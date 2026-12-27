#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-run}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DERIVED_DATA="$ROOT_DIR/build/RotorFSDerivedData"
CONFIGURATION="${ROTORFS_CONFIGURATION:-Debug}"
case "$CONFIGURATION" in
  Debug|Release) ;;
  *)
    echo "ROTORFS_CONFIGURATION must be Debug or Release" >&2
    exit 2
    ;;
esac
APP_PRODUCT_NAME="RotorFS"
EXPECTED_BUNDLE_ID="com.dev7a.RotorFS"
EXPECTED_EXTENSION_BUNDLE_ID="com.dev7a.RotorFS.agent.filesystem"
EXPECTED_AGENT_BUNDLE_ID="com.dev7a.RotorFS.agent"
EXPECTED_COMMAND_IDENTIFIER="com.dev7a.RotorFS.command"
AGENT_PLIST_NAME="com.dev7a.RotorFS.agent.plist"

# A Release build takes its settings from the project alone: an xcconfig
# file in the environment would override them for every target.
if [[ "$CONFIGURATION" == Release && -n "${XCODE_XCCONFIG_FILE:-}" ]]; then
  echo "Unset XCODE_XCCONFIG_FILE: a Release build takes its settings from the project alone." >&2
  exit 2
fi

DEFAULT_BUILD_IDENTIFIER="$(
  "$ROOT_DIR/script/build_identifier.sh" "$CONFIGURATION"
)"
BUILD_IDENTIFIER="${ROTORFS_BUILD_IDENTIFIER:-$DEFAULT_BUILD_IDENTIFIER}"
if [[ ! "$BUILD_IDENTIFIER" =~ ^[A-Za-z0-9._-]+$ ]] ||
   (( ${#BUILD_IDENTIFIER} > 128 )); then
  echo "ROTORFS_BUILD_IDENTIFIER must use 1-128 letters, numbers, dots, underscores, or hyphens" >&2
  exit 2
fi

APP_BUNDLE="$DERIVED_DATA/Build/Products/$CONFIGURATION/$APP_PRODUCT_NAME.app"
APP_BINARY="$APP_BUNDLE/Contents/MacOS/$APP_PRODUCT_NAME"
AGENT_APP="$APP_BUNDLE/Contents/Helpers/RotorFSAgent.app"
AGENT_BINARY="$AGENT_APP/Contents/MacOS/RotorFSAgent"
COMMAND_TOOL="$APP_BUNDLE/Contents/Helpers/rotorfs"
FILESYSTEM_EXTENSION="$APP_BUNDLE/Contents/Helpers/RotorFSAgent.app/Contents/Extensions/RotorFSFileSystem.appex"
INSTALLED_APP="/Applications/$APP_PRODUCT_NAME.app"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

cleanup_build_registration() {
  case "$MODE" in
    --build-only|build)
      "$LSREGISTER" -u "$APP_BUNDLE" >/dev/null 2>&1 || true
      ;;
  esac
}
trap cleanup_build_registration EXIT

XCODE_ARGUMENTS=(
  -project "$ROOT_DIR/RotorFS.xcodeproj"
  -scheme RotorFS
  -configuration "$CONFIGURATION"
  -destination 'platform=macOS,arch=arm64'
  -derivedDataPath "$DERIVED_DATA"
  ARCHS=arm64
  ONLY_ACTIVE_ARCH=YES
  "ROTORFS_BUILD_IDENTIFIER=$BUILD_IDENTIFIER"
)
CAN_LAUNCH=1
CODE_SIGNING_IDENTITIES="$(security find-identity -p codesigning -v 2>/dev/null || true)"
if [[ "$CODE_SIGNING_IDENTITIES" != *'"Apple Development:'* ]]; then
  echo "No Apple Development identity found; compiling without code signing." >&2
  echo "FSKit registration and mounting require development signing." >&2
  XCODE_ARGUMENTS+=(CODE_SIGNING_ALLOWED=NO)
  CAN_LAUNCH=0
else
  TEAM_ID="${ROTORFS_DEVELOPMENT_TEAM:-}"
  if [[ -z "$TEAM_ID" ]]; then
    TEAM_ID="$(security find-certificate -c 'Apple Development' -p 2>/dev/null \
      | openssl x509 -noout -subject -nameopt RFC2253 2>/dev/null \
      | sed -n 's/.*OU=\([^,]*\).*/\1/p' \
      | head -1)"
  fi
  if [[ -z "$TEAM_ID" ]]; then
    echo "Set ROTORFS_DEVELOPMENT_TEAM to the Apple Developer team ID." >&2
    exit 1
  fi
  XCODE_ARGUMENTS+=(-allowProvisioningUpdates DEVELOPMENT_TEAM="$TEAM_ID")
fi

# A bundle an earlier build left can hold helpers this project no longer
# embeds, and Xcode never removes them, so every build starts from none.
case "$APP_BUNDLE" in
  "$DERIVED_DATA"/Build/Products/*.app) /bin/rm -rf "$APP_BUNDLE" ;;
esac
xcodebuild "${XCODE_ARGUMENTS[@]}" build
if [[ "$CAN_LAUNCH" -eq 1 ]]; then
  /usr/bin/codesign --verify --strict --all-architectures "$AGENT_APP"
  /usr/bin/codesign --verify --strict --all-architectures "$FILESYSTEM_EXTENSION"
  APP_SIGNING_DETAILS="$(/usr/bin/codesign -dv --verbose=4 \
    "$APP_BUNDLE" 2>&1)"
  EXTENSION_SIGNING_DETAILS="$(/usr/bin/codesign -dv --verbose=4 \
    "$FILESYSTEM_EXTENSION" 2>&1)"
  if [[ "$APP_SIGNING_DETAILS" != *"Identifier=$EXPECTED_BUNDLE_ID"* ||
        "$EXTENSION_SIGNING_DETAILS" != *"Identifier=$EXPECTED_EXTENSION_BUNDLE_ID"* ]]; then
    echo "signed RotorFS bundle identifiers do not match $CONFIGURATION" >&2
    exit 1
  fi
  AGENT_SIGNED_ENTITLEMENTS="$(/usr/bin/codesign -d --entitlements :- \
    "$AGENT_APP" 2>/dev/null)"
  EXTENSION_SIGNED_ENTITLEMENTS="$(/usr/bin/codesign -d --entitlements :- \
    "$FILESYSTEM_EXTENSION" 2>/dev/null)"
  if [[ "$AGENT_SIGNED_ENTITLEMENTS" != *"$TEAM_ID.com.dev7a.RotorFS.identity"* ]]; then
    echo "signed Agent is missing the RotorFS Keychain access group" >&2
    exit 1
  fi
  if [[ "$AGENT_SIGNED_ENTITLEMENTS" != *"$TEAM_ID.com.dev7a.RotorFS.ipc"* ||
        "$EXTENSION_SIGNED_ENTITLEMENTS" != *"$TEAM_ID.com.dev7a.RotorFS.ipc"* ]]; then
    echo "signed Agent or filesystem extension is missing the RotorFS IPC App Group" >&2
    exit 1
  fi
  # The whole string element is matched, so a longer group's name does not
  # pass for this one.
  if [[ "$AGENT_SIGNED_ENTITLEMENTS" != *"<string>$TEAM_ID.rotorfs</string>"* ||
        "$EXTENSION_SIGNED_ENTITLEMENTS" != *"<string>$TEAM_ID.rotorfs</string>"* ]]; then
    echo "signed Agent or filesystem extension is missing the RotorFS shared-memory App Group" >&2
    exit 1
  fi
  if [[ "$EXTENSION_SIGNED_ENTITLEMENTS" == *"$TEAM_ID.com.dev7a.RotorFS.identity"* ]]; then
    echo "signed filesystem extension crossed the RotorFS identity entitlement boundary" >&2
    exit 1
  fi
  if [[ "$AGENT_SIGNED_ENTITLEMENTS" != *"com.apple.developer.fskit.mount"* ||
        "$EXTENSION_SIGNED_ENTITLEMENTS" == *"com.apple.developer.fskit.mount"* ]]; then
    echo "signed Agent is missing the FSKit mount capability, or the filesystem extension holds it" >&2
    exit 1
  fi
  EXPECTED_IPC_GROUP="$TEAM_ID.com.dev7a.RotorFS.ipc"
  AGENT_IPC_GROUP="$(/usr/libexec/PlistBuddy -c \
    'Print :RotorFSIPCApplicationGroup' "$AGENT_APP/Contents/Info.plist")"
  EXTENSION_IPC_GROUP="$(/usr/libexec/PlistBuddy -c \
    'Print :RotorFSIPCApplicationGroup' "$FILESYSTEM_EXTENSION/Contents/Info.plist")"
  if [[ "$AGENT_IPC_GROUP" != "$EXPECTED_IPC_GROUP" ||
        "$EXTENSION_IPC_GROUP" != "$EXPECTED_IPC_GROUP" ]]; then
    echo "signed Agent or filesystem extension has the wrong IPC App Group configuration" >&2
    exit 1
  fi
  EXPECTED_SHARED_MEMORY_GROUP="$TEAM_ID.rotorfs"
  AGENT_SHARED_MEMORY_GROUP="$(/usr/libexec/PlistBuddy -c \
    'Print :RotorFSSharedMemoryGroup' "$AGENT_APP/Contents/Info.plist")"
  EXTENSION_SHARED_MEMORY_GROUP="$(/usr/libexec/PlistBuddy -c \
    'Print :RotorFSSharedMemoryGroup' "$FILESYSTEM_EXTENSION/Contents/Info.plist")"
  if [[ "$AGENT_SHARED_MEMORY_GROUP" != "$EXPECTED_SHARED_MEMORY_GROUP" ||
        "$EXTENSION_SHARED_MEMORY_GROUP" != "$EXPECTED_SHARED_MEMORY_GROUP" ]]; then
    echo "signed Agent or filesystem extension has the wrong shared-memory App Group configuration" >&2
    exit 1
  fi
else
  echo "Agent app and filesystem extension are compile-only and unsigned." >&2
fi

AGENT_PLIST="$APP_BUNDLE/Contents/Library/LaunchAgents/$AGENT_PLIST_NAME"
# The app embeds two helpers: the Agent, which hosts every runtime on its
# own threads, and the rotorfs command, a client of the Agent.
if [[ "$(LC_ALL=C /bin/ls -A "$APP_BUNDLE/Contents/Helpers")" != \
      "$(/usr/bin/printf '%s\n' RotorFSAgent.app rotorfs)" ]]; then
  echo "the app must embed the Agent and the rotorfs command and no other helper: $APP_BUNDLE/Contents/Helpers" >&2
  exit 1
fi
for bundled_artifact in "$AGENT_BINARY" "$COMMAND_TOOL"; do
  if [[ ! -x "$bundled_artifact" || -L "$bundled_artifact" ]]; then
    echo "missing bundled service artifact: $bundled_artifact" >&2
    exit 1
  fi
done

# The App and the Agent both carry the compiled asset catalog: the App for its
# icon and its menu bar template symbol, the Agent because
# its trust notification banners show the RotorFS icon. actool supplies
# CFBundleIconName through its partial Info.plist, so a missing key means the
# catalog never reached the target.
for iconed_bundle in "$APP_BUNDLE" "$AGENT_APP"; do
  if [[ ! -f "$iconed_bundle/Contents/Resources/Assets.car" ]]; then
    echo "missing compiled asset catalog: $iconed_bundle/Contents/Resources/Assets.car" >&2
    exit 1
  fi
  if [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconName' \
        "$iconed_bundle/Contents/Info.plist" 2>/dev/null)" != AppIcon ]]; then
    echo "missing CFBundleIconName in $iconed_bundle/Contents/Info.plist" >&2
    exit 1
  fi
done
if [[ ! -f "$AGENT_PLIST" ]]; then
  echo "missing bundled LaunchAgent property list: $AGENT_PLIST" >&2
  exit 1
fi
/usr/bin/plutil -lint "$AGENT_PLIST" >/dev/null
if [[ "$CAN_LAUNCH" -eq 1 ]]; then
  # A Mach service the plist does not declare fails bootstrap check-in
  # silently: the Agent stays alive and every client times out.
  AGENT_MACH_SERVICE="$TEAM_ID.com.dev7a.RotorFS.ipc.agent"
  COMMAND_MACH_SERVICE="$TEAM_ID.com.dev7a.RotorFS.ipc.command"
  if [[ "$(/usr/libexec/PlistBuddy -c \
        "Print :MachServices:$AGENT_MACH_SERVICE" "$AGENT_PLIST" \
        2>/dev/null)" != true ]]; then
    echo "the bundled LaunchAgent does not declare $AGENT_MACH_SERVICE" >&2
    exit 1
  fi
  # The rotorfs command's service, and no service beside the two.
  if [[ "$(/usr/libexec/PlistBuddy -c \
        "Print :MachServices:$COMMAND_MACH_SERVICE" "$AGENT_PLIST" \
        2>/dev/null)" != true ||
        "$(/usr/bin/plutil -extract MachServices raw -o - "$AGENT_PLIST" \
        2>/dev/null | /usr/bin/sort)" != \
        "$(/usr/bin/printf '%s\n' "$AGENT_MACH_SERVICE" \
        "$COMMAND_MACH_SERVICE" | /usr/bin/sort)" ]]; then
    echo "the bundled LaunchAgent does not declare exactly $AGENT_MACH_SERVICE and $COMMAND_MACH_SERVICE" >&2
    exit 1
  fi
fi
if [[ "$CAN_LAUNCH" -eq 1 ]]; then
  AGENT_SIGNING_DETAILS="$(/usr/bin/codesign -dv --verbose=4 \
    "$AGENT_APP" 2>&1)"
  if [[ "$AGENT_SIGNING_DETAILS" != *"Identifier=$EXPECTED_AGENT_BUNDLE_ID"* ||
        "$AGENT_SIGNING_DETAILS" != *"TeamIdentifier=$TEAM_ID"* ]]; then
    echo "signed agent app has the wrong identifier or Team ID" >&2
    exit 1
  fi
  # The Agent's second service admits the rotorfs command by this identifier
  # and team.
  /usr/bin/codesign --verify --strict --all-architectures "$COMMAND_TOOL"
  COMMAND_SIGNING_DETAILS="$(/usr/bin/codesign -dv --verbose=4 \
    "$COMMAND_TOOL" 2>&1)"
  if [[ "$(/usr/bin/sed -n 's/^Identifier=//p' \
          <<<"$COMMAND_SIGNING_DETAILS")" != "$EXPECTED_COMMAND_IDENTIFIER" ||
        "$(/usr/bin/sed -n 's/^TeamIdentifier=//p' \
          <<<"$COMMAND_SIGNING_DETAILS")" != "$TEAM_ID" ]]; then
    echo "signed rotorfs command has the wrong identifier or Team ID" >&2
    exit 1
  fi
fi

open_app() {
  if [[ "$INSTALLED_APP" != "/Applications/RotorFS.app" ]]; then
    echo "refusing to replace unexpected install path: $INSTALLED_APP" >&2
    exit 1
  fi
  # Development replacement has the same lifetime constraints as a release:
  # refuse active mounts/sessions, unregister the old Agent before the swap,
  # then register and verify the replacement before opening its UI.
  ROTORFS_DEVELOPMENT_TEAM="$TEAM_ID" \
    "$ROOT_DIR/script/install_release.sh" --development-app "$APP_BUNDLE"
}

if [[ "$CAN_LAUNCH" -eq 0 && "$MODE" != "--build-only" && "$MODE" != "build" ]]; then
  echo "Build succeeded, but launch is blocked until an Apple Development identity is available." >&2
  exit 1
fi

case "$MODE" in
  run)
    open_app
    ;;
  --build-only|build)
    printf 'build identifier %s\n' "$BUILD_IDENTIFIER"
    printf 'built %s\n' "$APP_BUNDLE"
    printf 'built %s\n' "$AGENT_APP"
    printf 'built %s\n' "$COMMAND_TOOL"
    ;;
  --debug|debug)
    open_app
    APP_PID=""
    for _ in {1..50}; do
      APP_PID="$(pgrep -x RotorFS | /usr/bin/head -1 || true)"
      [[ -n "$APP_PID" ]] && break
      sleep 0.1
    done
    if [[ -z "$APP_PID" ]]; then
      echo "RotorFS did not start for debugger attachment" >&2
      exit 1
    fi
    lldb -p "$APP_PID"
    ;;
  --logs|logs)
    open_app
    /usr/bin/log stream --info --style compact --predicate 'process == "RotorFS" OR process == "RotorFSFileSystem"'
    ;;
  --telemetry|telemetry)
    open_app
    /usr/bin/log stream --info --style compact --predicate 'subsystem == "com.dev7a.RotorFS"'
    ;;
  --verify|verify)
    open_app
    sleep 2
    pgrep -x RotorFS >/dev/null
    codesign --verify --strict --all-architectures --verbose=2 "$INSTALLED_APP"
    ;;
  *)
    echo "usage: $0 [run|--build-only|--debug|--logs|--telemetry|--verify]" >&2
    exit 2
    ;;
esac
