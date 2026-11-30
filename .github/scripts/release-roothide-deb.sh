#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
LOADER_ROOT="$REPO_ROOT/packages/loader"
IOS_ROOT="$LOADER_ROOT/ios"
PACKAGE_DIR="$IOS_ROOT/packages"

fail() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || fail "required command not found: $1"
}

[[ "$(uname -s)" == "Darwin" ]] || fail "RootHide iOS packaging must run on macOS"
[[ -n "${THEOS:-}" && -d "$THEOS/makefiles" ]] || fail "THEOS is unset or its makefiles directory is missing"

export THEOS_PACKAGE_SCHEME="${THEOS_PACKAGE_SCHEME:-roothide}"
[[ "$THEOS_PACKAGE_SCHEME" == "roothide" ]] || fail "THEOS_PACKAGE_SCHEME must be roothide"
export FINALPACKAGE=1

require_command unbound-tools
require_command gmake
require_command dpkg-deb
require_command shasum
require_command gh

# Actions supplies GH_TOKEN. Locally, fall back to the token from gh auth login.
if [[ -z "${GH_TOKEN:-}" ]]; then
  if [[ -n "${GITHUB_TOKEN:-}" ]]; then
    export GH_TOKEN="$GITHUB_TOKEN"
  else
    GH_TOKEN="$(gh auth token 2>/dev/null)" || fail "GH_TOKEN is missing and gh is not authenticated"
    export GH_TOKEN
  fi
fi

repository="${GITHUB_REPOSITORY:-jumeny/unbound}"
target_sha="${GITHUB_SHA:-$(git -C "$REPO_ROOT" rev-parse HEAD)}"

mkdir -p "$PACKAGE_DIR"
rm -f "$PACKAGE_DIR"/*.deb "$PACKAGE_DIR"/*.deb.sha256

loader_version="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$LOADER_ROOT/version.json")"
[[ -n "$loader_version" ]] || fail "could not read loader version from version.json"

# unbound-tools expects to run from packages/loader when stamping ios/control.
(cd "$LOADER_ROOT" && unbound-tools loader-version --set "$loader_version")

printf 'Building Unbound RootHide %s\n' "$loader_version"
printf 'Source commit: %s\n' "$target_sha"
printf 'Package scheme: %s\n' "$THEOS_PACKAGE_SCHEME"
printf 'Theos: %s\n' "$THEOS"

unbound-tools build tweak \
  --root "$LOADER_ROOT" \
  --configuration release \
  --non-interactive

shopt -s nullglob
packages=("$PACKAGE_DIR"/*.deb)
[[ "${#packages[@]}" -eq 1 ]] || {
  printf 'Expected exactly one .deb, found %s\n' "${#packages[@]}" >&2
  printf '%s\n' "${packages[@]}" >&2
  exit 1
}

deb="${packages[0]}"
deb_name="$(basename "$deb")"
checksum="$deb.sha256"
checksum_name="$(basename "$checksum")"

dpkg-deb --info "$deb"

package_name="$(dpkg-deb -f "$deb" Package)"
architecture="$(dpkg-deb -f "$deb" Architecture)"
package_version="$(dpkg-deb -f "$deb" Version)"

[[ "$package_name" == "app.unbound.ios" ]] || fail "unexpected package name: $package_name"
[[ "$architecture" == "iphoneos-arm64e" ]] || fail "unexpected Debian architecture: $architecture"
[[ "$package_version" == "$loader_version" ]] || fail "expected version $loader_version, got $package_version"

# Store a portable checksum line that can be checked from the package directory.
(
  cd "$PACKAGE_DIR"
  shasum -a 256 "$deb_name" > "$checksum_name"
  shasum -a 256 --check "$checksum_name"
)

tag="roothide-v$package_version"
title="Unbound RootHide $package_version"
notes="RootHide build from the jumeny/unbound fork. Architecture: iphoneos-arm64e. Integrity verification remains enabled; this fork build may not carry the upstream attestation."

printf '\nPublishing %s (%s)\n' "$deb_name" "$architecture"

if gh release view "$tag" --repo "$repository" >/dev/null 2>&1; then
  # Re-running the same version replaces only these two release assets.
  gh release upload "$tag" "$deb" "$checksum" --clobber --repo "$repository"
  gh release edit "$tag" --repo "$repository" --title "$title" --notes "$notes"
else
  gh release create "$tag" "$deb" "$checksum" \
    --repo "$repository" \
    --target "$target_sha" \
    --title "$title" \
    --notes "$notes"
fi

# Verify the release actually contains both expected files before succeeding.
assets="$(gh release view "$tag" --repo "$repository" --json assets --jq '.assets[].name')"
grep -Fxq "$deb_name" <<< "$assets" || fail "release is missing $deb_name"
grep -Fxq "$checksum_name" <<< "$assets" || fail "release is missing $checksum_name"
release_url="$(gh release view "$tag" --repo "$repository" --json url --jq '.url')"

sha256="$(awk '{print $1}' "$checksum")"
printf '\nPublished release: %s\n' "$release_url"
printf 'Package: %s\nVersion: %s\nArchitecture: %s\nSHA-256: %s\n' \
  "$package_name" "$package_version" "$architecture" "$sha256"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    printf '### RootHide release published\n\n'
    printf '| Field | Value |\n|---|---|\n'
    printf '| Release | %s |\n' "$release_url"
    printf '| Package | %s |\n' "$package_name"
    printf '| Version | %s |\n' "$package_version"
    printf '| Architecture | %s |\n' "$architecture"
    printf '| Asset | %s |\n' "$deb_name"
    printf '| SHA-256 | %s |\n' "$sha256"
  } >> "$GITHUB_STEP_SUMMARY"
fi
