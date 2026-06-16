#!/usr/bin/env bash
# Download, build, and install the latest cmake from source.  Try to build
# static binaries that can simply be copied to other machines (possibly
# running legacy OS) and Just Work (TM).
#
# This script also downloads and builds static OpenSSL as a necessity,
# since it's a dependency of CMake.  Can use this script as a starting
# point for statically building `git` binaries, since that also requires
# OpenSSL to be useful for everyday use.
#
# Set `PREFIX` environment variable to specify a custom install dir.  If
# unset, install dir defaults to `THIS-SCRIPT'S-CONTAINING-DIR/.install`.
#
# TODO:
# - [ ] Support Windows build target (amd64)
# - [ ] Support Windows build host (auto-install Git Bash?)
# - [ ] Support Mac OS build target (amd64 and aarch64)
# - [ ] Support Mac OS build host
# - [ ] Auto-install prerequisites `jq` and `zig`
# - [ ] Use `wget` as downloader if `curl` isn't available
# - [ ] Add `--clean` flag to re-download and build from scratch
set -eo pipefail

self="$(basename "$0")"
here="$(cd "$(dirname "$0")" && pwd)"
export PREFIX="${PREFIX:-"$here/.install"}"
dbg() { true && (printf '[DBG]: '; printf "$@") >&2 || :; }
error() { (printf '\n%s: ERROR: ' "$self"; printf "$@") >&2; exit 1; }
unquote_json() { sed -E 's|^.*"([^"]+)".*$|\1|'; }

# Target host CPU/OS by default.
TARGET_CPU="$(printf '%s' "${TARGET_CPU:-$(uname -m)}" | tr [A-Z] [a-z])"
TARGET_OS="$(printf '%s' "${TARGET_OS:-$(uname -s)}" | tr [A-Z] [a-z])"

case "$TARGET_OS" in
  win*|mingw*|msys*|cygwin*) TARGET_OS=windows;;
  darwin*) TARGET_OS=macos;;
esac
case "$TARGET_CPU" in
  x86_64|x64|amd64) TARGET_CPU=x86_64;;
  arm64|aarch64) TARGET_CPU=aarch64;;
esac

# Determine zig's target triple based on CPU/OS.
if [ "$TARGET_OS" = windows ] && [ "$TARGET_CPU" = aarch64 ]; then
  target_triple="aarch64-windows-gnu"
elif [ "$TARGET_OS" = windows ] && [ "$TARGET_CPU" = x86_64 ]; then
  target_triple="x86_64-windows-msvc"
elif [ "$TARGET_OS" = linux ]; then
  target_triple="$TARGET_CPU-linux-musl"
elif [ "$TARGET_OS" = macos ]; then
  target_triple="$TARGET_CPU-macos.13"
else
  error 'unsupported CPU/OS target: %s\n' "$TARGET_CPU/$TARGET_OS"
fi
dbg 'zig target triple: %s\n' "$target_triple"

