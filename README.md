# RotorFS

Fast shared folders between Macs, over Thunderbolt 5.

RotorFS is a Mac app that mounts a folder from another Mac, the sharing Mac,
on your Mac as a native FSKit volume, and moves the data over RDMA on
Thunderbolt 5. When a large file is already in the
sharing Mac's memory, an app reading it from start to end gets about 8.5 GB/s
over one cable, five times as fast as macOS file sharing on the same
cable. Two cables set up as separate links reach about 17 GB/s. Keep AI
models, datasets and other large files on one Mac and use them in place from
your other Macs: any app reads the volume like a local disk, so nothing has to
be copied first.

You install RotorFS on every Mac you use with it, and each one needs
Thunderbolt 5 and macOS 27.

[Download](https://github.com/dev7a/rotorfs/releases) ·
[Requirements](#requirements) · [Install](#install) ·
[Quick start](#quick-start) · [User guide](docs/USER_GUIDE.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/lab-dark.svg">
  <img src="docs/images/lab-light.svg" width="820" alt="A home lab connected with RotorFS, drawn as glass blocks over a lit floor. A Mac Studio shares its folders and has Thunderbolt storage on a rear port. A Mac mini connects from its rear Thunderbolt 5 port to another of the Mac Studio's rear ports and opens its folders over RDMA, at about 8.5 GB/s. A MacBook Pro connects with two cables, from the Mac Studio's two front Thunderbolt 5 ports to the two on its left side, and opens its folders over both links, at about 17 GB/s.">
</picture>

## Why RotorFS

Model weights and datasets run to tens or hundreds of gigabytes. Copying them
to every Mac in a lab costs disk space on each one, and the copying takes
time. Network file sharing avoids the copies, but for a single reader it runs
at a fraction of the speed, as [Performance](#performance) shows. RotorFS
makes another Mac's folder fast enough to work from directly.

- **Fast.** RDMA moves file data straight between the two Macs' memory, and
  extra cables add speed, most of all to reads; see
  [Requirements](#requirements) for the port setup.
- **Any app.** The folder shows up in Finder like a disk, so apps read and
  write it through the usual file APIs, with no plug-in or SDK.
  [Limitations](#limitations) lists the exceptions.
- **Simple pairing.** You pair two Macs once, over a Thunderbolt cable, by
  checking that both screens show the same code. There are no accounts,
  passwords or server to set up.
- **Off the cable, too.** Once two Macs are paired, they can also connect
  over Ethernet or Wi-Fi, through mutually authenticated TLS 1.3.

## Performance

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/performance-dark.svg">
  <img src="docs/images/performance-light.svg" width="820" alt="Bar chart of sequential read throughput from another Mac, in GB/s, for a file in the sharing Mac's memory. 1 stream: RotorFS 17.1 over two cables and 8.6 over one, SMB 1.7, NFS 0.8. 4 streams: RotorFS 15.9 over two cables and 9.1 over one, SMB 6.0, NFS 2.6.">
</picture>

Sequential reads of about 50 GB from a file in the sharing Mac's memory, in
GB/s:

| | 1 stream | 4 streams |
|---|---:|---:|
| **RotorFS, two cables** | **17.1** | **15.9** |
| **RotorFS, one cable** | **8.6** | **9.1** |
| SMB (macOS file sharing), one cable | 1.7 | 6.0 |
| NFS v3 over TCP, one cable | 0.8 | 2.6 |

RotorFS's lead is widest with one stream; with four streams at once, SMB
closes part of the gap.

The **Monitoring** view shows reads and writes as they happen. Here, over two
cables, the MacBook Pro reads a 50 GB model file from the Mac Studio's `hub`
folder while it writes into the Mac Studio's `Downloads` folder:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/monitoring-dark.png">
  <img src="docs/images/monitoring-light.png" width="820" alt="RotorFS's Monitoring view during a two-cable read and write. The read gauge shows about 17 GB/s and the write gauge about 6.7 to 6.9 GB/s; the one-minute chart holds both near those rates; the MacBook Pro's row shows about 1 TB read and 395 GB written in the last minute; and a table lists Downloads, read and write, and hub, read only, both in use by the MacBook Pro over Thunderbolt.">
</picture>

- The file was already in the sharing Mac's memory, as a file is when
  something read it recently. A file the sharing Mac has to read from its disk
  can't come faster than that disk, so how fast it reads depends on the disk
  more than on the connection.
- **1 stream** reads the file from start to end; **4 streams** each read a
  quarter of it at once. Measured with `fio` in 8 MiB blocks, bypassing your
  Mac's cache (`F_NOCACHE`).
- SMB ran on one cable with multichannel off, since parallel cables on the
  default Thunderbolt Bridge would form a network loop. NFS used 1 MiB reads
  and writes; Finder's default of 32 KiB was slower still.
- A MacBook Pro with M5 Max read from a Mac Studio with M3 Ultra, both on
  macOS 27.2, over Thunderbolt 5.

Sequential writes to another Mac, 40 GiB in total, in GB/s:

| | 1 stream | 4 streams |
|---|---:|---:|
| **RotorFS, two cables** | **6.0** | **6.5** |
| SMB (macOS file sharing), one cable | 0.9 | 1.0 |
| NFS v3 over TCP, one cable | 1.8 | 3.2 |

The writes went to the sharing Mac's internal SSD, which writes 6.5 GB/s
locally, so RotorFS wrote as fast as that disk allows. The runs used the same
`fio` settings, are timed until the last file closes, and with 4 streams write
four 10 GiB files at once.

Writing the other way, into the MacBook Pro's SSD, which writes up to 12 GB/s
locally, RotorFS wrote about 7.4 GB/s over one cable. Over two cables, 4
streams reached 9.3 GB/s and 1 stream about 8 GB/s, so extra cables help
writes less than reads.

## How it works

On each Mac, RotorFS has three parts: the app; a background service that
shares folders, keeps connections open, finds other Macs and handles
pairing; and a file system extension that macOS runs for each mounted
folder.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/map-dark.png">
  <img src="docs/images/map-light.png" width="820" alt="The RotorFS window showing the Map, with each Mac drawn as its model. The Mac Studio shares its Downloads folder, read and write, and hub, read only; the MacBook Pro shares its own Downloads, which is open on the Mac Studio. The Thunderbolt connection between them uses two links and carries about 17 GB/s one way and 6.7 GB/s the other while the MacBook Pro reads from hub and writes into the Mac Studio's Downloads.">
</picture>

When your Mac mounts a folder from the sharing Mac, the extension reads and
writes it over RDMA on the Thunderbolt cable, or on up to four cables at once,
skipping the TCP/IP network stack that macOS file sharing goes through. If no
RDMA link answers, RotorFS uses TCP, on the cable or over Ethernet or Wi-Fi;
[Security](#security) says what's encrypted on each route. RotorFS picks the
route when you connect, trying the cable first, and
[Limitations](#limitations) explains what happens if that route goes away.

Apps can list folders, read file information and free space, create, delete,
truncate and atomically rename files, and use symbolic links. A file that's
still open in an app keeps working after it's deleted, as long as the folder
doesn't reconnect and RotorFS doesn't upgrade or downgrade its connection
while the file is open.

The name stands for RDMA Over Thunderbolt Or Roam.

## Requirements

Every Mac needs macOS 27 and RDMA over Thunderbolt, which requires
Thunderbolt 5. These Macs have it:

| Mac | Chips with Thunderbolt 5 |
|---|---|
| Mac Studio | M3 Ultra, M4 Max or a later chip |
| Mac mini | M4 Pro or a later Pro chip |
| MacBook Pro | M4 Pro, M4 Max or a later Pro or Max chip |

A Mac with Thunderbolt 4 can't use RDMA over Thunderbolt, so it can't pair
with another Mac, and without pairing it can't connect over Ethernet or Wi-Fi
either.

- **A Thunderbolt cable between two Macs the first time they pair.** Pairing
  runs over RDMA on the cable, so RotorFS can confirm, once, that the Mac at
  the other end really holds the identity it presents. After that, the two
  Macs can also connect over Ethernet or Wi-Fi.
- **Someone logged in on the sharing Mac.** RotorFS shares a folder only
  while the macOS user who shared it is logged in; see
  [What runs on your Mac](#what-runs-on-your-mac).
- **Standalone ports for more than one cable.** One cable works with the
  Thunderbolt Bridge that macOS sets up by default. Two to four cables between
  the same two Macs need standalone ports outside the bridge, because parallel
  cables on a bridge form a network loop. RotorFS doesn't change network
  settings itself: use [RDMALink](https://github.com/dev7a/rdmalink), a
  separate app, to set up each Mac, and see
  [Thunderbolt connections with IPv6](docs/THUNDERBOLT_IPV6.md) for how the
  setup works and how to check it.

## Install

Install the same release on every Mac.

1. **Turn on RDMA over Thunderbolt.** On each Mac, open **System Settings →
   Privacy & Security → Developer Tools**, turn on **RDMA over Thunderbolt**,
   and restart. Apple's
   [TN3205: Low-latency communication with RDMA over Thunderbolt](https://developer.apple.com/documentation/technotes/tn3205-low-latency-communication-with-rdma-over-thunderbolt)
   explains the feature, including how to turn it on from macOS Recovery with
   `rdma_ctl enable`.
2. **Download and install.** Download the latest disk image from
   [GitHub Releases](https://github.com/dev7a/rotorfs/releases), open it, drag
   **RotorFS** onto **Applications**, and eject the disk image.
3. **Open RotorFS from Applications.** RotorFS runs only from
   `/Applications/RotorFS.app`; if you open a copy from anywhere else, RotorFS
   asks you to move it to Applications.
4. **Finish setup.** The first time, the **This Mac** card opens with
   **Welcome to RotorFS** above a checklist, and each item says what it's for
   until it's done. Work through the checklist, where **Identity** completes
   on its own, and answer the macOS prompt about your local network:
   - **Finder integration:** click **Open System Settings…** and turn RotorFS
     on in **General → Login Items & Extensions → File System Extensions**.
     Until you do, this Mac can't open folders from other Macs.
   - **Background sharing:** if it needs approval, click its **Open System
     Settings…** button and allow RotorFS in Login Items, so sharing keeps
     running after you close the window.
   - **Local network:** when macOS asks whether RotorFS may find devices on
     your local network, click **Allow**. Without that permission, the Macs
     can't find or connect to each other. If you dismissed the prompt, turn
     RotorFS on in **System Settings → Privacy & Security → Local Network**.

   You'll see **Ready** on the card when setup is done.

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

The first command checks the disk image against its published checksum, and
the second asks Gatekeeper to assess its signature and notarization. Each
release also carries a receipt, `release.json`, that names the commit and tag
it was built from, as
[Verifying a release](script/release/README.md#verifying-a-release)
describes. Betas are listed as pre-releases;
[Cutting a beta](script/release/README.md#cutting-a-beta) gives their disk
image names.

</details>

## Quick start

Connect the two Macs with a Thunderbolt cable, open RotorFS on both, and wait
until each shows **Ready**. In these steps, the **sharing Mac** has the folder
and **your Mac** opens it.

1. On the sharing Mac, click **Share Folder…** in the RotorFS window's
   toolbar and pick a folder. Choose **Read Only** or **Read & Write**, then
   click **Share**.
2. Each Mac shows a card for the other Mac, with a six-character pairing code.
   Check that both screens show the same code. If they don't, the Mac on the
   cable isn't the one you expect, so don't pair with it.
3. On your Mac, click **Pair…** on the sharing Mac's card, then click
   **Pair**.
4. On the sharing Mac, a request to pair appears with the same code. Check
   it, then click **Pair**.
5. Back on your Mac, click **Connect** next to one of the sharing Mac's
   folders. RotorFS mounts it and opens it in Finder. When that Mac shares
   several folders, **Connect All** opens all of them.

From now on, either Mac can open any folder the other shares, including
folders it shares later, over the cable or over Ethernet or Wi-Fi. If the
sharing Mac declines, or nobody answers within five minutes, click
**Try Again** on your Mac. [Pair two Macs](docs/USER_GUIDE.md#pair-two-macs)
explains the other choices, such as **Later**, and what to do if the codes
don't match.

## Everyday use

### Disconnect and reconnect

To disconnect, eject the volume in Finder as you would an external disk,
before you unplug the cable or shut down either Mac. RotorFS remembers the
folder, so you can click **Connect** to open it again later. If Finder can't
eject the volume, it names the app that still has a file open.

If a connection drops, for example because the cable was unplugged, the
volume stays in Finder and RotorFS reconnects it by itself over whichever
route works now, such as Wi-Fi once the cable is out, trying for up to an
hour. When you plug the cable back in, RotorFS upgrades the folder's
connection to the cable again a few seconds later, without an eject. With
**Reconnect folders automatically** or **Upgrade connections automatically**
turned off in **Settings → Connections**, click **Reconnect** or **Use Faster
Link** on the folder's row instead. If RotorFS doesn't offer **Reconnect**,
eject the volume if it's still in Finder, then click **Connect**.
The user guide explains
[when a connection is interrupted](docs/USER_GUIDE.md#when-a-connection-is-interrupted)
and [which route a folder takes](docs/USER_GUIDE.md#which-route-a-folder-takes).

### Share from Finder

To share a folder you're looking at in Finder, drag it onto the RotorFS
window or onto RotorFS's icon in the Dock, or Control-click it and choose
**Services → Share with RotorFS…**. Then pick **Read Only** or
**Read & Write** and click **Share**. This works for one folder at a time,
and not for a file, package, alias or symbolic link. If the item is missing
from the Services menu, turn it on in **System Settings → Keyboard → Keyboard
Shortcuts → Services**.

### Stop sharing or remove a share

To stop sharing a folder for a while, turn off its switch on the **This Mac**
card. To remove the share, click the **…** button next to the folder and
choose **Remove Share…**, then confirm; the folder and its files stay where
they are. Either way, Macs that have the folder open are disconnected. While
another Mac has the folder open, its row says so, for example **MacBook Pro
is using it.**, and RotorFS asks before it stops or removes the share.
[Share folders](docs/USER_GUIDE.md#share-folders) explains access, which is
set per share and applies to every paired Mac.

### Unpair a Mac

To unpair a Mac, click the info button on its card, then click **Unpair…**
and confirm. The connections between the two Macs end and both Macs forget
their saved connections to each other's folders, but no folder or file is
deleted, and a volume that's still in Finder stays until you eject it. If
the other Mac is offline, RotorFS tells it later. To use that Mac's folders
again, pair the two Macs over the cable.

### Window, menu bar and Settings

The window has two views, **Map** and **Monitoring**, which the control in
the middle of the toolbar switches between. Click a folder or a Mac on the
Map to select it; the **Folder** and **Mac** menus then have the commands
for it, and each folder's **…** button has them too.

You can close the window: your shares and open folders keep working, and
the menu bar item lists the same Macs and folders. Quitting RotorFS leaves
them on too, and the first time you quit while a folder is shared or open,
an alert says so.

**Settings** (⌘,) has four tabs. **General** has switches for opening at
login, the menu bar item and notifications. **Connections** has **Reconnect
folders automatically** and **Upgrade connections automatically**, which
reconnect a folder whose connection drops and upgrade its connection to a
faster link when one comes up, and **Use multiple Thunderbolt links**.
**Advanced** has four switches that use extra processor cores for speed and
help your Mac keep up with files that another Mac creates or removes.
**Status** shows the setup checklist and the build that's running. All the
switches but **Open at login** are on by default, **Recheck missing items
from other Macs** from macOS 27.2. The
[settings tables](docs/USER_GUIDE.md#settings) say what each one does and
costs.

## Limitations

- **Simultaneous edits.** Two Macs that change the same file aren't kept in
  step: their writes can overwrite each other, and a Mac can keep showing an
  earlier version of a file that another Mac, or the sharing Mac itself, just
  changed. Apps must coordinate conflicting edits themselves.
- **Unsent writes.** A write returns before its data reaches the sharing
  Mac's disk. RotorFS asks the sharing Mac to write a file's data to disk when
  the file is closed, but macOS doesn't pass `fsync`, `F_FULLFSYNC` or `sync`
  to RotorFS, so those calls return without waiting for the sharing Mac. If
  that final write fails, the close can't tell the app; the app sees the error
  on its next operation on the file. That's why
  [Disconnect and reconnect](#disconnect-and-reconnect) says to eject volumes
  before a cable comes out.
- **One route at a time.** A folder uses one route at a time. If that route
  goes away while the volume is still in Finder, RotorFS can reconnect the
  folder over a route that works, by itself or when you click **Reconnect**, as
  [When a connection is interrupted](docs/USER_GUIDE.md#when-a-connection-is-interrupted)
  explains. A write in progress when the route goes away fails and can be
  left partly written, and reconnecting doesn't resend it. When a faster
  route appears while a folder is open, RotorFS upgrades the folder's
  connection to it, and apps using the folder wait a few seconds meanwhile,
  unless you turned off **Upgrade connections automatically**; then RotorFS
  upgrades the connection when you click **Use Faster Link**. A file an app
  has open after it was deleted, or after the other Mac moved or replaced it,
  works only over the connection it was opened on: RotorFS doesn't upgrade a
  folder's connection while such a file is open, and if the folder
  reconnects, or RotorFS downgrades the folder's connection after a cable
  loses its link, the app's next use of the file fails. RotorFS also doesn't
  upgrade a folder's connection while an app has a file open that couldn't be
  opened the same way again, because the other Mac changed the file or a
  folder it's in. An extra Thunderbolt cable joins an open folder only if
  **Use multiple Thunderbolt links** was on when the folder opened and still
  is; if the folder opened with it off, eject the folder in Finder and click
  **Connect** with it on.
- **Login.** Saved connections don't open at login or after a restart; click
  **Connect** to open them. Folders you were sharing are shared again as soon
  as you log in.
- **File operations.** A RotorFS volume doesn't support hard links or
  changing file permissions. It doesn't show the sockets, named pipes or
  device files in a shared folder, or volumes mounted inside it, and
  another Mac can't delete or replace a folder that still holds one. An
  existing file whose permissions let its owner write it but not read it
  can't be opened for writing from another Mac.
- **A macOS fault when a cable is pulled.** If a Thunderbolt link goes down
  just as a transfer starts on it, for example because its cable is pulled,
  macOS can end the RotorFS process that started the transfer; the bug is
  reported to Apple. If that process is the file system extension on your
  Mac, the volume disappears as if you had ejected it. If it's the background
  service, on either Mac, macOS restarts the service, and the connections it
  held end.

## Security

- **Pairing belongs to each macOS user.** Each user on a Mac has their own
  RotorFS identity in the Keychain and their own paired Macs. A Mac's name,
  address or network interface never grants access: on every connection, each
  Mac checks the other against the identity it recorded when they paired,
  using mutual TLS 1.3.
- **Encryption.** TLS 1.3 protects peer control, session setup and file data
  over TCP. Peer control is the channel the Macs use to pair, list each
  other's shares and unpair. File data that moves over RDMA on the
  Thunderbolt cable is not encrypted, and neither are the read and write
  requests that travel with it: RotorFS relies on the direct cable between
  your Macs, so someone who can observe the cable can read that traffic.
- **Confinement.** The app, the background service and the file system
  extension run in the App Sandbox, and RotorFS installs no privileged helper
  or root daemon. A connected Mac reaches only what's inside the shared
  folder; the sharing Mac doesn't follow symbolic links out of it.
- **What other devices can see.** Before two Macs are paired, either one
  can see the other's name and the names and access of its shared folders
  over the Thunderbolt cable, but can't open them. So that Macs can pair, each
  Mac announces its computer name, identity fingerprint, model identifier,
  such as `Mac15,14`, which also tells its chip family, and the hardware
  addresses of its Thunderbolt ports over
  Bonjour on its Thunderbolt connections, unencrypted, and those
  announcements stay on the cable. On Ethernet and Wi-Fi, a Mac announces
  itself only while it is paired with another Mac, or is finishing unpairing
  from one (at most 24 hours). That announcement carries no computer name or
  fingerprint in its own fields, only a random tag that its paired Macs can
  recognize, but like every Bonjour announcement it points to the Mac's local
  host name, such as `Example-Mac.local`, which macOS makes from the computer
  name unless you change it. And while a folder is shared, its port is open on
  every network and presents this Mac's certificate, and with it the identity
  fingerprint, to any device that connects, before RotorFS turns away one it
  isn't paired with.

The [security model](docs/SECURITY.md) describes all of this in full.

## What runs on your Mac

- `RotorFS.app` is the window and the menu bar item. Your shares and
  connections keep running when it's closed or quit.
- `RotorFSAgent` is the background service: a per-user LaunchAgent that macOS
  lists in Login Items, and that the setup checklist calls **Background
  sharing**. It listens on TCP port `19819` and advertises `_rotorfs._tcp`
  over Bonjour, on Ethernet and Wi-Fi only while this Mac is paired with
  another Mac, or is finishing unpairing from one (at most 24 hours). It
  shares each folder on its own TCP port, the next free one from `19820` up
  to `19999`.
- The file system extension, which System Settings lists as RotorFS under
  **File System Extensions**, provides each mounted volume to Finder and every
  other app, in a separate process that macOS manages.

The background service starts when you log in, keeps running while the
screen is locked and stops when you log out, so nothing is shared before
login.

## Update

Keep every Mac on the same release: Macs on different releases can't always
connect, and RotorFS then shows the other Mac as unreachable or as needing a
compatible version. Your shares, saved connections and paired Macs carry
over, and RotorFS migrates them if a release changes how they're stored.

To update a Mac:

1. Eject this Mac's RotorFS volumes in Finder and quit RotorFS. Finder can't
   replace the app while it's open, and replacing it while a volume is
   mounted ejects that volume, which can lose changes not yet sent to the
   other Mac.
2. Drag the new **RotorFS** onto **Applications**, choose **Replace**, and
   eject the disk image.
3. Open RotorFS. macOS turns Finder integration off whenever the app is
   replaced, so click **Open System Settings…** next to **Finder
   integration** and turn RotorFS on again.

Other Macs can keep using this Mac's folders while you update it, and RotorFS
finishes the update once those Macs eject the folders;
[Finishing an update](docs/USER_GUIDE.md#finishing-an-update) explains the
wait.

To remove RotorFS from a Mac, see [Uninstall](docs/USER_GUIDE.md#uninstall).

## Troubleshooting

### The other Mac doesn't appear or can't be paired

On both Macs, check that:

- RotorFS shows **Ready**.
- RDMA over Thunderbolt is on ([Install](#install), step 1).
- RotorFS is allowed under **System Settings → Privacy & Security → Local
  Network**.
- Both run the same release.

If **Pair…** is dimmed on the other Mac's card, the reason is shown under
it.

### Finder integration is off after an update

That's expected: macOS turns it off whenever the app is replaced. Turn it
back on as in step 3 of [Update](#update).

### Finder integration says macOS registered a different copy

macOS is using the Finder integration of another copy of RotorFS, not the
one in Applications. Remove the other copies:

- If the RotorFS disk image is still mounted, eject it.
- If another copy is somewhere else, such as Downloads, move it to the Trash.

RotorFS checks again every two seconds while it's open, so the message
clears once macOS stops listing the other copy. If Finder integration then
needs approval, turn it back on as in step 3 of [Update](#update).

### RotorFS says it's finishing an update

Eject this Mac's RotorFS volumes, and on the other Macs eject this Mac's
folders; updating RotorFS on those Macs starts with that step anyway. The
update then finishes on its own, and
[Finishing an update](docs/USER_GUIDE.md#finishing-an-update) explains what
to do if it doesn't.

### RotorFS offers to reset itself

This means RotorFS can't read its saved configuration on this Mac, either
because the file is damaged or because a newer release saved it. If a newer
release saved it, install that release to keep your configuration.
Otherwise, check what a reset forgets in
[Reset RotorFS](docs/USER_GUIDE.md#reset-rotorfs), then click
**Reset RotorFS…** on the **This Mac** card.

### A file created on another Mac can't be found

If an app on your Mac looked for a file before another Mac created it, macOS
can keep reporting `No such file or directory` for that name. With **Recheck
missing items from other Macs** turned on in **Settings → Advanced**, as it
is by default from macOS 27.2, the file turns up within seconds, except at
the top level of the shared folder. At the top level, or with the setting
off, eject the volume and click **Connect**. The
[user guide](docs/USER_GUIDE.md#a-file-created-on-another-mac-cant-be-found)
has the details.

### A name another Mac deleted is still taken

If the sharing Mac deletes, moves or replaces a file or folder your Mac has
seen, making a new folder or alias with that name can fail with
`File exists`. With **Watch for items other Macs remove** turned on in
**Settings → Advanced**, as it is by default, RotorFS has macOS forget the
old item within about 5 seconds, unless an app on your Mac still has it
open. The
[user guide](docs/USER_GUIDE.md#a-name-another-mac-deleted-is-still-taken)
has the details.

### A folder shows `Stale NFS file handle`

If the sharing Mac deletes a folder and makes a new one with the same name,
macOS on your Mac still remembers the old folder. With **Watch for items
other Macs remove** on, RotorFS has macOS forget it within about 5 seconds;
otherwise the first app that lists it or opens something in it gets
`No such file or directory` once, RotorFS then has macOS forget the old
folder, and the next try finds the new one. If an app
keeps getting `Stale NFS file handle` for the folder, eject the volume and
click **Connect**. The
[user guide](docs/USER_GUIDE.md#a-folder-shows-stale-nfs-file-handle) has the
details.

### Copying large files is slow

A copy runs no faster than the slower of two disks: the sharing Mac's, for
files that aren't in its memory, and the one you copy to. `cp` is much
slower on any volume a file system extension provides, because it copies
without the file cache, one piece at a time; the `rsync` that comes with
macOS is slower still. Use Finder or `ditto` for large files. The
[user guide](docs/USER_GUIDE.md#copying-large-files-is-slow) has the numbers.

## Documentation

- [User guide](docs/USER_GUIDE.md): the window, pairing, sharing, settings,
  updates and troubleshooting
- [Security model](docs/SECURITY.md)
- [Thunderbolt connections with IPv6](docs/THUNDERBOLT_IPV6.md)
- [Changelog](CHANGELOG.md)
- [Third-party sources and licenses](docs/PROVENANCE.md)

## Build from source

To build, test, sign or change RotorFS, start with the
[development guide](docs/DEVELOPMENT.md). The [app design](docs/DESIGN.md)
specifies the app's windows, wording and states.

## License and acknowledgments

RotorFS is released under the MIT License, Copyright (c) 2026 Alessandro
Bologna / Dev7A; [LICENSE](LICENSE) has the full text. Its FSKit layer
follows the design of [SSHMount](https://github.com/timongentzsch/SSHmount)
but contains no SSHMount code. SSHMount's MIT notice, and the notices for the
Rust crates and standard library in RotorFS's core, are in `ThirdParty/` and
in the app and extension bundles;
[Third-party sources and licenses](docs/PROVENANCE.md) lists them.
