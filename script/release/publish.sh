#!/usr/bin/env bash
# Publishes the notarized disk image to GitHub Releases.
#
# It checks the downloaded assets against their own receipt first, reads this
# version's notes from CHANGELOG.md, then checks that the tag on GitHub is
# still the tag that was verified, creates a DRAFT release, uploads, verifies
# every asset landed with the size it has here, rechecks the tag, and only
# then undrafts. A release is therefore never visible with missing or stale
# assets, and a rerun can only replace the assets of a draft that was created
# for this exact source.
#
# A vX.Y.Z-beta.N tag publishes a beta of X.Y.Z the same way, as a GitHub
# pre-release titled "RotorFS X.Y.Z beta N", which is never the latest release.
# Its notes are CHANGELOG.md's Unreleased section, under a line saying what it is.
#
# RELEASE_PRERELEASE, true or false, says whether the release is a pre-release.
# A beta always is one. A vX.Y.Z tag is one where the repository publishes
# every tag as a pre-release (release.yml decides); it keeps its title and its
# version's notes, under a line saying what it is.
set -euo pipefail
: "${RELEASE_TAG_OBJECT:?}" "${RUNNER_TEMP:?}" "${GH_TOKEN:?}" "${GH_REPO:?}" "${RELEASE_TAG:?}" "${RELEASE_SHA:?}" "${RELEASE_PRERELEASE:?}"
[[ "$RELEASE_TAG" =~ ^v([0-9]+\.[0-9]+\.[0-9]+)(-beta\.([1-9][0-9]*))?$ ]] || exit 1
version="${BASH_REMATCH[1]}"
beta="${BASH_REMATCH[3]}"
[[ "$RELEASE_PRERELEASE" == true || "$RELEASE_PRERELEASE" == false ]] || exit 1
[[ -z "$beta" || "$RELEASE_PRERELEASE" == true ]] || exit 1
prerelease="$RELEASE_PRERELEASE"
# The image's name carries the build number, which only the receipt records.
# The name is believed only after the receipt has been checked against the
# tag, the source and the image's own bytes.
asset="$(VERSION="$version" python3 - <<'PY'
import hashlib, json, os, re
from pathlib import Path
p = Path('release-assets')
tag = os.environ['RELEASE_TAG']
r = json.loads((p / 'release.json').read_text())
assert re.fullmatch(r'[0-9]+', r['build'])
name = f"RotorFS-{tag[1:]}-{r['build']}.dmg"
assert {f.name for f in p.iterdir()} == {name, 'SHA256SUMS', 'release.json'}
assert r['tag'] == tag and r['commit'] == os.environ['RELEASE_SHA']
assert r['tag_object'] == os.environ['RELEASE_TAG_OBJECT']
assert r['version'] == os.environ['VERSION'] and r['asset'] == name
assert r['notarization']['app']['status'] == 'Accepted'
assert r['notarization']['image']['status'] == 'Accepted'
assert (p / 'SHA256SUMS').read_text() == hashlib.sha256((p / name).read_bytes()).hexdigest() + '  ' + name + '\n'
print(name)
PY
)"
# The notes are this version's section of CHANGELOG.md at the release commit,
# which is the checkout this runs in, then what the assets are. Read before
# any call to GitHub: a version with no notes is refused with nothing created.
notes="$RUNNER_TEMP/release-notes.md"
title="RotorFS $version"
section="$version"
if [[ -n "$beta" ]]; then
  title="RotorFS $version beta $beta"
  section=Unreleased
