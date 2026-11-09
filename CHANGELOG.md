# Changelog

What changed in each RotorFS release, newest first. A release is cut from a
signed `vX.Y.Z` tag, and its notes are that version's section here. A beta is
cut from a signed `vX.Y.Z-beta.N` tag, and its notes are the Unreleased
section. See [script/release/README.md](script/release/README.md).

## Unreleased

The first public version of RotorFS. RotorFS is a Mac app that opens a folder
from another Mac as a native FSKit volume and moves its data over RDMA on
Thunderbolt 5. When a large file is already in the sharing Mac's memory, an
app reading it from start to end gets about 8.5 GB/s over one cable and
about 17 GB/s over two. Over Ethernet, Wi-Fi, or a cable without an RDMA
route, RotorFS uses TCP with TLS 1.3. Every Mac needs macOS 27 and
Thunderbolt 5.

- Share a folder with **Share Folder…**, in the window's toolbar or the menu
  bar, or in Finder with **Services → Share with RotorFS…**. Each share is
  **Read Only** or **Read & Write** for every Mac this Mac trusts. Changing a
  share's access disconnects only the Macs using that share.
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
  open keeps working after it's deleted, as long as the folder doesn't
  reconnect and RotorFS doesn't upgrade or downgrade its connection while the
  file is open.
- **Connect** tries the RDMA routes on the Thunderbolt cable first. If none
  answers, it tries the TCP routes at once, preferring the cable, then wired
  Ethernet, then Wi-Fi.
- When a faster link comes up while a folder is open, such as the cable
  coming back, another Thunderbolt cable, or Ethernet for a folder on Wi-Fi,
  RotorFS upgrades the folder's connection to it a few seconds later,
  without ejecting the folder. It finishes what the folder was doing on the
  old link and holds what apps ask of it while the new one comes up, so apps
  wait a few seconds rather than getting an error. The folder's row says
  **Upgrading the connection…** meanwhile. To upgrade connections only when
  you click **Use Faster Link** on the folder's row, turn off **Upgrade
  connections automatically** in **Settings → General**.
- Eject a volume in Finder to disconnect it. RotorFS keeps the saved
  connection for the next **Connect**.
- If a connection loses its route, the volume stays in Finder, and RotorFS
  reconnects the same volume by itself over a route that works now, for
  example over Wi-Fi once the cable is out. It tries within seconds, then
  less often for an hour, and again whenever a cable or network comes back,
  and the folder's row says **Reconnecting…** meanwhile. The notification
  waits for the first attempt, so a connection that comes back within
  seconds shows none. To reconnect only when you click **Reconnect**, turn
  off **Reconnect folders automatically** in **Settings → General**. If the
  other Mac can't give the folder back the way it was opened, for example
  read-only where it was read and write, RotorFS asks you to eject it in
  Finder and connect again.
- Read and write over two to four Thunderbolt cables between the same two
  Macs, each on a standalone port outside Thunderbolt Bridge. Reads gain the
  most. If one of the cables loses its link, RotorFS downgrades the folder's
  connection to the cables still up at once, without a notification, and
  runs the reads in flight again there, so apps wait a few seconds rather
  than getting an error. When the cable comes back, RotorFS upgrades the
  connection again, as for any faster link.
  [RDMALink](https://github.com/dev7a/rdmalink) sets up the ports.
- RotorFS saves processor time on both Macs during large transfers over
  RDMA. While a read's data crosses the cable, RotorFS sleeps until shortly
  before it can have arrived rather than checking for it without pause.
  Thunderbolt checks every frame on the cable, so RotorFS checks every
  message's header, every small message and the contents of about one large
  message in 64, a sample that moves across every buffer and so catches a
  fault that repeats. Over TCP, RotorFS checks every byte.
- When a file's data has to come from the sharing Mac's disk, the sharing
  Mac asks the disk for the data of each read over RDMA ahead of time, for a
  folder on an APFS volume, so a fast disk or RAID has enough requests
  waiting to run at its full speed.
- **Settings → General** has switches for opening at login, the menu bar item
  and notifications. Two more, **Reconnect folders automatically** and
  **Upgrade connections automatically**, are on by default, and so are the
  five Advanced switches: **Use multiple Thunderbolt links**, **Use extra
  processor cores for shared folders**, **Use an extra processor core for
  small reads**, **Recheck missing items from other Macs**, which needs
  macOS 27.2 or later, and **Watch for items other Macs remove**, with which
  your Mac forgets a file or folder within about 5 seconds of another Mac
  deleting, moving or replacing it. The
  [user guide](https://github.com/dev7a/rotorfs/blob/main/docs/USER_GUIDE.md#settings)
  says what each one does and costs.
- RotorFS has one window, with Map, Network and Monitoring pages, and a menu
  bar item. The window can go full screen, and hides its sidebar when it's
  too narrow for the sidebar and the page. Rates and sizes follow your
  region's number format, and VoiceOver reads a pairing code character by
  character. The window shows each Mac in the picture Finder uses for its
  model, or as a generic Mac when this Mac's macOS doesn't know the model,
  and the menu bar item shows a symbol for each kind of Mac. With
  notifications on, RotorFS tells you when another Mac asks to trust this one
  or a connection is interrupted, and clicking a notification opens the copy
  of RotorFS in Applications.
- Each macOS user has their own P-256 identity in the Keychain. Every
  connection checks the other Mac's pinned identity with mutual TLS 1.3, and
  pairing adds a proof over RDMA on the cable. A Mac's name or address never
  grants access.
- The app, the background service and the file system extension run in the
  App Sandbox, and nothing runs as root. A connected Mac reaches only what is
  inside the shared folder.
- On the Thunderbolt cable, each Mac announces its name, identity
  fingerprint, model identifier, such as `Mac15,14`, and Thunderbolt hardware
  addresses, so that Macs can pair. The model identifier also tells the Mac's
  chip family. On Ethernet and Wi-Fi, a Mac announces itself only while it
  trusts another Mac, or for at most 24 hours while it finishes removing one,
  and then only with a random tag that its trusted Macs recognize.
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
- A write in progress when a folder's route goes away fails and can be left
  partly written, and reconnecting doesn't resend it.
- A file an app has open after it was deleted, or after the other Mac moved
  or replaced it, works only over the connection it was opened on: RotorFS
  doesn't upgrade the folder's connection while such a file is open, and if
  the folder reconnects, or RotorFS downgrades its connection after a cable
  loses its link, the app's next use of the file fails. RotorFS also doesn't
  upgrade a folder's connection while an app has a file open that couldn't be
  opened the same way again, because the other Mac changed the file or a
  folder it's in.
- A RotorFS volume doesn't support hard links or changes to file permissions.
  It doesn't show the sockets, named pipes or device files in a shared
  folder, or volumes mounted inside it, and another Mac can't delete or
  replace a folder that still holds one.
- An existing file whose permissions let its owner write it but not read it
  can't be opened for writing from another Mac.
- If a Thunderbolt link goes down just as a transfer starts on it, macOS can
  end the RotorFS process that started the transfer. The fault is in macOS
  and has been reported to Apple.
