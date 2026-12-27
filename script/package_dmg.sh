#!/usr/bin/env bash
set -euo pipefail

REPLACE=0
case "${1:-}" in
  "") ;;
  --replace) REPLACE=1 ;;
  *)
    echo "usage: $0 [--replace]" >&2
    exit 2
    ;;
esac
if [[ $# -gt 1 ]]; then
  echo "usage: $0 [--replace]" >&2
  exit 2
fi

# The archive and the export both sign with the Developer ID identity in the
# Keychain and the Developer ID provisioning profiles of the Agent and the
# FSKit module, the two components whose restricted entitlements need one.
# No Xcode account is involved, on a Mac or on a runner. Three groups of
# environment variables switch this script onto the path a release build on
# a CI runner takes:
#   * ROTORFS_DEVELOPER_ID_PROFILES names a directory holding exactly those
#     two profiles. Without it, they are the ones in Xcode's own profile
#     directory: the unexpired Developer ID profiles for the two components
#     that were made by hand, not by Xcode, exactly one for each.
#   * APPLE_API_KEY_PATH, APPLE_API_KEY_ID and APPLE_API_ISSUER_ID together
#     name an App Store Connect team API key that notarytool authenticates
#     with, instead of the ROTORFS_NOTARY_PROFILE Keychain profile.
#   * RELEASE_TAG, RELEASE_SHA and RELEASE_TAG_OBJECT name the verified tag a
#     release is cut from. The run must then notarize, must build exactly that
#     commit, and writes dist/release-assets/: the image, SHA256SUMS over its
#     stapled bytes, and release.json (script/release/receipt.sh).

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
DERIVED_DATA="$ROOT_DIR/build/RotorFSDistributionDerivedData"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
WORK_DIR="$(/usr/bin/mktemp -d /private/tmp/rotorfs-dmg.XXXXXX)"
ARCHIVE_PATH="$WORK_DIR/RotorFS.xcarchive"
EXPORT_PATH="$WORK_DIR/export"
EXPORT_OPTIONS="$WORK_DIR/ExportOptions.plist"
APP_BUNDLE=""
ATTACHED_DEVICE=""

# The archive, the export and the mounted image each leave a copy of the
# app, and Launch Services registers them with their FSKit module. An Agent
# installed from this image next would find a second RotorFS and report
# RFS-101 until something took those copies back, so the package takes back
# what it built, before any of it leaves the disk: pluginkit can remove a
# record only while its bundle is still at the path it was registered from.
# Each module goes first (children before the app that holds them), then
# each bundle's Launch Services record.
release_build_products() {
  local root bundle
  for root in "$@"; do
    [[ -n "$root" && -d "$root" ]] || continue
    while IFS= read -r -d '' bundle; do
      case "$bundle" in
        *.appex) /usr/bin/pluginkit -r "$bundle" >/dev/null 2>&1 || true ;;
      esac
      "$LSREGISTER" -u "$bundle" >/dev/null 2>&1 || true
    done < <(/usr/bin/find "$root" -depth \( -name '*.app' -o -name '*.appex' \) -print0)
  done
}

cleanup() {
  local result=$?
  trap - EXIT INT TERM
  release_build_products "${MOUNT_POINT:-}" "$WORK_DIR" \
    "$DERIVED_DATA/Build/Intermediates.noindex/ArchiveIntermediates"
  if [[ -n "$ATTACHED_DEVICE" ]]; then
    /usr/sbin/diskutil eject "$ATTACHED_DEVICE" >/dev/null 2>&1 || true
  fi
  case "$WORK_DIR" in
    /private/tmp/rotorfs-dmg.*)
      [[ ! -e "$WORK_DIR" ]] || /bin/rm -r "$WORK_DIR"
      ;;
    *)
      echo "refusing to remove unexpected package work path: $WORK_DIR" >&2
      result=1
      ;;
  esac
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

fail() {
  echo "$1" >&2
  exit 1
}

APPLE_API_KEY_SET=0
for value in "${APPLE_API_KEY_PATH:-}" "${APPLE_API_KEY_ID:-}" \
    "${APPLE_API_ISSUER_ID:-}"; do
  [[ -z "$value" ]] || APPLE_API_KEY_SET=$((APPLE_API_KEY_SET + 1))
done
NOTARY_CREDENTIALS=(--keychain-profile "${ROTORFS_NOTARY_PROFILE:-}")
NOTARIZE=0
[[ -z "${ROTORFS_NOTARY_PROFILE:-}" ]] || NOTARIZE=1
if (( APPLE_API_KEY_SET == 3 )); then
  [[ -f "$APPLE_API_KEY_PATH" ]] ||
    fail "APPLE_API_KEY_PATH names no file: $APPLE_API_KEY_PATH"
  NOTARY_CREDENTIALS=(
    --key "$APPLE_API_KEY_PATH"
    --key-id "$APPLE_API_KEY_ID"
    --issuer "$APPLE_API_ISSUER_ID"
  )
  NOTARIZE=1
elif (( APPLE_API_KEY_SET > 0 )); then
  fail "Set APPLE_API_KEY_PATH, APPLE_API_KEY_ID and APPLE_API_ISSUER_ID together, or none of them."
fi

