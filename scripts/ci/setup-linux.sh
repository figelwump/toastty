#!/usr/bin/env bash
# Install distro-native headers and the same Swift release on both CI images.
set -euo pipefail

swift_version=6.4.1
. /etc/os-release
case "$ID:$VERSION_ID" in
  ubuntu:24.04|ubuntu:26.04) ;;
  *) echo "Unsupported hosted Linux image: $ID $VERSION_ID" >&2; exit 1 ;;
esac
test "$(uname -m)" = x86_64
# Key the native Ghostty cache by the actual distro, not the moving runner label.
printf 'image=ubuntu-%s\n' "$VERSION_ID" >>"${GITHUB_OUTPUT:?}"

# Read only Ubuntu's own archive. The hosted images also list third-party
# sources (such as packages.microsoft.com) that nothing here installs from,
# and one of them failing must not fail the setup. Every apt-get call below
# uses this list; List-Cleanup=0 keeps the other sources' cached lists.
ubuntu_sources=/etc/apt/sources.list.d/ubuntu.sources
test -f "$ubuntu_sources" || { echo "Missing $ubuntu_sources" >&2; exit 1; }
apt_ubuntu_only=(
  -o "Dir::Etc::SourceList=$ubuntu_sources"
  -o Dir::Etc::SourceParts=-
)
sudo apt-get "${apt_ubuntu_only[@]}" -o APT::Get::List-Cleanup=0 update
sudo apt-get "${apt_ubuntu_only[@]}" install -y --no-install-recommends \
  build-essential pkg-config python3 bubblewrap dbus-daemon gpg jq netcat-openbsd uuid-runtime \
  adwaita-icon-theme desktop-file-utils fakeroot fonts-dejavu-core \
  libgtk-4-dev libgtk-4-bin libadwaita-1-dev \
  gstreamer1.0-tools gstreamer1.0-plugins-good \
  libwebkitgtk-6.0-dev libegl-dev libgl1-mesa-dri libegl-mesa0 \
  libcurl4-openssl-dev libedit-dev libicu-dev libsqlite3-dev libxml2-dev \
  libncurses-dev libzstd-dev zlib1g-dev

# Ubuntu 24.04's opt-in AppArmor profile lets WebKit's bubblewrap sandbox
# start on the hosted image without relaxing the system-wide restriction.
probe_bwrap() {
  bwrap --unshare-user --unshare-pid --ro-bind / / /usr/bin/true
}
if [[ "$VERSION_ID" == 24.04 && "${GITHUB_ACTIONS:-}" == true ]] && ! probe_bwrap; then
  sudo apt-get "${apt_ubuntu_only[@]}" install -y --no-install-recommends apparmor-profiles
  sudo apparmor_parser -r -W /usr/share/apparmor/extra-profiles/bwrap-userns-restrict
  probe_bwrap
fi

swift_dir="${RUNNER_TEMP:?}/swift-$swift_version"
swift_dist="swift-$swift_version-RELEASE-ubuntu$VERSION_ID"
ubuntu_id="${VERSION_ID/./}"
swift_url="https://download.swift.org/swift-$swift_version-release/ubuntu$ubuntu_id/swift-$swift_version-RELEASE/$swift_dist.tar.gz"
swift_download="$(mktemp -d "${RUNNER_TEMP:?}/swift-download.XXXXXX")"
trap 'rm -rf -- "$swift_download"' EXIT
mkdir -m 700 "$swift_download/gnupg"
curl -fsSL --retry 3 "$swift_url" -o "$swift_download/swift.tar.gz"
curl -fsSL --retry 3 "$swift_url.sig" -o "$swift_download/swift.tar.gz.sig"
# Source: https://www.swift.org/keys/active/ (the single Swift 6.x release key).
# To rotate, download only the new release key and check its primary fingerprint
# with gpg --show-keys --with-fingerprint against Swift's published fingerprint.
# Update the checked-in key and its pin together, then verify a signed CI install.
swift_release_key="$(dirname -- "${BASH_SOURCE[0]}")/keys/release-key-swift-6.x.asc"
swift_release_fingerprint=52BB7E3DE28A71BE22EC05FFEF80A866B47A981F
gpg --batch --homedir "$swift_download/gnupg" --import "$swift_release_key"
gpg --batch --homedir "$swift_download/gnupg" --status-fd 1 \
  --verify "$swift_download/swift.tar.gz.sig" "$swift_download/swift.tar.gz" \
  | awk -v pinned="$swift_release_fingerprint" '$2 == "VALIDSIG" && ($3 == pinned || $NF == pinned) { valid=1 } END { exit !valid }'
mkdir -p "$swift_dir"
tar -xzf "$swift_download/swift.tar.gz" --strip-components=1 -C "$swift_dir"
"$swift_dir/usr/bin/swift" --version
printf 'TOASTTY_SWIFT_TOOLCHAIN=%s\n' "$swift_dir" >>"${GITHUB_ENV:?}"
printf '%s/usr/bin\n' "$swift_dir" >>"${GITHUB_PATH:?}"
