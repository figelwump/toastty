#!/usr/bin/env bash
# Build Linux release packages from one release build.
#
# Usage: scripts/linux/package.sh --version X.Y.Z [--build-number N]
#          [--format deb|appimage|snap|flatpak|all]... [--no-build]
#
# Formats default to deb and appimage, the two published on GitHub Releases
# (scripts/release/publish-linux-release.sh); `all` adds the snap and Flatpak
# drafts.
#
# Output: artifacts/release/linux/<version>-<build>/
#   toastty_<version>-<build>_amd64.deb
#   Toastty-<version>-x86_64.AppImage (+ .zsync for AppImage updaters)
#   toastty_<version>_amd64.snap          (needs snapcraft)
#   com.GiantThings.toastty-<version>.flatpak  (needs flatpak-builder)
#   package-metadata.env
#
# Every format wraps the stage that `install.sh --prefix /usr --destdir`
# produces. The Flatpak builds from source
# inside the GNOME SDK instead. Formats whose tools are missing fail with the
# command to install them; the others still build.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
version=""
build_number="1"
formats=()
build=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) version="$2"; shift ;;
    --build-number) build_number="$2"; shift ;;
    --format) formats+=("$2"); shift ;;
    --no-build) build=0 ;;
    -h|--help) sed -n '2,22p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "package.sh: unknown argument: $1" >&2; exit 64 ;;
  esac
  shift
