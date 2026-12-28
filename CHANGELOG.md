# Changelog

What changed in each RotorFS release, newest first. A release is cut from a
signed `vX.Y.Z` tag, and its notes are that version's section here. A beta is
cut from a signed `vX.Y.Z-beta.N` tag, and its notes are the Unreleased
section. See [script/release/README.md](script/release/README.md).

## Unreleased

The first public version of RotorFS. RotorFS is a Mac app that opens a folder
from another Mac as a native FSKit volume, with no kernel extension to
install, and moves its data over RDMA on Thunderbolt 5. Reads reach about
9 GB/s over one cable and about 17.5 GB/s over two. Over Ethernet, Wi-Fi, or
a cable without an RDMA route, RotorFS uses TCP with TLS 1.3. Every Mac needs
macOS 27 and Thunderbolt 5.

- Share a folder with **Share Folder…** (⌘N), in the window's toolbar, the
  File menu or the menu bar, by dragging it from Finder onto the RotorFS
  window or RotorFS's icon in the Dock, or in Finder with **Services → Share
  with RotorFS…**. Each share is **Read Only** or **Read & Write** for every
  paired Mac. Changing a share's access disconnects only the computers using
  that share.
- A shared folder's row says when another Mac is using it. Turning off the
  switch of a folder in use asks first, as **Remove Share…** always does, and
  the alert says which Mac, or how many computers, will be disconnected.
- Pair two Mac computers once, over a Thunderbolt cable. Click the other Mac
  in the Connections view: its panel shows the six-character pairing code, the
  same on both computers. Click **Pair…** there: the two computers are paired
  only once the person at each Mac clicks **Pair**, and the other Mac can also
  answer **Later** or **Decline**. Pairing needs RDMA over Thunderbolt on both
  computers: turn it on in **System Settings → Privacy & Security → Developer
  Tools**, then restart the Mac.
- Pairing covers every folder either Mac shares, now or later, between the
  macOS users who paired. Once two computers are paired, they can also connect
  over Ethernet or Wi-Fi. **Unpair…**, under **Details…** in the panel of a
  Mac or in the **Mac** menu, ends the pairing on both computers and deletes
  no folder or file.
- Open a folder on a paired Mac with **Connect**. While two or more of its
  folders can be opened and none is open, **Connect All** opens them all at
  once. Apps can list folders, read file information and free space, read and
  write, create, delete, truncate and atomically rename files, and use
  symbolic links. A file that's still open keeps working after it's deleted,
  as long as the folder doesn't reconnect and RotorFS doesn't upgrade or
  downgrade its connection while the file is open.
- **Connect** tries the RDMA routes on the Thunderbolt cable first. If none
  answers, it tries the TCP routes at once, preferring the cable, then wired
  Ethernet, then Wi-Fi.
- When a faster link comes up while a folder is open, such as the cable
  coming back, another Thunderbolt cable, a port turned back on for RotorFS,
  or Ethernet for a folder on Wi-Fi, RotorFS upgrades the folder's
  connection to it a few seconds later, without ejecting the folder. It
  finishes what the folder was doing on the old link and holds what apps ask
  of it, reads and writes alike, while the new one comes up, so apps wait a
  few seconds rather than getting an error. The folder's row says
  **Upgrading the connection…** meanwhile. To upgrade connections only when
  you click **Use Faster Link** on the folder's row, turn off **Upgrade
  connections automatically** in **Settings → Connections**.
- Eject a volume in Finder to disconnect it. RotorFS keeps the saved
  connection for the next **Connect**.