### Check prerequisites.
check_prereq() {
  command -v "$1" >/dev/null 2>&1 && return
  printf '%s: ERROR: missing prerequisite %s.\n' "$self" "'$1'" >&2
  shift; [ $# -gt 0 ] && printf "$@" >&2
  exit 1
}
check_prereq 'curl'
check_prereq 'zig'
check_prereq 'jq'

if command -v sha256sum >/dev/null 2>&1; then
  :
elif command -v shasum >/dev/null 2>&1; then
  sha256sum() { command shasum -a 256 "$@"; }
else
  error "missing prerequisite 'sha256sum'.\\n"
fi

# Use Github API to determine latest release of project $1, where $1 is
# GITHUB-ACCOUNT/PROJECT-NAME (e.g., "burntsushi/ripgrep" to get latest
# ripgrep).  Output a JSON object with info about the latest release.
gh_latest_release() {
  (set -eo pipefail
  local filter='(rc|alpha|beta|nightly)'
  dbg 'Getting latest stable %s...\n' "'$(sed 's#.*/##' <<< "$1")'"
  # Get a JSON array of the project's releases.
  curl -kfsSL \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2026-03-10" \
    "https://api.github.com/repos/$1/releases" |
  # Determine latest STABLE release (no betas, prereleases, etc).
  jq '[ .[]
    # Filter out releases tagged "-rc", "-alpha", etc.
    | select(.tag_name | test("[_-]'"$filter"'[_-]?([0-9]+|\\\\b)") | not)

    # Filter out releases explicitly marked prerelease.
    | select(.prerelease | not)
    ]
    # Sort by version.
    | sort_by(.tag_name | sub("^.*?(?<x>[0-9]+(\\.[0-9]+)*).*$"; "\(.x)")
              | split(".") | map(tonumber))
    # Last element is latest release.
    .[-1]')
}

# Read JSON Github asset array from stdin and retrieve the asset whose
# "browser_download_url" matches the given jq regex $1.
gh_getbyurl() {
  jq '.assets[] | select(.browser_download_url | test("'"$1"'"; "i"))'
}

# Escape string $1 to make it usable in a jq regex.
jqreesc() {
  sed -e 's#\([].*+?^$()|{}\[]\)#\\\1#g' -e 's#\(["\]\)#\\\1#g' <<< "$1"
}

# Download a given URL $1 to directory $2.  Optionally give a SHA hash $3
# to verify the download.  Skip the download if a local copy already exists
# and its SHA matches the given SHA.
download_and_extract() {
  local url="$1" dldir="$2" expected_sha="$3"
  local pkg="${url##*/}"
  if [ -z "$url" ] || [ -z "$dldir" ]; then
    printf '%s: ERROR: bad arguments\n' "${FUNCNAME[0]}" >&2
    printf 'Usage: %s URL DST-DIR [SHA]\n' "${FUNCNAME[0]}" >&2
    exit 1
  fi
  mkdir -p "$dldir"
  [ -d "$dldir" ] || error 'could not mkdir %s\n' "'$dldir'"

  # Don't download if we can verify that we already have it.
  local actual_sha= skip_download=false
  if [ -f "$dldir/$pkg" ] && [ -r "$dldir/$pkg" ]; then
    actual_sha="$(sha256sum "$dldir/$pkg" | awk '{print $1}')"
    if [ -n "$expected_sha" ] && [ "$actual_sha" = "$expected_sha" ]; then
      dbg 'Already have %s; skipping download.\n' "$pkg"
      skip_download=true
    fi
  fi
  if ! $skip_download; then
    dbg 'Downloading %s...\n' "'$url'"
    curl -kfL "$url" > "$dldir/$pkg"
    actual_sha="$(sha256sum "$dldir/$pkg" | awk '{print $1}')"

    if [ -n "$expected_sha" ] && [ "$actual_sha" != "$expected_sha" ]; then
      printf '%s: ERROR: downloaded package corrupted.\n' "$self" >&2
      printf '  expected sha = %s\n' "'$expected_sha'" >&2
      printf '  actual sha   = %s\n' "'$actual_sha'" >&2
      printf 'Check your network and firewall settings.\n' >&2
      exit 1
    fi
  fi

  dbg 'Extracting %s...\n' "'$pkg'"
  case "$pkg" in
    *.tar.gz|*.tgz)  (cd "$dldir" && tar xzf "$pkg");;
    *.tar.bz2|*.tbz) (cd "$dldir" && tar xjf "$pkg");;
    *.tar.xz|*.txz)  (cd "$dldir" && tar xJf "$pkg");;
    *zip)            (cd "$dldir" && unzip -q "$pkg");;
    *) error 'unrecogized archive format: %s\n' "$pkg"
  esac
}

### OpenSSL ###

# Download latest OpenSSL source.
openssl_latest_json="$(gh_latest_release "openssl/openssl")"
#printf 'openssl_asset_json =\n%s\n' "$openssl_latest_json"
openssl_latest_tag="$(jq -r '.tag_name' <<< "$openssl_latest_json")"
openssl_asset_json="$(printf '%s' "$openssl_latest_json" |
                      gh_getbyurl "$(jqreesc "$openssl_latest_tag.tar.gz")\$")"
openssl_download_url="$(jq -r '.browser_download_url' <<< "$openssl_asset_json")"
openssl_expected_sha="$(jq -r '.digest' <<< "$openssl_asset_json" | sed 's|^.*:||')"
dbg 'OpenSSL latest tag: %s\n' "'$openssl_latest_tag'"
dbg 'OpenSSL download URL: %s\n' "'$openssl_download_url'"
dbg 'OpenSSL expected SHA: %s\n' "'$openssl_expected_sha'"

download_and_extract \
  "$openssl_download_url" "$here/.download/openssl" "$openssl_expected_sha"

# Build OpenSSL.
srcdir="$(ls -1d "$here"/.download/openssl/*/ | tail -n1)"
dbg 'srcdir: |%s|\n' "$srcdir"
(
  cd "$srcdir"
  export CC="zig cc -target $target_triple -static"
  export CXX="zig c++ -target $target_triple -static"
  export CFLAGS="-O2 -fno-strict-aliasing -g0"
  export CXXFLAGS="$CFLAGS"
  flag_parallel="$(nproc)" &&
    flag_parallel="-j$(( ($flag_parallel + 1) / 2 ))" ||
    flag_parallel=''
  dbg 'flag_parallel = %s\n' "'$flag_parallel'"

  [ "$TARGET_OS" = linux ] || error '!!! TODO: Windows and Mac OS support !!!\n'
  if [ -f .build-success ]; then
    dbg 'OpenSSL already built; skipping.\n'
  else
    ./Configure linux-generic64 no-shared --prefix="$PREFIX" &&
    make $flag_parallel &&
    make install &&
    touch .build-success &&
    (printf '\nSuccessfully installed to %s.\n' "'$PREFIX'"; :) ||
    error 'build/install failed.\n'
  fi
)

