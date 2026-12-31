#!/bin/bash
# Builds build/Burn.app (release), signed ad-hoc unless BURN_SIGNING_IDENTITY names a certificate.
# Never relaunches or kills anything: open the app yourself.
# BURN_REVISION and BURN_CHANNEL (brew, owner) are stamped into Info.plist before signing: `burn setup` tells builds
# apart by them.
set -euo pipefail
# cd follows only the paths given here, never an exported CDPATH.
unset CDPATH

root="$(cd "$(dirname "$0")/.." && pwd)"
app="${root}/build/Burn.app"
contents="${app}/Contents"
# The build profile: the identifying values this bundle carries. profile/public.json by
# default; another build passes BURN_PROFILE. Keys:
#   infoPlist          the Info.plist to bundle, relative to the profile file
#   bundleIdentifier   that Info.plist's CFBundleIdentifier (checked, so a profile names its identity)
#   controlIdentifier  burn-control's code signing identifier
#   loggerSubsystem    the log subsystem, compiled in (scripts/profile-swift.sh, Sources/BurnProfile)
# Any missing, empty or non-string value fails the build: it never falls back to another identity.
# Only an unset BURN_PROFILE means public; a set but empty one fails below.
profile="${BURN_PROFILE-${root}/profile/public.json}"
if [[ "${profile}" != /* || ! -f "${profile}" ]]; then
  echo "build-app: BURN_PROFILE must be an absolute path to a profile file, not '${profile}'" >&2
  exit 1
fi
# The non-empty string at key $2 of plist/JSON file $1, with no control characters. plutil ends the value with one
# newline; the x keeps $(...) from stripping a newline of the value's own.
string_value() {
  local value
  value="$(plutil -extract "$2" raw -expect string -o - "$1" && printf x)" && value="${value%$'\n'x}" \
    && [[ -n "${value}" && "${value}" != *[[:cntrl:]]* ]] \
    || { echo "build-app: $1 has no plain string $2" >&2; exit 1; }
  printf '%s' "${value}"
}
info_plist="$(string_value "${profile}" infoPlist)"
info_plist="$(dirname "${profile}")/${info_plist}"
# plutil also accepts JSON, which macOS doesn't read in a bundle.
[[ -f "${info_plist}" && "$(head -c 5 "${info_plist}")" == "<?xml" ]] \
  || { echo "build-app: no XML Info.plist at ${info_plist}" >&2; exit 1; }
bundle_identifier="$(string_value "${profile}" bundleIdentifier)"
[[ "$(string_value "${info_plist}" CFBundleIdentifier)" == "${bundle_identifier}" ]] \
  || { echo "build-app: ${info_plist} is not bundle ${bundle_identifier}" >&2; exit 1; }
control_identifier="$(string_value "${profile}" controlIdentifier)"
for identifier in "${bundle_identifier}" "${control_identifier}"; do
  # In the C locale, where a-z is lowercase only.
  (LC_ALL=C; [[ "${identifier}" =~ ^[a-z][a-z0-9]*(-+[a-z0-9]+)*(\.[a-z0-9]+(-+[a-z0-9]+)*)+$ ]]) \
    || { echo "build-app: '${identifier}' is not a reverse-DNS identifier" >&2; exit 1; }
done

# burn-control to bundle: the root package's (default), or BURN_CONTROL_BINARY, an absolute
# path to a burn-control built elsewhere. Signed the same way either way.
control_binary="${BURN_CONTROL_BINARY:-}"
if [[ -n "${control_binary}" && ( "${control_binary}" != /* || ! -f "${control_binary}" || ! -x "${control_binary}" ) ]]; then
  echo "build-app: BURN_CONTROL_BINARY must be an absolute path to an executable file, not '${control_binary}'" >&2
  exit 1
fi

# Ad-hoc signing ("-") by default: Burn needs no Apple certificate.
identity="${BURN_SIGNING_IDENTITY:--}"
# brew's own sandbox forbids a nested one. This script's own arguments go to every `swift build`.
swift_args=(--disable-sandbox "$@")
revision="${BURN_REVISION:-$(git -C "${root}" rev-parse HEAD 2>/dev/null || printf unknown)}"
channel="${BURN_CHANNEL:-source}"

# The page (web/), built into one HTML file. npm runs no package scripts (--ignore-scripts): nothing a dependency
# ships runs at build time.
(cd "${root}/web" && npm ci --loglevel=error --ignore-scripts && npm run build --silent)

# The profile's Swift values, regenerated on every build so a file written for another profile
# is never compiled. Every swift build passes the flag that compiles it (BuildProfile.swift).
"${root}/scripts/profile-swift.sh" "${profile}"
profile_swift=(-Xswiftc -DBURN_PROFILE_GENERATED)
swift build --package-path "${root}" --configuration release "${swift_args[@]}" "${profile_swift[@]}" --product BurnApp
# The account service. The public build is always made: the Claude helper is that binary under its own name.
swift build --package-path "${root}" --configuration release "${swift_args[@]}" "${profile_swift[@]}" --product burn-control
bin="$(swift build --package-path "${root}" --configuration release "${swift_args[@]}" --show-bin-path)"
control_binary="${control_binary:-${bin}/burn-control}"

rm -rf "${app}"
mkdir -p "${contents}/MacOS" "${contents}/Resources"
cp "${info_plist}" "${contents}/Info.plist"
plutil -replace BurnRevision -string "${revision}" "${contents}/Info.plist"
plutil -replace BurnChannel -string "${channel}" "${contents}/Info.plist"
cp "${bin}/BurnApp" "${contents}/MacOS/BurnApp"
cp "${root}/THIRD-PARTY-NOTICES.txt" "${contents}/Resources/"
cp "${root}/web/dist/index.html" "${contents}/Resources/index.html"
cp "${root}/App/Burn.icns" "${contents}/Resources/Burn.icns"
# The helpers sit in MacOS so Bundle.main is Burn.app.
cp "${control_binary}" "${contents}/MacOS/burn-control"
cp "${bin}/burn-control" "${contents}/MacOS/burn-claude"
# Each bundled binary must carry this profile's Swift marker (BuildProfile.swift), checked on the copies that get
# signed: another build rewriting Generated.swift mid-build would leave its own profile's values and marker instead.
for binary in BurnApp burn-control burn-claude; do
  "${root}/scripts/check-burn-profile.sh" "${contents}/MacOS/${binary}" "${profile}"
done

xattr -cr "${app}"
# burn-control signs with the profile's identifier. The Claude helper, burn-claude, is signed
# as its file name.
codesign --force --options runtime --timestamp=none --identifier "${control_identifier}" --sign "${identity}" "${contents}/MacOS/burn-control"
codesign --force --options runtime --timestamp=none --identifier burn-claude --sign "${identity}" "${contents}/MacOS/burn-claude"
codesign --force --options runtime --timestamp=none --sign "${identity}" "${app}"
codesign --verify --deep --strict --verbose=2 "${app}"
printf '%s\n' "Signed with ${identity}" "${app}"