- The `rotorfs` command-line tool connects a folder and ejects its volume from
  Terminal or over SSH, for a Mac you reach without its screen, such as a Mac
  mini in a rack. `rotorfs list`, `connect`, `eject` and `status` work while
  the same user is logged in at the screen of that Mac; pairing, sharing a
  folder and settings stay in the app. The tool is in
  `RotorFS.app/Contents/Helpers`: run it by that path, or link it into a
  folder on your path. A Homebrew cask,
  `brew install --cask dev7a/tap/rotorfs`, installs RotorFS and links the
  tool onto your path. If apps have files open on a volume, `rotorfs eject`
  names them and stops, unless you add `--force`. Ejecting over SSH needs an
  administrator account. Before you use the tool over SSH, open RotorFS once
  after each install or update, and answer macOS if it asks whether to open
  it: until someone answers, the tool waits and prints nothing. The first
  time a folder uses Thunderbolt RDMA, macOS
  asks at the screen for access to Network Volumes, and the volume can't be
  ejected until someone answers: `connect` and `status` say that RotorFS is
  waiting, and `eject` stops. After you update from a version of RotorFS
  without the tool, turn RotorFS off and on in **System Settings → General →
  Login Items & Extensions**, or log out and back in, before you use it. Do
  this when no volume is mounted on this Mac and no other computer is using
  its folders, because it stops the background service. The [user
  guide](https://github.com/dev7a/rotorfs/blob/main/docs/USER_GUIDE.md#use-rotorfs-from-terminal)
  lists every option.
- If a connection loses its route, the volume stays in Finder, and RotorFS
  reconnects the same volume by itself over a route that works now, for
  example over Wi-Fi once the cable is out. It tries within seconds, then
  less often for an hour, and again whenever a cable or network comes back,
  and the folder's row says **Reconnecting…** meanwhile. The notification
  waits for the first attempt, so a connection that comes back within
  seconds shows none. To reconnect only when you click **Reconnect**, turn
  off **Reconnect folders automatically** in **Settings → Connections**. If
  the other Mac can't give the folder back the way it was opened, for
  example read-only where it was read and write, RotorFS asks you to eject
  it in Finder and connect again.
- Read and write over two to four Thunderbolt cables between the same two
  computers, each on a standalone port outside Thunderbolt Bridge. Reads gain
  the most. If one of the cables loses its link, RotorFS downgrades the
  folder's connection to the cables still up at once, without a notification.
  A read in flight runs again there, so apps wait a few seconds rather than
  getting an error, and a write in flight fails. When the cable comes back,
  RotorFS upgrades the connection again, as for any faster link.
  [RDMALink](https://github.com/dev7a/rdmalink) sets up the ports.
- All the folders open between two computers over a Thunderbolt cable use one
  RDMA connection on that cable, in both directions, whichever Mac shares
  them. The background service on each Mac holds that connection, and each
  folder's reads and writes over RDMA go through it. However many folders are
  open, that leaves the port's other RDMA connections to other apps. If other
  apps hold every RDMA connection a port allows on your Mac, RotorFS connects
  the folder over a slower route, and the folder's row says why: quit the app
  that uses RDMA on that port, then click **Use Faster Link**. If the full
  port is on the sharing Mac, the row says only **Thunderbolt is available.**
- Over RDMA, a folder you can write to sends its writes on channels of their
  own, beside the ones it reads on. Reading a file and copying another into
  the same folder run side by side, rather than one waiting for the other.
  Over two cables, each can run at about 9 GB/s at once when the disk on the
  sharing Mac keeps up. The write channels use the RDMA connection each cable
  already has.
- Each Thunderbolt port has a switch that turns it on or off for RotorFS. It's
  **Use for RotorFS** in the port's panel in the Connections view, and the
  switch beside the port under **Ports** in the window's sidebar. **Settings →
  Connections** has the same switches under **Thunderbolt ports RotorFS can
  use**, each port named by where it is, such as **Back, far left**. All are
  on by default. Turn a port off to leave its cable to another app that uses
  RDMA. A cable carries folders only if both computers have its port on. A
  port that's off still finds the Mac on its other end and pairs with it, and
  paired computers tell each other as soon as a port changes.
- A folder that uses a cable keeps running when its port is turned off.
  RotorFS downgrades the folder's connection to the cables that are left, or
  to the network, and apps reading or writing it wait for a moment. When
  every cable to a Mac is on a port that's off, each folder's row says so.
  Turning the port back on upgrades the connection again, if **Upgrade
  connections automatically** is on. A paired Mac that can't be reached when
  a port changes isn't told. Its folders on that cable are interrupted about
  20 seconds later and reconnect like any other.
- RotorFS saves processor time on both computers during large transfers over
  RDMA. While a read's data crosses the cable, RotorFS sleeps until shortly
  before it can have arrived rather than checking for it without pause.
  Thunderbolt checks every frame on the cable, so RotorFS checks every
  message's header, every small message and the contents of about one large
  message in 64, a sample that moves across every buffer and so catches a
  fault that repeats. Over TCP, RotorFS checks every byte.
- When a file's data has to come from the disk on the sharing Mac, the sharing
  Mac asks the disk for the data of each read over RDMA ahead of time, for a
  folder on an APFS volume, so a fast disk or RAID has enough requests waiting
  to run at its full speed.
- An app that reads a large file from start to end through a memory map,
  such as `llama-server` loading an AI model, loads it faster over
  Thunderbolt RDMA. RotorFS notices the sequential reads and asks macOS to
  read ahead of the app in parallel. This covers every file in a Read Only
  folder, and the files in a Read & Write folder that your Mac doesn't have
  open for writing. The first time a folder uses Thunderbolt RDMA, macOS asks
  once for access to Network Volumes. If you decline, folders still open and
  read normally, without read-ahead; to allow it later, turn on **Network
  Volumes** for RotorFS in **System Settings → Privacy & Security → Files &
  Folders**, then eject the folder and connect it again. To skip read-ahead
  and the prompt, turn off **Read ahead in large files** in **Settings →
  Advanced** before you connect.
- RotorFS has one window and a menu bar item. The window has two views,
  **Connections** and **Monitoring**, which the control in the middle of the
  toolbar switches between, as do **View → Connections** (⌘1) and **View →
  Monitoring** (⌘2). It opens at the size and place you left it, on the view
  you left, and can go full screen. Hiding or minimizing it keeps RotorFS in
  the Dock, and closing it leaves RotorFS in the menu bar while the menu bar
  item is on. **Window → RotorFS** (⌘0) opens the window or brings it to the
  front, and **Help → RotorFS Help** (⌘?) and **Troubleshooting** open the
  website's guide and troubleshooting pages.
- The Connections view draws this Mac and every Mac RotorFS knows in three
  dimensions, each as its model on a grid floor, with every Thunderbolt cable
  in the ports it uses. For a cable on the Thunderbolt Bridge, the end at the
  other Mac is drawn at a free port. A Mac that RotorFS has no drawing for
  stands as a plain slab. Under the name of each Mac, a line says how it's
  reached and what of it is open, such as **Thunderbolt · 1 of 2 folders
  open**. While two cables carry folders, the line starts with **Thunderbolt ·
  2 links**. While data moves, the read and write rates follow, in RotorFS's
  own colors, whatever accent color macOS uses.
- In the Connections view, a cable that carries folders is solid and brightens
  in steps as the rates rise, except in Low Power Mode. A cable whose port is
  off for RotorFS at either end is gray, one to a Mac that isn't paired is
  dashed gray, and one whose connection is coming back is dashed orange. A Mac
  reached over Ethernet or Wi-Fi has a dotted line on the floor, and while
  it's reached over Ethernet, a cable also runs from the Ethernet port of this
  Mac. A Mac that's away is drawn faint. A legend along the bottom names the
  kinds drawn now.
- The window's sidebar holds the work on this Mac. **This Mac**, at the top,
  has the setup checklist until every item is done, then the folders this Mac
  shares, each with a switch. **Ports** lists the Thunderbolt ports on this
  Mac, each with what its cable goes to. **Other computers** has a row for
  each other Mac, with the same line and rates as under its name. The sidebar
  floats over the view on glass, so a Mac under it shows through, except with
  **Reduce Transparency** or **Increase Contrast** on.
- To use the folders on another Mac, click it, its name or its row in **Other
  computers**. The view turns to it and its panel opens, with its folders,
  **Connect All** and **Details…**, or with the pairing code and **Pair…** for
  a Mac on the cable that isn't paired yet. From the keyboard, the Left and
  Right Arrow keys go from Mac to Mac and Return opens one; Esc, the panel's ×
  or a click on the empty floor closes it. Click a port, or its row under
  **Ports**, to see what's at the other end of its cable. Drag to turn the
  view and scroll to zoom. To move the view, drag with two fingers pressed on
  the trackpad, with a mouse's right button, or with Shift held. **View → Fit
  All Computers**, or the Fit button, brings every Mac back into view, and
  **View → Stack Desktop Computers** draws Mac Studio and Mac mini computers
  on top of each other, as they're often kept. With **Reduce Motion** turned
  on in macOS, the view goes to a Mac without gliding.
- The **Folder** and **Mac** menus act on the Mac whose panel is open and
  on the folder you click in it, or on a folder you click under **This
  Mac**. They list every command, such as **Connect**, **Show in Finder**,
  **Change Access…**, **Pair…** and **Unpair…**, and dim the ones that
  don't apply. A folder's **…** button, or a Control-click on its row,
  opens a menu of that folder's commands.
- A paired Mac on Ethernet or Wi-Fi shows as online in the Connections view
  before any of its folders is open, with **Ethernet** or **Wi-Fi** under its
  name. RotorFS looks once a minute for each paired Mac that isn't online,
  which may wake a Mac that's asleep. To stop that, turn off **Look for paired
  computers on the network** in **Settings → Advanced**. Such a Mac is then
  online while one of its folders is open, and you can still connect its
  folders from its panel.
- **Monitoring** shows reads and writes over a time range from one minute to
  an hour, which RotorFS remembers. A gauge for each direction fills toward
  the highest rate that direction reached in the range, a chart draws both
  rates with the totals under it, **By Mac** has a row for each paired Mac
  that moved data in the range or has a folder open with this Mac now, and a
  table lists the computers using folders on this Mac now.
- Where RotorFS reports a problem, a small gray chip under the sentence shows
  its report code, which starts with `RFS-`. Clicking the chip copies a
  report, with the code, the sentence, the RotorFS build, the name of the Mac,
  the route and the time, to paste when you ask for help.
- Rates and sizes follow your region's number format, and VoiceOver reads a
  pairing code character by character. The menu bar item lists the same
  computers and folders as the Connections view, with a symbol for each kind
  of Mac. Once you turn notifications on with **Turn On…**, under **This Mac**
  in the window's sidebar or in **Settings → General**, and macOS allows them,
  RotorFS tells you when another Mac asks to pair with this one or a
  connection is interrupted, and clicking a notification opens the copy of
  RotorFS in Applications.
- **Settings** has four tabs, which group their switches in cards, with a
  short description under each switch except the Thunderbolt port switches.
  **General** has switches for opening at login, the menu bar item and
  notifications. **Connections** has **Reconnect folders automatically**,
  **Upgrade connections automatically**, **Use multiple Thunderbolt links**
  and a switch for each Thunderbolt port. **Advanced** has **Use extra
  processor cores for shared folders**, **Use an extra processor core for
  small reads** and **Read ahead in large files** under **Read speed**, and
  **Recheck missing items from other computers**, **Watch for items removed on
  other computers** and **Look for paired computers on the network** under
  **Folders and network**. **Recheck missing items from other computers**
  needs macOS 27.2 or later. With **Watch for items removed on other
  computers**, your Mac forgets a file or folder within about 5 seconds of
  another Mac deleting, moving or replacing it. Every switch but **Open at
  login** is on by default. **Status** shows the setup checklist and the
  identifier of the build that's running. The [user
  guide](https://github.com/dev7a/rotorfs/blob/main/docs/USER_GUIDE.md#settings)
  says what each switch does and costs.
- Each macOS user has their own P-256 identity in the Keychain. Every
  connection checks the pinned identity of the other Mac with mutual TLS 1.3,
  and pairing adds a proof over RDMA on the cable. The name or address of a
  Mac never grants access.
- The app, the background service and the file system extension run in the
  App Sandbox, and nothing runs as root. The `rotorfs` tool runs outside the
  sandbox, because macOS lets only an unsandboxed process eject a volume that
  another process mounted, and it runs only when you run it. A connected Mac
  reaches only what is inside the shared folder.
- On the Thunderbolt cable, each Mac announces its name, identity fingerprint,
  model identifier, such as `Mac15,14`, and Thunderbolt hardware addresses, so
  that two computers can pair. The model identifier also tells the chip family
  of the Mac. Before two computers are paired, either one can see the other's
  name and the names and access of its shared folders over the cable, but
  can't open them. On Ethernet and Wi-Fi, a Mac announces itself only while it
  is paired with another Mac, or for at most 24 hours while it finishes
  unpairing from one, and then only with a random tag that its paired
  computers recognize. Over their authenticated connection, a paired Mac also
  gets a list of the Thunderbolt ports on this Mac, with where each one is,
  its hardware address and whether it's off for RotorFS. RotorFS also asks the
  network for other computers that run it: on every network for 2 seconds at
  login, on the cable while it looks for a Mac to pair with, on every network
  while the Mac is paired, and after an unpairing until the other Mac confirms
  it, on every network for the first 24 hours and then only on the cable.
- RotorFS sends nothing to its developer or to any server: no analytics, no
  crash reports and no update checks. It logs only to the macOS log, where the
  names of computers, folders and files show as `<private>` unless a
  configuration profile on that Mac tells macOS to record private data.
- A per-user background service shares folders and keeps connections open from
  login to logout, also while the window is closed and after you quit RotorFS.
  The first time you choose **Quit RotorFS**, or press ⌘Q, while a folder is
  shared or open, an alert says so. Saved connections never open on their own.
- Install by dragging RotorFS from the disk image onto Applications, then work
  through the setup checklist under **This Mac**, at the top of the window's
  sidebar. The first time, **Welcome to RotorFS** above it says what to do
  next. Each item says what it's for until it's done. An item that needs your
  approval names its switch in System Settings, such as **Background App
  Activity** or **File System Extensions**, with an **Open System Settings…**
  button. Until RotorFS is on under **Background App Activity**, **Finder
  integration** and **Identity** may say **Waiting for Background sharing**,
  and **Other computers** says **Turn on Background sharing to find other
  computers.** For a moment after the window opens, **This Mac** says
  **Checking…** while RotorFS reads its state. Releases are signed with
  Developer ID and notarized, and each one comes with a `SHA256SUMS` file and
  a `release.json` receipt.
- **This Mac** says **Ready** once every setup item is done, and then lists
  the folders this Mac shares. If an item needs you again, for example
  **Finder integration** after an update, the checklist comes back. Folders
  already shared stay shared meanwhile, and the menu bar still lists them. You
  can't share another folder until setup is done: **Share Folder…** is dimmed
  in the toolbar, the **File** menu and the menu bar, the window doesn't
  accept a dropped folder, and a folder sent from the **Services** menu in
  Finder or dropped on the Dock icon gets the reason on the **Share a Folder**
  sheet. While **Finder integration** is off, **Connect**, **Connect All** and
  **Reconnect** are dimmed too, and the menu bar says why in a notice with an
  **Open System Settings…** button. Paired computers and their folders stay in
  the Connections view meanwhile.
- Hold the pointer over a dimmed **Connect** or **Share Folder…** to see why
  it's dimmed. For **Connect**, **Connect All** and **Reconnect**, VoiceOver
  reads the reason as the button's hint. A dimmed **Pair…** shows its reason
  under it.
- RotorFS needs the Local Network permission to find and reach other
  computers, over Thunderbolt too: click **Allow** when macOS asks. Without
  it, once the computers are paired or joined by a cable, **Background
  sharing** says RotorFS is waiting for Local Network permission, and its
  **Open System Settings…** button opens **Privacy & Security → Local
  Network**, where RotorFS is listed as **RotorFSAgent**. RotorFS notices when
  you turn it on, and the computers find each other a few seconds later.
- Install this version on every Mac. A Mac with an earlier version of RotorFS
  still appears and stays paired, and its folders are listed, but neither Mac
  can open the other's folders, and the error doesn't mention the version. It
  also can't pair with this Mac: update every Mac before you pair them, and
  don't unpair two computers until both are updated. To update, eject the
  RotorFS volumes on this Mac, quit RotorFS and replace it in Applications.
  macOS turns Finder integration off whenever the app is replaced, so the
  checklist asks you to turn it on again. Other computers can keep using
  folders on this Mac meanwhile, and the update finishes once they eject them.
  Shares, saved connections and paired computers carry over. Moving RotorFS to
  the Trash stops its sharing within about 10 seconds.
- If RotorFS can't read its configuration, it offers **Reset RotorFS…**, which
  clears the configuration: the shares, saved connections and paired computers
  of this Mac. It keeps your folders, their files, your identity and your
  preferences.

Known limitations:

- File data that moves over RDMA on the Thunderbolt cable is not encrypted,
  and neither are the read and write requests that travel with it.
- Two computers that change the same file aren't kept in step. Apps must
  coordinate conflicting edits themselves.
- A write returns before its data reaches the disk on the sharing Mac. RotorFS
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
  end the RotorFS process that started the transfer, which is the background
  service on either Mac. macOS restarts the service, and the connections it
  held end. The fault is in macOS and has been reported to Apple.