### CMake ###

cmake_latest_json="$(gh_latest_release "kitware/cmake")"
cmake_latest_tag="$(jq -r '.tag_name' <<< "$cmake_latest_json" | sed 's|^v||')"
dbg 'Latest stable release: %s\n' "$cmake_latest_tag"

# Get the download url and hash for our specific target cpu/os.
if [ "$TARGET_OS" = macos ]; then
  cmake_bin_archive="macos-universal"
elif [ "$TARGET_OS" = windows ] && [ "$TARGET_CPU" = aarch64 ]; then
  cmake_bin_archive="windows-arm64"
else
  cmake_bin_archive="$TARGET_OS-$TARGET_CPU"
fi
cmake_bin_archive="$(jqreesc "$cmake_bin_archive")"
cmake_asset_json="$(printf '%s' "$cmake_latest_json" | jq '.assets[] |
  select(.browser_download_url | test("'"$cmake_bin_archive"'"; "i")) |
  select(.content_type | contains("zip"))')"
cmake_download_url="$(jq -r '.browser_download_url' <<< "$cmake_asset_json")"
cmake_expected_sha="$(jq -r '.digest' <<< "$cmake_asset_json" | sed 's|^.*:||')"
dbg 'Download URL: %s\n' "$cmake_download_url"
dbg 'Expected SHA: %s\n' "$cmake_expected_sha"
#printf 'cmake_asset_json =\n%s\n' "$cmake_asset_json"

cmake_src_archive="$(jqreesc "cmake-$cmake_latest_tag.tar.gz")"
#cmake_src_archive="$(printf '%s' "cmake-$cmake_latest_tag.tar.gz" |
#  sed -e 's#\([].*+?^$"()|{}\[]\)#\\\1#g' -e 's#\\#\\\\#g')"
cmake_src_asset_json="$(printf '%s' "$cmake_latest_json" | jq '.assets[] |
  select(.browser_download_url | test("'"$cmake_src_archive"'"; "i")) |
  select(.content_type | contains("zip"))')"
cmake_src_download_url="$(jq -r '.browser_download_url' <<< "$cmake_src_asset_json")"
cmake_src_expected_sha="$(jq -r '.digest' <<< "$cmake_src_asset_json" | sed 's|^.*:||')"
dbg 'Source download URL: %s\n' "$cmake_src_download_url"
dbg 'Source expected SHA: %s\n' "$cmake_src_expected_sha"
#printf 'cmake_src_asset_json =\n%s\n' "$cmake_src_asset_json"

### Download and extract cmake.
download_and_extract \
  "$cmake_download_url" "$here/.download/cmake/dist" "$cmake_expected_sha"
download_and_extract \
  "$cmake_src_download_url" "$here/.download/cmake/src" "$cmake_src_expected_sha"

### Build and install cmake.
srcdir="$(ls -1d "$here"/.download/cmake/src/*/ | tail -n1)"
dbg 'srcdir: |%s|\n' "$srcdir"
(
  cd "$srcdir"
  export OPENSSL_ROOT_DIR="$here/.install"
  if true; then
    export CC="zig cc -target $target_triple -static -Wl,-z,stack-size=2097152"
    export CXX="zig c++ -target $target_triple -static -Wl,-z,stack-size=2097152"
  else
    # Use system linker if the '-Wl,-z,stack-size' shenanigans don't get
    # zig's built-in linker to work.
    command -v lld >/dev/null 2>&1 &&
      flag_ld='-fuse-ld=lld -Wno-unused-command-line-argument' ||
      flag_ld='-fuse-ld=ld -Wno-unused-command-line-argument'
    export CC="zig cc -target $target_triple -static $flag_ld"
    export CXX="zig c++ -target $target_triple -static $flag_ld"
  fi
  export CFLAGS='-O2 -fno-strict-aliasing -g0'
  export CXXFLAGS="$CFLAGS -Wno-deprecated-literal-operator"
  flag_parallel="$(nproc)" &&
    flag_parallel="--parallel=$(( ($flag_parallel + 1) / 2 ))" ||
    flag_parallel=''
  dbg 'flag_parallel = %s\n' "'$flag_parallel'"

  if [ -f .build-success ]; then
    dbg 'OpenSSL already built; skipping.\n'
  else
    ./bootstrap --prefix="$PREFIX" $flag_parallel &&
    make &&
    make install &&
    touch .build-success &&
    (printf '\nSuccessfully installed to %s.\n' "'$PREFIX'"; :) ||
    error 'build/install failed.\n'
  fi
)
