# Releasing RotorFS

A release is a signed tag and nothing else: pushing `v<version>` builds, signs,
notarizes, staples and publishes `RotorFS-<version>-<build>.dmg` to GitHub
Releases. The run goes tag → preflight → test → notarize → publish, and each
job starts only after the one before it passes.

A local build doesn't need any of this. `script/package_dmg.sh` builds and
signs on a Mac that holds the Developer ID identity and the two Developer ID
provisioning profiles, the same way a release does. It also notarizes and
staples when it has notary credentials: a notarytool keychain profile that
`ROTORFS_NOTARY_PROFILE` names, stored once with
`xcrun notarytool store-credentials <name>`, or the API key a release uses.
Without them, the image is signed but not notarized, and the script says so
at the end. The development guide has the details, under
[Package a Developer ID disk image](../../docs/DEVELOPMENT.md#package-a-developer-id-disk-image).

## What is here

| File | What it does |
| --- | --- |
| `verify-tag.sh` | Verifies a tag is annotated and signed by an approved key, in a throwaway keyring |
| `trusted-signers.asc` | The approved public keys, read from `main` and never from the tag |
| `install-rust-toolchain.sh` | Installs the Rust toolchain `rust-toolchain.toml` pins on a release runner and checks it against `script/rust-toolchain.sha256` |
| `receipt.sh` | Writes `SHA256SUMS` and `release.json` beside a stapled image |
| `publish.sh` | Creates a draft release, uploads, verifies, then makes it visible |
| `changelog.py` | Prints one version's section of `CHANGELOG.md`, or `Unreleased` for a beta: the release's notes |
| `cask.py` | Prints the Homebrew cask that installs a release's disk image and links the `rotorfs` command onto the path |
| `test_release.py` | Drives `publish.sh` against a fake `gh`: what must never be published |
| `test_release_tag.py` | Drives `verify-tag.sh` against generated keys and tags |
| `test_receipt.py` | Drives `receipt.sh` against fixtures, with no Xcode and no Apple |
| `test_cask.py` | Drives `cask.py` against fixtures |

All four tests run in `script/test.sh` and need no network; `test_release.py`
covers `changelog.py` too.

## Where a tag publishes

The same commits and tags reach more than one repository, so `release.yml`
decides by repository what a tag publishes. A tag publishes in exactly two
repositories, each matched by its whole name:

- In `dev7a/rotorfs`, a `vX.Y.Z` tag publishes a release, and a
  `vX.Y.Z-beta.N` tag publishes a beta as a pre-release.
- In `dev7a/rotorfs-staging`, where each version is tested before
  `dev7a/rotorfs` publishes it, every tag publishes a signed, notarized
  pre-release, which only that repository's collaborators can download. A
  `vX.Y.Z` pre-release keeps the release's title and notes, under a line
  saying it is a pre-release.

Every other repository, a fork included, is refused in `preflight`: its first
step stops the run before anything is checked out, built or signed.

Wherever it runs, every job runs on a GitHub-hosted runner, never a
self-hosted one.

## Setting up the repository

Each repository a tag publishes in needs these, configured once in its
settings:

- **A tag ruleset** on `refs/tags/v*` that restricts creating, updating and
  deleting tags, with only the repository's admins on its bypass list and no
  app or integration. A tag push runs the `release.yml` of the commit the tag
  names, whatever `main` holds, so the ruleset is what keeps anyone but an
  admin from starting a run that reaches the signing secrets.
- **A `release` environment** whose deployment policy admits only tags that
  match `v*`, so no branch or pull request can run a job in it. Only the
  `notarize` job names it, so only that job receives its secrets. Give it the
  repository's owner as a required reviewer wherever GitHub allows one, so no
  release is signed before the owner approves it. A public repository can
  have one; a private repository on GitHub's Team plan can't, so in
  `dev7a/rotorfs-staging` only the tag ruleset keeps the signing secrets
  from a tag that no admin pushed.
- **The environment's secrets:**
  - `DEVELOPER_ID_P12_BASE64`: the Developer ID Application certificate and
    its private key, as a base64-encoded PKCS#12 file;
  - `DEVELOPER_ID_P12_PASSWORD`: that file's password;
  - `DEVELOPER_ID_PROFILES_BASE64`: the Developer ID provisioning profiles of
    the Agent (`com.dev7a.RotorFS.agent`) and of the FSKit module
    (`com.dev7a.RotorFS.agent.filesystem`), as one base64-encoded `tar.gz`
    that holds the two `.provisionprofile` files;
  - `APPLE_API_KEY_BASE64`: an App Store Connect team API key, the
    `.p8` file, base64-encoded; notarytool authenticates with it;
  - `APPLE_API_KEY_ID` and `APPLE_API_ISSUER_ID`: that key's ID and its
    issuer ID.
- **An `APPLE_TEAM_ID` variable**, which must equal the Team ID that
  `release.yml` pins: the app is signed by that one team, and the job stops
  if the variable names another.
- **`trusted-signers.asc` on `main`**, holding the public key of everyone who
  may sign a release tag.

The two macOS jobs run on `xcode-27`, GitHub's macOS 27 image, which carries
several Xcodes. Both select Xcode 27.2 (build 27B52) by its path,
`/Applications/Xcode_27.2.app`, and check its version and build. An image
update that changes the default Xcode doesn't change a release, and one that
removes Xcode 27.2 build 27B52 stops a release until `release.yml` names
another.

## Cutting a release

1. **Prepare the version on `main`.** In one change:
   - bump `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in
     `Version.xcconfig`;
   - rename `CHANGELOG.md`'s `## Unreleased` heading to
     `## X.Y.Z — YYYY-MM-DD (build N)`;
   - add a new, empty `## Unreleased` heading above it.

   That section is the release's notes. Check it with
   `python3 script/release/changelog.py X.Y.Z < CHANGELOG.md`.
2. **Sign a tag on that commit:** `git tag -s vX.Y.Z -m "RotorFS X.Y.Z"`. The tag
   must be annotated, signed by a key in `trusted-signers.asc`, and named
   exactly `v` plus the marketing version.
3. **Push the tag:** `git push origin vX.Y.Z`.
4. **Watch the run.** Where the `release` environment has a required
   reviewer, `notarize` waits for that reviewer's approval.

If `publish` fails, the release stays a draft and nothing is public. There are
two ways to rerun it:
- **Re-run failed jobs** runs only `publish` again. It downloads the artifact
  the earlier `notarize` uploaded, which GitHub keeps for 7 days, and replaces
  that draft's assets. After those 7 days the download fails and nothing
  changes.
- **Re-run all jobs** checks the tag again, runs the gate, builds, signs and
  notarizes a new image, and replaces that draft's assets with it.

Never edit a draft's assets by hand; the checks that make the receipt
meaningful all run in `publish.sh`.

## Cutting a beta

A beta goes through the same four jobs and is published as a GitHub
pre-release, which is never the latest release:
- its title is "RotorFS X.Y.Z beta N";
- its disk image is `RotorFS-X.Y.Z-beta.N-<build>.dmg`;
- its notes are the `## Unreleased` section of `CHANGELOG.md`, under a line
  saying which beta it is.

The app inside keeps the plain version, `X.Y.Z (build)`, because macOS
expects version numbers.

1. **Prepare the build on `main`:**
   - set `MARKETING_VERSION` to the version under test;
   - bump `CURRENT_PROJECT_VERSION`; every beta and the final release need
     their own build, and preflight refuses a tag whose build is not greater
     than the build at every other `v*` tag;
   - leave the changelog under `## Unreleased`, and check it with
     `python3 script/release/changelog.py Unreleased < CHANGELOG.md`.
2. **Sign and push the tag:**

   ```sh
   git tag -s vX.Y.Z-beta.N -m "RotorFS X.Y.Z beta N"
   git push origin vX.Y.Z-beta.N
   ```

   `N` counts from 1. Any other suffix stops at preflight.

The final `vX.Y.Z` release still needs its own `## X.Y.Z` changelog section
and a build number later than any of its betas. Preflight refuses a beta of a
version whose `vX.Y.Z` tag already exists.

## How a release runs

`.github/workflows/release.yml` runs on a pushed `v*` tag. It has four jobs,
each with only the permissions it needs. Only `publish` holds a writable token
(`contents: write`), and `publish.sh` uses it only to create, upload to and
edit the tag's release:

1. **preflight**, on Ubuntu, checks the tag before anything is built:
   - the repository is one a tag may publish in, as the section on
     [where a tag publishes](#where-a-tag-publishes) describes; this comes
     first, before the checkout;
   - the tag is `vX.Y.Z` or `vX.Y.Z-beta.N`, annotated and signed by a key in
     `trusted-signers.asc` as it is on `main`;
   - its commit is on `main`;
   - `Version.xcconfig` at that commit carries the tag's `X.Y.Z`, and a build
     number greater than the build at every other `v*` tag;
   - `CHANGELOG.md` at that commit has notes for it: the version's section, or
     `## Unreleased` for a beta.
2. **test** runs `script/test.sh` on the tagged commit, on GitHub's macOS
   runner. It first installs the Rust toolchain `rust-toolchain.toml` pins
   with `install-rust-toolchain.sh`, with rustup and no self-update, and stops
   unless every package rustup installed has the hash listed in a channel
   manifest that matches `script/rust-toolchain.sha256`. It names no
   environment, so it never receives the release secrets.
3. **notarize** starts only after `test` passes, and after the `release`
   environment's required reviewer, if it has one, approves it, on the same
   macOS image. It holds the environment's secrets and runs
   `script/package_dmg.sh` in release mode:
   - before it decodes any secret, it installs and checks the pinned Rust
     toolchain the way `test` does;
   - also before it decodes any secret, it fetches, of the crates
     `CoreRust/Cargo.lock` pins, those an arm64 macOS build of the package
     compiles from crates.io: `libc`, `rustix`, `bitflags` and `errno`, and
     the test-only `proptest` and the crates it pulls in, which the release
     build never compiles. Cargo checks each against the SHA-256 the lockfile
     records. The fetch names the target, so crates that only other systems
     need, which the lockfile also names, are not downloaded;
   - it imports the signing certificate into a temporary keychain, which it
     deletes when the job ends, whether the job passed or failed;
   - it builds the tagged commit;
   - it signs with Developer ID, then notarizes and staples the app, and
     then the disk image that holds it;
   - it writes the image, `SHA256SUMS` and `release.json` to
     `dist/release-assets/`.
4. **publish**, on Ubuntu, checks the assets against their receipt, creates a
   draft release with the version's notes, uploads, checks every asset on
   GitHub, and only then makes the release visible. For a beta, the draft is
   a pre-release with the beta's title and notes. In the staging repository,
   every draft is a pre-release. A resumed draft must be a pre-release
   exactly when the new one would be.

The tag object and its commit are rechecked on GitHub before and after the
upload. Runs for one tag are never canceled. Each `notarize` attempt names
its artifact for its run and attempt, and `publish` downloads only the one
named by the `notarize` attempt it follows, so it never publishes files that
another attempt left behind.

## Verifying a release

```sh
shasum -a 256 -c SHA256SUMS      # the stapled image's bytes
spctl --assess --type open --context context:primary-signature -vv <disk image>
```

Replace `<disk image>` with the disk image's file name.

`release.json` names the commit and tag object the image was built from, and
carries the notarization results of the app and of the image.

## Installing a release

On each Mac, open the disk image, drag RotorFS onto Applications, open
RotorFS, and turn Finder integration on from its setup checklist. An update
installs the same way, after this Mac's RotorFS volumes are ejected in Finder
and RotorFS is quit. The README has the steps, under
[Install](../../README.md#install) and [Update](../../README.md#update).

From a checkout of this repository, `script/install_release.sh` installs a
release over a running copy without waiting for the old background service
to retire; the development guide describes it, under
[Install a disk image with the script](../../docs/DEVELOPMENT.md#install-a-disk-image-with-the-script).
Run it on each Mac, with every RotorFS volume ejected in Finder on that Mac
and on any Mac using a folder it shares. A beta installs the same way, with
its `vX.Y.Z-beta.N` tag:

```sh
gh release download vX.Y.Z --repo dev7a/rotorfs --pattern 'RotorFS-*.dmg' --pattern SHA256SUMS
shasum -a 256 -c SHA256SUMS
script/install_release.sh <disk image>
```

The script takes the signing team to expect from the RotorFS already
installed. On a Mac with no RotorFS installed, or one whose copy proves no
team, it stops with `No installed RotorFS proves the expected signing team`
until `ROTORFS_DISTRIBUTION_TEAM` names the team. Releases are signed by team
`BV5XC39R5P`, so the first installation is:

```sh
ROTORFS_DISTRIBUTION_TEAM=BV5XC39R5P script/install_release.sh <disk image>
```
