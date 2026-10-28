#!/usr/bin/env bash
set -euo pipefail

# The identifier ends with the name of the build configuration it is for.
CONFIGURATION="${1:-Debug}"
if [[ ! "$CONFIGURATION" =~ ^[A-Z][A-Za-z]*$ ]]; then
  echo "configuration must be the name of a build configuration, such as Debug or Release" >&2
  exit 2
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE_REVISION="$(git -C "$ROOT_DIR" rev-parse --verify HEAD)"
SOURCE_STATE_HASH="$({
  printf 'revision:%s\n' "$SOURCE_REVISION"
  git -C "$ROOT_DIR" diff --no-ext-diff --binary HEAD --
  while IFS= read -r -d '' untracked_file; do
    printf 'untracked:%s\n' "$untracked_file"
    /usr/bin/shasum -a 256 "$ROOT_DIR/$untracked_file"
  done < <(git -C "$ROOT_DIR" ls-files --others --exclude-standard -z)
} | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}')"

printf '%s-%s-%s\n' \
  "${SOURCE_REVISION:0:12}" \
  "${SOURCE_STATE_HASH:0:12}" \
  "$CONFIGURATION"
