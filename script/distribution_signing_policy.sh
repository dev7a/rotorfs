#!/usr/bin/env bash

# Shared Developer ID signing policy for the RotorFS packaging scripts.
# Every shipped component carries a provisioning profile; the Agent's FSKit
# mount capability and the helpers' Keychain group need one.

# Print absent, regular, or invalid without opening the profile path.
rotorfs_distribution_profile_state() {
  if [[ $# -ne 1 ]]; then
    return 2
  fi

  local profile_path="$1"
  if [[ ! -e "$profile_path" && ! -L "$profile_path" ]]; then
    /usr/bin/printf '%s\n' absent
  elif [[ -f "$profile_path" && ! -L "$profile_path" ]]; then
    /usr/bin/printf '%s\n' regular
  else
    /usr/bin/printf '%s\n' invalid
  fi
}

# Return success only when a Developer ID profile authorizes the exact
# RotorFS identity Keychain group. Apple profiles can use the team wildcard.
rotorfs_profile_authorizes_identity_group() {
  if [[ $# -ne 3 ]]; then
    return 2
  fi

  local profile_plist="$1"
  local team_id="$2"
  local expected_group="$3"
  local group_index=0
  local authorized_group

  [[ "$team_id" =~ ^[A-Z0-9]{10}$ ]] || return 1
  [[ "$expected_group" == "$team_id.com.dev7a.RotorFS.identity" ]] || return 1
  [[ -f "$profile_plist" && ! -L "$profile_plist" ]] || return 1
  /usr/bin/plutil -lint "$profile_plist" >/dev/null 2>&1 || return 1

  while authorized_group="$(
    /usr/libexec/PlistBuddy \
      -c "Print :Entitlements:keychain-access-groups:$group_index" \
      "$profile_plist" 2>/dev/null
  )"; do
    if [[ "$authorized_group" == "$expected_group" ||
          "$authorized_group" == "$team_id.*" ]]; then
      return 0
    fi
    group_index=$((group_index + 1))
  done
  return 1
}

# Return success only when signed entitlements carry exactly the two App
# Groups the Agent and the FSKit extension hold, in this order: the IPC
# group, and then the group that names their shared memory. The order is
# checked because the scripts that name the Agent's Mach service and find
# the group container read the first group.
rotorfs_signed_entitlements_carry_agent_groups() {
  if [[ $# -ne 2 ]]; then
    return 2
  fi

  local entitlements_plist="$1"
  local team_id="$2"
  local groups_key='com.apple.security.application-groups'
  local groups_key_path='com\.apple\.security\.application-groups'

  [[ "$team_id" =~ ^[A-Z0-9]{10}$ ]] || return 1
  [[ -f "$entitlements_plist" && ! -L "$entitlements_plist" ]] || return 1
  /usr/bin/plutil -lint "$entitlements_plist" >/dev/null 2>&1 || return 1
  # PlistBuddy reads :0 from a dictionary with a key named 0 as it does
  # from an array, so the value's type is checked first.
  [[ "$(/usr/bin/plutil -type "$groups_key_path" \
      "$entitlements_plist" 2>/dev/null || true)" == array ]] || return 1
  [[ "$(/usr/libexec/PlistBuddy -c "Print :$groups_key:0" \
      "$entitlements_plist" 2>/dev/null || true)" == \
      "$team_id.com.dev7a.RotorFS.ipc" ]] || return 1
  [[ "$(/usr/libexec/PlistBuddy -c "Print :$groups_key:1" \
      "$entitlements_plist" 2>/dev/null || true)" == \
      "$team_id.rotorfs" ]] || return 1
  if /usr/libexec/PlistBuddy -c "Print :$groups_key:2" \
      "$entitlements_plist" >/dev/null 2>&1; then
    return 1
  fi
  return 0
}

# Signed macOS code uses the prefixed spelling. Reject both spellings so a
# packaging-tool change cannot make a debuggable component pass this gate.
rotorfs_signed_entitlements_are_non_debuggable() {
  if [[ $# -ne 1 ]]; then
    return 2
  fi

  local entitlements_plist="$1"
  local debug_key
  [[ -f "$entitlements_plist" && ! -L "$entitlements_plist" ]] || return 1
  /usr/bin/plutil -lint "$entitlements_plist" >/dev/null 2>&1 || return 1
  for debug_key in get-task-allow com.apple.security.get-task-allow; do
    if /usr/libexec/PlistBuddy -c "Print :$debug_key" \
        "$entitlements_plist" >/dev/null 2>&1; then
      return 1
    fi
  done
  return 0
}

# Return success only when the Mach-O at the path imports neither of the
# Swift runtime's dynamic replacement lookups. A module compiled with
# -enable-implicit-dynamic, which only the gate's test compiles ask for, looks
# up every function's implementation through swift_getFunctionReplacement,
# and a module that replaces one imports swift_getOrigOfReplaceable; a
# stripped binary keeps its imports.
rotorfs_macho_has_no_dynamic_replacement() {
  if [[ $# -ne 1 ]]; then
    return 2
  fi

  local imports
  imports="$(/usr/bin/nm -u -- "$1" 2>/dev/null)" || return 1
  [[ $'\n'"$imports"$'\n' != *$'\n_swift_getFunctionReplacement\n'* &&
     $'\n'"$imports"$'\n' != *$'\n_swift_getOrigOfReplaceable\n'* ]]
}
