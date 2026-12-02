#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  cat <<'EOF'
Usage: ./scripts/dev/run-release.sh

Build and run Toastty in Release configuration in the current terminal.
Set app environment variables on the command line or export them first.
ARCH defaults to arm64. Set ARCH=x86_64 for an Intel Mac.
EOF
  exit 0
fi
if [[ $# -ne 0 ]]; then
  printf 'Usage: ./scripts/dev/run-release.sh\n' >&2
  exit 2
fi

root_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
derived_path="$root_dir/artifacts/dev-runs/release/Derived"
app_path="$derived_path/Build/Products/Release/Toastty.app"
cd "$root_dir"

./scripts/dev/bootstrap-worktree.sh
xcodebuild \
  -workspace toastty.xcworkspace \
  -scheme ToasttyApp-Release \
  -configuration Release \
  -destination "platform=macOS,arch=${ARCH:-arm64}" \
  -derivedDataPath "$derived_path" \
  build

# A Toastty terminal or agent can inherit the socket of the app that launched it.
unset TOASTTY_SOCKET_PATH
export TOASTTY_DEV_WORKTREE_ROOT="$root_dir"
export TOASTTY_RUNTIME_LABEL="${TOASTTY_RUNTIME_LABEL:-dev-release}"
export TOASTTY_DERIVED_PATH="$derived_path"

printf 'Launching %s\n' "$app_path"
exec "$app_path/Contents/MacOS/Toastty"