done
[[ -n "$version" ]] || { echo "package.sh: --version is required" >&2; exit 64; }
[[ "$version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || { echo "package.sh: version must look like 1.2.3" >&2; exit 64; }
[[ ${#formats[@]} -gt 0 ]] || formats=(deb appimage)
if [[ " ${formats[*]} " == *" all "* ]]; then formats=(deb appimage snap flatpak); fi

app_id=com.GiantThings.toastty
github_repo="${TOASTTY_GITHUB_REPO:-figelwump/toastty}"
arch_deb=amd64
arch_appimage=x86_64
[[ "$(uname -m)" == "x86_64" ]] || { echo "package.sh: only x86_64 is supported for now" >&2; exit 1; }

out="$repo_root/artifacts/release/linux/$version-$build_number"
work="$out/work"
rm -rf "$work"
mkdir -p "$out" "$work"
stage="$work/stage"

log() { printf '[package] %s\n' "$*"; }

source_commit="$(git -C "$repo_root" rev-parse HEAD)"
source_dirty=0
[[ -z "$(git -C "$repo_root" status --porcelain)" ]] || source_dirty=1
source_verified=0
ghostty_prefix="${TOASTTY_GHOSTTY_PREFIX:-$repo_root/linux/.deps/ghostty}"
ghostty_builder="$repo_root/linux/ghostty/build-libghostty.sh"
ghostty_pin="$(sed -nE 's/^GHOSTTY_COMMIT="([0-9a-f]{40})"$/\1/p' "$ghostty_builder")"
ghostty_hash="$( { echo "$ghostty_pin"; cat "$repo_root"/linux/ghostty/patches/*.patch; } | sha256sum | cut -d' ' -f1)"

# --- Build and stage ---------------------------------------------------------

if [[ "$build" == "1" ]]; then
  log "Release build"
  "$repo_root/scripts/linux/build.sh" --release --product toastty-linux --product toastty --product toastty-agent-shim --product toastty-crash-backtrace
  if [[ -n "$ghostty_pin" && -f "$ghostty_prefix/ghostty-metadata.env" ]] &&
    grep -qxF "GHOSTTY_COMMIT=$ghostty_pin" "$ghostty_prefix/ghostty-metadata.env" &&
    grep -qxF "GHOSTTY_SOURCE_HASH=$ghostty_hash" "$ghostty_prefix/ghostty-metadata.env"; then
    source_verified=1
  else
    log "Ghostty provenance is unavailable; these packages cannot be published"
  fi
else
  log "Using existing binaries without release provenance; these packages cannot be published"
fi

log "Staging /usr into $stage"
"$repo_root/scripts/linux/install.sh" --release --no-build --prefix /usr --destdir "$stage" >/dev/null
libdir="$stage/usr/lib/toastty"
printf '%s\n%s\n' "$version" "$build_number" > "$libdir/share/toastty/version"

# AppStream release entry for this version.
metainfo="$stage/usr/share/metainfo/$app_id.metainfo.xml"
release_date="$(date -u +%Y-%m-%d)"
python3 - "$metainfo" "$version" "$release_date" <<'PY'
import re, sys
path, version, date = sys.argv[1:]
text = open(path).read()
entry = f'    <release version="{version}" date="{date}"/>\n'
if "<releases>" in text:
    text = text.replace("<releases>\n", "<releases>\n" + entry, 1)
else:
    text = text.replace("</component>", f"  <releases>\n{entry}  </releases>\n</component>", 1)
open(path, "w").write(text)
PY

# Packages install as root: 0755 directories and executables, 0644 files,
# whatever the build user's umask was.
chmod -R u+rwX,go+rX,go-w "$stage"

declare -A produced=()
declare -A failed=()

# --- .deb ----------------------------------------------------------------------

# Debian package names (with a minimum version) for the system libraries the
# staged ELF files link directly (DT_NEEDED), skipping the ones the stage
# bundles. Their own dependencies come in through those packages.
deb_depends() {
  local -A packages=()
  # Dictation runs this tool and loads its audio-source plugins at runtime.
  packages["gstreamer1.0-tools"]=1
  packages["gstreamer1.0-plugins-good"]=1
  local -A bundled=()
  local file name path package installed
  for file in "$libdir"/lib/*.so*; do bundled["$(basename "$file")"]=1; done
  while IFS= read -r file; do
    file "$file" | grep -q 'ELF' || continue
    local resolved
    resolved="$(LD_LIBRARY_PATH="$libdir/lib" ldd "$file" 2>/dev/null)"
    while IFS= read -r name; do
      [[ -n "${bundled[$name]:-}" ]] && continue
      path="$(awk -v n="$name" '$1 == n && $3 ~ /^\// {print $3; exit}' <<<"$resolved")"
      [[ -n "$path" ]] || continue
      package="$(dpkg -S "$(readlink -f "$path")" 2>/dev/null | head -n1 | cut -d: -f1)" \
        || package="$(dpkg -S "$path" 2>/dev/null | head -n1 | cut -d: -f1)" || true
      [[ -n "$package" ]] && packages["$package"]=1
    done < <(objdump -p "$file" 2>/dev/null | awk '$1 == "NEEDED" {print $2}')
  done < <(find "$libdir/bin" "$libdir/lib" "$libdir/libexec" -type f 2>/dev/null)
  local -a entries=()
  for package in "${!packages[@]}"; do
    installed="$(dpkg-query -W -f='${Version}' "$package" 2>/dev/null)"
    # The upstream part of the version, so a rebuild of the same library still satisfies it.
    installed="${installed#*:}"
    installed="${installed%%-*}"
    entries+=("$package (>= $installed)")
  done
  printf '%s\n' "${entries[@]}" | sort | paste -sd, | sed 's/,/, /g'
}

build_deb() {
  command -v dpkg-deb >/dev/null && command -v fakeroot >/dev/null \
    || { echo "install dpkg-deb and fakeroot (sudo apt install dpkg fakeroot)"; return 1; }
  local root="$work/deb"
  rm -rf "$root"
  cp -a "$stage" "$root"
  mkdir -p "$root/DEBIAN" "$root/etc/apparmor.d"
  # WebKit's sandbox needs an AppArmor profile on Ubuntu 24.04 and later.
  install -m 0644 "$repo_root/linux/packaging/deb/toastty.apparmor" "$root/etc/apparmor.d/toastty"
  chmod 0755 "$root/etc" "$root/etc/apparmor.d"
  echo /etc/apparmor.d/toastty > "$root/DEBIAN/conffiles"
  install -m 0755 "$repo_root/linux/packaging/deb/postinst" "$repo_root/linux/packaging/deb/postrm" "$root/DEBIAN/"
  local depends installed_size maintainer
  # Like dh_make: DEBFULLNAME/DEBEMAIL, else the git identity.
  maintainer="${DEBFULLNAME:-$(git -C "$repo_root" config user.name)} <${DEBEMAIL:-$(git -C "$repo_root" config user.email)}>"
  depends="$(deb_depends)"
  installed_size="$(du -sk --exclude=DEBIAN "$root" | cut -f1)"
  cat > "$root/DEBIAN/control" <<EOF
Package: toastty
Version: $version-$build_number
Architecture: $arch_deb
Maintainer: $maintainer
Installed-Size: $installed_size
Depends: $depends
Section: x11
Priority: optional
Homepage: https://github.com/figelwump/toastty
Description: Terminal workspaces for running and following coding agents
 Toastty is a GTK terminal workspace app built on Ghostty, with split panes,
 workspace tabs, browser and document panels, and managed coding agents.
EOF
  (cd "$root" && find usr -type f -print0 | sort -z | xargs -0 md5sum > DEBIAN/md5sums)
  local deb="$out/toastty_${version}-${build_number}_${arch_deb}.deb"
  fakeroot dpkg-deb --build --root-owner-group -Zxz "$root" "$deb" >/dev/null
  produced[deb]="$deb"
}

# --- AppImage ----------------------------------------------------------------

# appimagetool: scripts/linux/fetch-appimagetool.sh installs the pinned one at
# linux/.deps/tools/appimagetool-x86_64.AppImage; APPIMAGETOOL or PATH override it.
appimagetool="${APPIMAGETOOL:-$(command -v appimagetool || echo "$repo_root/linux/.deps/tools/appimagetool-x86_64.AppImage")}"

build_appimage() {
  [[ -x "$appimagetool" ]] \
    || { echo "appimagetool not found: run scripts/linux/fetch-appimagetool.sh, or set APPIMAGETOOL"; return 1; }
  local appdir="$work/AppDir"
  rm -rf "$appdir"
  mkdir -p "$appdir"
  cp -a "$stage/usr" "$appdir/usr"
  cat > "$appdir/AppRun" <<'EOF'
#!/bin/sh
# Toastty AppImage entry point. GTK 4, libadwaita and WebKitGTK 6.0 come from
# the host; Toastty, Ghostty and the Swift runtime are bundled.
here="$(dirname "$(readlink -f "$0")")"
case "$(basename "${ARGV0:-$0}")" in
  toastty) exec "$here/usr/lib/toastty/bin/toastty" "$@" ;;
esac
exec "$here/usr/lib/toastty/bin/toastty-linux" "$@"
EOF
  chmod 0755 "$appdir/AppRun"
  sed -e "s|^Exec=.*|Exec=toastty-linux|" -e "s|^TryExec=.*|TryExec=toastty-linux|" \
    "$stage/usr/share/applications/$app_id.desktop" > "$appdir/$app_id.desktop"
  cp "$stage/usr/share/icons/hicolor/256x256/apps/$app_id.png" "$appdir/$app_id.png"
  local image="$out/Toastty-$version-$arch_appimage.AppImage"
  # Update information for AppImageUpdate and other AppImage updaters: the
  # latest GitHub release's AppImage, diffed through its .zsync file.
  local update_info="gh-releases-zsync|${github_repo%%/*}|${github_repo#*/}|latest|Toastty-*-$arch_appimage.AppImage.zsync"
  rm -f "$image" "$image.zsync"
  (cd "$out" && ARCH="$arch_appimage" APPIMAGE_EXTRACT_AND_RUN=1 VERSION="$version" \
    "$appimagetool" --no-appstream --updateinformation "$update_info" "$appdir" "$image") >"$work/appimagetool.log" 2>&1 \
    || { tail -20 "$work/appimagetool.log"; return 1; }
  [[ -s "$image.zsync" ]] || { echo "appimagetool did not write $image.zsync"; return 1; }
  produced[appimage]="$image"
  produced[appimage_zsync]="$image.zsync"
}

# --- snap --------------------------------------------------------------------

build_snap() {
  command -v snapcraft >/dev/null \
    || { echo "install snapcraft (sudo snap install snapcraft --classic) and LXD, or run on Ubuntu 26.04 with --destructive-mode"; return 1; }
  local project="$work/snap"
  rm -rf "$project"
  mkdir -p "$project/snap"
  cp "$repo_root/linux/packaging/snap/snapcraft.yaml" "$project/snap/snapcraft.yaml"
  sed -i "s/^version: .*/version: '$version'/" "$project/snap/snapcraft.yaml"
  cp -a "$stage" "$project/stage"
  (cd "$project" && snapcraft pack ${TOASTTY_SNAPCRAFT_ARGS:-} --output "$out/toastty_${version}_${arch_deb}.snap") \
    || return 1
  produced[snap]="$out/toastty_${version}_${arch_deb}.snap"
}

# --- Flatpak -----------------------------------------------------------------

build_flatpak() {
  command -v flatpak-builder >/dev/null \
    || { echo "install flatpak and flatpak-builder (sudo apt install flatpak flatpak-builder), then: flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo"; return 1; }
  local manifest="$repo_root/linux/packaging/flatpak/$app_id.yml"
  local repo="$work/flatpak-repo"
  flatpak-builder --user --install-deps-from=flathub --force-clean --repo="$repo" \
    --default-branch="$version" "$work/flatpak-build" "$manifest" || return 1
  flatpak build-bundle "$repo" "$out/$app_id-$version.flatpak" "$app_id" "$version" || return 1
  produced[flatpak]="$out/$app_id-$version.flatpak"
}

for format in "${formats[@]}"; do
  log "Building $format"
  # Not in a subshell: build_* records its artifact in `produced`.
  if ! "build_$format" > "$work/$format.log" 2>&1; then
    failed[$format]=1
    printf 'warning: %s not built:\n' "$format" >&2
    tail -n 20 "$work/$format.log" >&2
  fi
done

{
  echo "TOASTTY_LINUX_VERSION=$version"
  echo "TOASTTY_LINUX_BUILD_NUMBER=$build_number"
  echo "TOASTTY_LINUX_SOURCE_COMMIT=$source_commit"
  if [[ "$(git -C "$repo_root" rev-parse HEAD)" != "$source_commit" || -n "$(git -C "$repo_root" status --porcelain)" ]]; then
    source_dirty=1
  fi
  echo "TOASTTY_LINUX_SOURCE_DIRTY=$source_dirty"
  echo "TOASTTY_LINUX_SOURCE_VERIFIED=$source_verified"
  echo "TOASTTY_LINUX_GLIBC=$(ldd --version | head -n1 | awk '{print $NF}')"
  for format in "${!produced[@]}"; do
    echo "TOASTTY_LINUX_${format^^}=${produced[$format]#"$repo_root/"}"
  done
} > "$out/package-metadata.env"

rm -rf "$work"
for format in "${!produced[@]}"; do log "built ${produced[$format]#"$repo_root/"}"; done
[[ ${#failed[@]} -eq 0 ]]
