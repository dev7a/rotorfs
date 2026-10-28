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
