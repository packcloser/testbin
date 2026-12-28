#!/usr/bin/env bash
# Require every Mach-O under the given directories to record one macOS as the
# oldest it runs on.
#   macos-floor.sh <version> <directory>...
# zig records its own default where a target names no version, and a zig bump
# moves it: the zig and Rust targets name it (.justfile).
set -euo pipefail
export LC_ALL=C

want=${1:?macOS version}
shift
[ $# -gt 0 ] || { echo "macos-floor: no directory given" >&2; exit 1; }

files=$(find "$@" -type f | sort)
count=0
while IFS= read -r file; do
  minos=$(otool -l "${file}" 2> /dev/null | awk '$1 == "minos" { print $2; exit }')
  # Not a Mach-O: a licence, a script.
  [ -n "${minos}" ] || continue
  count=$((count + 1))
  if [ "${minos}" != "${want}" ]; then
    echo "macos-floor: ${file} is built for macOS ${minos} and later, expected ${want}" >&2
    exit 1
  fi
done <<< "${files}"
[ "${count}" -gt 0 ] || { echo "macos-floor: no Mach-O under $*" >&2; exit 1; }
echo "macos-floor: ${count} binaries run on macOS ${want} and later"
