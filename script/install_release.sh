#!/usr/bin/env bash
set -euo pipefail

# Installs the RotorFS.app inside a disk image from script/package_dmg.sh
# at /Applications/RotorFS.app on this Mac, replacing the copy already
# there. This is the drag-and-drop installation the README describes, done
# the way a Mac that already runs RotorFS needs it done: the app and its
# LaunchAgent are stopped first, because a running Agent keeps the image it
# started from and every client rejects it by code signature until it
# retires itself once nothing is in use, which this does not wait for; the
# registrations Launch Services and FSKit hold are repaired afterwards, so
# the module FSKit elects is the installed one and no other; and a copy of
# the module stays registered while the installed one is replaced, so FSKit
# leaves RotorFS's switch under File System Extensions as it was.
# build_and_run.sh
# uses --development-app for the same guarded replacement of a signed local
# build, without requiring a Developer ID disk image.

OPEN_AFTER_INSTALL=1
if [[ "${1:-}" == "--no-open" ]]; then
  OPEN_AFTER_INSTALL=0
  shift
fi
DEVELOPMENT_INSTALL=0
if [[ "${1:-}" == "--development-app" ]]; then
  DEVELOPMENT_INSTALL=1
  shift
fi
if [[ $# -ne 1 ]]; then
  echo "usage: $0 [--no-open] DISK_IMAGE | [--no-open] --development-app APP_BUNDLE" >&2
  exit 2
fi

SOURCE_PATH="$1"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALLED_APP="/Applications/RotorFS.app"
INSTALLED_EXTENSION="$INSTALLED_APP/Contents/Helpers/RotorFSAgent.app/Contents/Extensions/RotorFSFileSystem.appex"
HOST_BUNDLE_ID="com.dev7a.RotorFS"
EXTENSION_BUNDLE_ID="com.dev7a.RotorFS.agent.filesystem"
AGENT_LABEL="com.dev7a.RotorFS.agent"
# The TCP ports shares this Mac serves accept their clients on: the first
# is TLShareDefaultPort in Core/RotorFSCore.h, every share after the
# first takes the next free port up to the last, as
# TLProductStore.firstAvailablePort allocates them, and a share may be
# given a port of its own outside that range. The Agent's own listeners
# are read as well, so a share on any port counts; the peer-control
# listener is the one listener of the Agent's that serves no share.
SHARE_PORT_FIRST="19820"
SHARE_PORT_LAST="19999"
PEER_CONTROL_PORT="19819"
CURRENT_UID="$(/usr/bin/id -u)"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
WORK_DIR="$(/usr/bin/mktemp -d /private/tmp/rotorfs-install.XXXXXX)"
MOUNT_POINT="$WORK_DIR/mount"
MOUNTED_APP="$MOUNT_POINT/RotorFS.app"
SOURCE_APP="$MOUNTED_APP"
STAGED_APP="$WORK_DIR/RotorFS.app"
PREVIOUS_APP="$WORK_DIR/previous"
ATTACHED_DEVICE=""
BRIDGE_APP=""
AGENT_UNREGISTERED=0
AGENT_RESTORED=0
INSTALL_COMPLETE=0

# The processes of an installed RotorFS, as their command lines read.
# launchd starts the Agent by a path relative to the app bundle, so its
# command line is the relative path and the name is what identifies it;
# the app's and the extension's can carry arguments after the path.
APP_PROCESS='^/Applications/RotorFS[.]app/Contents/MacOS/RotorFS( |$)'
AGENT_PROCESS='(^|/)RotorFSAgent[.]app/Contents/MacOS/RotorFSAgent$'
EXTENSION_PROCESS='^/Applications/RotorFS[.]app/Contents/Helpers/RotorFSAgent[.]app/Contents/Extensions/RotorFSFileSystem[.]appex/Contents/MacOS/RotorFSFileSystem( |$)'

# Whatever Launch Services or FSKit noted about a bundle that is about to
# leave its path is taken back while the bundle is still there: pluginkit
# removes a module record by the path it was registered from, and a record
# whose bundle is gone cannot be removed afterwards and stands between
# FSKit and the installed module. The removal is not taken on trust: the
# listing afterwards must be read and must name no path inside the bundle,
# and a record that survives, or a listing that could not be read, is
# reported as false, so the bundle stays on its path where the record can
# still be removed. A path pluginkit never knew answers "no plugin at",
# which the listing then confirms; a listing with no record at all is a
# successful, empty one.
release_bundle_records() {
  local bundle="$1" listing
  /usr/bin/pluginkit -r "$bundle/Contents/Helpers/RotorFSAgent.app/Contents/Extensions/RotorFSFileSystem.appex" >/dev/null 2>&1 || true
  "$LSREGISTER" -u "$bundle/Contents/Helpers/RotorFSAgent.app" >/dev/null 2>&1 || true
  "$LSREGISTER" -u "$bundle" >/dev/null 2>&1 || true
  if ! listing="$(/usr/bin/pluginkit -m -v -A -D -i "$EXTENSION_BUNDLE_ID" 2>/dev/null)"; then
    return 1
  fi
  [[ "$listing" != *"$bundle/"* ]]
}

# True once pluginkit lists a record of the extension at exactly this path,
# allowing the moment a registration takes to reach the listing, as long as
# install_hygiene.sh allows it. The path is the last tab-separated field of
# a listing line.
extension_registered_at() {
  local extension="$1"
  for _ in {1..10}; do
    if /usr/bin/pluginkit -m -v -A -D -i "$EXTENSION_BUNDLE_ID" 2>/dev/null |
       /usr/bin/awk -F '\t' -v path="$extension" \
         '$NF == path { found = 1 } END { exit !found }'; then
      return 0
    fi
    /bin/sleep 0.2
  done
  return 1
}

# A bridge is released only once the installed extension carries the
# identifier. The Launch Services rescan is what registers it with a
# version; when the listing does not show it in time, it is registered
# directly, as install_hygiene.sh would.
installed_extension_registered() {
  if extension_registered_at "$INSTALLED_EXTENSION"; then
    return 0
  fi
  /usr/bin/pluginkit -a "$INSTALLED_EXTENSION" >/dev/null 2>&1 || true
  extension_registered_at "$INSTALLED_EXTENSION"
}

cleanup() {
  local result=$?
  local keep_work_dir=0 keep_image=0 state service_result bundle
  local bundles=("$MOUNTED_APP" "$STAGED_APP")
  # Every wait below is bounded, and an interrupt between handing the
  # identifier back and releasing a bridge would leave the second
  # registered copy this exists to prevent, so cleanup runs to its end.
  trap - EXIT
  trap '' INT TERM
  # A run that ended between moving the old app aside and moving the new
  # one in puts the old app back and registers it again; the module FSKit
  # elects may still want install_hygiene.sh --repair. An old app this
  # could not put back, or a run that ended after the swap and before the
  # registrations were repaired, stays in the work directory, which is kept
  # and named rather than deleted with the one copy known to be whole. A
  # completed run deletes the old app with the work directory.
  if [[ -d "$PREVIOUS_APP" && "$INSTALL_COMPLETE" -eq 0 ]]; then
    if [[ ! -e "$INSTALLED_APP" ]] &&
       /bin/mv "$PREVIOUS_APP" "$INSTALLED_APP"; then
      "$LSREGISTER" -f -R -trusted "$INSTALLED_APP" >/dev/null 2>&1 || true
      echo "The previous app is back at $INSTALLED_APP; run script/install_hygiene.sh --repair before opening it." >&2
    else
      echo "The previous app is kept at $PREVIOUS_APP." >&2
      keep_work_dir=1
      result=1
    fi
  fi
  # The Agent was unregistered for the swap. A run that ends before
  # service-only registration completes registers it for whichever bundle is
  # installed, through the app's own service-only mode, so the Mac is not
  # left with an app and no Agent.
  if [[ "$AGENT_UNREGISTERED" -eq 1 && "$AGENT_RESTORED" -eq 0 &&
        -d "$INSTALLED_APP" ]]; then
    service_result=0
    state="$("$INSTALLED_APP/Contents/MacOS/RotorFS" --service-register \
      2>/dev/null)" || service_result=$?
    case "$service_result:$state" in
      0:enabled|3:requires-approval)
        echo "The LaunchAgent of $INSTALLED_APP is registered again ($state)." >&2
        ;;
      *)
        echo "The LaunchAgent of $INSTALLED_APP could not be registered again; open the app to register it." >&2
        ;;
    esac
  fi
  # A bundle FSKit still holds a record of stays on its path, image and
  # work directory with it, so the record can still be removed; the run
  # says where. A bridge still registered is handed to whichever app is
  # installed first, registered again with Launch Services, since a run
  # that stopped after its records were taken back left it with none, so
  # FSKit keeps the identifier; the bridge of a development install is the
  # build it installs from, outside the work directory.
  if [[ -n "$BRIDGE_APP" ]]; then
    if [[ -d "$INSTALLED_EXTENSION" ]]; then
      "$LSREGISTER" -f -R -trusted "$INSTALLED_APP" >/dev/null 2>&1 || true
      if ! installed_extension_registered; then
        echo "pluginkit lists no registration of the installed extension at $INSTALLED_EXTENSION; run script/install_hygiene.sh --repair, and turn RotorFS on under File System Extensions if FSKit has it off." >&2
      fi
    fi
    if [[ "$BRIDGE_APP" != "$MOUNTED_APP" ]]; then
      bundles+=("$BRIDGE_APP")
    fi
  fi
  for bundle in "${bundles[@]}"; do
    if [[ -d "$bundle" ]] && ! release_bundle_records "$bundle"; then
      echo "FSKit's records of the extension at $bundle could not be shown gone; the bundle stays there until pluginkit lists no record of it." >&2
      case "$bundle" in
        "$WORK_DIR"/*) keep_work_dir=1 ;;
      esac
      if [[ "$bundle" == "$MOUNTED_APP" ]]; then
        keep_image=1
      fi
      result=1
    fi
  done
  if [[ -n "$ATTACHED_DEVICE" ]]; then
    if [[ "$keep_image" -eq 0 ]]; then
      /usr/sbin/diskutil eject "$ATTACHED_DEVICE" >/dev/null 2>&1 || true
    else
      echo "The disk image stays attached at $MOUNT_POINT ($ATTACHED_DEVICE)." >&2
    fi
  fi
  if [[ "$keep_work_dir" -eq 0 ]]; then
    case "$WORK_DIR" in
      /private/tmp/rotorfs-install.*)
        [[ ! -e "$WORK_DIR" ]] || /bin/rm -r "$WORK_DIR"
        ;;
      *)
        echo "refusing to remove unexpected install work path: $WORK_DIR" >&2
        result=1
        ;;
    esac
  fi
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

fail() {
  echo "$1" >&2
  exit 1
}

# launchd answers 113 for a job it does not have. Any other failure is a
# lookup that did not happen, not an absence, and the bundle is never
# replaced on one.
AGENT_JOB_STATUS=0
AGENT_JOB_ERROR=""
read_agent_job() {
  AGENT_JOB_STATUS=0
  AGENT_JOB_ERROR="$(/bin/launchctl print "gui/$CURRENT_UID/$AGENT_LABEL" 2>&1 >/dev/null)" ||
    AGENT_JOB_STATUS=$?
}

agent_job_lookup_failed() {
  fail "launchd could not say whether the RotorFS Agent is registered (launchctl print exited $AGENT_JOB_STATUS: $AGENT_JOB_ERROR); nothing was replaced."
}

# The Team ID a bundle's signature reports, or nothing for a bundle that
# is unsigned or ad hoc signed, which codesign reports as "not set". This
# is a reading of what codesign prints, and what codesign prints about a
# bundle includes text the bundle's signer chose; the value is checked for
# the shape of a Team ID and then proved by the signing machinery below
# before anything is trusted to it.
team_identifier() {
  /usr/bin/codesign -dv --verbose=4 "$1" 2>&1 |
    /usr/bin/sed -n '/^TeamIdentifier=not set$/d; s/^TeamIdentifier=//p' ||
    true
}

is_team_identifier() {
  [[ "$1" =~ ^[A-Z0-9]{10}$ ]]
}

# The signing machinery evaluates a requirement against the code it verifies:
# a chain from Apple's anchor whose leaf belongs to the team. The two field
# markers are the Developer ID intermediate and the Developer ID Application
# leaf, so a Development or App Store signature from the same team does not
# pass for a release. Text codesign prints about a bundle is not consulted:
# a bundle identifier is anyone's to choose, a valid signature alone says
# only that the bundle is whole, and an ad hoc signature can carry any text
# into codesign's own report.
signed_by_team() {
  local code="$1" team="$2"
  /usr/bin/codesign --verify --strict \
    -R "=anchor apple generic and certificate leaf[subject.OU] = \"$team\"" \
    "$code" >/dev/null 2>&1
}

require_release_signer() {
  local code="$1" reported
  if ! /usr/bin/codesign --verify --strict \
    -R "=anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$EXPECTED_TEAM\"" \
    "$code" >/dev/null 2>&1; then
    reported="$(team_identifier "$code")"
    fail "$code does not carry a Developer ID Application signature from team $EXPECTED_TEAM; the signature it presents names team ${reported:-(none)}."
  fi
}

# True once no process of this user matches, allowing the time an orderly
# quit takes. Another user's RotorFS is that user's; the Agent this run
# boots out is the one in this user's launchd domain.
none_running() {
  local pattern="$1"
  for _ in {1..40}; do
    if ! /usr/bin/pgrep -u "$CURRENT_UID" -f "$pattern" >/dev/null; then
      return 0
    fi
    /bin/sleep 0.5
  done
  return 1
}

if [[ "$CURRENT_UID" -eq 0 ]]; then
  fail "Run this as the user who is signed in, not as root: the LaunchAgent and the FSKit module belong to that user's session."
fi
if [[ "$DEVELOPMENT_INSTALL" -eq 1 ]]; then
  if [[ ! -d "$SOURCE_PATH" || -L "$SOURCE_PATH" ]]; then
    fail "The development app is missing or symbolic: $SOURCE_PATH"
  fi
  SOURCE_APP="$(cd "$SOURCE_PATH" && pwd -P)"
  case "$SOURCE_APP/" in
    "$INSTALLED_APP/"*)
      fail "The development source must be outside the installed app: $SOURCE_APP"
      ;;
  esac
elif [[ ! -f "$SOURCE_PATH" || -L "$SOURCE_PATH" ]]; then
  fail "The disk image is missing or symbolic: $SOURCE_PATH"
fi

# The Macs holding a session on a share this Mac serves, one address per
# line: the remote ends of established TCP lanes to a share's port, whether
# or not anything is mounted here. The ports that count are the allocated
# range and every port this user's Agent listens on other than peer
# control, so a share given a port of its own counts too.
inbound_peers() {
  local pid listeners=""
  while IFS= read -r pid; do
    [[ -n "$pid" ]] || continue
    listeners+=" $(/usr/sbin/lsof -nP -a -p "$pid" -iTCP -sTCP:LISTEN -F n \
      2>/dev/null | /usr/bin/sed -n -E 's/^n.*:([0-9]+)$/\1/p' |
      /usr/bin/grep -v -x "$PEER_CONTROL_PORT" | /usr/bin/tr '\n' ' ' || true)"
  done < <(/usr/bin/pgrep -u "$CURRENT_UID" -f "$AGENT_PROCESS" || true)
  /usr/sbin/netstat -anl -p tcp 2>/dev/null |
    /usr/bin/awk -v first="$SHARE_PORT_FIRST" -v last="$SHARE_PORT_LAST" \
      -v listeners="$listeners" '
      BEGIN {
        count = split(listeners, values, " ")
        for (i = 1; i <= count; i++) if (values[i] != "") served[values[i]] = 1
      }
      $1 ~ /^tcp/ && $NF == "ESTABLISHED" {
        local_port = $4
        sub(/^.*[.]/, "", local_port)
        if (local_port ~ /^[0-9]+$/ &&
            ((local_port + 0 >= first + 0 && local_port + 0 <= last + 0) ||
             (local_port in served))) {
          sub(/[.][0-9]+$/, "", $5)
          print $5
        }
      }' | /usr/bin/sort -u
}

# The Agent this run stops serves every RotorFS volume mounted here and
# every session another Mac holds on a share of this Mac's, and nothing
# here can end either: the Agent has no privilege to unmount, a volume
# pulled out from under Finder is the state the app spends a whole row
# explaining, and the other Mac's Finder is out of reach. Ejecting is the
# person's step, here or there, and this refuses until it is done. The
# reading is taken before any work begins and again just before the Agent
# is stopped, since the Agent goes on accepting mounts and sessions while
# the image is verified and copied; a client that arrives between that
# second reading and the stop is the window this cannot close.
refuse_while_in_use() {
  local volumes peers pattern pid uid
  volumes="$(/sbin/mount -t rotorfs)"
  if [[ -n "$volumes" ]]; then
    echo "RotorFS volumes are mounted; eject them in Finder, then run this again:" >&2
    printf '%s\n' "$volumes" |
      /usr/bin/sed -E 's/^[^ ]+ on //; s/ \([^()]*\)$//; s/^/  /' >&2
    exit 1
  fi
  peers="$(inbound_peers)"
  if [[ -n "$peers" ]]; then
    echo "Another Mac is connected to a share this Mac serves; eject it there, then run this again:" >&2
    printf '%s\n' "$peers" | /usr/bin/sed 's/^/  /' >&2
    exit 1
  fi
  # Another user of this Mac may be running RotorFS from the bundle this
  # run replaces: a replacement under that user's processes leaves them on
  # an image their clients reject, and those processes are theirs to end,
  # not this run's.
  for pattern in "$APP_PROCESS" "$AGENT_PROCESS" "$EXTENSION_PROCESS"; do
    while IFS= read -r pid; do
      [[ -n "$pid" ]] || continue
      uid="$(/bin/ps -o uid= -p "$pid" 2>/dev/null | /usr/bin/tr -d ' ')"
      if [[ -n "$uid" && "$uid" != "$CURRENT_UID" ]]; then
        fail "RotorFS is running for another user of this Mac (uid $uid); have them log out, then run this again."
      fi
    done < <(/usr/bin/pgrep -f "$pattern" || true)
  done
}

refuse_while_in_use

# The team the image must come from is the one the installed app is proved
# to belong to: the team its signature reports, once the signing machinery
# confirms a chain from Apple's anchor to a leaf of that team, which a
# Development signature from a build of this repository has as much as a
# release does. A Mac whose RotorFS proves no team, or has none installed,
# is told the team to expect through ROTORFS_DISTRIBUTION_TEAM, the
# variable package_dmg.sh reads for the same fact; when both are known they
# must agree.
INSTALLED_TEAM=""
PREVIOUS_BUILD_IDENTIFIER=""
if [[ -e "$INSTALLED_APP" ]]; then
  INSTALLED_BUNDLE_ID="$(/usr/bin/defaults read \
    "$INSTALLED_APP/Contents/Info" CFBundleIdentifier 2>/dev/null || true)"
  if [[ "$INSTALLED_BUNDLE_ID" != "$HOST_BUNDLE_ID" ]]; then
    fail "Refusing to replace $INSTALLED_APP: its bundle identifier is ${INSTALLED_BUNDLE_ID:-(none)}, not $HOST_BUNDLE_ID."
  fi
  INSTALLED_TEAM="$(team_identifier "$INSTALLED_APP")"
  if ! is_team_identifier "$INSTALLED_TEAM" ||
     ! signed_by_team "$INSTALLED_APP" "$INSTALLED_TEAM"; then
    INSTALLED_TEAM=""
  fi
  PREVIOUS_BUILD_IDENTIFIER="$(/usr/libexec/PlistBuddy -c \
    'Print :RotorFSBuildIdentifier' "$INSTALLED_APP/Contents/Info.plist" \
    2>/dev/null || true)"
fi
TEAM_VARIABLE="ROTORFS_DISTRIBUTION_TEAM"
if [[ "$DEVELOPMENT_INSTALL" -eq 1 ]]; then
  TEAM_VARIABLE="ROTORFS_DEVELOPMENT_TEAM"
fi
EXPECTED_TEAM="${!TEAM_VARIABLE:-$INSTALLED_TEAM}"
if [[ -z "$EXPECTED_TEAM" ]]; then
  fail "No installed RotorFS proves the expected signing team; set $TEAM_VARIABLE to that Team ID."
fi
if ! is_team_identifier "$EXPECTED_TEAM"; then
  fail "$TEAM_VARIABLE is not a Team ID: $EXPECTED_TEAM"
fi
if [[ -n "$INSTALLED_TEAM" && "$INSTALLED_TEAM" != "$EXPECTED_TEAM" ]]; then
  fail "The installed app belongs to team $INSTALLED_TEAM, and $TEAM_VARIABLE names $EXPECTED_TEAM."
fi

# The image is refused before it is attached unless it, too, is signed by
# the team with a Developer ID Application certificate, as package_dmg.sh
# signs it.
if [[ "$DEVELOPMENT_INSTALL" -eq 0 ]]; then
  require_release_signer "$SOURCE_PATH"
  /bin/mkdir "$MOUNT_POINT"
  /usr/sbin/diskutil image attach \
    --readOnly \
    --nobrowse \
    --mountPoint "$MOUNT_POINT" \
    --plist \
    "$SOURCE_PATH" > "$WORK_DIR/attach.plist"
  ATTACHED_DEVICE="$(/usr/bin/plutil -extract \
    system-entities.0.dev-entry raw -o - "$WORK_DIR/attach.plist")"
  if [[ ! "$ATTACHED_DEVICE" =~ ^disk[0-9]+$ ]]; then
    fail "The disk image attached as an unexpected device: $ATTACHED_DEVICE"
  fi
fi
if [[ ! -d "$SOURCE_APP" ]]; then
  fail "The source holds no RotorFS.app: $SOURCE_APP"
fi
SOURCE_EXTENSION="$SOURCE_APP/Contents/Helpers/RotorFSAgent.app/Contents/Extensions/RotorFSFileSystem.appex"
SOURCE_BUNDLE_ID="$(/usr/bin/defaults read \
  "$SOURCE_APP/Contents/Info" CFBundleIdentifier 2>/dev/null || true)"
if [[ "$SOURCE_BUNDLE_ID" != "$HOST_BUNDLE_ID" ]]; then
  fail "The source app has the bundle identifier ${SOURCE_BUNDLE_ID:-(none)}, not $HOST_BUNDLE_ID."
fi
/usr/bin/codesign --verify --deep --strict --all-architectures \
  --verbose=2 "$SOURCE_APP"
# The rotorfs command is checked when the image holds one. An older image
# carries none, and the deep verify above proves the app's seal over what
# the image does carry.
signed_code=("$SOURCE_APP" "$SOURCE_APP/Contents/Helpers/RotorFSAgent.app")
if [[ -e "$SOURCE_APP/Contents/Helpers/rotorfs" ]]; then
  signed_code+=("$SOURCE_APP/Contents/Helpers/rotorfs")
fi
signed_code+=("$SOURCE_EXTENSION")
for code in "${signed_code[@]}"; do
  if [[ "$DEVELOPMENT_INSTALL" -eq 1 ]]; then
    signed_by_team "$code" "$EXPECTED_TEAM" ||
      fail "$code does not carry an Apple-issued signature from development team $EXPECTED_TEAM."
  else
    require_release_signer "$code"
  fi
done
NEW_BUILD_IDENTIFIER="$(/usr/libexec/PlistBuddy -c \
  'Print :RotorFSBuildIdentifier' "$SOURCE_APP/Contents/Info.plist")"

# The new app is copied to the work directory, on the same volume as
# /Applications, and verified there before anything running is stopped or
# anything installed is touched: a copy that fails — a full disk, a read
# error — leaves the Mac exactly as it was.
/usr/bin/ditto "$SOURCE_APP" "$STAGED_APP"
/usr/bin/codesign --verify --deep --strict --all-architectures \
  --verbose=2 "$STAGED_APP"
release_bundle_records "$STAGED_APP" ||
  fail "FSKit's records of the extension in the staged copy at $STAGED_APP could not be shown gone; the copy stays there until pluginkit lists no record of it."

# The app is asked to quit before anything on disk changes, and the Agent is
# unregistered before replacement: KeepAlive would start the old image
# again if it were only signalled. The new app registers and verifies the
# Agent through its service-only command after replacement. The FSKit
# extension's process outlives the last volume it served for a while and is
# given that while, then ended the same way. A
# process still standing after the orderly ways is ended by signal; one
# standing after that stops the run, since a replacement under a live
# process installs nothing anyone can use.
if /usr/bin/pgrep -u "$CURRENT_UID" -f "$APP_PROCESS" >/dev/null; then
  /usr/bin/osascript -e "tell application id \"$HOST_BUNDLE_ID\" to quit" \
    >/dev/null 2>&1 || true
  if ! none_running "$APP_PROCESS"; then
    /usr/bin/pkill -TERM -u "$CURRENT_UID" -f "$APP_PROCESS" >/dev/null || true
    none_running "$APP_PROCESS" || fail "RotorFS did not quit."
  fi
fi
refuse_while_in_use
# Remove the service registration through the installed bundle before the
# swap. Booting out its job alone leaves SMAppService enabled for the old
# signed image, forcing a later UI launch to repair it. This maintenance
# path runs only after local mounts and remote sessions have been checked.
AGENT_UNREGISTERED=1
if [[ -d "$INSTALLED_APP" ]]; then
  SERVICE_RESULT=0
  SERVICE_STATE="$("$INSTALLED_APP/Contents/MacOS/RotorFS" --service-unregister)" ||
    SERVICE_RESULT=$?
  case "$SERVICE_RESULT:$SERVICE_STATE" in
    0:not-registered|4:not-found)
      ;;
    *)
      fail "The previous RotorFS service could not be unregistered; nothing was replaced."
      ;;
  esac
fi
for _ in {1..20}; do
  read_agent_job
  [[ "$AGENT_JOB_STATUS" -eq 113 ]] && break
  /bin/sleep 0.5
done
case "$AGENT_JOB_STATUS" in
  113) ;;
  0) fail "The RotorFS Agent is still in launchd after unregistering; nothing was replaced." ;;
  *) agent_job_lookup_failed ;;
esac
if ! none_running "$AGENT_PROCESS"; then
  /usr/bin/pkill -TERM -u "$CURRENT_UID" -f "$AGENT_PROCESS" >/dev/null || true
  none_running "$AGENT_PROCESS" || fail "The RotorFS Agent did not stop."
fi
if ! none_running "$EXTENSION_PROCESS"; then
  /usr/bin/pkill -TERM -u "$CURRENT_UID" -f "$EXTENSION_PROCESS" >/dev/null || true
  none_running "$EXTENSION_PROCESS" || fail "The RotorFS file system extension did not stop."
fi

# The waits above can last tens of seconds, and the app opened again in
# that time registers its Agent again at once: the last reading before the
# swap is of the processes and the job, and of the volumes, sessions and
# other users once more, so nothing is renamed under a RotorFS that came
# back. A run that stops here has replaced nothing, and cleanup registers
# the Agent again.
refuse_while_in_use
for pattern in "$APP_PROCESS" "$AGENT_PROCESS" "$EXTENSION_PROCESS"; do
  if /usr/bin/pgrep -u "$CURRENT_UID" -f "$pattern" >/dev/null; then
    fail "RotorFS was opened again while the installation ran; nothing was replaced. Quit it, then run this again."
  fi
done
read_agent_job
case "$AGENT_JOB_STATUS" in
  113) ;;
  0) fail "The RotorFS Agent was registered again while the installation ran; nothing was replaced. Quit RotorFS, then run this again." ;;
  *) agent_job_lookup_failed ;;
esac

# FSKit keeps its own list of the modules the person turned on under File
# System Extensions, by bundle identifier, and drops an identifier as soon
# as no registration carries it, even for under a second: the module that
# comes back is a new one, turned off, and nothing mounts until the person
# turns it on again. pkd's election does not enter into it, and a second
# registration of the same identifier changes nothing there. So the
# source's extension, which stays on its path until this run releases it,
# is registered before the installed app's records are taken back, and
# carries the identifier until the new app's own registration is listed.
# A bridge that does not take is reported and the run goes on; the last
# lines say whether FSKit has RotorFS turned on.
BRIDGE_APP="$SOURCE_APP"
if ! /usr/bin/pluginkit -a "$SOURCE_EXTENSION" >/dev/null 2>&1 ||
   ! extension_registered_at "$SOURCE_EXTENSION"; then
  echo "The extension at $SOURCE_EXTENSION could not be registered to carry RotorFS through the replacement; FSKit may turn RotorFS off." >&2
fi

# Two renames on one volume: the old app steps aside, the verified copy
# takes its place, and cleanup puts the old one back if the run ends
# between the two. mv into a directory that exists would nest rather than
# replace, so the path is confirmed empty between them.
if [[ -e "$INSTALLED_APP" ]]; then
  release_bundle_records "$INSTALLED_APP" ||
    fail "FSKit's records of the installed extension at $INSTALLED_APP could not be shown gone; nothing was replaced."
  /bin/mv "$INSTALLED_APP" "$PREVIOUS_APP"
fi
if [[ -e "$INSTALLED_APP" ]]; then
  fail "$INSTALLED_APP reappeared while the old app was being moved aside."
fi
/bin/mv "$STAGED_APP" "$INSTALLED_APP"

# Complete the new Agent's registration before publishing the containing
# app's final filesystem registration or opening its management UI. The
# service-only command verifies an enabled Agent's signed build identity.
# Registration that needs user approval is complete but not running yet;
# the UI explains that state and monitors approval. Other failures still stop
# the install before the ordinary UI can try to use an unverified Agent.
SERVICE_RESULT=0
SERVICE_STATE="$("$INSTALLED_APP/Contents/MacOS/RotorFS" --service-register)" ||
  SERVICE_RESULT=$?
case "$SERVICE_RESULT:$SERVICE_STATE" in
  0:enabled|3:requires-approval)
    AGENT_RESTORED=1
    ;;
  *)
    fail "The installed RotorFS Agent could not be verified before opening the app (state: ${SERVICE_STATE:-unknown}, exit: $SERVICE_RESULT)."
    ;;
esac
refuse_while_in_use
"$LSREGISTER" -f -R -trusted "$INSTALLED_APP"

# The bridge goes once the installed extension carries the identifier. A
# failed removal keeps the source at its registered path; for a disk image,
# cleanup keeps it attached too.
installed_extension_registered ||
  fail "pluginkit lists no registration of the installed extension at $INSTALLED_EXTENSION; run script/install_hygiene.sh --repair."
release_bundle_records "$SOURCE_APP" ||
  fail "FSKit's records of the source extension at $SOURCE_APP could not be shown gone; the source stays there until pluginkit lists no record of it."
BRIDGE_APP=""
if [[ -n "$ATTACHED_DEVICE" ]] &&
   /usr/sbin/diskutil eject "$ATTACHED_DEVICE" >/dev/null 2>&1; then
  ATTACHED_DEVICE=""
fi
"$ROOT_DIR/script/install_hygiene.sh" --repair "$INSTALLED_APP"
INSTALL_COMPLETE=1

# Whether FSKit has RotorFS turned on, as the installed app reads it from
# FSKit: an update keeps the person's switch, and a first installation
# starts with it off.
EXTENSION_STATUS="$("$INSTALLED_APP/Contents/MacOS/RotorFS" \
  --service-extension-status 2>/dev/null)" || EXTENSION_STATUS=""

# Gatekeeper's verdict is reported, not enforced: an image built without a
# notary profile is one the packager said was not notarized, and this
# installs what it was given. The line says which kind of build is now in
# /Applications.
GATEKEEPER_ASSESSMENT="$(/usr/sbin/spctl -a -t exec -vv "$INSTALLED_APP" 2>&1 ||
  true)"

if [[ -n "$PREVIOUS_BUILD_IDENTIFIER" ]]; then
  printf 'replaced build %s\n' "$PREVIOUS_BUILD_IDENTIFIER"
fi
printf 'installed build %s at %s\n' "$NEW_BUILD_IDENTIFIER" "$INSTALLED_APP"
if [[ "$DEVELOPMENT_INSTALL" -eq 1 ]]; then
  printf 'Development installation from team %s; not a distribution artifact.\n' "$EXPECTED_TEAM"
fi
printf 'Gatekeeper: %s\n' "$(printf '%s\n' "$GATEKEEPER_ASSESSMENT" |
  /usr/bin/tr '\n' ' ')"

# The UI can be opened independently in the user's login session,
# including a first launch through Finder or to guide service approval.
if [[ "$SERVICE_STATE" == requires-approval ]]; then
  printf 'RotorFS Agent is registered and requires approval in System Settings > General > Login Items & Extensions.\n'
else
  printf 'RotorFS Agent is verified and ready.\n'
fi
case "$EXTENSION_STATUS" in
  enabled) ;;
  disabled|not-found)
    printf 'Turn RotorFS on in System Settings > General > Login Items & Extensions > File System Extensions; no RotorFS volume mounts until it is on.\n'
    ;;
  other-copy)
    printf 'FSKit lists a RotorFS outside %s; run script/install_hygiene.sh --repair.\n' \
      "$INSTALLED_APP"
    ;;
  *)
    printf 'FSKit did not report whether RotorFS is on (%s); if a volume does not mount, turn RotorFS on in System Settings > General > Login Items & Extensions > File System Extensions.\n' \
      "${EXTENSION_STATUS:-no answer}"
    ;;
esac
if [[ "$OPEN_AFTER_INSTALL" -eq 0 ]]; then
  printf 'Open %s in Finder to launch the app.\n' \
    "$INSTALLED_APP"
elif /usr/bin/open "$INSTALLED_APP" 2>/dev/null; then
  printf 'RotorFS is open.\n'
else
  printf "RotorFS did not open from this session; open %s from a login session at the screen of this Mac.\n" \
    "$INSTALLED_APP"
fi
