#!/usr/bin/env bash
set -euo pipefail

# The embedded LaunchAgent's job label names the job; its Mach services are
# named below the App Group the Agent, the app, and the extension share,
# because a sandboxed client may only reach a service whose name begins
# with one of its own groups, and the sandboxed Agent may only check in to
# one. The group carries the team prefix, which is known only once the Agent
# is signed, so the service names are written here from the Agent's own
# signed entitlements rather than checked in. That group is the first of the
# Agent's two; the second names its shared memory. The label is the Agent's
# bundle identifier, the app's with `.agent` after it, and the app's service
# takes the same name below the group, so a build that gives the app an
# identifier of its own gives its Agent a job and a service of their own. The
# second service is the rotorfs command's, named the same way after the
# command's signing identifier, the app's with `.command` after it.

APP_BUNDLE_ID="${PRODUCT_BUNDLE_IDENTIFIER:?}"
if [[ ! "$APP_BUNDLE_ID" =~ ^com\.dev7a\.RotorFS(\.[A-Za-z][A-Za-z0-9]*)?$ ]]; then
  echo "unsupported RotorFS app bundle identifier: $APP_BUNDLE_ID" >&2
  exit 2
fi
LABEL="$APP_BUNDLE_ID.agent"
SERVICE_SUFFIX="${LABEL#com.dev7a.RotorFS.}"
COMMAND_IDENTIFIER="$APP_BUNDLE_ID.command"
COMMAND_SERVICE_SUFFIX="${COMMAND_IDENTIFIER#com.dev7a.RotorFS.}"

# An unsigned build carries no entitlements to read, and it cannot launch
# the Agent either, so the bundle keeps the placeholder.
if [[ "${CODE_SIGNING_ALLOWED:-YES}" != "YES" ||
      -z "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]]; then
  echo "note: unsigned build; the LaunchAgent Mach services stay unresolved" >&2
  exit 0
fi

APP_BUNDLE="${TARGET_BUILD_DIR:?}/${WRAPPER_NAME:?}"
LAUNCH_AGENT_DIRECTORY="$APP_BUNDLE/Contents/Library/LaunchAgents"
SOURCE_PLIST="$LAUNCH_AGENT_DIRECTORY/com.dev7a.RotorFS.agent.plist"
DESTINATION_PLIST="$LAUNCH_AGENT_DIRECTORY/$LABEL.plist"
AGENT_APP="$APP_BUNDLE/Contents/Helpers/RotorFSAgent.app"

if [[ ! -d "$AGENT_APP" ]]; then
  echo "the service Agent is missing from the app bundle" >&2
  exit 1
fi
if [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' \
      "$AGENT_APP/Contents/Info.plist" 2>/dev/null)" != "$LABEL" ]]; then
  echo "the service Agent's bundle identifier is not $LABEL" >&2
  exit 1
fi
APPLICATION_GROUP="$(/usr/bin/codesign -d --entitlements - --xml "$AGENT_APP" \
  2>/dev/null |
  /usr/bin/plutil -extract 'com\.apple\.security\.application-groups.0' \
    raw -o - - 2>/dev/null)" || APPLICATION_GROUP=""
if [[ ! "$APPLICATION_GROUP" =~ ^[A-Z0-9]{10}\.com\.dev7a\.RotorFS\.ipc$ ]]; then
  echo "the signed service Agent carries no RotorFS App Group" >&2
  exit 1
fi
AGENT_TEAM="$(/usr/bin/codesign -dv "$AGENT_APP" 2>&1 |
  /usr/bin/sed -n 's/^TeamIdentifier=//p')"
if [[ "${APPLICATION_GROUP%%.*}" != "$AGENT_TEAM" ]]; then
  echo "the service Agent's App Group prefix and team differ" >&2
  exit 1
fi
MACH_SERVICE="$APPLICATION_GROUP.$SERVICE_SUFFIX"
COMMAND_MACH_SERVICE="$APPLICATION_GROUP.$COMMAND_SERVICE_SUFFIX"

if [[ -f "$SOURCE_PLIST" && "$SOURCE_PLIST" != "$DESTINATION_PLIST" ]]; then
  if [[ -e "$DESTINATION_PLIST" ]]; then
    /bin/rm -f "$DESTINATION_PLIST"
  fi
  /bin/mv "$SOURCE_PLIST" "$DESTINATION_PLIST"
fi
if [[ ! -f "$DESTINATION_PLIST" ]]; then
  echo "the LaunchAgent is missing from the app bundle" >&2
  exit 1
fi

/usr/libexec/PlistBuddy -c "Set :Label $LABEL" "$DESTINATION_PLIST"
/usr/libexec/PlistBuddy -c "Delete :MachServices" "$DESTINATION_PLIST"
/usr/libexec/PlistBuddy -c "Add :MachServices dict" "$DESTINATION_PLIST"
/usr/libexec/PlistBuddy \
  -c "Add :MachServices:$MACH_SERVICE bool true" "$DESTINATION_PLIST"
/usr/libexec/PlistBuddy \
  -c "Add :MachServices:$COMMAND_MACH_SERVICE bool true" "$DESTINATION_PLIST"

# Exactly the two services, each declared true.
if [[ "$(/usr/libexec/PlistBuddy -c 'Print :Label' \
      "$DESTINATION_PLIST")" != "$LABEL" ||
      "$(/usr/libexec/PlistBuddy -c "Print :MachServices:$MACH_SERVICE" \
      "$DESTINATION_PLIST")" != true ||
      "$(/usr/libexec/PlistBuddy \
      -c "Print :MachServices:$COMMAND_MACH_SERVICE" \
      "$DESTINATION_PLIST")" != true ||
      "$(/usr/bin/plutil -extract MachServices raw -o - \
      "$DESTINATION_PLIST" | /usr/bin/sort)" != \
      "$(/usr/bin/printf '%s\n' "$MACH_SERVICE" "$COMMAND_MACH_SERVICE" |
      /usr/bin/sort)" ]]; then
  echo "the embedded LaunchAgent has an invalid service identity" >&2
  exit 1
fi
/usr/bin/plutil -lint "$DESTINATION_PLIST" >/dev/null
