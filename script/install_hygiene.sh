#!/usr/bin/env bash
set -euo pipefail

MODE="check"
if [[ "${1:-}" == "--repair" ]]; then
  MODE="repair"
  shift
fi
if [[ $# -gt 2 ]]; then
  echo "usage: $0 [--repair] [INSTALLED_APP] [BUILD_ARTIFACT]" >&2
  exit 2
fi

INSTALLED_APP="${1:-/Applications/RotorFS.app}"
BUILD_ARTIFACT="${2:-}"
HOST_BUNDLE_ID="com.dev7a.RotorFS"
AGENT_BUNDLE_ID="com.dev7a.RotorFS.agent"
EXTENSION_BUNDLE_ID="com.dev7a.RotorFS.agent.filesystem"
# The module of a build that gives the app an identifier of its own, such as
# com.dev7a.RotorFS.<name>, is com.dev7a.RotorFS.<name>.agent.filesystem.
OTHER_EXTENSION_BUNDLE_ID_PATTERN="^com[.]dev7a[.]RotorFS[.][A-Za-z][A-Za-z0-9]*[.]agent[.]filesystem$"
FSKIT_MODULE_SDK="com.apple.fskit.fsmodule"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

# Every path below is compared as a string against the canonical ones
# Launch Services, Spotlight and pluginkit report, and those comparisons
# are what keeps the installed app out of the destructive arms: a path
# spelled any other way matches none of them, and the installed copy reads
# as a stale one to unregister. A trailing slash is the one spelling worth
# taking off, because that is what shell completion produces; any other
# spelling is refused rather than guessed at.
without_trailing_slashes() {
  local path="$1"
  while [[ "$path" == */ && ${#path} -gt 1 ]]; do
    path="${path%/}"
  done
  printf '%s' "$path"
}

is_not_canonical_path() {
  local path="$1"
  [[ "$path" != /* || "$path" == *//* || "$path" == */./* ||
     "$path" == */../* || "$path" == */. || "$path" == */.. ]]
}

INSTALLED_APP="$(without_trailing_slashes "$INSTALLED_APP")"
if [[ -n "$BUILD_ARTIFACT" ]]; then
  BUILD_ARTIFACT="$(without_trailing_slashes "$BUILD_ARTIFACT")"
fi
if is_not_canonical_path "$INSTALLED_APP"; then
  echo "app paths must be absolute and canonical" >&2
  exit 2
fi
if [[ -n "$BUILD_ARTIFACT" ]] && is_not_canonical_path "$BUILD_ARTIFACT"; then
  echo "app paths must be absolute and canonical" >&2
  exit 2
fi
INSTALLED_AGENT="$INSTALLED_APP/Contents/Helpers/RotorFSAgent.app"
INSTALLED_EXTENSION="$INSTALLED_APP/Contents/Helpers/RotorFSAgent.app/Contents/Extensions/RotorFSFileSystem.appex"

if [[ ! -d "$INSTALLED_APP" ]]; then
  echo "installed app is missing: $INSTALLED_APP" >&2
  exit 1
fi
INSTALLED_BUNDLE_ID="$(/usr/bin/defaults read \
  "$INSTALLED_APP/Contents/Info" CFBundleIdentifier)"
if [[ "$INSTALLED_BUNDLE_ID" != "$HOST_BUNDLE_ID" ]]; then
  echo "installed app has the wrong bundle identifier" >&2
  exit 1
fi
if [[ ! -d "$INSTALLED_EXTENSION" ]]; then
  echo "installed file system extension is missing: $INSTALLED_EXTENSION" >&2
  exit 1
fi
if [[ "$MODE" == "repair" ]]; then
  # Every RotorFS build mounts a file system type whose name starts with
  # rotorfs.
  MOUNTS="$(/sbin/mount | /usr/bin/awk '/ [(]rotorfs[^,)]*[,)]/')"
  if [[ -n "$MOUNTS" ]]; then
    echo "RotorFS volumes are mounted; eject them before repairing registration." >&2
    exit 1
  fi
  if /usr/bin/pgrep -x RotorFSFileSystem >/dev/null; then
    echo "A RotorFS file system extension is running; wait for it to exit before repairing registration." >&2
    exit 1
  else
    PROCESS_STATUS=$?
    if [[ "$PROCESS_STATUS" != 1 ]]; then
      echo "Could not inspect running file system extensions." >&2
      exit 1
    fi
  fi
fi

registered_paths() {
  "$LSREGISTER" -dump 2>/dev/null | /usr/bin/awk \
    -v host="$HOST_BUNDLE_ID" -v agent="$AGENT_BUNDLE_ID" \
    -v extension="$EXTENSION_BUNDLE_ID" '
      /^-+$/ { path = ""; next }
      /^path:[[:space:]]+/ {
        path = $0
        sub(/^path:[[:space:]]+/, "", path)
        sub(/[[:space:]]+\(0x[[:xdigit:]]+\)$/, "", path)
        next
      }
      /^identifier:[[:space:]]+/ {
        identifier = $0
        sub(/^identifier:[[:space:]]+/, "", identifier)
        if (path != "" && (identifier == host || identifier == agent || identifier == extension)) {
          print path
        }
      }
    ' | /usr/bin/sort -u
}

# Every FSKit module registration of a RotorFS build on this Mac, as
# "identifier<tab>path". Launch Services registers the module of every
# copy of the app it finds, and pluginkit keeps a record of its own:
# taking the app out of the Launch Services database leaves that record
# exactly where it was, and FSKit elects among every record it finds, so a
# build product's module goes on standing between FSKit and the installed
# one long after the copy stopped being discoverable. The listing puts the
# path last and the identifier first behind a flag column, so the path is
# the final tab-separated field and the identifier is the first with its
# version suffix cut away; a version pluginkit prints as "(null)" is still
# that extension.
fskit_registrations() {
  /usr/bin/pluginkit -m -v -A -D -p "$FSKIT_MODULE_SDK" 2>/dev/null |
    /usr/bin/awk -F '\t' \
      -v extension="$EXTENSION_BUNDLE_ID" \
      -v other="$OTHER_EXTENSION_BUNDLE_ID_PATTERN" '
        NF < 4 { next }
        {
          identifier = $1
          sub(/^[^[:alnum:]]*/, "", identifier)
          sub(/\(.*$/, "", identifier)
          path = $NF
          if (path !~ /^\//) { next }
          if (identifier == extension || identifier ~ other) {
            print identifier "\t" path
          }
        }'
}

# How many registrations pluginkit lists for the extension at the
# installed path. The identifier alone is not the question: a stale record
# the sweep below could not take away carries the same identifier, and a
# repair that read one of those as the installed module being registered
# would leave the installation with no module of its own.
installed_extension_registration_count() {
  local listing
  listing="$(/usr/bin/pluginkit -m -A -D -v -i "$EXTENSION_BUNDLE_ID" 2>/dev/null)" || return
  printf '%s\n' "$listing" | /usr/bin/awk -v path="$INSTALLED_EXTENSION" \
    'index($0, path) { count++ } END { print count + 0 }'
}

# True once the installed extension is registered at its own path,
# allowing a moment for one to appear. A Launch Services rescan lands
# asynchronously, and a rescan that was enough spares the repair below.
installed_extension_is_registered() {
  for _ in {1..10}; do
    local count
    if ! count="$(installed_extension_registration_count)"; then
      echo "Could not inspect installed extension registration." >&2
      exit 1
    fi
    if [[ "$count" != "0" ]]; then
      return 0
    fi
    /bin/sleep 0.2
  done
  return 1
}

REGISTERED_PATHS="$(registered_paths)"
DISCOVERABLE_PATHS="$(/usr/bin/mdfind "kMDItemCFBundleIdentifier == '$HOST_BUNDLE_ID'")"
FSKIT_REGISTRATIONS="$(fskit_registrations)"

if [[ "$MODE" == "repair" ]]; then
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    case "$path" in
      "$INSTALLED_APP"|"$INSTALLED_AGENT"|"$INSTALLED_EXTENSION")
        ;;
      "$BUILD_ARTIFACT"|"$BUILD_ARTIFACT/Contents/Helpers/RotorFSAgent.app/Contents/Extensions/RotorFSFileSystem.appex")
        if [[ -n "$BUILD_ARTIFACT" ]]; then
          "$LSREGISTER" -u "$path" >/dev/null 2>&1 || true
        fi
        ;;
      *)
        "$LSREGISTER" -u "$path" >/dev/null 2>&1 || true
        printf 'unregistered stale RotorFS path: %s\n' "$path"
        ;;
    esac
  done <<< "$REGISTERED_PATHS"
fi

FAILURES=0
while IFS= read -r path; do
  [[ -n "$path" ]] || continue
  if [[ "$path" != "$INSTALLED_APP" &&
        ( -z "$BUILD_ARTIFACT" || "$path" != "$BUILD_ARTIFACT" ) ]]; then
    if [[ "$MODE" == "repair" ]]; then
      "$LSREGISTER" -u "$path" >/dev/null 2>&1 || true
      printf 'unregistered discoverable RotorFS copy: %s\n' "$path"
    else
      echo "unexpected discoverable RotorFS app: $path" >&2
      FAILURES=1
    fi
  fi
done <<< "$DISCOVERABLE_PATHS"

# Launch Services registers the FSKit module of every RotorFS bundle it
# finds, and a developer Mac rebuilds those constantly: each build product,
# under the product's identifier or one of its own, adds a module, FSKit elects
# among them, and the App — finding no identity at the packaged URL —
# reports a RotorFS registered somewhere else, which no eject can cure.
# Every registration whose path is not the installed extension's is
# removed here, and the bundle that carries it loses its Launch Services
# registration with it, so the next election has one candidate. What a
# repair could not take away is reported as it is and fails the run
# below: an election with two candidates is the state this exists to
# clear, and a run that said it had cleared it would be worth less than
# one that says it could not.
while IFS=$'\t' read -r identifier path; do
  [[ -n "$path" ]] || continue
  if [[ "$identifier" == "$EXTENSION_BUNDLE_ID" &&
        "$path" == "$INSTALLED_EXTENSION" ]]; then
    continue
  fi
  if [[ "$MODE" == "repair" ]]; then
    # pluginkit takes a record away by the path it was registered from, so
    # a record whose bundle has already left the disk cannot be removed at
    # all: it answers "no plugin at" and stands. Saying which of the two
    # happened is the whole of what this run can do about it, and the
    # check below fails on whatever survived rather than reporting a
    # repair that converged on nothing.
    if /usr/bin/pluginkit -r "$path" >/dev/null 2>&1; then
      printf 'unregistered stale RotorFS FSKit module: %s\n' "$path"
    else
      echo "could not unregister the RotorFS FSKit module at $path" >&2
    fi
    case "$path" in
      */Contents/Extensions/*.appex)
        MODULE_HOST_APP="${path%/Contents/Extensions/*}"
        # The installed app is never taken out of Launch Services here:
        # its own module is skipped above, and a record of another
        # identifier at that path would otherwise unregister the
        # installation this run exists to leave working.
        if [[ -n "$MODULE_HOST_APP" &&
              "$MODULE_HOST_APP" != "$INSTALLED_APP" ]]; then
          "$LSREGISTER" -u "$MODULE_HOST_APP" >/dev/null 2>&1 || true
        fi
        ;;
    esac
  else
    echo "unexpected RotorFS FSKit module registration: $path" >&2
    FAILURES=1
  fi
done <<< "$FSKIT_REGISTRATIONS"

if [[ "$MODE" == "repair" ]]; then
  # A copy into /Applications does not always leave Launch Services with a
  # module to elect. If a Launch Services rescan leaves no registration of
  # the installed module, it is registered directly with pluginkit; the
  # rescan is tried first because it records the module's version.
  if ! installed_extension_is_registered; then
    "$LSREGISTER" -f -R "$INSTALLED_APP/Contents/Helpers/RotorFSAgent.app" >/dev/null 2>&1 || true
    if ! installed_extension_is_registered; then
      if /usr/bin/pluginkit -a "$INSTALLED_EXTENSION" >/dev/null 2>&1; then
        printf 'registered the installed RotorFS FSKit module: %s\n' \
          "$INSTALLED_EXTENSION"
      else
        echo "could not register the RotorFS FSKit module at $INSTALLED_EXTENSION" >&2
        FAILURES=1
      fi
    fi
  fi
  # pkd's election for the installed module. It is not FSKit's switch under
  # File System Extensions: FSKit keeps that by bundle identifier, on its
  # own, and nothing here turns it on.
  /usr/bin/pluginkit -e use -i "$EXTENSION_BUNDLE_ID" >/dev/null 2>&1 || true
  # What the sweep could not take away. FSKit elects among every record it
  # finds, so one left standing here is the state the App reports as a
  # RotorFS registered somewhere else, and the run says so rather than
  # passing on the strength of a sweep that did not converge. A record
  # whose bundle is gone from disk is the one this cannot clear: putting a
  # bundle back at that path and repairing again is what removes it.
  FSKIT_REGISTRATIONS="$(fskit_registrations)"
  SURVIVING_MODULES="$(printf '%s\n' "$FSKIT_REGISTRATIONS" |
    /usr/bin/grep -v -F -x "$EXTENSION_BUNDLE_ID"$'\t'"$INSTALLED_EXTENSION" ||
    true)"
  if [[ -n "$SURVIVING_MODULES" ]]; then
    echo "RotorFS FSKit module registrations outside the installed app survived the repair:" >&2
    printf '%s\n' "$SURVIVING_MODULES" >&2
    FAILURES=1
  fi
fi

REGISTERED_PATHS="$(registered_paths)"
while IFS= read -r path; do
  [[ -n "$path" ]] || continue
  case "$path" in
    "$INSTALLED_APP"|"$INSTALLED_AGENT"|"$INSTALLED_EXTENSION") ;;
    *)
      echo "unexpected RotorFS Launch Services registration: $path" >&2
      FAILURES=1
      ;;
  esac
done <<< "$REGISTERED_PATHS"

PLUGIN_OUTPUT="$(/usr/bin/pluginkit -m -A -D -v -i "$EXTENSION_BUNDLE_ID" 2>&1)"
PLUGIN_COUNT="$(printf '%s\n' "$PLUGIN_OUTPUT" |
  /usr/bin/grep -F -c "$EXTENSION_BUNDLE_ID(" || true)"
if [[ "$PLUGIN_COUNT" != "1" ]] ||
   ! printf '%s\n' "$PLUGIN_OUTPUT" | /usr/bin/grep -Fq "$INSTALLED_EXTENSION"; then
  echo "expected exactly one registered extension at $INSTALLED_EXTENSION" >&2
  printf '%s\n' "$PLUGIN_OUTPUT" >&2
  FAILURES=1
elif [[ "$MODE" == "check" ]]; then
  # The one registration is there. Whether FSKit mounts it is FSKit's own
  # switch under File System Extensions, which pluginkit's "+" does not
  # show: that is pkd's election, and FSKit does not consult it. The
  # installed app reads the switch from FSKit. A module turned off there is
  # the state every Mac starts in until the person turns RotorFS on, so the
  # check reports it rather than failing an installation that is otherwise
  # exactly right; a module FSKit finds somewhere else fails the check, as
  # a second registration does. Repair changes registrations and nothing it
  # does turns the switch; install_release.sh reports it after its repair.
  EXTENSION_STATUS="$("$INSTALLED_APP/Contents/MacOS/RotorFS" \
    --service-extension-status 2>/dev/null)" || EXTENSION_STATUS=""
  case "$EXTENSION_STATUS" in
    enabled) ;;
    disabled|not-found)
      echo "note: FSKit does not have RotorFS turned on; turn it on in System Settings > General > Login Items & Extensions > File System Extensions" >&2
      ;;
    other-copy)
      echo "FSKit lists a RotorFS module outside $INSTALLED_APP" >&2
      FAILURES=1
      ;;
    *)
      echo "note: FSKit's switch for RotorFS could not be read through $INSTALLED_APP" >&2
      ;;
  esac
fi

if (( FAILURES != 0 )); then
  exit 1
fi
printf 'PASS install_hygiene app=%s extension=%s copies=1\n' \
  "$INSTALLED_APP" "$INSTALLED_EXTENSION"