RELEASE_MODE=0
RELEASE_LABEL=""
if [[ -n "${RELEASE_TAG:-}${RELEASE_SHA:-}${RELEASE_TAG_OBJECT:-}" ]]; then
  : "${RELEASE_TAG:?Set RELEASE_TAG, RELEASE_SHA and RELEASE_TAG_OBJECT together}"
  : "${RELEASE_SHA:?Set RELEASE_TAG, RELEASE_SHA and RELEASE_TAG_OBJECT together}"
  : "${RELEASE_TAG_OBJECT:?Set RELEASE_TAG, RELEASE_SHA and RELEASE_TAG_OBJECT together}"
  RELEASE_MODE=1
  (( NOTARIZE )) ||
    fail "A release run must notarize: set the App Store Connect API key or ROTORFS_NOTARY_PROFILE."
  # vX.Y.Z, or vX.Y.Z-beta.N for a beta of X.Y.Z. The image takes the tag's
  # label, so a beta is named as one: RotorFS-X.Y.Z-beta.N-<build>.dmg.
  [[ "$RELEASE_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-beta\.[1-9][0-9]*)?$ ]] ||
    fail "Not a release tag: $RELEASE_TAG"
  RELEASE_LABEL="${RELEASE_TAG#v}"
  [[ "$RELEASE_SHA" =~ ^[0-9a-f]{40}$ ]] || fail "Not a commit hash: $RELEASE_SHA"
  [[ "$RELEASE_TAG_OBJECT" =~ ^[0-9a-f]{40}$ ]] ||
    fail "Not a tag object hash: $RELEASE_TAG_OBJECT"
  [[ "$(git -C "$ROOT_DIR" rev-parse --verify HEAD)" == "$RELEASE_SHA" ]] ||
    fail "The checkout is not the release commit $RELEASE_SHA."
  [[ ! -e "$DIST_DIR/release-assets" ]] ||
    fail "A release run starts without dist/release-assets; remove it first."
fi

SIGNING_POLICY_SCRIPT="$ROOT_DIR/script/distribution_signing_policy.sh"
if [[ ! -f "$SIGNING_POLICY_SCRIPT" || -L "$SIGNING_POLICY_SCRIPT" ]]; then
  fail "RotorFS distribution signing policy is missing or symbolic."
fi
# shellcheck source=distribution_signing_policy.sh
source "$SIGNING_POLICY_SCRIPT"
declare -F rotorfs_profile_authorizes_identity_group >/dev/null ||
  fail "RotorFS distribution signing policy is invalid."
declare -F rotorfs_distribution_profile_state >/dev/null ||
  fail "RotorFS distribution profile policy is invalid."
declare -F rotorfs_profile_authorizes_identity_group >/dev/null ||
  fail "RotorFS Keychain profile policy is invalid."
declare -F rotorfs_signed_entitlements_are_non_debuggable >/dev/null ||
  fail "RotorFS debug-entitlement policy is invalid."

SOURCE_BUILD_IDENTIFIER="$(
  "$ROOT_DIR/script/build_identifier.sh" Release
)"
if [[ "${ROTORFS_BUILD_IDENTIFIER+x}" == x ]]; then
  if [[ "$ROTORFS_BUILD_IDENTIFIER" != "$SOURCE_BUILD_IDENTIFIER" ]]; then
    fail "ROTORFS_BUILD_IDENTIFIER must equal the current Release source identifier: $SOURCE_BUILD_IDENTIFIER"
  fi
fi
BUILD_IDENTIFIER="$SOURCE_BUILD_IDENTIFIER"
if [[ ! "$BUILD_IDENTIFIER" =~ ^[A-Za-z0-9._-]+$ ]] ||
   (( ${#BUILD_IDENTIFIER} > 128 )); then
  echo "ROTORFS_BUILD_IDENTIFIER must use 1-128 letters, numbers, dots, underscores, or hyphens" >&2
  exit 2
fi

require_current_source_identifier() {
  local phase="$1"
  local current_identifier
  current_identifier="$("$ROOT_DIR/script/build_identifier.sh" Release)"
  if [[ "$current_identifier" != "$BUILD_IDENTIFIER" ]]; then
    fail "The source tree changed $phase; expected $BUILD_IDENTIFIER, found $current_identifier."
  fi
}

CODE_SIGNING_IDENTITIES="$(
  /usr/bin/security find-identity -p codesigning -v 2>/dev/null || true
)"
DEVELOPER_ID_IDENTITIES="$(
  printf '%s\n' "$CODE_SIGNING_IDENTITIES" |
    /usr/bin/sed -n '/"Developer ID Application:/p'
)"
if [[ -z "$DEVELOPER_ID_IDENTITIES" ]]; then
  fail "No valid Developer ID Application identity was found. Build the distribution DMG on a Mac that holds the Developer ID private key."
fi

TEAM_ID="${ROTORFS_DISTRIBUTION_TEAM:-}"
if [[ -z "$TEAM_ID" ]]; then
  TEAM_IDS="$(
    printf '%s\n' "$DEVELOPER_ID_IDENTITIES" |
      /usr/bin/sed -n 's/.*(\([A-Z0-9][A-Z0-9]*\))".*/\1/p' |
      /usr/bin/sort -u
  )"
  if [[ "$(printf '%s\n' "$TEAM_IDS" | /usr/bin/awk 'NF { count++ } END { print count + 0 }')" -ne 1 ]]; then
    fail "Set ROTORFS_DISTRIBUTION_TEAM because the Developer ID identities use more than one team."
  fi
  TEAM_ID="$TEAM_IDS"
fi
if [[ ! "$TEAM_ID" =~ ^[A-Z0-9]+$ ]]; then
  fail "ROTORFS_DISTRIBUTION_TEAM must be an Apple Developer team identifier."
fi
if [[ "$DEVELOPER_ID_IDENTITIES" != *"($TEAM_ID)"* ]]; then
  fail "No valid Developer ID Application identity matches team $TEAM_ID."
fi

# How the archive and the export sign: with one Developer ID identity and the
# profiles in PROFILES_DIR, never through an Xcode account (see the top of this
# script). Xcode looks for profiles in PROFILES_INSTALL_DIR; a profile from
# ROTORFS_DEVELOPER_ID_PROFILES is copied there, and an identical copy already
# there is left.
PROFILES_INSTALL_DIR="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
/bin/mkdir -p "$PROFILES_INSTALL_DIR"
EXPORT_PROFILES=()
if [[ -n "${ROTORFS_DEVELOPER_ID_PROFILES:-}" ]]; then
  [[ -d "$ROTORFS_DEVELOPER_ID_PROFILES" ]] ||
    fail "ROTORFS_DEVELOPER_ID_PROFILES names no directory: $ROTORFS_DEVELOPER_ID_PROFILES"
  PROFILES_DIR="$ROTORFS_DEVELOPER_ID_PROFILES"
else
  # Xcode's directory also holds development profiles and the Developer ID
  # profiles Xcode made for its own signing. Only the hand-made Developer ID
  # profiles sign a build, and exactly one of each must be there, so a stale
  # one is never picked by accident.
  PROFILES_DIR="$WORK_DIR/developer-id-profiles"
  /bin/mkdir "$PROFILES_DIR"
  NOW="$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ)"
  AGENT_PROFILES=()
  FILESYSTEM_PROFILES=()
  for profile in "$PROFILES_INSTALL_DIR"/*.provisionprofile; do
    [[ -f "$profile" && ! -L "$profile" ]] || continue
    decoded="$WORK_DIR/installed-profile.plist"
    /usr/bin/security cms -D -i "$profile" > "$decoded" 2>/dev/null || continue
    [[ "$(/usr/bin/plutil -extract IsXcodeManaged raw -o - "$decoded" 2>/dev/null)" == false &&
       "$(/usr/bin/plutil -extract ProvisionsAllDevices raw -o - "$decoded" 2>/dev/null)" == true &&
       "$(/usr/bin/plutil -extract ExpirationDate raw -o - "$decoded" 2>/dev/null)" > "$NOW" ]] ||
      continue
    case "$(/usr/bin/plutil -extract \
        'Entitlements.com\.apple\.application-identifier' raw -o - "$decoded" 2>/dev/null)" in
      "$TEAM_ID.com.dev7a.RotorFS.agent") AGENT_PROFILES+=("$profile") ;;
      "$TEAM_ID.com.dev7a.RotorFS.agent.filesystem") FILESYSTEM_PROFILES+=("$profile") ;;
    esac
  done
  for found in "com.dev7a.RotorFS.agent=${#AGENT_PROFILES[@]}" \
      "com.dev7a.RotorFS.agent.filesystem=${#FILESYSTEM_PROFILES[@]}"; do
    case "${found#*=}" in
      1) ;;
      0) fail "No unexpired, hand-made Developer ID profile for ${found%=*} is in $PROFILES_INSTALL_DIR. Install it there, or set ROTORFS_DEVELOPER_ID_PROFILES to a directory that holds exactly the two profiles to sign with." ;;
      *) fail "${found#*=} unexpired, hand-made Developer ID profiles for ${found%=*} are in $PROFILES_INSTALL_DIR. Remove the stale ones, or set ROTORFS_DEVELOPER_ID_PROFILES to a directory that holds exactly the two profiles to sign with." ;;
    esac
  done
  /bin/cp "${AGENT_PROFILES[0]}" "${FILESYSTEM_PROFILES[0]}" "$PROFILES_DIR/"
fi

# The identity is the one whose certificate every profile names: a Mac can
# hold more than one Developer ID identity, and a profile signs only with
# the certificates it lists.
DEVELOPER_ID_CANDIDATES="$(
  printf '%s\n' "$DEVELOPER_ID_IDENTITIES" |
    /usr/bin/sed -n "s/^ *[0-9][0-9]*) \([0-9A-F]\{40\}\) \"Developer ID Application: .*($TEAM_ID)\"$/\1/p"
)"
PROFILE_SETTINGS=()
for profile in "$PROFILES_DIR"/*.provisionprofile; do
  [[ -e "$profile" || -L "$profile" ]] || continue
  [[ -f "$profile" && ! -L "$profile" ]] ||
    fail "Not a regular provisioning profile file: $profile"
  decoded="$WORK_DIR/developer-id-profile-${#PROFILE_SETTINGS[@]}.plist"
  /usr/bin/security cms -D -i "$profile" > "$decoded" ||
    fail "Not a provisioning profile: $profile"
  uuid="$(/usr/bin/plutil -extract UUID raw -o - "$decoded")"
  profile_team="$(/usr/bin/plutil -extract TeamIdentifier.0 raw -o - "$decoded")"
  application_identifier="$(/usr/bin/plutil -extract \
    'Entitlements.com\.apple\.application-identifier' raw -o - "$decoded")"
  all_devices="$(/usr/bin/plutil -extract ProvisionsAllDevices raw -o - \
    "$decoded" 2>/dev/null || true)"
  if [[ ! "$uuid" =~ ^[0-9A-Fa-f-]{36}$ || "$profile_team" != "$TEAM_ID" ||
        "$all_devices" != true || "$application_identifier" != "$TEAM_ID".* ]]; then
    fail "Not a Developer ID profile for team $TEAM_ID: $profile"
  fi
  profile_certificates=""
  certificate_index=0
  while certificate="$(/usr/bin/plutil -extract \
      "DeveloperCertificates.$certificate_index" raw -o - "$decoded" 2>/dev/null)"; do
    profile_certificates+="$(printf '%s' "$certificate" | /usr/bin/base64 -D |
      /usr/bin/shasum | /usr/bin/awk '{print toupper($1)}')"$'\n'
    certificate_index=$((certificate_index + 1))
  done
  DEVELOPER_ID_CANDIDATES="$(printf '%s\n' "$DEVELOPER_ID_CANDIDATES" |
    /usr/bin/grep -F -x -f <(printf '%s' "$profile_certificates") || true)"
  profile_bundle_identifier="${application_identifier#"$TEAM_ID".}"
  [[ "$profile_bundle_identifier" =~ ^[A-Za-z0-9.-]+$ ]] ||
    fail "Unexpected application identifier in $profile: $application_identifier"
  installed_profile="$PROFILES_INSTALL_DIR/$uuid.provisionprofile"
  /usr/bin/cmp -s "$profile" "$installed_profile" ||
    /bin/cp "$profile" "$installed_profile"
  # Xcode names the profile per target through
  # $(PRODUCT_BUNDLE_IDENTIFIER:c99extidentifier), which turns the dots of a
  # bundle identifier into underscores, as the substitution here does.
  PROFILE_SETTINGS+=(
    "ROTORFS_DEVELOPER_ID_PROFILE_${profile_bundle_identifier//[.-]/_}=$uuid")
  EXPORT_PROFILES+=("$profile_bundle_identifier" "$uuid")
done
(( ${#PROFILE_SETTINGS[@]} > 0 )) ||
  fail "No provisioning profiles in $PROFILES_DIR."
DEVELOPER_ID_IDENTITY="$DEVELOPER_ID_CANDIDATES"
[[ "$DEVELOPER_ID_IDENTITY" =~ ^[0-9A-F]{40}$ ]] ||
  fail "No single Developer ID Application identity for team $TEAM_ID matches the certificate every profile names."
# A shipped target with no profile here gets an empty specifier: only the
# Agent and the FSKit module carry restricted entitlements.
# shellcheck disable=SC2016  # Xcode, not the shell, expands $(…) here.
ARCHIVE_SIGNING=(
  CODE_SIGN_STYLE=Manual
  "CODE_SIGN_IDENTITY=$DEVELOPER_ID_IDENTITY"
  'PROVISIONING_PROFILE_SPECIFIER=$(ROTORFS_DEVELOPER_ID_PROFILE_$(PRODUCT_BUNDLE_IDENTIFIER:c99extidentifier))'
  "${PROFILE_SETTINGS[@]}"
)

# App/AppIcon.icon is an Icon Composer document; only Xcode 26 and newer ship
# an actool that can compile one.
# `|| true`: an actool too old to print that key makes the pipeline fail,
# and under `set -e` a bare assignment would end the script before the
# guard below could say why.
ACTOOL_MAJOR_VERSION="$(
  /usr/bin/xcrun actool --version 2>/dev/null |
    /usr/bin/grep -A1 -F '<key>short-bundle-version</key>' |
    /usr/bin/sed -n 's|.*<string>\([0-9][0-9]*\).*|\1|p' |
    /usr/bin/head -1 || true
)"
if [[ ! "$ACTOOL_MAJOR_VERSION" =~ ^[0-9]+$ ]] || (( ACTOOL_MAJOR_VERSION < 26 )); then
  fail "The RotorFS app icon needs actool from Xcode 26 or newer; found ${ACTOOL_MAJOR_VERSION:-no version}."
fi

# A release takes its build settings from the project alone: an xcconfig
# file in the environment would override them for every target.
if [[ -n "${XCODE_XCCONFIG_FILE:-}" ]]; then
  fail "Unset XCODE_XCCONFIG_FILE: a release takes its settings from the project alone."
fi

/usr/bin/xcodebuild \
  -project "$ROOT_DIR/RotorFS.xcodeproj" \
  -scheme RotorFS \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -derivedDataPath "$DERIVED_DATA" \
  -archivePath "$ARCHIVE_PATH" \
  "${ARCHIVE_SIGNING[@]}" \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=YES \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  "ROTORFS_BUILD_IDENTIFIER=$BUILD_IDENTIFIER" \
  archive

/usr/bin/plutil -create xml1 "$EXPORT_OPTIONS"
/usr/bin/plutil -insert method -string developer-id "$EXPORT_OPTIONS"
/usr/bin/plutil -insert destination -string export "$EXPORT_OPTIONS"
/usr/bin/plutil -insert signingStyle -string manual "$EXPORT_OPTIONS"
/usr/bin/plutil -insert signingCertificate \
  -string "$DEVELOPER_ID_IDENTITY" "$EXPORT_OPTIONS"
/usr/bin/plutil -insert provisioningProfiles -dictionary "$EXPORT_OPTIONS"
for (( index = 0; index < ${#EXPORT_PROFILES[@]}; index += 2 )); do
  /usr/bin/plutil -insert \
    "provisioningProfiles.${EXPORT_PROFILES[index]//./\\.}" \
    -string "${EXPORT_PROFILES[index + 1]}" "$EXPORT_OPTIONS"
done
/usr/bin/plutil -insert teamID -string "$TEAM_ID" "$EXPORT_OPTIONS"
/usr/bin/plutil -insert manageAppVersionAndBuildNumber \
  -bool false "$EXPORT_OPTIONS"

EXPORT_ATTEMPT=1
EXPORT_ATTEMPT_LIMIT=5
while :; do
  EXPORT_LOG="$WORK_DIR/export-attempt-$EXPORT_ATTEMPT.log"
  if /usr/bin/xcodebuild \
    -exportArchive \
    -archivePath "$ARCHIVE_PATH" \
    -exportPath "$EXPORT_PATH" \
    -exportOptionsPlist "$EXPORT_OPTIONS" \
    2>&1 | /usr/bin/tee "$EXPORT_LOG"; then
    break
  fi

  if ! /usr/bin/grep -Fq \
    "A timestamp was expected but was not found" "$EXPORT_LOG"; then
    fail "Developer ID export failed."
  fi
  if (( EXPORT_ATTEMPT >= EXPORT_ATTEMPT_LIMIT )); then
    fail "Developer ID export could not get a secure timestamp after $EXPORT_ATTEMPT attempts."
  fi

  echo "Developer ID timestamp failed; retrying the same archive ($EXPORT_ATTEMPT/$EXPORT_ATTEMPT_LIMIT)." >&2
  case "$EXPORT_PATH" in
    "$WORK_DIR"/export)
      [[ ! -e "$EXPORT_PATH" ]] || /bin/rm -r "$EXPORT_PATH"
      ;;
    *)
      fail "Refusing to remove an unexpected export path: $EXPORT_PATH"
      ;;
  esac
  EXPORT_ATTEMPT=$((EXPORT_ATTEMPT + 1))
  /bin/sleep 2
done

APP_BUNDLE="$EXPORT_PATH/RotorFS.app"
if [[ ! -d "$APP_BUNDLE" ]]; then
  fail "Developer ID export did not produce RotorFS.app."
fi
require_current_source_identifier "during the Developer ID archive and export"

require_developer_id_signature() {
  local component="$1"
  local details
  /usr/bin/codesign --verify --strict --all-architectures "$component"
  details="$(/usr/bin/codesign -dv --verbose=4 "$component" 2>&1)"
  if [[ "$details" != *"Authority=Developer ID Application:"* ||
        "$details" != *"TeamIdentifier=$TEAM_ID"* ]]; then
    fail "Developer ID export signed an app component with the wrong identity: $component"
  fi
  if [[ "$details" != *"flags="*"runtime"* ||
        "$details" != *"Timestamp="* ]]; then
    fail "Developer ID export omitted the hardened runtime or secure timestamp: $component"
  fi
}

write_signed_entitlements() {
  local component="$1"
  local output_plist="$2"
  if ! /usr/bin/codesign -d --entitlements :- "$component" \
      >"$output_plist" 2>/dev/null; then
    fail "Could not read signed entitlements: $component"
  fi
  if [[ ! -s "$output_plist" ]]; then
    /usr/bin/plutil -create xml1 "$output_plist"
  elif ! /usr/bin/plutil -lint "$output_plist" >/dev/null; then
    fail "Signed entitlements are not a property list: $component"
  fi
}

require_absent_entitlement() {
  local entitlements_plist="$1"
  local key_path="$2"
  local description="$3"
  if /usr/libexec/PlistBuddy -c "Print :$key_path" \
      "$entitlements_plist" >/dev/null 2>&1; then
    fail "$description has an unexpected $key_path entitlement."
  fi
}

require_exact_single_entitlement_value() {
  local entitlements_plist="$1"
  local key_path="$2"
  local expected_value="$3"
  local description="$4"
  local actual_value
  actual_value="$(/usr/libexec/PlistBuddy -c "Print :$key_path:0" \
    "$entitlements_plist" 2>/dev/null || true)"
  if [[ "$actual_value" != "$expected_value" ]] ||
     /usr/libexec/PlistBuddy -c "Print :$key_path:1" \
       "$entitlements_plist" >/dev/null 2>&1; then
    fail "$description does not authorize exactly $expected_value in $key_path."
  fi
}

# The Agent and the FSKit extension carry the IPC group and then the group
# that names their shared memory, and no other.
require_agent_application_groups() {
  local entitlements_plist="$1"
  local description="$2"
  if ! rotorfs_signed_entitlements_carry_agent_groups \
      "$entitlements_plist" "$TEAM_ID"; then
    fail "$description does not authorize exactly $TEAM_ID.com.dev7a.RotorFS.ipc and then $TEAM_ID.rotorfs in com.apple.security.application-groups."
  fi
}

reject_get_task_allow() {
  local entitlements_plist="$1"
  local description="$2"
  if ! rotorfs_signed_entitlements_are_non_debuggable \
      "$entitlements_plist"; then
    fail "$description retained a debug entitlement or has invalid signed entitlements."
  fi
}

validate_arm64_macho_inventory() {
  local app_bundle="$1"
  local inventory_label="$2"
  local macho_count=0
  local candidate
  local file_description
  local architectures
  local entitlements_plist
  while IFS= read -r -d '' candidate; do
    file_description="$(LC_ALL=C /usr/bin/file -b "$candidate")"
    [[ "$file_description" == *"Mach-O"* ]] || continue
    macho_count=$((macho_count + 1))
    architectures="$(/usr/bin/lipo -archs "$candidate" 2>/dev/null || true)"
    if [[ "$architectures" != arm64 ]]; then
      fail "$inventory_label contains a Mach-O file with architecture set '$architectures': $candidate"
    fi
    /usr/bin/codesign --verify --strict --all-architectures "$candidate" ||
      fail "$inventory_label contains an unsigned or invalid Mach-O file: $candidate"
    entitlements_plist="$WORK_DIR/macho-entitlements-$macho_count.plist"
    write_signed_entitlements "$candidate" "$entitlements_plist"
    reject_get_task_allow "$entitlements_plist" "$candidate"
    rotorfs_macho_has_no_dynamic_replacement "$candidate" ||
      fail "$inventory_label contains a Mach-O file built for Swift dynamic replacement: $candidate"
  done < <(/usr/bin/find "$app_bundle" -type f -print0)
  if (( macho_count == 0 )); then
    fail "$inventory_label contains no Mach-O regular files."
  fi
}

validate_distribution_profile() {
  local component="$1"
  local bundle_identifier="$2"
  local requires_fskit="$3"
  local requires_agent_groups="${4:-false}"
  local requires_identity_keychain_group="${5:-false}"
  local signed_entitlements_plist="$6"
  local profile="$component/Contents/embedded.provisionprofile"
  local profile_plist="$WORK_DIR/profile-${bundle_identifier//./-}.plist"
  local profile_state
  local profile_team
  local profile_application_identifier
  local provisions_all_devices
  local get_task_allow

  profile_state="$(rotorfs_distribution_profile_state "$profile")" ||
    fail "Developer ID profile policy failed for $bundle_identifier."
  if [[ "$profile_state" == absent ]]; then
    fail "Developer ID export omitted the provisioning profile for $bundle_identifier."
  fi
  if [[ "$profile_state" != regular ]]; then
    fail "Developer ID export produced an invalid provisioning profile object for $bundle_identifier."
  fi
  if ! /usr/bin/security cms -D -i "$profile" > "$profile_plist"; then
    fail "Developer ID export produced an invalid provisioning profile for $bundle_identifier."
  fi
  profile_team="$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$profile_plist")"
  profile_application_identifier="$(
    /usr/libexec/PlistBuddy \
      -c 'Print :Entitlements:com.apple.application-identifier' \
      "$profile_plist" 2>/dev/null ||
    /usr/libexec/PlistBuddy \
      -c 'Print :Entitlements:application-identifier' \
      "$profile_plist" 2>/dev/null
  )"
  provisions_all_devices="$(
    /usr/libexec/PlistBuddy -c 'Print :ProvisionsAllDevices' \
      "$profile_plist" 2>/dev/null || true
  )"
  if [[ "$profile_team" != "$TEAM_ID" ||
        "$provisions_all_devices" != true ||
        "$profile_application_identifier" != "$TEAM_ID.$bundle_identifier" ]]; then
    fail "Developer ID export used the wrong provisioning profile for $bundle_identifier."
  fi
  if /usr/libexec/PlistBuddy -c 'Print :ProvisionedDevices' \
      "$profile_plist" >/dev/null 2>&1; then
    fail "Developer ID profile is restricted to registered devices: $bundle_identifier."
  fi
  get_task_allow="$(
    /usr/libexec/PlistBuddy -c 'Print :Entitlements:get-task-allow' \
      "$profile_plist" 2>/dev/null || true
  )"
  if [[ "$get_task_allow" == true ]]; then
    fail "Developer ID profile allows debugging: $bundle_identifier."
  fi
  if [[ "$requires_fskit" == true &&
        "$(/usr/libexec/PlistBuddy \
          -c 'Print :Entitlements:com.apple.developer.fskit.fsmodule' \
          "$profile_plist" 2>/dev/null || true)" != true ]]; then
    fail "Developer ID profile does not allow the FSKit module capability."
  fi
  if [[ "$requires_agent_groups" == true ]]; then
    require_agent_application_groups \
      "$signed_entitlements_plist" \
      "$bundle_identifier signed entitlements"
  else
    require_absent_entitlement \
      "$signed_entitlements_plist" \
      'com.apple.security.application-groups' \
      "$bundle_identifier signed entitlements"
  fi
  if [[ "$requires_identity_keychain_group" == true ]]; then
    require_exact_single_entitlement_value \
      "$signed_entitlements_plist" \
      'keychain-access-groups' \
      "$TEAM_ID.com.dev7a.RotorFS.identity" \
      "$bundle_identifier signed entitlements"
    if ! rotorfs_profile_authorizes_identity_group \
        "$profile_plist" "$TEAM_ID" \
        "$TEAM_ID.com.dev7a.RotorFS.identity"; then
      fail "Developer ID profile does not authorize the RotorFS identity Keychain group: $bundle_identifier."
    fi
  else
    require_absent_entitlement \
      "$signed_entitlements_plist" \
      'keychain-access-groups' \
      "$bundle_identifier signed entitlements"
  fi
  if [[ "$requires_fskit" == true &&
        "$(/usr/libexec/PlistBuddy \
          -c 'Print :com.apple.developer.fskit.fsmodule' \
          "$signed_entitlements_plist" 2>/dev/null || true)" != true ]]; then
    fail "Signed entitlements and profile disagree on the FSKit module capability: $bundle_identifier."
  fi
}

BUNDLE_IDENTIFIER="$(/usr/libexec/PlistBuddy -c \
  'Print :CFBundleIdentifier' "$APP_BUNDLE/Contents/Info.plist")"
VERSION="$(/usr/libexec/PlistBuddy -c \
  'Print :CFBundleShortVersionString' "$APP_BUNDLE/Contents/Info.plist")"
BUILD_NUMBER="$(/usr/libexec/PlistBuddy -c \
  'Print :CFBundleVersion' "$APP_BUNDLE/Contents/Info.plist")"
EXPORTED_BUILD_IDENTIFIER="$(/usr/libexec/PlistBuddy -c \
  'Print :RotorFSBuildIdentifier' "$APP_BUNDLE/Contents/Info.plist")"
if [[ "$BUNDLE_IDENTIFIER" != "com.dev7a.RotorFS" ]]; then
  fail "Developer ID export has the wrong bundle identifier."
fi
if (( RELEASE_MODE )) && [[ "${RELEASE_LABEL%%-*}" != "$VERSION" ]]; then
  fail "Tag $RELEASE_TAG does not name the app's version $VERSION."
fi
for value in "$VERSION" "$BUILD_NUMBER" "$EXPORTED_BUILD_IDENTIFIER"; do
  if [[ -z "$value" || ! "$value" =~ ^[A-Za-z0-9._-]+$ ]]; then
    fail "Distribution version metadata is missing or unsafe: $value"
  fi
done
if [[ "$EXPORTED_BUILD_IDENTIFIER" != "$BUILD_IDENTIFIER" ]]; then
  fail "Developer ID export changed the RotorFS build identifier."
fi

AGENT_APP="$APP_BUNDLE/Contents/Helpers/RotorFSAgent.app"
FILESYSTEM_EXTENSION="$APP_BUNDLE/Contents/Helpers/RotorFSAgent.app/Contents/Extensions/RotorFSFileSystem.appex"
COMMAND_TOOL="$APP_BUNDLE/Contents/Helpers/rotorfs"
# The app embeds two helpers: the Agent, which hosts every share server,
# connection session, route probe, and peer proof on its own threads and
# which the App reaches over XPC, and the rotorfs command, a client of the
# Agent's second service. Any other helper in the export is a packaging
# regression.
[[ "$(LC_ALL=C /bin/ls -A "$APP_BUNDLE/Contents/Helpers")" == \
    "$(/usr/bin/printf '%s\n' RotorFSAgent.app rotorfs)" &&
   -f "$COMMAND_TOOL" && ! -L "$COMMAND_TOOL" ]] ||
  fail "Developer ID export embeds a helper other than the Agent and the rotorfs command."
EXPECTED_AGENT_IPC_GROUP="$TEAM_ID.com.dev7a.RotorFS.ipc"
EXPECTED_SHARED_MEMORY_GROUP="$TEAM_ID.rotorfs"
AGENT_BUNDLE_IDENTIFIER="$(/usr/libexec/PlistBuddy -c \
  'Print :CFBundleIdentifier' "$AGENT_APP/Contents/Info.plist")"
if [[ "$AGENT_BUNDLE_IDENTIFIER" != "com.dev7a.RotorFS.agent" ]]; then
  fail "Developer ID export has the wrong RotorFSAgent bundle identifier."
fi
AGENT_IPC_APPLICATION_GROUP="$(/usr/libexec/PlistBuddy -c \
  'Print :RotorFSIPCApplicationGroup' "$AGENT_APP/Contents/Info.plist")"
EXTENSION_IPC_APPLICATION_GROUP="$(/usr/libexec/PlistBuddy -c \
  'Print :RotorFSIPCApplicationGroup' \
  "$FILESYSTEM_EXTENSION/Contents/Info.plist")"
AGENT_MACH_SERVICE="$EXPECTED_AGENT_IPC_GROUP.agent"
COMMAND_MACH_SERVICE="$EXPECTED_AGENT_IPC_GROUP.command"
PACKAGED_LAUNCH_AGENT="$APP_BUNDLE/Contents/Library/LaunchAgents/com.dev7a.RotorFS.agent.plist"
if [[ "$(/usr/libexec/PlistBuddy -c \
      "Print :MachServices:$AGENT_MACH_SERVICE" \
      "$PACKAGED_LAUNCH_AGENT" 2>/dev/null)" != true ]]; then
  echo "the packaged LaunchAgent does not declare $AGENT_MACH_SERVICE" >&2
  exit 1
fi
# The rotorfs command's service, and no service beside the two.
if [[ "$(/usr/libexec/PlistBuddy -c \
      "Print :MachServices:$COMMAND_MACH_SERVICE" \
      "$PACKAGED_LAUNCH_AGENT" 2>/dev/null)" != true ||
      "$(/usr/bin/plutil -extract MachServices raw -o - \
      "$PACKAGED_LAUNCH_AGENT" 2>/dev/null | /usr/bin/sort)" != \
      "$(/usr/bin/printf '%s\n' "$AGENT_MACH_SERVICE" \
      "$COMMAND_MACH_SERVICE" | /usr/bin/sort)" ]]; then
  echo "the packaged LaunchAgent does not declare exactly $AGENT_MACH_SERVICE and $COMMAND_MACH_SERVICE" >&2
  exit 1
fi
if [[ "$AGENT_IPC_APPLICATION_GROUP" != "$EXPECTED_AGENT_IPC_GROUP" ||
      "$EXTENSION_IPC_APPLICATION_GROUP" != "$EXPECTED_AGENT_IPC_GROUP" ]]; then
  fail "The expanded Agent or FSKit Info.plist has the wrong RotorFS IPC App Group."
fi
AGENT_SHARED_MEMORY_GROUP="$(/usr/libexec/PlistBuddy -c \
  'Print :RotorFSSharedMemoryGroup' "$AGENT_APP/Contents/Info.plist" \
  2>/dev/null || true)"
EXTENSION_SHARED_MEMORY_GROUP="$(/usr/libexec/PlistBuddy -c \
  'Print :RotorFSSharedMemoryGroup' \
  "$FILESYSTEM_EXTENSION/Contents/Info.plist" 2>/dev/null || true)"
if [[ "$AGENT_SHARED_MEMORY_GROUP" != "$EXPECTED_SHARED_MEMORY_GROUP" ||
      "$EXTENSION_SHARED_MEMORY_GROUP" != "$EXPECTED_SHARED_MEMORY_GROUP" ]]; then
  fail "The expanded Agent or FSKit Info.plist has the wrong RotorFS shared-memory App Group."
fi
# The App and the Agent both ship the compiled asset catalog: the App for its
# icon and its menu bar template symbol, the Agent because
# its trust notification banners show the RotorFS icon. actool supplies
# CFBundleIconName through its partial Info.plist, so a missing key means the
# catalog never reached the exported bundle.
for iconed_bundle in "$APP_BUNDLE" "$AGENT_APP"; do
  [[ -f "$iconed_bundle/Contents/Resources/Assets.car" ]] ||
    fail "Developer ID export is missing a compiled asset catalog: $iconed_bundle/Contents/Resources/Assets.car"
  if [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconName' \
        "$iconed_bundle/Contents/Info.plist" 2>/dev/null)" != AppIcon ]]; then
    fail "Developer ID export is missing CFBundleIconName in $iconed_bundle/Contents/Info.plist"
  fi
done
# Each of the three bundles runs its own executable, so each carries its own
# privacy manifest, the one in its source folder, unchanged: Xcode copies it
# as a resource, and a manifest missing or different here never reached the
# export. docs/SECURITY.md lists what each one declares and why.
for manifest_entry in \
  "$APP_BUNDLE:App" \
  "$AGENT_APP:Agent" \
  "$FILESYSTEM_EXTENSION:Extension"; do
  manifest="${manifest_entry%:*}/Contents/Resources/PrivacyInfo.xcprivacy"
  if [[ ! -f "$manifest" || -L "$manifest" ]] ||
     ! /usr/bin/plutil -lint "$manifest" >/dev/null ||
     ! /usr/bin/cmp -s \
        "$ROOT_DIR/${manifest_entry##*:}/PrivacyInfo.xcprivacy" "$manifest"; then
    fail "Developer ID export does not carry the privacy manifest from its source folder: $manifest"
  fi
done
for component in \
  "$APP_BUNDLE" \
  "$AGENT_APP" \
  "$FILESYSTEM_EXTENSION" \
  "$COMMAND_TOOL"; do
  require_developer_id_signature "$component"
done
/usr/bin/codesign --verify --deep --strict --all-architectures \
  --verbose=2 "$APP_BUNDLE"
validate_arm64_macho_inventory "$APP_BUNDLE" "Developer ID export"

COMPONENT_BUILD_IDENTIFIER="$(/usr/libexec/PlistBuddy -c \
  'Print :RotorFSBuildIdentifier' "$AGENT_APP/Contents/Info.plist")"
if [[ "$COMPONENT_BUILD_IDENTIFIER" != "$BUILD_IDENTIFIER" ]]; then
  fail "The app and agent build identifiers do not match."
fi

# The rotorfs command is a tool, not a bundle: it signs under the identifier
# the Agent's second service admits, and the information property list
# linked into its binary carries that identifier, the version it prints and
# the build identifier it compares with the Agent's at the handshake.
COMMAND_SIGNING_DETAILS="$(/usr/bin/codesign -dv --verbose=4 \
  "$COMMAND_TOOL" 2>&1)"
if [[ "$(/usr/bin/sed -n 's/^Identifier=//p' \
        <<<"$COMMAND_SIGNING_DETAILS")" != com.dev7a.RotorFS.command ||
      "$(/usr/bin/sed -n 's/^TeamIdentifier=//p' \
        <<<"$COMMAND_SIGNING_DETAILS")" != "$TEAM_ID" ]]; then
  fail "Developer ID export signed the rotorfs command with the wrong identifier or team."
fi
COMMAND_INFO_PLIST="$WORK_DIR/command-info.plist"
/usr/bin/xcrun segedit "$COMMAND_TOOL" \
  -extract __TEXT __info_plist "$COMMAND_INFO_PLIST" ||
  fail "Could not read the information property list linked into the rotorfs command."
for command_info_entry in \
  "CFBundleIdentifier=com.dev7a.RotorFS.command" \
  "CFBundleShortVersionString=$VERSION" \
  "CFBundleVersion=$BUILD_NUMBER" \
  "RotorFSBuildIdentifier=$BUILD_IDENTIFIER"; do
  if [[ "$(/usr/libexec/PlistBuddy -c "Print :${command_info_entry%%=*}" \
        "$COMMAND_INFO_PLIST" 2>/dev/null || true)" != \
        "${command_info_entry#*=}" ]]; then
    fail "The rotorfs command's ${command_info_entry%%=*} does not match the app's."
  fi
done

MAIN_ENTITLEMENTS_PLIST="$WORK_DIR/main-entitlements.plist"
AGENT_ENTITLEMENTS_PLIST="$WORK_DIR/agent-entitlements.plist"
EXTENSION_ENTITLEMENTS_PLIST="$WORK_DIR/extension-entitlements.plist"
COMMAND_ENTITLEMENTS_PLIST="$WORK_DIR/command-entitlements.plist"
write_signed_entitlements "$APP_BUNDLE" "$MAIN_ENTITLEMENTS_PLIST"
write_signed_entitlements "$AGENT_APP" "$AGENT_ENTITLEMENTS_PLIST"
write_signed_entitlements \
  "$FILESYSTEM_EXTENSION" "$EXTENSION_ENTITLEMENTS_PLIST"
write_signed_entitlements "$COMMAND_TOOL" "$COMMAND_ENTITLEMENTS_PLIST"

for entitlements_entry in \
  "$MAIN_ENTITLEMENTS_PLIST:main app" \
  "$AGENT_ENTITLEMENTS_PLIST:Agent" \
  "$EXTENSION_ENTITLEMENTS_PLIST:FSKit extension" \
  "$COMMAND_ENTITLEMENTS_PLIST:rotorfs command"; do
  reject_get_task_allow \
    "${entitlements_entry%%:*}" "${entitlements_entry#*:}"
done

# The rotorfs command claims no entitlement, so it needs no provisioning
# profile. It is not sandboxed, because macOS lets only an unsandboxed
# process unmount a volume another process mounted, and it holds no App
# Group, Keychain group or FSKit capability: it reaches the Agent by a Mach
# service name, and the Agent admits it by its signature.
for command_absent_key in \
  com.apple.security.app-sandbox \
  com.apple.security.application-groups \
  keychain-access-groups \
  com.apple.developer.fskit.mount \
  com.apple.developer.fskit.fsmodule; do
  require_absent_entitlement "$COMMAND_ENTITLEMENTS_PLIST" \
    "$command_absent_key" 'rotorfs command'
done
[[ "$(/usr/bin/plutil -convert json -o - "$COMMAND_ENTITLEMENTS_PLIST")" == '{}' ]] ||
  fail "The rotorfs command claims an entitlement; it must claim none."

# The App reaches the Agent through its group and accepts Finder-selected
# folders through Services. Persistent grants and identity stay in the Agent.
require_exact_single_entitlement_value "$MAIN_ENTITLEMENTS_PLIST" \
  'com.apple.security.application-groups' \
  "$TEAM_ID.com.dev7a.RotorFS.ipc" 'main app'
require_absent_entitlement "$MAIN_ENTITLEMENTS_PLIST" \
  'keychain-access-groups' 'main app'
require_absent_entitlement "$MAIN_ENTITLEMENTS_PLIST" \
  'com.apple.security.temporary-exception.files.absolute-path.read-only' 'main app'
require_absent_entitlement "$MAIN_ENTITLEMENTS_PLIST" \
  'com.apple.security.temporary-exception.files.absolute-path.read-write' 'main app'
[[ "$(/usr/libexec/PlistBuddy -c \
    'Print :com.apple.security.files.user-selected.read-write' \
    "$MAIN_ENTITLEMENTS_PLIST" 2>/dev/null || true)" == true ]] ||
  fail "the packaged App cannot receive Finder-selected folders"
for sandboxed_entry in \
  "$MAIN_ENTITLEMENTS_PLIST:main app" \
  "$AGENT_ENTITLEMENTS_PLIST:Agent" \
  "$EXTENSION_ENTITLEMENTS_PLIST:FSKit extension"; do
  sandboxed_plist="${sandboxed_entry%%:*}"
  sandboxed_label="${sandboxed_entry#*:}"
  [[ "$(/usr/libexec/PlistBuddy -c \
      'Print :com.apple.security.app-sandbox' \
      "$sandboxed_plist" 2>/dev/null || true)" == true ]] ||
    fail "the packaged $sandboxed_label is not sandboxed"
done
[[ "$(/usr/libexec/PlistBuddy -c \
    'Print :com.apple.security.temporary-exception.iokit-user-client-class:0' \
    "$AGENT_ENTITLEMENTS_PLIST" 2>/dev/null || true)" == IORDMAFamilyUC ]] ||
  fail "the packaged Agent cannot open an RDMA device"
# The share folder dialog is the Agent's own, so the sandbox must actually
# grant it the folder the user picks; the bookmark entitlement alone only
# permits re-using a grant it never received.
[[ "$(/usr/libexec/PlistBuddy -c \
    'Print :com.apple.security.files.user-selected.read-write' \
    "$AGENT_ENTITLEMENTS_PLIST" 2>/dev/null || true)" == true ]] ||
  fail "the packaged Agent cannot open a folder the user selects"
# The signed entitlements are the only place a profile- or build-setting-
# injected class can be caught, so the packaged Agent must carry exactly
# the one device class and no other.
if /usr/libexec/PlistBuddy -c \
    'Print :com.apple.security.temporary-exception.iokit-user-client-class:1' \
    "$AGENT_ENTITLEMENTS_PLIST" >/dev/null 2>&1; then
  fail "the packaged Agent carries more than the one permitted device class"
fi
require_exact_single_entitlement_value "$AGENT_ENTITLEMENTS_PLIST" \
  'com.apple.security.temporary-exception.files.absolute-path.read-only' \
  '/Volumes/' 'Agent'
require_absent_entitlement "$AGENT_ENTITLEMENTS_PLIST" \
  'com.apple.security.temporary-exception.files.absolute-path.read-write' 'Agent'
require_agent_application_groups "$AGENT_ENTITLEMENTS_PLIST" 'Agent'
require_exact_single_entitlement_value "$AGENT_ENTITLEMENTS_PLIST" \
  'keychain-access-groups' \
  "$TEAM_ID.com.dev7a.RotorFS.identity" 'Agent'
require_agent_application_groups \
  "$EXTENSION_ENTITLEMENTS_PLIST" 'FSKit extension'
require_absent_entitlement "$EXTENSION_ENTITLEMENTS_PLIST" \
  'keychain-access-groups' 'FSKit extension'
# The extension opens no RDMA device: every RDMA lane runs through the
# Agent's link, which owns the queue pair. So the signed extension must carry
# no IOKit user-client exception at all.
require_absent_entitlement "$EXTENSION_ENTITLEMENTS_PLIST" \
  'com.apple.security.temporary-exception.iokit-user-client-class' \
  'FSKit extension'
require_absent_entitlement "$EXTENSION_ENTITLEMENTS_PLIST" \
  'com.apple.security.temporary-exception.files.absolute-path.read-only' \
  'FSKit extension'
require_absent_entitlement "$EXTENSION_ENTITLEMENTS_PLIST" \
  'com.apple.security.temporary-exception.files.absolute-path.read-write' \
  'FSKit extension'
if [[ "$(/usr/libexec/PlistBuddy \
      -c 'Print :com.apple.developer.fskit.fsmodule' \
      "$EXTENSION_ENTITLEMENTS_PLIST" 2>/dev/null || true)" != true ]]; then
  fail "The FSKit extension omitted its module entitlement."
fi
for non_extension_entitlements in \
  "$MAIN_ENTITLEMENTS_PLIST" "$AGENT_ENTITLEMENTS_PLIST"; do
  require_absent_entitlement "$non_extension_entitlements" \
    'com.apple.developer.fskit.fsmodule' 'non-FSKit component'
done

# The Agent's hosted connection sessions are the mount initiator: they ask
# fskitd to mount through FSClient, which requires the FSKit mount
# capability in both the signature and the Developer ID profile. No other
# component may hold it.
[[ "$(/usr/libexec/PlistBuddy \
    -c 'Print :com.apple.developer.fskit.mount' \
    "$AGENT_ENTITLEMENTS_PLIST" 2>/dev/null || true)" == true ]] ||
  fail "The Agent omitted its FSKit mount entitlement."
for non_mounting_entitlements in \
  "$MAIN_ENTITLEMENTS_PLIST" "$EXTENSION_ENTITLEMENTS_PLIST"; do
  require_absent_entitlement "$non_mounting_entitlements" \
    'com.apple.developer.fskit.mount' 'non-mounting component'
done

validate_distribution_profile \
  "$AGENT_APP" "com.dev7a.RotorFS.agent" false true true \
  "$AGENT_ENTITLEMENTS_PLIST"
AGENT_PROFILE_PLIST="$WORK_DIR/profile-com-dev7a-RotorFS-agent.plist"
[[ "$(/usr/libexec/PlistBuddy \
    -c 'Print :Entitlements:com.apple.developer.fskit.mount' \
    "$AGENT_PROFILE_PLIST" 2>/dev/null || true)" == true ]] ||
  fail "Developer ID profile does not allow the FSKit mount capability for the Agent."
validate_distribution_profile \
  "$FILESYSTEM_EXTENSION" "com.dev7a.RotorFS.agent.filesystem" true true false \
  "$EXTENSION_ENTITLEMENTS_PLIST"

# Notarization runs when ROTORFS_NOTARY_PROFILE names a keychain profile
# stored with `xcrun notarytool store-credentials`, or when the App Store
# Connect API key above is set. The app and the disk image are each submitted,
# and a submission Apple does not accept fetches its log into dist/ and stops
# the run. Submitting the same bytes again is safe (Apple dedupes by content)
# and stapling is idempotent. NOTARY_RESULT_JSON and NOTARY_SUBMISSION_ID are
# where the accepted submission is left, for the receipt and the summary.
NOTARY_RESULT_JSON=""
NOTARY_SUBMISSION_ID=""
notarize() {
  local artefact="$1"
  local label="$2"
  local submit_plist="$WORK_DIR/notary-$label.plist"
  local submission_status notary_log
  /usr/bin/xcrun notarytool submit "$artefact" \
    "${NOTARY_CREDENTIALS[@]}" \
    --wait --output-format plist > "$submit_plist"
  NOTARY_SUBMISSION_ID="$(/usr/bin/plutil -extract id raw -o - "$submit_plist")"
  submission_status="$(/usr/bin/plutil -extract status raw -o - \
    "$submit_plist")"
  if [[ "$submission_status" != "Accepted" ]]; then
    /bin/mkdir -p "$DIST_DIR"
    notary_log="$DIST_DIR/notary-$NOTARY_SUBMISSION_ID.json"
    /usr/bin/xcrun notarytool log "$NOTARY_SUBMISSION_ID" \
      "${NOTARY_CREDENTIALS[@]}" "$notary_log" || true
    # On a release runner dist/ is never uploaded after a failure, so the
    # log goes to the job's output too.
    /bin/cat "$notary_log" >&2 || true
    fail "Notarization of the $label was $submission_status for submission $NOTARY_SUBMISSION_ID; see $notary_log"
  fi
  NOTARY_RESULT_JSON="$WORK_DIR/notary-$label.json"
  /usr/bin/plutil -convert json -o "$NOTARY_RESULT_JSON" "$submit_plist"
}

# The app is notarized and stapled on its own before it goes on the image, so
# every copy of it carries its ticket and Gatekeeper can check it without
# reaching Apple. Stapling adds the ticket beside the signature and leaves
# the code hash the image check below compares unchanged.
NOTARY_APP_JSON=""
APP_SUBMISSION_ID=""
if (( NOTARIZE )); then
  APP_ZIP="$WORK_DIR/RotorFS.zip"
  /usr/bin/ditto -c -k --keepParent "$APP_BUNDLE" "$APP_ZIP"
  notarize "$APP_ZIP" app
  NOTARY_APP_JSON="$NOTARY_RESULT_JSON"
  APP_SUBMISSION_ID="$NOTARY_SUBMISSION_ID"
  /usr/bin/xcrun stapler staple "$APP_BUNDLE"
  /usr/bin/xcrun stapler validate "$APP_BUNDLE"
  APP_ASSESSMENT="$(/usr/sbin/spctl --assess --type execute -vv \
    "$APP_BUNDLE" 2>&1)" ||
    fail "Gatekeeper rejected the stapled app: $APP_ASSESSMENT"
  if [[ "$APP_ASSESSMENT" != *"source=Notarized Developer ID"* ]]; then
    fail "Gatekeeper did not report a notarized app: $APP_ASSESSMENT"
  fi
fi

PAYLOAD="$WORK_DIR/RotorFS-payload.noindex"
TEMP_DMG="$WORK_DIR/RotorFS.dmg"
MOUNT_POINT="$WORK_DIR/mount"
/bin/mkdir "$PAYLOAD" "$MOUNT_POINT"
/usr/bin/ditto "$APP_BUNDLE" "$PAYLOAD/RotorFS.app"
/bin/ln -s /Applications "$PAYLOAD/Applications"

/usr/sbin/diskutil image create from \
  --format UDZO \
  --volumeName "RotorFS ${RELEASE_LABEL:-$VERSION}" \
  --plist \
  "$PAYLOAD" "$TEMP_DMG" > "$WORK_DIR/create.plist"

CERTIFICATE_PREFIX="$WORK_DIR/distribution-certificate-"
/usr/bin/codesign -d --extract-certificates="$CERTIFICATE_PREFIX" \
  "$APP_BUNDLE" >/dev/null 2>&1
LEAF_CERTIFICATE="${CERTIFICATE_PREFIX}0"
if [[ ! -f "$LEAF_CERTIFICATE" ]]; then
  fail "Could not extract the Developer ID certificate from RotorFS.app."
fi
LEAF_FINGERPRINT="$(
  /usr/bin/openssl x509 -inform DER -in "$LEAF_CERTIFICATE" \
    -noout -fingerprint -sha1 |
    /usr/bin/awk -F= '{ value=$2; gsub(":", "", value); print value }'
)"
if [[ -z "$LEAF_FINGERPRINT" ||
      "$CODE_SIGNING_IDENTITIES" != *"$LEAF_FINGERPRINT"* ]]; then
  fail "The exported app certificate has no matching private signing identity."
fi
/usr/bin/codesign --force --timestamp \
  --sign "$LEAF_FINGERPRINT" "$TEMP_DMG"
/usr/bin/codesign --verify --verbose=2 "$TEMP_DMG"
DMG_SIGNING_DETAILS="$(/usr/bin/codesign -dv --verbose=4 "$TEMP_DMG" 2>&1)"
if [[ "$DMG_SIGNING_DETAILS" != *"Authority=Developer ID Application:"* ||
      "$DMG_SIGNING_DETAILS" != *"TeamIdentifier=$TEAM_ID"* ||
      "$DMG_SIGNING_DETAILS" != *"Timestamp="* ]]; then
  fail "The disk image does not have a valid timestamped Developer ID signature."
fi

/usr/sbin/diskutil image attach \
  --readOnly \
  --nobrowse \
  --mountPoint "$MOUNT_POINT" \
  --plist \
  "$TEMP_DMG" > "$WORK_DIR/attach.plist"
ATTACHED_DEVICE="$(/usr/bin/plutil -extract \
  system-entities.0.dev-entry raw -o - "$WORK_DIR/attach.plist")"
if [[ ! "$ATTACHED_DEVICE" =~ ^disk[0-9]+$ ]]; then
  fail "Disk image returned an unexpected device: $ATTACHED_DEVICE"
fi

MOUNTED_APP="$MOUNT_POINT/RotorFS.app"
if [[ ! -L "$MOUNT_POINT/Applications" ||
      "$(/usr/bin/readlink "$MOUNT_POINT/Applications")" != "/Applications" ]]; then
  fail "Disk image is missing the Applications link."
fi
/usr/bin/codesign --verify --deep --strict --all-architectures \
  --verbose=2 "$MOUNTED_APP"
MOUNTED_BUILD_IDENTIFIER="$(/usr/libexec/PlistBuddy -c \
  'Print :RotorFSBuildIdentifier' "$MOUNTED_APP/Contents/Info.plist")"
if [[ "$MOUNTED_BUILD_IDENTIFIER" != "$BUILD_IDENTIFIER" ]]; then
  fail "Mounted app build identifier does not match the Developer ID export."
fi
BUILT_CDHASH="$(/usr/bin/codesign -dvvv "$APP_BUNDLE" 2>&1 |
  /usr/bin/awk -F= '/^CDHash=/{print $2}')"
MOUNTED_CDHASH="$(/usr/bin/codesign -dvvv "$MOUNTED_APP" 2>&1 |
  /usr/bin/awk -F= '/^CDHash=/{print $2}')"
if [[ -z "$BUILT_CDHASH" || "$MOUNTED_CDHASH" != "$BUILT_CDHASH" ]]; then
  fail "Mounted app code hash does not match the Developer ID export."
fi
if (( NOTARIZE )); then
  /usr/bin/xcrun stapler validate "$MOUNTED_APP" ||
    fail "The app on the disk image does not carry its notarization ticket."
fi

# The mounted copy's records go while it is still at the path they were
# registered from: once the image is ejected, the exit cleanup finds an
# empty mount point and pluginkit could no longer remove its module.
release_build_products "$MOUNT_POINT"
/usr/sbin/diskutil eject "$ATTACHED_DEVICE" >/dev/null
ATTACHED_DEVICE=""

# The image is notarized while it is still the temporary one, before
# publication: a submission, staple, or Gatekeeper failure must never leave a
# rejected image at the canonical dist path. A rebuild with --replace is a new
# submission. The SHA-256 below is computed after stapling, so the printed
# hash always matches the shipped bytes.
NOTARIZED=0
NOTARY_IMAGE_JSON=""
IMAGE_SUBMISSION_ID=""
if (( NOTARIZE )); then
  notarize "$TEMP_DMG" image
  NOTARY_IMAGE_JSON="$NOTARY_RESULT_JSON"
  IMAGE_SUBMISSION_ID="$NOTARY_SUBMISSION_ID"
  /usr/bin/xcrun stapler staple "$TEMP_DMG"
  /usr/bin/xcrun stapler validate "$TEMP_DMG"
  GATEKEEPER_ASSESSMENT="$(/usr/sbin/spctl -a -t open \
    --context context:primary-signature -v "$TEMP_DMG" 2>&1)" ||
    fail "Gatekeeper rejected the stapled disk image: $GATEKEEPER_ASSESSMENT"
  if [[ "$GATEKEEPER_ASSESSMENT" != *"source=Notarized Developer ID"* ]]; then
    fail "Gatekeeper did not report a notarized source: $GATEKEEPER_ASSESSMENT"
  fi
  NOTARIZED=1
fi

/bin/mkdir -p "$DIST_DIR"
OUTPUT_DMG="$DIST_DIR/RotorFS-${RELEASE_LABEL:-$VERSION}-$BUILD_NUMBER.dmg"
require_current_source_identifier "before final DMG publication"
if [[ -e "$OUTPUT_DMG" || -L "$OUTPUT_DMG" ]]; then
  if [[ "$REPLACE" -ne 1 ]]; then
    fail "Output already exists; rerun with --replace: $OUTPUT_DMG"
  fi
  if [[ ! -f "$OUTPUT_DMG" || -L "$OUTPUT_DMG" ]]; then
    fail "Refusing to replace unexpected output: $OUTPUT_DMG"
  fi
  /bin/rm "$OUTPUT_DMG"
fi
/bin/mv "$TEMP_DMG" "$OUTPUT_DMG"
/usr/bin/codesign --verify --verbose=2 "$OUTPUT_DMG"

if (( RELEASE_MODE )); then
  RELEASE_ASSETS="$DIST_DIR/release-assets"
  /bin/mkdir "$RELEASE_ASSETS"
  /bin/cp "$OUTPUT_DMG" "$RELEASE_ASSETS/"
  VERSION="$VERSION" BUILD_NUMBER="$BUILD_NUMBER" TEAM_ID="$TEAM_ID" \
    BUNDLE_IDENTIFIER="$BUNDLE_IDENTIFIER" \
    NOTARY_APP_JSON="$NOTARY_APP_JSON" \
    NOTARY_IMAGE_JSON="$NOTARY_IMAGE_JSON" \
    "$ROOT_DIR/script/release/receipt.sh" \
    "$RELEASE_ASSETS" "$(/usr/bin/basename "$OUTPUT_DMG")"
fi

DMG_SHA256="$(/usr/bin/shasum -a 256 "$OUTPUT_DMG" |
  /usr/bin/awk '{print $1}')"
printf 'created %s\n' "$OUTPUT_DMG"
printf 'build identifier %s\n' "$BUILD_IDENTIFIER"
printf 'app CDHash %s\n' "$BUILT_CDHASH"
printf 'DMG SHA-256 %s\n' "$DMG_SHA256"
printf 'The app and disk image use timestamped Developer ID signatures.\n'
if [[ "$NOTARIZED" -eq 1 ]]; then
  printf 'Notarization submissions %s (app) and %s (disk image) were accepted; both tickets are stapled.\n' \
    "$APP_SUBMISSION_ID" "$IMAGE_SUBMISSION_ID"
else
  printf 'The app and disk image are not notarized. Set ROTORFS_NOTARY_PROFILE to a notarytool keychain profile, or the App Store Connect API key, to notarize and staple both.\n'
fi
