# RotorFS

Fast shared folders between Mac computers, over Thunderbolt 5.

RotorFS opens a folder from another Mac in Finder, like a local disk, and
moves the data over Thunderbolt 5. It uses FSKit from Apple, so its file
system runs outside the kernel, with no kernel extension to install. Reads reach
about 9 GB/s over one cable, up to five times as fast as macOS file sharing,
and about 17.5 GB/s over two. Loading 305.6 GB of a 508.4 GB memory-mapped AI
model from another Mac takes about 20 seconds over two cables. The
[performance section](#performance) shows how these figures were measured.

Install RotorFS on every Mac you use with it. Each one needs Thunderbolt 5
and macOS 27.

[Download](https://github.com/dev7a/rotorfs/releases) ·
[Requirements](#requirements) · [Install](#install) ·
[Quick start](#quick-start) · [User guide](docs/USER_GUIDE.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/lab-blueprint-dark.svg">
  <img src="docs/images/lab-blueprint-light.svg" width="820" alt="Two Thunderbolt 5 cables run from NVMe storage in one Mac to memory in another. One cable reads at about 9 GB/s, two at about 17.5 GB/s.">
</picture>

## Why RotorFS

AI models and datasets run to tens or hundreds of gigabytes. Copying them to
every Mac in a lab takes time and disk space on each one. Network file sharing
avoids the copies, but a single reader gets a fraction of the speed, as the
[performance section](#performance) below shows. With RotorFS, you keep large
files on one Mac and use them in place from the others.

- **Fast.** RDMA moves file data straight between the memory of the two
  computers. Extra cables add speed, most of all to reads.
- **Works with any app.** The folder shows up in Finder like a disk, so apps
  use it with no plug-in or SDK. The [limitations section](#limitations) below
  lists the exceptions.
- **Simple pairing.** You pair two computers once, over a Thunderbolt cable,
  by checking that both screens show the same code. There are no accounts,
  passwords or server to set up.
- **Off the cable, too.** Once two computers are paired, they can also
  connect over Ethernet or Wi-Fi, encrypted with TLS 1.3, and each Mac checks
  the other's identity.

## Performance

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/performance-dark.svg">
  <img src="docs/images/performance-light.svg" width="820" alt="Chart of read performance from another Mac over Thunderbolt 5 for files in memory on the sharing Mac. Sequential fio (GB/s), 1 stream: RotorFS 17.6 over two cables and 9.3 over one, SMB 1.7, NFS 0.8; 4 streams: RotorFS 16.3 over two cables and 9.3 over one, SMB 6.0, NFS 2.6. Memory-mapped load of a 508.4 GB GGUF model in unchanged llama-server (305.6 GB loaded, two cables, cold client, seconds to first text): RotorFS with kernel read-ahead 19.8 s (18.5 GB/s whole-scan average, 2.2 s Metal residency, 15.9 GB/s to ready), RotorFS v0.1.0-beta.7 97.2 s.">
</picture>

Sequential reads of about 43 GB from a file in memory on the sharing Mac, in
GB/s:

| | 1 stream | 4 streams |
|---|---:|---:|
| **RotorFS, two cables** | **17.6** | **16.3** |
| **RotorFS, one cable** | **9.3** | **9.3** |
| SMB (macOS file sharing), one cable | 1.7 | 6.0 |
| NFS v3 over TCP, one cable | 0.8 | 2.6 |

RotorFS's lead is widest with one stream. With four streams at once, SMB
closes part of the gap.

The file was already in memory on the sharing Mac, as a file is when
something read it recently. A file the sharing Mac has to read from its disk
comes no faster than that disk.

Memory-mapped model loading (305.6 GB loaded of a 508.4 GB GGUF model in
unchanged `llama-server`, Read Only, cold client cache, two cables):

| | To ready | To first text | Bulk scan | Metal residency |
|---|---:|---:|---:|---:|
| **RotorFS, kernel read-ahead** | **19.3 s** (15.9 GB/s) | **19.8 s** | **18.5 GB/s** (avg) | **2.2 s** |
| RotorFS, v0.1.0-beta.7 | 96.8 s (3.2 GB/s) | 97.2 s | 5.9 GB/s (median) | 42.9 s |

On a folder connected over Thunderbolt RDMA (**Read Only**, or
**Read & Write** for files your Mac doesn't have open for writing), RotorFS
notices sequential memory-mapped (and cached sequential) scans automatically
and reads ahead of the app in parallel, avoiding the macOS limit of paging
in one megabyte at a time. The 19.8 s load (measured on a folder
shared Read Only) is 4.9× faster than v0.1.0-beta.7 with less than 0.1% extra
traffic and identical output. Reading a cold 16 GiB mapped range straight from
the SSD of the sharing Mac, a Mac Studio with M5 Ultra, sustained 14.1 GB/s. You
can turn this off in **Settings → Advanced → Read ahead in large files**.

Sequential writes to another Mac, 40 GiB in total, in GB/s:

| | 1 stream | 4 streams |
|---|---:|---:|
| **RotorFS, two cables** | **5.9** | **6.5** |
| SMB (macOS file sharing), one cable | 0.9 | 1.0 |
| NFS v3 over TCP, one cable | 1.8 | 3.2 |

These writes went to the internal SSD of the Mac Studio with M3 Ultra, which
writes 6.5 GB/s locally, so RotorFS wrote as fast as that disk allows.
Writing the other way over two cables, into the faster SSD of the Mac Studio
with M5 Ultra, RotorFS wrote about 9.2 GB/s with 1 stream and 10.3 GB/s with
4 streams.

<details>
<summary>How these were measured</summary>

- A Mac Studio with M3 Ultra shared the file over Thunderbolt 5: to a Mac
  Studio with M5 Ultra on two cables, and to a MacBook Pro with M5 Max on one
  cable and over SMB and NFS. All three ran macOS 27.2.
- **1 stream** reads the file from start to end; **4 streams** each read a
  quarter of it at once. The writes with 4 streams write four 10 GiB files at
  once.
- Measured with `fio` in 8 MiB blocks, bypassing the cache on your Mac
  (`F_NOCACHE`). Writes are timed until the last file closes.
- SMB ran on one cable with multichannel off, since parallel cables on the
  default Thunderbolt Bridge would form a network loop. NFS used 1 MiB reads
  and writes; the Finder default of 32 KiB was slower still.
- Memory-mapped model loading used a Mac Studio (M5 Ultra, 512 GiB) serving a
  508.4 GB GGUF on a folder shared Read Only to a Mac Studio (M3 Ultra,
  512 GiB) over two Thunderbolt 5 cables on macOS 27.2, with unchanged
  `llama-server` (`--load-mode mmap --lazy-mode on -ngl all`, loading
  305.6 GB). Each trial started from a freshly mounted volume with zero client
  pages resident and the model warm in memory on the sharing Mac (both the
  read-ahead run and the v0.1.0-beta.7 baseline). Bulk scan is the whole-scan
  average across the mapped weight extents for kernel read-ahead (18.8 GB/s
  median across 1 MiB intervals) and the 1 MiB-interval median for
  v0.1.0-beta.7. An uncached 16 GiB mapped scan from the internal SSD of the
  sharing Mac sustained 14.1 GB/s. Loading from a Read & Write folder took
  the same time as from a Read Only folder.

</details>

The **Monitoring** view shows reads and writes as they happen. Here, over two
cables, a Mac Studio keeps reading a 43 GB file from a folder on another Mac
Studio while it writes another file into the same folder:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/monitoring-dark.png">
  <img src="docs/images/monitoring-light.png" width="820" alt="RotorFS's Monitoring view on a Mac Studio during a two-cable read and write. The read and write gauges each show about 8.5 to 9 GB/s, the one-minute chart holds both near 9 GB/s, and the row for the other Mac Studio shows about 525 GB read and as much written in the last minute.">
</picture>

## How it works

On each Mac, RotorFS has four parts: the app; a background service that
shares folders, finds other computers, handles pairing and keeps connections
open; a file system extension, built on FSKit from Apple, that macOS runs for
each folder you open from another Mac; and the `rotorfs` command-line tool,
which runs only when you run it.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/macs-dark.png">
  <img src="docs/images/macs-light.png" width="820" alt="The Connections view of the RotorFS window on a Mac Studio, with a second Mac Studio stacked on it and a MacBook Pro beside them, joined by Thunderbolt cables. The sidebar lists the three folders this Mac shares, its six Thunderbolt ports and the other computers. This Mac has a folder from the other Mac Studio open over two cables, reading and writing it at about 9 GB/s each way.">
</picture>

When you open a folder from another Mac, the extension reads and writes it
through the background service. The service moves the data over RDMA on the
Thunderbolt cable, or on up to four cables at once, and skips the TCP/IP
network stack that macOS file sharing goes through. If no RDMA link answers,
RotorFS uses TCP, on the cable or over Ethernet or Wi-Fi. It picks the route
when you connect, trying the cable first; the user guide explains
[which route a folder takes](docs/USER_GUIDE.md#which-route-a-folder-takes).

The name stands for RDMA Over Thunderbolt Or Roam.

## Requirements

Every Mac needs macOS 27 and RDMA over Thunderbolt, which requires
Thunderbolt 5. These Mac computers have it:

| Mac | Chips with Thunderbolt 5 |
|---|---|
| Mac Studio | M3 Ultra, M4 Max or a later chip |
| Mac mini | M4 Pro or a later Pro chip |
| MacBook Pro | M4 Pro, M4 Max or a later Pro or Max chip |

A Mac with Thunderbolt 4 can't use RDMA over Thunderbolt, so it can't pair
with another Mac, and without pairing it can't connect over Ethernet or Wi-Fi
either.

You also need:

- **A Thunderbolt cable between two Mac computers the first time they
  pair.** Pairing runs over RDMA on the cable, so that each Mac can be sure,
  once, which Mac is at the other end. After that, the two computers can also
  connect over Ethernet or Wi-Fi.
- **Someone logged in on the sharing Mac.** RotorFS shares a folder only
  while the macOS user who shared it is logged in.
- **Standalone ports for more than one cable.** One cable works with the
  Thunderbolt Bridge that macOS sets up by default. Two to four cables
  between the same two computers need standalone ports, because parallel cables
  on a bridge form a network loop. RotorFS doesn't change network settings
  itself: set up each Mac with [RDMALink](https://github.com/dev7a/rdmalink),
  a separate app. The guide to
  [Thunderbolt connections with IPv6](docs/THUNDERBOLT_IPV6.md) explains the
  setup and how to check it.

## Install

Install the same release on every Mac.

1. **Turn on RDMA over Thunderbolt.** On each Mac, open **System Settings →
   Privacy & Security → Developer Tools**, turn on **RDMA over Thunderbolt**,
   and restart. The Apple technote
   [TN3205: Low-latency communication with RDMA over Thunderbolt](https://developer.apple.com/documentation/technotes/tn3205-low-latency-communication-with-rdma-over-thunderbolt)
   explains the feature, including how to turn it on from macOS Recovery with
   `rdma_ctl enable`.
2. **Download and install.** Download the latest disk image from
   [GitHub Releases](https://github.com/dev7a/rotorfs/releases), open it, drag
   **RotorFS** onto **Applications**, and eject the disk image. Or install it
   with [Homebrew](https://brew.sh), which installs the same disk image and
   links the [`rotorfs` command](docs/COMMAND_LINE_TOOL.md) onto your path:

   ```sh
   brew install --cask dev7a/tap/rotorfs
   ```
3. **Open RotorFS from Applications.** RotorFS runs only from
   `/Applications/RotorFS.app`. If you open a copy from anywhere else, it asks
   you to move it to Applications.
4. **Finish setup.** The first time, **This Mac**, at the top of the window's
   sidebar, shows **Welcome to RotorFS** and a setup checklist. **Identity**
   completes on its own. For the rest:
   - **Finder integration:** click **Open System Settings…** and turn RotorFS
     on in **General → Login Items & Extensions → File System Extensions**.
     Until you do, **Connect** is dimmed and this Mac can't open folders from
     another Mac.
   - **Background sharing:** if it needs approval, click its **Open System
     Settings…** button, scroll to **Background App Activity** and turn
     RotorFS on, so sharing keeps running after you close the window.
   - **Local network:** when macOS asks whether RotorFS may find devices on
     your local network, click **Allow**. Without it, the computers can't
     find or reach each other, even over Thunderbolt. If you dismissed the
     prompt, turn on **RotorFSAgent**, the name RotorFS has in that list, in
     **System Settings → Privacy & Security → Local Network**.

   **This Mac** shows **Ready** when setup is done.

<details>
<summary>Verify the download</summary>

Releases are signed with Developer ID and notarized. To check a download,
save the release's `SHA256SUMS` file next to the disk image and run these
commands in that folder, with the disk image's file name in place of
`<disk image>`:

```sh
shasum -a 256 -c SHA256SUMS
spctl --assess --type open --context context:primary-signature -vv <disk image>
```

The first command checks the disk image against its published checksum. The
second asks Gatekeeper to assess its signature and notarization. Each release
also carries a receipt, `release.json`, that names the commit and tag it was
built from, as the
[release guide](script/release/README.md#verifying-a-release) describes. Betas
are listed as pre-releases, and their disk images are named
`RotorFS-X.Y.Z-beta.N-<build>.dmg`.

</details>

## Quick start

Connect the two computers with a Thunderbolt cable, open RotorFS on both, and
wait until each shows **Ready**. In these steps, the **sharing Mac** has the
folder and **your Mac** opens it.

1. On the sharing Mac, click **Share Folder…** in the toolbar and pick a
   folder. Choose **Read Only** or **Read & Write**, then click **Share**.
2. On each Mac, click the other Mac in the Connections view. Its panel shows a
   six-character pairing code. Check that both screens show the same code. If
   they don't, the Mac on the cable isn't the one you expect, so don't pair
   with it.
3. On your Mac, click **Pair…** in the panel for the sharing Mac, then click
   **Pair**.
4. On the sharing Mac, a pairing request appears with the same code. Check
   it, then click **Pair**.
5. On your Mac, click **Connect** next to one of the folders in that panel.
   RotorFS opens it in Finder. When that Mac shares several folders,
   **Connect All** opens them all. The first time a folder uses Thunderbolt
   RDMA (on connect, reconnect or an upgrade to RDMA; never over TCP), macOS
   asks once whether RotorFS may access files on a network volume: click
   **Allow** to speed up large memory-mapped reads such as AI models. If you
   decline, folders still open and read normally; you can turn it on later
   under **System Settings → Privacy & Security → Files & Folders → RotorFS →
   Network Volumes**, then eject the folder and connect it again. To skip
   read-ahead and the prompt, turn off **Read ahead in large files** in
   **Settings → Advanced** before you connect.

From now on, either Mac can open any folder the other shares, including
folders it shares later, over the cable, Ethernet or Wi-Fi. If the sharing
Mac declines, or nobody answers within five minutes, click **Try Again** on
your Mac.
The user guide's section on
[pairing two Mac computers](docs/USER_GUIDE.md#pair-two-mac-computers) explains
the other answers, such as **Later**.

## Everyday use

### Disconnect and reconnect

Eject the volume in Finder, as you would an external disk, before you unplug
the cable or shut down either Mac. RotorFS remembers the folder, so you can
click **Connect** to open it again later. If Finder can't eject the volume,
it names the app that still has a file open.

If a connection drops, for example because the cable was unplugged, the
volume stays in Finder. RotorFS reconnects it over whatever route works now,
such as Wi-Fi, and keeps trying for up to an hour. When you plug the cable
back in, RotorFS upgrades the connection to it a few seconds later, without
an eject. If you turned off **Reconnect folders automatically** or **Upgrade
connections automatically** in **Settings → Connections**, click
**Reconnect** or **Use Faster Link** on the folder's row instead.
The user guide has more on
[what happens when a connection is interrupted](docs/USER_GUIDE.md#when-a-connection-is-interrupted).

On a Mac you reach over SSH, the `rotorfs` command connects and ejects
folders, as the next section describes.

### Connect and eject from Terminal

The `rotorfs` command does the everyday steps from Terminal or over SSH, for
a Mac you reach without its screen, such as a Mac mini in a rack:

```sh
rotorfs list
rotorfs connect hub
rotorfs eject hub
```

`rotorfs connect` waits until the volume is mounted and prints its path, such
as `/Volumes/hub`. `rotorfs eject` names the processes that keep files open on
the volume and stops, unless you add `--force`. `rotorfs status` shows the
background service and each saved connection. Pairing, sharing a folder and
settings stay in the app. The command is in
`/Applications/RotorFS.app/Contents/Helpers`: run it by that path, or link it
into a folder on your path. If you installed RotorFS with
Homebrew, it's on your path as `rotorfs`. Before you use the command over SSH,
open RotorFS once after each install or update, at the screen or through
Screen Sharing, and answer macOS if it asks whether to open it. Until someone
answers, the command waits and prints nothing. The user guide's section on
[using RotorFS from Terminal](docs/USER_GUIDE.md#use-rotorfs-from-terminal)
lists every option, and the design of the
[command-line tool](docs/COMMAND_LINE_TOOL.md) has its exit statuses.

### Share from Finder

Drag a folder onto the RotorFS window or onto RotorFS's icon in the Dock, or
Control-click it in Finder and choose **Services → Share with RotorFS…**.
Then choose **Read Only** or **Read & Write** and click **Share**. This works
for one folder at a time, and not for a file, package, alias or symbolic
link. If the item is missing from the Services menu, turn it on in **System
Settings → Keyboard → Keyboard Shortcuts → Services**.

### Stop sharing or remove a share

To stop sharing a folder for a while, turn off its switch under **This Mac**
in the sidebar. To remove the share, click the **…** button next to the
folder, choose **Remove Share…** and confirm; the folder and its files stay
where they are. Either way, every Mac that has the folder open is
disconnected, and RotorFS asks first while another Mac is using it.
The user guide's section on
[sharing folders](docs/USER_GUIDE.md#share-folders) explains access, which is
set per share and applies to every paired Mac.

### Unpair a Mac

Open the Mac in the Connections view, click **Details…** in its panel, then
click **Unpair…** and confirm. No folder or file is deleted. To use its
folders again, pair the two computers again over the cable.
The user guide explains
[what else unpairing does](docs/USER_GUIDE.md#unpair-a-mac).

### Window, menu bar and Settings

The window has two views. **Connections** draws this Mac, the other
computers and the cables between them. Its sidebar lists the folders this
Mac shares, its Thunderbolt ports and the other computers; click a Mac to see
its folders. **Monitoring** shows reads and writes as they happen.

You can close the window: your shares and open folders keep working, and the
menu bar item lists the same computers and folders. Quitting RotorFS leaves your
shares and open folders running too.

**Settings** (⌘,) has four tabs: **General**, **Connections**, **Advanced**
and **Status**. The user guide describes
[the window](docs/USER_GUIDE.md#the-window), the
[menu bar](docs/USER_GUIDE.md#menu-bar) and
[every setting](docs/USER_GUIDE.md#settings), with what each one costs.

## Limitations

- **Editing from two Mac computers.** Two computers that change the same file
  aren't kept in step. Their writes can overwrite each other, and a Mac can keep
  showing an earlier version of a file that another Mac, or the sharing Mac
  itself, just changed. Apps must coordinate conflicting edits themselves.
- **Eject before unplugging.** A write returns before its data reaches the
  disk of the sharing Mac. RotorFS asks the sharing Mac to write a file's data
  to disk when the file is closed. macOS doesn't pass `fsync`, `F_FULLFSYNC` or
  `sync` to RotorFS, so those calls return without waiting for the sharing
  Mac. If that final write fails, the app sees the error on its next use of
  the file, not when it closes it. So eject volumes before you unplug a
  cable.
- **When a connection drops.** The volume stays in Finder, and RotorFS can
  reconnect it over a route that still works. A write in progress at that
  moment fails and can be left partly written, and reconnecting doesn't
  resend it. When a faster route comes back, RotorFS upgrades the
  connection, and apps using the folder wait a few seconds. A file an app
  still has open after it was deleted, or after the other Mac moved or
  replaced it, works only on the connection it was opened on. RotorFS
  doesn't upgrade the connection while such a file is open, and after a
  reconnect or downgrade, the app's next use of the file fails.
  The user guide's section on
  [which route a folder takes](docs/USER_GUIDE.md#which-route-a-folder-takes)
  has the details.
- **After you log in.** Saved connections don't open at login or after a restart; click
  **Connect** to open them. Folders you were sharing are shared again as soon
  as you log in.
- **The `rotorfs` command needs a login at the screen.** The command talks
  to the background service, which runs only while its user is logged in at
  the screen of the Mac, so over SSH the command works only while that user
  is logged in there. The first setup and pairing need someone at the screen
  too, once, and so does turning Finder integration back on after every
  update, because replacing the app turns it off. Ejecting over SSH needs an
  administrator account.
- **File operations.** Apps can create, delete, truncate and atomically
  rename files, and use symbolic links. A RotorFS volume doesn't support hard
  links or changing file permissions. It doesn't show the sockets, named
  pipes or device files in a shared folder, or volumes mounted inside it, and
  another Mac can't delete or replace a folder that still holds one. An
  existing file whose permissions let its owner write it but not read it
  can't be opened for writing from another Mac.
- **A pulled cable.** If a Thunderbolt link goes down
  just as a transfer starts on it, macOS can end RotorFS's background
  service, on either Mac. macOS restarts the service, but the connections it
  held end. The bug is reported to Apple.

## Security

- **Pairing belongs to each macOS user.** Each user on a Mac has their own
  RotorFS identity in the Keychain and their own paired computers. On every
  connection, each Mac checks the other against the identity it recorded
  when they paired, using mutual TLS 1.3. The name, address or network
  interface of a Mac never grants access.
- **Encryption.** TLS 1.3 protects peer control, the channel the computers
  use to pair, list each other's shares and unpair, as well as session setup and
  file data over TCP. File data that moves over RDMA on the Thunderbolt cable
  is not encrypted, and neither are the read and write requests that travel
  with it or the file details a finished write returns. RotorFS relies on the
  direct cable between your computers, so anyone who can tap the cable can
  read that traffic.
- **Sandboxed.** The app, the background service and the file system
  extension run in the App Sandbox, and RotorFS installs no kernel extension,
  privileged helper or root daemon. The `rotorfs` command-line tool is the one
  part outside the App Sandbox, because macOS lets only an unsandboxed process
  eject a volume that another process mounted. It runs only when you run it,
  claims no entitlements, and reaches the background service through a
  listener of its own, which admits only the tool, running as the same user,
  and accepts only its short list of requests: the status, connecting or
  reconnecting a folder, and refreshing a folder list. A connected Mac reaches only what's
  inside the shared folder; the sharing Mac doesn't follow symbolic links out
  of it.
- **What other devices can see.** Before pairing, a Mac on the Thunderbolt
  cable can see the name, model, Thunderbolt port addresses and identity
  fingerprint of this Mac, and the names and access of its shared folders,
  but can't open them. On Ethernet and Wi-Fi, RotorFS announces only a random
  tag, and only while this Mac is paired with another Mac or finishing
  unpairing from one. It also asks every network for other computers that
  run RotorFS, at login and at the other times the privacy policy lists, so
  any device there can tell that this Mac runs it. Each shared folder's port
  is open on every network, and any device that connects can read the
  identity fingerprint of this Mac before RotorFS turns it away. The
  [privacy policy](https://dev7a.github.io/rotorfs/privacy/#announce) lists
  every detail, including the local host name that Bonjour points to.

The [security model](docs/SECURITY.md) describes all of this in full.

## What runs on your Mac

- `RotorFS.app` is the window and the menu bar item. Your shares and
  connections keep running when it's closed or quit.
- `RotorFSAgent` is the background service, which the setup checklist calls
  **Background sharing**. It's a per-user LaunchAgent that macOS lists in
  Login Items. It starts when you log in, keeps running while the screen is
  locked and stops when you log out, so nothing is shared before login. It
  listens on TCP port `19819`, shares each folder on the next free TCP port
  from `19820` to `19999`, and advertises `_rotorfs._tcp` over Bonjour, as the
  [security section](#security) above describes.
- The file system extension, which System Settings lists as RotorFS under
  **File System Extensions**, provides each mounted volume to Finder and every
  other app. It's an FSKit extension, so it runs outside the kernel, in a
  separate process that macOS manages.
- `rotorfs`, in `RotorFS.app/Contents/Helpers`, is the command-line tool. It
  runs only when you run it, and asks the background service of your own user
  to connect a folder, or macOS to eject its volume.

## Update

Keep every Mac on the same release, and update them all before you pair two
computers or connect to a folder. Computers on different releases often
can't pair or open each other's folders, and the error may not mention the
release: pairing can fail with **The Thunderbolt check with the other Mac
failed**, for example. Paired computers stay paired, and your shares and
saved connections carry over.

To update a Mac:

1. In Finder, eject the RotorFS volumes on this Mac, and quit RotorFS.
   Finder can't replace the app while it's open, and replacing it while a
   volume is mounted ejects that volume, which can lose changes not yet sent
   to the other Mac. On a Mac you reach over SSH, eject each volume with
   `rotorfs eject` before you replace the app. If you installed RotorFS with
   Homebrew, `brew upgrade` replaces the app too, so do this step first.
2. Drag the new **RotorFS** onto **Applications**, choose **Replace**, and
   eject the disk image. If you installed RotorFS with Homebrew, run
   `brew upgrade --cask rotorfs` instead.
3. Open RotorFS. macOS turns Finder integration off whenever the app is
   replaced, so **This Mac** shows the setup checklist again. Click **Open
   System Settings…** next to **Finder integration** and turn RotorFS on
   again.

Other computers can keep using the folders this Mac shares while you update
it. RotorFS finishes the update once they eject the folders; the user
guide's section on
[finishing an update](docs/USER_GUIDE.md#finishing-an-update) explains the
wait. To remove RotorFS from a Mac, see
[Uninstall](docs/USER_GUIDE.md#uninstall) in the user guide.

## Troubleshooting

### The other Mac doesn't appear or can't be paired

On each Mac, check that:

- RotorFS shows **Ready**.
- RDMA over Thunderbolt is on ([Install](#install), step 1).
- **RotorFSAgent** is on in **System Settings → Privacy & Security → Local
  Network**.
- Both run the same release.

If **Pair…** is dimmed in the panel for the other Mac, the reason is shown
under it.

### The setup checklist is back and my shared folders aren't listed

**This Mac** shows the checklist whenever a setup item isn't done, for
example after an update. Your folders stay shared meanwhile, and the sidebar
lists them again once you finish the item the checklist shows:

- **Finder integration** or **Background sharing** says **Not allowed
  yet**: turn RotorFS on as in step 4 of [Install](#install).
- **Background sharing** says RotorFS is waiting for Local Network
  permission: click **Open System Settings…** and turn on **RotorFSAgent**
  under **Privacy & Security → Local Network**. The computers find each other
  a few seconds later.
- **Background sharing** shows another message: click **Try Again**, or do
  what the message says.

The user guide lists
[what you can't do until setup is done](docs/USER_GUIDE.md#when-the-checklist-comes-back).

### Finder integration says macOS registered a different copy

macOS is using the Finder integration of another copy of RotorFS, not the
one in Applications. Move every other copy to the Trash, such as one in
Downloads or one built from the source. If the message stays, eject the
RotorFS disk image. RotorFS checks every two seconds, so the message clears
soon after macOS stops listing the other copy. If Finder integration then
needs approval, turn it back on as in step 3 of [Update](#update).

### RotorFS says it's finishing an update

Eject the RotorFS volumes on this Mac, and on the other computers eject the
folders from this Mac. The update then finishes on its own. If it doesn't,
the user guide's section on
[finishing an update](docs/USER_GUIDE.md#finishing-an-update) explains what
to do.

### RotorFS offers to reset itself

RotorFS can't read its saved configuration on this Mac, either because the
file is damaged or because a newer release saved it. If a newer release
saved it, install that release to keep your configuration. Otherwise, check
[what a reset forgets](docs/USER_GUIDE.md#reset-rotorfs) in the user guide,
then click **Reset RotorFS…** under **This Mac** in the sidebar.

### More in the user guide

- [A folder can't use RDMA although the cable is plugged in](docs/USER_GUIDE.md#a-folder-cant-use-rdma-although-the-cable-is-plugged-in):
  another app may be using all the RDMA connections a Thunderbolt port
  allows.
- [A file created on another Mac can't be found](docs/USER_GUIDE.md#a-file-created-on-another-mac-cant-be-found)
- [A name another Mac deleted is still taken](docs/USER_GUIDE.md#a-name-another-mac-deleted-is-still-taken)
- [A folder shows `Stale NFS file handle`](docs/USER_GUIDE.md#a-folder-shows-stale-nfs-file-handle)
- [Copying large files is slow](docs/USER_GUIDE.md#copying-large-files-is-slow):
  use Finder or `ditto`; `cp` and the `rsync` that comes with macOS are much
  slower.

## Documentation

- [Website](https://dev7a.github.io/rotorfs/): getting started, a shorter
  guide and troubleshooting, which **Help → RotorFS Help** and
  **Help → Troubleshooting** open
- [User guide](docs/USER_GUIDE.md): the window, pairing, sharing, settings,
  updates and troubleshooting
- [Command-line tool](docs/COMMAND_LINE_TOOL.md): the `rotorfs` command,
  its exit statuses and how it reaches the background service
- [Security model](docs/SECURITY.md)
- [Thunderbolt connections with IPv6](docs/THUNDERBOLT_IPV6.md)
- [Changelog](CHANGELOG.md)
- [Third-party sources and licenses](docs/PROVENANCE.md)

## Build from source

To build, test, sign or change RotorFS, start with the
[development guide](docs/DEVELOPMENT.md). The
[app design document](docs/DESIGN.md) specifies the app's windows, wording and
states.

## License and acknowledgments

RotorFS is released under the MIT License, Copyright (c) 2026 Alessandro
Bologna / Dev7A; the full text is in [LICENSE](LICENSE). Its FSKit layer
follows the design of [SSHMount](https://github.com/timongentzsch/SSHmount)
but contains no SSHMount code. SSHMount's MIT notice, and the notices for the
Rust crates and standard library in RotorFS's core, are in `ThirdParty/` and
in the app and extension bundles; they're listed in
[Third-party sources and licenses](docs/PROVENANCE.md).

## Trademarks

Apple, Mac, Mac Studio, Mac mini, MacBook, MacBook Pro, macOS, Finder,
FileVault, Keychain, iCloud, iCloud Keychain, Bonjour, Metal, App Store,
Objective-C, RealityKit, Retina, Safari, SF Symbols, Spotlight, Swift,
SwiftUI, WebKit and Xcode are trademarks of Apple Inc., registered in the
U.S. and other countries and regions. Thunderbolt is a trademark of Intel
Corporation or its subsidiaries. RotorFS is an independent project, not
affiliated with or endorsed by Apple or Intel.
