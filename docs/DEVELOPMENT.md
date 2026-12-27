# Developing RotorFS

This guide is for people who build, test, sign, package or install RotorFS
from source. To install and use a release, start with the
[README](../README.md). The [app design document](DESIGN.md) specifies the
app's windows, wording and states, the [security model](SECURITY.md) describes
its identities, trust and protocols, and the
[release guide](../script/release/README.md) explains how a release is cut.

## Requirements

- An Apple silicon Mac running macOS 27. The test suite compiles and runs
  against macOS 27 FSKit APIs on the host, so it does not run on an earlier
  macOS or on an Intel Mac.
- Xcode 27 with the macOS 27 SDK.
- rustup 1.28.1 or later, with the Rust toolchain that `rust-toolchain.toml`
  pins, including rustfmt and Clippy; RotorFS builds for arm64 only. Install
  the toolchain once by running this in the checkout:

  ```sh
  rustup toolchain install
  ```

  Builds use the checked-in lockfile, with `--locked`, and never install
  toolchains themselves. The first build fetches from crates.io the pinned
  crates that a macOS build compiles. Cargo checks each one against the
  SHA-256 that the lockfile records.

The Agent (`RotorFSAgent`, RotorFS's background service) and the FSKit
extension link the Rust core. The core links the `libc`, `rustix` and `errno`
crates, and the `bitflags` crate that `rustix` uses. Its tests also use
`proptest` and the crates it pulls in, which never ship. `CoreRust/Cargo.lock`
pins them with their checksums, and they are listed in
[Third-party sources and licenses](PROVENANCE.md).

## Signing and identifiers

`./script/test.sh` and an unsigned build need no Apple Developer account and
no Thunderbolt hardware, so anyone can run them. Installing a build from
source, registering its FSKit extension and mounting a volume need a signed
build. Signed builds use the project's identifiers, the `com.dev7a.RotorFS`
bundle identifiers and the team-prefixed `com.dev7a.RotorFS.ipc` App Group
and `com.dev7a.RotorFS.identity` Keychain group, and the project's Apple
Developer team.

The Agent and the FSKit extension hold a second team-prefixed App Group,
`rotorfs`, after the first. It names the POSIX shared memory the two share:
in the App Sandbox such a name is a group's identifier, a slash and the
object's own name, in at most 31 bytes, and the first group's identifier
alone has 32. With a 10-character team prefix the second has 18, which leaves
12 bytes for the object's own name. The app holds the first group only. The
order is fixed, because the scripts that name the Agent's two Mach services,
`<team>.com.dev7a.RotorFS.ipc.agent` for the app and
`<team>.com.dev7a.RotorFS.ipc.command` for the `rotorfs` command, and find
the group container read the first group from the signed Agent. Each
bundle's Info.plist names its groups for the code, as
`RotorFSIPCApplicationGroup` and `RotorFSSharedMemoryGroup`. The release's
provisioning profiles list no App Group: the team prefix makes a group the
team's own, and the signature carries it.

A Developer ID release carries provisioning profiles for the Agent
(`com.dev7a.RotorFS.agent`) and the FSKit extension
(`com.dev7a.RotorFS.agent.filesystem`). The `rotorfs` command
(`com.dev7a.RotorFS.command`) needs none: it claims no entitlements, runs
outside the App Sandbox and holds no App Group, and its information property
list, with its identifier and build identifier, is embedded in the
executable. A development build that
`script/build_and_run.sh` signs uses automatic signing in Xcode
(`-allowProvisioningUpdates`) for every target, so Xcode must be signed in to
the team.

A fork that signs its own builds must change these identifiers to ones
registered to its own team, in the Xcode project, the entitlements, the
sources and the scripts that check them. `git grep -l com.dev7a.RotorFS`
lists the files that name them. The `rotorfs` App Group needs no change,
because the team prefix already makes it the fork's own.

`script/build_and_run.sh` signs for the team that `ROTORFS_DEVELOPMENT_TEAM`
names, or else for the team of the Apple Development certificate in the
keychain. `script/package_dmg.sh` signs with Developer ID for the team that
`ROTORFS_DISTRIBUTION_TEAM` names, or else for the team of the keychain's
Developer ID Application identities, which must then all belong to one team.

## Test

Run the complete repository test suite. It needs no signing identity and no
Thunderbolt hardware. One Rust core test opens 256 files at once, which with
the process's other descriptors exceeds the soft limit of 256 open files that
macOS gives a shell by default, so raise the limit first:

```sh
ulimit -Sn 10240
./script/test.sh
```

## Build

Build without installation:

```sh
./script/build_and_run.sh --build-only
```

On a Mac with no Apple Development identity, this compiles without code
signing. With one, it signs for that identity's team, which works only for the
project's team or a fork that changed the identifiers (see
[Signing and identifiers](#signing-and-identifiers)). To compile the Xcode
project unsigned on any Mac, whatever identities its keychain holds:

```sh
xcodebuild -project RotorFS.xcodeproj -scheme RotorFS -configuration Release \
  -destination 'generic/platform=macOS' \
  -derivedDataPath build/UnsignedDerivedData \
  -archivePath build/RotorFS.xcarchive \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO archive
```

An unsigned build cannot register its FSKit extension or mount a volume.

Running `script/build_and_run.sh` without `--build-only` builds Debug, or
Release when `ROTORFS_CONFIGURATION` names it, and installs it. It can replace
the installed app, register the extension, request Local Network access, and
launch processes. It uses the installer's guarded replacement sequence: active
mounts, peer sessions or another user's processes block replacement, and the
old Agent is unregistered before the bundle changes.
`script/build_and_run.sh` verifies the signed nested bundles, their
identifiers and their entitlements whenever an Apple Development identity is
available, including with `--build-only`, and then checks the `rotorfs`
command's signing identifier and team too. Signed or not, the build must hold
exactly the Agent and the `rotorfs` command in `Contents/Helpers`.

The app target depends on the `RotorFSCommand` target, which builds the
command from `Command/` and a few files of `Service/` and `Shared/`, and its
**Embed Command-Line Tool** phase copies the command into `Contents/Helpers`.
`./script/test.sh` also builds the command on its own, with its unit tests,
into its scratch folder; it never installs it.

## Versions and build identifiers

`Version.xcconfig` is the shared version source for all Xcode targets and
configurations. `MARKETING_VERSION` uses `MAJOR.MINOR.PATCH`. A beta of a
version is tagged `vX.Y.Z-beta.N`; its disk image carries the `-beta.N`
label, and the app inside keeps the plain `X.Y.Z`. See
[Cutting a beta](../script/release/README.md#cutting-a-beta). Set
`CURRENT_PROJECT_VERSION` to a new, increasing integer before distributing a
new build, including a rebuild of the same commit. Every Mac that installs the
same artifact has the same version and build number.

**RotorFS → About RotorFS** shows the release version and numeric build, plus
the selectable source build identifier (commit, source-state hash and build
configuration). Select the identifier and press Command-C to copy it. It is
also available in **Settings → Status**. The source identifier remains separate
from the numeric build that macOS uses.

## Package a Developer ID disk image

Create a timestamped Developer ID disk image:

```sh
ROTORFS_NOTARY_PROFILE=your-profile ./script/package_dmg.sh
```

The command signs with a Developer ID Application identity from your keychain
and two Developer ID provisioning profiles made by hand, not by Xcode: one for
the Agent (`com.dev7a.RotorFS.agent`) and one for the FSKit module
(`com.dev7a.RotorFS.agent.filesystem`), and none for the `rotorfs` command.
It looks for them in the Xcode profile
directory, `~/Library/Developer/Xcode/UserData/Provisioning Profiles`, or in
the directory that `ROTORFS_DEVELOPER_ID_PROFILES` names, which must hold
exactly the two. In the Xcode directory it ignores expired profiles,
development profiles and the profiles Xcode manages, and it stops if more
than one profile remains for either component; remove the stale ones, or use
`ROTORFS_DEVELOPER_ID_PROFILES`. The identity is the one whose certificate
both profiles list. The command uses no Xcode account. It creates
`dist/RotorFS-<version>-<build>.dmg`.

If `dist/` already holds an image with this version and build number, the
command builds, and notarizes when it can, before it stops with
`Output already exists`. Raise `CURRENT_PROJECT_VERSION` in
`Version.xcconfig` to avoid this. To overwrite the existing image instead, run
`./script/package_dmg.sh --replace` with the same environment; a notarized
rebuild is a new notary submission.

The command notarizes when it has notary credentials: `ROTORFS_NOTARY_PROFILE`
naming a keychain profile stored once with
`xcrun notarytool store-credentials your-profile`, or `APPLE_API_KEY_PATH`,
`APPLE_API_KEY_ID` and `APPLE_API_ISSUER_ID` naming an App Store Connect
team API key. Set all three of those or none; setting only some stops the
command.
With credentials, it notarizes the app and then the disk image, waits for each
to be accepted, staples both tickets, and verifies them with Gatekeeper.
Without them, the app and disk image are signed but not notarized. Before
it notarizes, `package_dmg.sh` checks the export: `Contents/Helpers` holds exactly
the Agent and the `rotorfs` command, and the command is signed by the same
team with the identifier `com.dev7a.RotorFS.command`, claims no entitlements,
and embeds the app's version, build number and build identifier. The
command prints the build identifier of the app it packaged, which
`RotorFSBuildIdentifier` in the installed app's `Info.plist` repeats, so what
a Mac runs can always be matched to the tree it came from.

RotorFS runs only from `/Applications/RotorFS.app`. Opened from a disk image
or a build directory, it asks to be moved and quits, so it enables neither its
service nor its FSKit extension there.

Published releases are built by `.github/workflows/release.yml` from a signed
`vX.Y.Z` tag. A signed `vX.Y.Z-beta.N` tag builds a beta the same way and
publishes it as a pre-release. They sign as `script/package_dmg.sh` does, with
the profiles from a secret of the repository's `release` environment, and
notarize with that team API key.
The [release guide](../script/release/README.md) describes the repository
setup a release needs, how a release or a beta is cut and runs, and how to
verify and install one.

## Install a disk image

Open the disk image, drag `RotorFS.app` onto its `Applications` link, eject
the disk image, and open `/Applications/RotorFS.app`. An update installs the
same way, after you eject the RotorFS volumes on this Mac and quit the app.
The README's [Update](../README.md#update) section gives users the steps, and
the [user guide](USER_GUIDE.md#finishing-an-update) explains what happens
while an update finishes.

The Agent from the old copy notices that its app was replaced. It keeps going
until nothing is using it, and then exits, and launchd starts the new Agent.
A RotorFS volume on this Mac, or a session from another Mac on a folder this
Mac shares, keeps the old Agent running for as long as the volume or session
lasts. Other work in flight, such as a pairing or an access change, keeps it
running for six minutes at most. A share that no other Mac is using does not
keep it running. Until it exits, the app says RotorFS is finishing an update,
and what it is waiting for. An Agent with no team identifier, from an ad hoc
signed or unsigned build, never retires this way.

Moving the app to the Trash, or deleting it, stops its Agent. Once the app it
started from has not been the one at `/Applications/RotorFS.app` for ten
seconds, the Agent stops sharing, whatever is in use, and exits. An Agent
that macOS starts from a copy in the Trash at login shares nothing and stops
the same way. Putting the app back, or installing it again, starts the Agent
again. RotorFS can stay listed under Login Items & Extensions until it is
removed there. An Agent with no team identifier does not stop this way
either.
For the details, see [Removing the app](SECURITY.md#removing-the-app) in the
security model.

Replacing the bundle has two effects of its own. macOS stops the file system
extension inside the old copy, and the volumes still mounted from it are
ejected without being asked, so a RotorFS volume on this Mac is gone within
seconds. And FSKit turns RotorFS off under File System Extensions, since for a
moment no registration carries the module's identifier; the app then asks for
**Finder integration** again in its setup checklist. The script below keeps
the image's copy registered across its swap, so it leaves that switch as it
was.

## Install a disk image with the script

Replace the copy a Mac already runs with the app in a new disk image, without
waiting for the old Agent to retire:

```sh
./script/install_release.sh "dist/RotorFS-<version>-<build>.dmg"
```

Replace `<version>` and `<build>` with the values in the image filename
produced by the packaging command above. Pass `--no-open` before the disk
image to install without opening the app.

The script refuses while RotorFS is in use, stops the old Agent itself, and
leaves the File System Extensions switch as it was.

On a Mac with no RotorFS installed, also name the team that signed the image;
without it the command stops with `No installed RotorFS proves the expected
signing team`:

```sh
ROTORFS_DISTRIBUTION_TEAM=<Team ID> ./script/install_release.sh "dist/RotorFS-<version>-<build>.dmg"
```

`<Team ID>` is the team of the Developer ID identity that packaged the image.
The release guide names the team that signs published releases, under
[Installing a release](../script/release/README.md#installing-a-release).

### What the script checks

It refuses to run while:

- a RotorFS volume is mounted on this Mac, since the Agent it stops is the one
  serving that volume. Eject every RotorFS volume in Finder first;
- another Mac is connected to a share this Mac serves. It lists the network
  address of that Mac; eject the volume on that Mac;
- another user of this Mac is running RotorFS.

It checks again just before it stops the Agent, and again before it replaces
the app.

It requires the image, and the app, its Agent and its FSKit extension inside
it, to carry a Developer ID Application signature from one team. It checks
the `rotorfs` command the same way when the image contains one, and an image
without the command still installs. The signing machinery evaluates the team
as a code requirement. The team is the one the installed app is proved to
belong to, the same way. On a Mac with no RotorFS installed, or one whose copy
proves no team, it is the team `ROTORFS_DISTRIBUTION_TEAM` names. When both
are known, they must agree.

### What the script does

1. It copies the app to a staging path on the same volume and verifies the
   copy.
2. It quits the app.
3. It unregisters the old Agent through the installed app and waits for it to
   leave launchd. If the Agent is still running, the script stops it, rather
   than waiting for it to retire, and fails if it does not stop.
4. It waits for the file system extension's process to end, and stops it the
   same way if it does not.
5. It registers the image's copy of the extension. FSKit turns RotorFS off
   under File System Extensions whenever no registration carries the module's
   identifier, and the copy on the image carries it.
6. It swaps the staged copy into `/Applications/RotorFS.app`. The old app is
   kept until the new one is in place.
7. It registers the new Agent by running the installed app with
   `--service-register`, and verifies the Agent when it is enabled. If macOS
   needs approval, the installation goes on, and the last lines say to
   approve RotorFS under
   **System Settings → General → Login Items & Extensions**. Any other result
   stops the installation.
8. It registers the installed copy with Launch Services, and releases the
   image's copy of the extension only once the installed one is listed. An
   update therefore leaves the File System Extensions switch as it was.
9. It runs `script/install_hygiene.sh --repair`, so the FSKit module FSKit
   elects is the installed one and no other.
10. It reports the Gatekeeper verdict on the installed app.
11. It opens the app. With `--no-open`, it prints a line saying to open the
    app instead. Step 7 has registered the Agent either way.

When FSKit has RotorFS off afterwards, as after a first installation, the last
lines say to turn it on in **System Settings → General → Login Items &
Extensions → File System Extensions**. A run that stops after step 3 and
before step 7 tries to register the Agent again for whichever app is
installed before it exits.

Shares, saved connections, trust records and their transactions persist in
the App Group container across the replacement, and a build that moves the
configuration schema forward migrates them; see
[Configuration format changes](#configuration-format-changes). A configuration
RotorFS cannot read is left untouched. **This Mac** in the window's sidebar,
the menu bar and **Settings → Status** then offer **Reset RotorFS…** to start
over on that Mac.

To install on a second Mac, copy the disk image, `script/install_release.sh`
and `script/install_hygiene.sh` there, keeping the scripts under a `script`
directory as here, and run the command on that Mac. Running it over ssh works:
`open` starts the app in the window session of the user who runs the command.
When that user has no session at the screen of that Mac, the last line of the
output says to open the installed app there instead.

## Configuration format changes

A change to the configuration format must ship a migration from the last
released schema, in the same pull request. The change raises
`TLProductStore.currentVersion`, and the store migrates a configuration in the
released schema to the new version.

A frozen copy of the released schema-7 configuration in
`Tests/TLProductCoreTests.swift` enforces this. The test suite loads it,
checks every record it holds, and writes it back unchanged. It holds every
value each stored enum can take, so renaming a value is a format change the
test catches.

**Reset RotorFS…** covers a configuration that can't be read: a damaged file,
or one a newer release saved. It is never the way past a format change.

## Check or repair the installation

Check or repair the installation on its own:

```sh
./script/install_hygiene.sh
./script/install_hygiene.sh --repair
```

Launch Services registers the FSKit module of every RotorFS bundle it finds,
and FSKit elects among them, so a build product left on disk — any Xcode or
`xcodebuild` build on a Mac that also has the app installed — can be the
module elected over the installed one. The app then reports a RotorFS
registered somewhere else, and no eject cures it. The repair unregisters every
copy but the installed one, without deleting any file, and puts the installed
module in use. pluginkit's `+` is that election only: FSKit keeps its own
switch under File System Extensions, which the check reads through the
installed app. It reports the switch when it is off, and fails when FSKit
finds RotorFS's module outside the installed app.

The check is stricter than the app, which reacts only to the modules FSKit
lists. The check also fails when:

- pluginkit lists a RotorFS module outside the installed app, under the
  product's identifier or a build's own, or does not list the installed
  module exactly once;
- Launch Services has a record of the app, the Agent or the module outside
  the installed app;
- Spotlight finds a RotorFS app anywhere else, such as in Downloads.

So a failed check after an install does not by itself mean the installed app
is broken. The repair deletes nothing, so a copy that Spotlight still finds
keeps failing the check until it is removed.

## Components

```text
Signed-in server user                    Signed-in client user

RotorFSAgent                             RotorFSAgent
    |                                        |
peer-control :19819 <--- pinned TLS 1.3 ---> peer-control :19819
    |                                        |
share server :19820+ <--- session setup ---> credential broker / FSKit
    ^                                        |
    |______________ RDMA file data __________|
                 or authenticated TLS/TCP
```

- `RotorFS.app` registers a per-user `SMAppService` LaunchAgent. The Agent's
  bundle contains the FSKit extension, so reopening the UI does not replace
  the extension's registration. FSKit still runs in a separate OS-managed
  process.
- The app does not read Keychain identity material or product
  configuration directly and spawns no helper: every operation goes to the
  agent over XPC. The folder dialog
  for a new share is the agent's own, so the agent holds the grant for the
  chosen folder and keeps its own app-scoped bookmark. The Finder Service
  instead transfers a temporary bookmark from the App; the Agent converts it
  into its own persistent grant. The App shows the prepared choice and hands
  that grant back only when the user confirms sharing. A share recorded by
  path alone, which a sandboxed agent cannot open, is retired when the agent
  loads its inventory, so share a folder through the app.
- One peer-control server, hosted on an agent thread, listens on fixed TCP
  port `19819` and advertises `_rotorfs._tcp` over Bonjour, on Ethernet and
  Wi-Fi only while this Mac is paired with another Mac, or is finishing
  unpairing from one (at most 24 hours). Each share takes its own TCP port,
  the next free one from `19820` up to `19999`.
- `RotorFSAgent` hosts each running share's server and each explicit saved
  connection's session on threads of its own and supervises peer control. It
  never mounts a saved connection automatically.
- The FSKit extension translates file operations from Finder and any other
  app into RotorFS protocol requests. RotorFS has no file browser of its own.
- The `rotorfs` command, in `Contents/Helpers`, is a client of the Agent's
  second XPC listener, which accepts only six requests. It runs outside the
  App Sandbox, so it can ask Disk Arbitration to unmount a RotorFS volume,
  which the sandboxed app and Agent cannot. The
  [command-line tool](COMMAND_LINE_TOOL.md) describes it, and
  `script/release/cask.py` writes its Homebrew cask.

Persistent supervision starts after login, continues while the screen is
locked, and ends at logout. RotorFS does not install a root daemon or serve
before login.