fi
{
  if [[ -n "$beta" ]]; then
    printf '%s\n\n' "Beta $beta of RotorFS $version, for testing before $version is released."
  elif [[ "$prerelease" == true ]]; then
    printf '%s\n\n' "A pre-release of RotorFS $version, for testing before $version is released."
  fi
  python3 "$(dirname "${BASH_SOURCE[0]}")/changelog.py" "$section" < CHANGELOG.md
} > "$notes"
printf '\n%s\n' "A signed and notarized RotorFS build for Mac computers with Apple silicon and Thunderbolt 5, with RDMA over Thunderbolt turned on, running macOS 27 or later. To install it, on each Mac: open the disk image, drag RotorFS onto Applications, and eject the disk image. Open RotorFS from Applications, click Open System Settings… under Finder integration in its setup checklist, and turn RotorFS on. To update, eject RotorFS volumes in Finder and quit RotorFS, drag the new RotorFS onto Applications and choose Replace, open it, and turn Finder integration on again the same way. SHA256SUMS verifies the stapled image; release.json records the source commit and the notarization of the app and of the image." >> "$notes"
# The trademark notice the website's footer and About RotorFS carry.
printf '\n%s\n' "Apple, Mac, Mac Studio, Mac mini, MacBook Pro, macOS, Finder, Keychain, iCloud, iCloud Keychain, Bonjour and Metal are trademarks of Apple Inc., registered in the U.S. and other countries and regions. Thunderbolt is a trademark of Intel Corporation or its subsidiaries. RotorFS is an independent project, not affiliated with or endorsed by Apple or Intel." >> "$notes"
# Require the same verified annotated tag object, not only the same peeled commit.
[[ "$(gh api "repos/$GH_REPO/git/ref/tags/$RELEASE_TAG" --jq .object.sha)" == "$RELEASE_TAG_OBJECT" ]] || exit 1
remote_sha="$(gh api "repos/$GH_REPO/commits/$RELEASE_TAG" --jq .sha)"
[[ "$remote_sha" == "$RELEASE_SHA" ]] || exit 1
# Listing errors must fail rather than being mistaken for an absent release.
existing="$(gh api --paginate "repos/$GH_REPO/releases?per_page=100" --jq ".[] | select(.tag_name == \"$RELEASE_TAG\") | [.id, .draft, .target_commitish, .prerelease] | @tsv")"
if [[ -n "$existing" ]]; then
  IFS=$'\t' read -r _release_id draft target existing_prerelease <<< "$existing"
  # Undrafting keeps the pre-release flag, so a resumed draft must already
  # have the one this tag publishes with.
  [[ "$draft" == true && "$target" == "$RELEASE_SHA" && "$existing_prerelease" == "$prerelease" ]] || {
    echo 'Refusing to modify a published release, or a draft for different source or of the other kind.' >&2
    exit 1
  }
else
  create=(--verify-tag --target "$RELEASE_SHA" --draft --title "$title" --notes-file "$notes")
  # GitHub never makes a pre-release the latest release.
  [[ "$prerelease" == false ]] || create+=(--prerelease)
  gh release create "$RELEASE_TAG" "${create[@]}"
fi
# A failed upload leaves a draft. Reruns may replace only this validated draft's assets.
gh release upload "$RELEASE_TAG" "release-assets/$asset" release-assets/SHA256SUMS release-assets/release.json --clobber
gh release view "$RELEASE_TAG" --json assets > "$RUNNER_TEMP/remote-assets.json"
ASSET="$asset" python3 - <<'PYASSETS'
import json, os
from pathlib import Path
assets = json.loads((Path(os.environ['RUNNER_TEMP']) / 'remote-assets.json').read_text())['assets']
expected = {os.environ['ASSET'], 'SHA256SUMS', 'release.json'}
assert len(assets) == 3 and {a['name'] for a in assets} == expected
for a in assets:
    assert a['size'] == (Path('release-assets') / a['name']).stat().st_size
PYASSETS
# Recheck the moving tag after the upload as well.
[[ "$(gh api "repos/$GH_REPO/git/ref/tags/$RELEASE_TAG" --jq .object.sha)" == "$RELEASE_TAG_OBJECT" ]] || exit 1
[[ "$(gh api "repos/$GH_REPO/commits/$RELEASE_TAG" --jq .sha)" == "$RELEASE_SHA" ]] || exit 1
gh release edit "$RELEASE_TAG" --draft=false
