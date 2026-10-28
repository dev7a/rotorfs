# Changelog

What changed in each RotorFS release, newest first. A release is cut from a
signed `vX.Y.Z` tag, and its notes are that version's section here. A beta is
cut from a signed `vX.Y.Z-beta.N` tag, and its notes are the Unreleased
section. See [script/release/README.md](script/release/README.md).

## Unreleased

The first public version of RotorFS. RotorFS is a Mac app that opens a folder
from another Mac as a native FSKit volume and moves its data over RDMA on
Thunderbolt 5. When a large file is already in the sharing Mac's memory, an
app reading it from start to end gets about 8 GB/s over one cable and about
16 GB/s over two. Over Ethernet, Wi-Fi, or a cable without an RDMA route,
RotorFS uses TCP with TLS 1.3. Every Mac needs macOS 27 and Thunderbolt 5.

- Share a folder with **Share Folder…**, or in Finder with
  **Services → Share with RotorFS…**. Each share is **Read Only** or
  **Read & Write** for every Mac this Mac trusts. Changing a share's access
  disconnects only the Macs using that share.
- Pair two Macs once, over a Thunderbolt cable. Both Macs show the same
  six-character pairing code, and nothing is trusted until the person at each
  Mac clicks **Trust**. Pairing needs RDMA over Thunderbolt on both Macs: turn
  it on in **System Settings → Privacy & Security → Developer Tools**, then
  restart the Mac.
- One trust covers every folder either Mac shares, now or later, between the
  macOS users who paired. Once two Macs trust each other, they can also
  connect over Ethernet or Wi-Fi. **Remove Trust…**, in a Mac's details, ends
  the trust on both Macs and deletes no folder or file.
- Open a trusted Mac's folder with **Connect**. Apps can list folders, read
  file information and free space, read and write, create, delete, truncate
  and atomically rename files, and use symbolic links. A file that's still
  open keeps working after it's deleted.
- **Connect** tries the RDMA routes on the Thunderbolt cable first. If none
  answers, it tries the TCP routes at once, preferring the cable, then wired
  Ethernet, then Wi-Fi. A folder keeps the route it opened with.
- Eject a volume in Finder to disconnect it. RotorFS keeps the saved
  connection for the next **Connect**. If a connection loses its route, the
  volume stays in Finder, and **Reconnect** can bring the same volume back
  over a route that works now, for example over Wi-Fi once the cable is out.
- Read and write over two to four Thunderbolt cables between the same two
  Macs, each on a standalone port outside Thunderbolt Bridge. Reads gain the
  most. [RDMALink](https://github.com/dev7a/rdmalink) sets up the ports.
- **Settings → General** has switches for opening at login, the menu bar item
  and notifications, and four Advanced switches, all on by default: **Use
  multiple Thunderbolt links**, **Use extra processor cores for shared
  folders**, **Use an extra processor core for small reads** and **Recheck
  missing items from other Macs**, which needs macOS 27.2 or later. The
  [user guide](https://github.com/dev7a/rotorfs/blob/main/docs/USER_GUIDE.md#settings)
  says what each one does and costs.
- RotorFS has one window, with Map, Network and Monitoring pages, and a menu
  bar item. With notifications on, it tells you when another Mac asks to trust
  this one or a connection is interrupted.
- Each macOS user has their own P-256 identity in the Keychain. Every
  connection checks the other Mac's pinned identity with mutual TLS 1.3, and
  pairing adds a proof over RDMA on the cable. A Mac's name or address never
  grants access.
- The app, the background service and the file system extension run in the
  App Sandbox, and nothing runs as root. A connected Mac reaches only what is
  inside the shared folder.
- On the Thunderbolt cable, each Mac announces its name, identity
  fingerprint, model and Thunderbolt hardware addresses, so that Macs can
  pair. On Ethernet and Wi-Fi, a Mac announces itself only while it trusts
  another Mac, or for at most 24 hours while it finishes removing one, and
  then only with a random tag that its trusted Macs recognize.
- RotorFS sends nothing to its developer or to any server: no analytics, no
  crash reports and no update checks. It logs only to the macOS log, where
  the names of Macs, folders and files show as `<private>`.
- A per-user background service shares folders and keeps connections open
  from login to logout, also while the window is closed. Saved connections
  never open on their own.
- Install by dragging RotorFS from the disk image onto Applications, then
  work through the setup checklist on the **This Mac** card. Releases are
  signed with Developer ID and notarized, and each one comes with a
  `SHA256SUMS` file and a `release.json` receipt.
- To update, eject this Mac's RotorFS volumes, quit RotorFS and replace it
  in Applications. Other Macs can keep using this Mac's folders meanwhile,
  and the update finishes once they eject them. Shares, saved connections and
  trusts carry over. Moving RotorFS to the Trash stops its sharing within
  about ten seconds.
- If RotorFS can't read its configuration, it offers **Reset RotorFS…**,
  which forgets this Mac's shares, saved connections and trusts, and keeps
  your folders, their files, your identity and your preferences.

Known limitations:

- File data that moves over RDMA on the Thunderbolt cable is not encrypted,
  and neither are the read and write requests that travel with it.
- Two Macs that change the same file aren't kept in step. Apps must
  coordinate conflicting edits themselves.
- A write returns before its data reaches the sharing Mac's disk. RotorFS
  saves a file's data there when the file closes, but `fsync`, `F_FULLFSYNC`
  and `sync` don't wait for it. Eject volumes before you unplug a cable or
  shut down a Mac.
- A folder doesn't move to another route or reconnect on its own, and a write
  in progress when its route goes away fails.
- A RotorFS volume doesn't support hard links or changes to file permissions.
  It doesn't show the sockets, named pipes or device files in a shared
  folder, or volumes mounted inside it, and another Mac can't delete or
  replace a folder that still holds one.
- An existing file whose permissions let its owner write it but not read it
  can't be opened for writing from another Mac.
- If a Thunderbolt link goes down just as a transfer starts on it, macOS can
  end the RotorFS process that started the transfer. The fault is in macOS
  and has been reported to Apple.
