#!/bin/bash
# Fails unless a built binary's values came from PROFILE: it must carry the sha256 marker scripts/profile-swift.sh
# wrote for that file. Every binary that reads a BuildProfile value keeps it. Reads the binary only; never runs it.
#   scripts/check-burn-profile.sh BINARY PROFILE
set -euo pipefail

usage="usage: check-burn-profile.sh BINARY PROFILE"
binary="${1:?${usage}}"
profile="${2:?${usage}}"
[[ -f "${binary}" && -f "${profile}" ]] || { echo "check-burn-profile: no ${binary} or ${profile}" >&2; exit 1; }
digest="$(shasum -a 256 < "${profile}" | cut -d' ' -f1)"
grep -qaF "burn-profile-swift-sha256:${digest}" "${binary}" \
  || { echo "check-burn-profile: ${binary} was not built from ${profile}" >&2; exit 1; }
