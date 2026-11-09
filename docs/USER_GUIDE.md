# RotorFS user guide

This guide covers what the [README](../README.md) leaves out: the window,
pairing in detail, sharing, routes, settings, updates and troubleshooting.
Start with the README for the requirements, installation and a quick start.

As in the README, the **sharing Mac** has the folder and **your Mac** opens
it. A Mac can be either one, depending on the folder.

## The window

RotorFS has one main window, a Settings window (⌘,) and a menu bar item. The
window's sidebar has three pages, which the View menu also lists:

- **Map** (⌘1) shows this Mac on the left and the other Macs on the right,
  with the link between them. Each Mac appears as its model, in the picture
  Finder uses for it; a model this Mac's macOS doesn't know yet appears as a
  generic Mac. This Mac's card holds the setup checklist during setup and the
  folders this Mac shares; **Share Folder…** in the toolbar adds one. A
  trusted Mac's card lists the folders it shares, and the card for a Mac on
  the cable that you don't trust yet shows the two Macs' pairing code.
  The link to each Mac names its route and shows the last minute of traffic.
- **Network** (⌘2) lists the trusted Macs, grouped by the link this Mac
  reaches them over: Thunderbolt, Ethernet, Wi-Fi or another network, with the
  Macs that aren't connected last. Each row shows that Mac's live read and
  write rates.
- **Monitoring** (⌘3) shows read and write activity over a time range you
  choose, from one minute to an hour, with totals for each Mac, and lists the
  Macs that have this Mac's folders open right now.

To see more about a trusted Mac, click the info button on its card or on its
row in **Network**. The details show when you started trusting it, its
route, the pairing code, how many of its folders you have open, both Macs'
identity fingerprints and the **Remove Trust…** button.

Settings has a **General** tab and a **Status** tab, which
[Settings](#settings) describes.

## Pair two Macs

Two Macs pair once, over a Thunderbolt cable. Trust covers both directions
and every share, and each share keeps its own access.

When you plug the cable in with RotorFS running on both Macs, each Mac shows
a card for the other with a six-character pairing code. Both Macs work out
the code from their two identities, so the same two Macs always get the same
code. Comparing the codes is how you check that you're trusting the right
Mac: matching codes make a mix-up very unlikely. If the codes don't match,
the Mac on the cable isn't the one you expect, so click **Cancel** on the Mac
that asked and **Don’t Trust** on the other.

1. On either Mac, click **Connect…** on the other Mac's card. Compare the
   code on the sheet with the other Mac's screen, then click **Trust**.
2. The other Mac shows the request with the same code. If RotorFS is running
   on that Mac, the request appears in its window, which opens if it was
   closed. If RotorFS isn't running there, a notification announces the
   request, as long as notifications are on.
3. On the other Mac, compare the code and click **Trust**. The two Macs now
   trust each other.

The person at the other Mac can answer in three ways:

- **Trust** completes the pairing.
- **Not Now** puts the question off. The sheet closes, but the request keeps
  waiting on that Mac's card and in its menu bar until someone answers it or
  it expires; click **Trust…** in either place to bring it back.
- **Don’t Trust** refuses the request. The Mac that asked shows the refusal,
  and neither Mac keeps any record of the request.

A request expires after five minutes. If it's refused or expires, click
**Try Again** on the Mac that asked. If you change your mind while waiting,
click **Cancel** on the Mac that asked. RotorFS withdraws the request from
the other Mac within about fifteen seconds, and you can click **Connect…**
again whenever you're ready.

When two Macs are joined by more than one cable, each still shows one card
for the other, and the sheet names the port the pairing runs over.

If you removed trust for a Mac earlier and one of its folders is still open
in Finder, eject that folder before you pair the two Macs again, because
RotorFS won't trust that Mac again while the volume is still mounted.

## Share folders

The README's [Quick start](../README.md#quick-start) and
[Share from Finder](../README.md#share-from-finder) show how to share a
folder. You can start from **Share Folder…** in the RotorFS window's toolbar or
in the menu bar, or choose **File → Share Folder…** (⌘N). A share is named after
its folder, with a number added if another share already uses that name.
Several trusted Macs can have the same share open at once.

### Access

Each share is **Read Only** or **Read & Write**, and the setting applies to
every Mac you trust; you can't set access per Mac. Other Macs can open the
files in a read-only share but not change them, and can change and delete
the files in a read-and-write share.

To change access, point at the folder on the **This Mac** card, click the
**…** button next to it and choose **Change Access…**, then confirm.
Control-clicking the folder opens the same menu. RotorFS briefly stops that
share and disconnects every Mac using it; Macs using your other shares stay
connected.

On a Mac that had the folder open, the change interrupts the connection, and
the folder can come back with the access it was opened with, as it can after
any interruption; see
[When a connection is interrupted](#when-a-connection-is-interrupted). After
a change to **Read Only**, a folder that was opened read and write can't come
back that way: its row asks you to eject the folder in Finder and click
**Connect**, and it then opens read-only. After a change to **Read & Write**,
a folder that was opened read-only comes back still read-only; to change
files in it, eject the folder in Finder and click **Connect**.

### Stop sharing

The README's
[Stop sharing or remove a share](../README.md#stop-sharing-or-remove-a-share)
has the steps, and you can also turn a share's switch off in the menu bar.
While the switch is off, other Macs see the folder as not being shared, and
every Mac that had it open is disconnected. The share stays off, even after
you log in again, until you turn the switch back on.

### Remove a share

Removing a share with **Remove Share…** disconnects every Mac that has it
open and forgets the share; the folder, its files and the Macs you trust are
unchanged. A Mac that had opened the folder can then clear its saved
connection, as [Forget a saved connection](#forget-a-saved-connection)
describes.

## Open folders from another Mac

When you click **Connect** next to a folder on the sharing Mac's card,
RotorFS mounts the folder, opens it in Finder and saves the connection, so
the folder stays on the card until you forget it.

### Which route a folder takes

When you click **Connect**, RotorFS first tries the RDMA routes over the
Thunderbolt cable, one at a time. If none answers, it tries the TCP routes at
the same time, preferring the cable, then wired Ethernet, then Wi-Fi, then
any other network. So if the Macs can reach each other only over the
network, the folder opens over the network. If RotorFS can't reach the
sharing Mac at all, check that it's awake and on the same network as your
Mac, or connect the two Macs with a cable.

If a faster route becomes available while a folder is open, for example
because you plugged the cable back in, RotorFS upgrades the folder's
connection to the fastest route that works now, without an eject, a few
seconds after the new link comes up. Apps using the folder wait a few seconds
meanwhile rather than getting an error, and the folder's row says
**Upgrading the connection…** from the moment the new link comes up. If
RotorFS doesn't upgrade the connection, the row says the faster route is
available and offers **Use Faster Link**, which does the same right away.
RotorFS doesn't upgrade a folder's connection while an app has a file open in
the folder that was deleted, or that the other Mac moved or replaced, after
the app opened it: that file works only over the connection it was opened
on. Nor does RotorFS upgrade a folder's connection while an app has a file
open that couldn't be opened the same way again, because the other Mac
changed the file or a folder it's in. Once the app closes the file, click
**Use Faster Link**, or RotorFS upgrades the connection the next time a link
comes up. To upgrade connections only when you choose, turn off **Upgrade
connections automatically** in **Settings → General**. The same applies to
extra cables you plug in after a folder opened, if **Use multiple Thunderbolt
links** was on when the folder opened and is still on. If the folder opened
with it off and it's on now, the row asks you to eject the folder in Finder
and click **Connect**. While it's off, the row doesn't mention the extra
cables.

With two to four cables on standalone ports and **Use multiple Thunderbolt
links** turned on, RotorFS reads and writes the folder over every cable whose
RDMA route answers. The folder still opens if only one of them does. Reads
get faster with each cable. Writes gain less: in tests, four files written at
once went about 25% faster over two cables than over one, and a single file a
little faster.
[Thunderbolt connections with IPv6](THUNDERBOLT_IPV6.md) explains how to set
up the ports.

If one of those cables loses its link while the folder is open, RotorFS
downgrades the folder's connection to the cables still up at once, without a
notification, even with **Reconnect folders automatically** turned off. The
folder's row says **Reconnecting…** meanwhile, and apps wait a few seconds
rather than getting an error: a read in flight runs again, and a write in
flight fails. When the cable comes back, RotorFS upgrades the connection
again, as for any faster link. A file an app has open after it was deleted,
or after the other Mac moved or replaced it, doesn't carry over to the
downgraded connection: the app's next use of it fails. If RotorFS can't
downgrade the connection to the cables still up, the folder is
interrupted, as
[When a connection is interrupted](#when-a-connection-is-interrupted)
describes.

### When a connection is interrupted

If a folder loses its route, its volume stays in Finder, and RotorFS says on
the folder's row what happened and what to do next. For a read-and-write
folder, RotorFS also warns that changes in progress might not have been
saved.

RotorFS offers **Reconnect** when all of these are true:

- The volume is still mounted, and it's still the one RotorFS mounted.
- The background service that mounted it is still running.
- The two Macs still trust each other.

Clicking **Reconnect** resumes that same volume over whichever route works
now, so a folder opened over Thunderbolt comes back over the network when the
cable is out. The volume keeps its place in Finder, its name and its files;
only the route under it changes. A file that an app has open after it was
deleted, or after the other Mac moved or replaced it, can't come back: the
app's next use of it fails.

With **Reconnect folders automatically** turned on in **Settings → General**,
as it is by default, RotorFS does the same by itself. It tries within seconds,
then less often, up to every five minutes, for an hour, and again whenever a
cable or network comes back. Meanwhile the folder's row says **Reconnecting…**,
between attempts too. To try right away, click the **…** button next to the
folder and choose **Reconnect Now**. The notification waits for the first
attempt, so a connection that comes back within seconds doesn't show one. A
connection that drops again within ten minutes of coming back notifies you at
once. After the hour, or with the switch off, the row asks you to click
**Reconnect**.

When RotorFS doesn't offer **Reconnect**, for example because its background
service restarted, eject the volume if it's still in Finder, then click
**Connect**.

A reconnect, by you or by RotorFS, can find that the sharing Mac can't give
the folder back the way it was opened: it doesn't serve the folder as the
same share now or, for a folder you opened read and write, doesn't give write
access to it now, for example after its access was changed to **Read Only**.
RotorFS then stops offering **Reconnect** and stops trying by itself, and the
folder's row asks you to eject the folder in Finder and click **Connect**.

### Forget a saved connection

To remove a saved connection, first eject the folder in Finder, because
RotorFS won't forget a connection while its volume is mounted. Then point at
the folder on the sharing Mac's card, click the **…** button next to it,
choose **Forget Connection…** and confirm. Only the saved connection goes:
the Macs still trust each other, and the files on the sharing Mac are
untouched.

If the sharing Mac removes a share you had opened, eject the volume, then
click **Forget Connection…** on the folder's row to clear it.

## Settings

Settings (⌘,) has two tabs. **General** has ten switches, the last five
under **Advanced**. **Status** always shows the setup checklist, which the
**This Mac** card shows only during setup, and the identifier of the build
that's running.

| Switch | Default | What it does | Cost | When a change applies |
|---|---|---|---|---|
| **Open at login** | Off | Opens RotorFS in the menu bar, without its window, when you log in. Sharing doesn't depend on it, because the background service starts at login by itself. If macOS hasn't approved the login item, click **Open Login Items Settings…** under the switch to allow it. | — | At your next login |
| **Show in menu bar** | On | Shows the RotorFS menu bar item. With it off, RotorFS keeps its Dock icon, so you can always get back to it. | — | Right away |
| **Show notifications** | On | Lets RotorFS notify you when another Mac asks to trust this one or a connection is interrupted. macOS also has to allow them: the first time, click **Turn On…** on the **This Mac** card or under the switch. If macOS blocks them, for example because you declined its prompt, click **Open System Settings…** under the switch and allow RotorFS notifications there. | — | Right away |
| **Reconnect folders automatically** | On | On your Mac: when a connection ends and its volume is still in Finder, RotorFS tries to reconnect it by itself. See [When a connection is interrupted](#when-a-connection-is-interrupted). With it off, a folder waits for you to click **Reconnect**, except that when one of a folder's several cables loses its link, RotorFS still downgrades the folder's connection to the others. | — | From the next attempt |
| **Upgrade connections automatically** | On | On your Mac: when a faster route to a folder's Mac comes up, such as the cable while the folder uses the network, another cable, or Ethernet while it uses Wi-Fi, RotorFS upgrades the folder's connection to it without ejecting the folder. See [Which route a folder takes](#which-route-a-folder-takes). With it off, click **Use Faster Link** on the folder's row. | Apps using a folder wait a few seconds while RotorFS upgrades its connection | From the next connection upgrade |
| **Use multiple Thunderbolt links** | On | On your Mac: when the Macs are joined by two to four cables on standalone ports, RotorFS reads and writes folders over all of them at once. | — | After you eject the folder in Finder and connect again: a folder that RotorFS reconnects, or whose connection RotorFS upgrades to a faster link, keeps the setting it opened with, except that while this switch is off, cables you plug in don't join a folder that's open |
| **Use extra processor cores for shared folders** | On | On the sharing Mac: uses up to two more processor cores per Thunderbolt link to speed up other Macs' reads. | More processor time on the sharing Mac, only while another Mac reads | Right away; a read already in progress finishes with the old setting |
| **Use an extra processor core for small reads** | On | On your Mac: speeds up apps that read many small pieces of a file, by about 10%. | One more core on your Mac for each folder an app reads this way, while those reads are coming in | Right away |
| **Recheck missing items from other Macs** | On from macOS 27.2; off and unavailable before it | On your Mac: lets an app find a file or folder within seconds when another Mac created it after the app first looked for it, except at the top level of a shared folder. See [Troubleshooting](#a-file-created-on-another-mac-cant-be-found). | A little extra work on both Macs, and the first look into a folder after a recheck takes a little longer | Right away |
| **Watch for items other Macs remove** | On | On your Mac: when another Mac deletes, moves or replaces a file or folder, macOS on your Mac forgets the old one within about 5 seconds, so you can make a new one with that name. See [Troubleshooting](#a-name-another-mac-deleted-is-still-taken). | A check every 5 seconds while a folder from another Mac is connected, a little work on both Macs | Right away |

## Menu bar

The menu bar item has the same Macs and folders as the Map, so you can open
folders from other Macs and turn shares on and off without opening the
window. **Share Folder…** and **Connect…** start from the menu bar too, then
open the window for the folder dialog or the pairing code. A Mac that's
asking to trust this one is listed first, with its pairing code; click
**Trust…** next to it to answer in the window.

Next to each trusted Mac's name you'll see the route and, while data is
moving, the read (↓) and write (↑) rates for that Mac. When two or more Macs
have the same folder from this Mac open at once, RotorFS can't tell their
traffic apart, so that traffic counts only in the totals on the
**Monitoring** page.

A badge on the menu bar icon means the background service needs attention
or is unavailable, or a Mac is asking to trust this one. Quitting RotorFS
from the menu bar closes the app but leaves background sharing on.

## Update, reset or remove RotorFS

### Finishing an update

The README's [Update](../README.md#update) section has the steps. While you
update a Mac, other Macs that have its folders open keep using them: the
background service from the old copy keeps those folders available until the
other Macs eject them, then restarts as the new version on its own. A RotorFS
volume still mounted on this Mac holds the update the same way. A shared
folder that no other Mac is using doesn't hold the update up, and other work
in progress, such as a pairing or an access change, holds it for six minutes
at most.

Until the old background service stops, RotorFS on this Mac says it's
finishing an update and what it's waiting for. Meanwhile, you can't open
folders from other Macs, change what this Mac shares or pair with another
Mac. Updating the other Macs ends the wait, because their first update step
ejects their RotorFS volumes.

If RotorFS keeps saying it's finishing an update when no volume is mounted
on this Mac and no other Mac is using its folders, turn RotorFS off and on in
**System Settings → General → Login Items & Extensions**, as the app
suggests.

If a copy of RotorFS was still open when the new one replaced it, that copy
asks you to quit it and open RotorFS again.

### Reset RotorFS

RotorFS offers a reset only when it can't read its saved configuration on
this Mac; the README's
[RotorFS offers to reset itself](../README.md#rotorfs-offers-to-reset-itself)
says why that happens and how to keep a configuration that a newer release
saved. Until you decide, RotorFS leaves the file as it is, and puts
**Reset RotorFS…** on the **This Mac** card, in the menu bar and in
**Settings → Status**.

A reset forgets the folders this Mac shares, its saved connections and the
Macs it trusts. It keeps your folders and their files, your RotorFS identity
in the Keychain and your RotorFS preferences. Before you reset, eject every
RotorFS volume in Finder; RotorFS won't reset while one is mounted.
Afterwards, each Mac that trusted this one has to stop trusting it before
the two Macs can pair again: on that Mac, click **Remove Trust…** in the
details for this Mac.

### Uninstall

1. Eject every RotorFS volume in Finder. A volume opened from another Mac
   stays mounted once RotorFS is gone but stops working, and changes it
   hasn't sent yet are lost.
2. Quit RotorFS. Finder doesn't move an app that's open to the Trash.
3. Drag RotorFS from **Applications** to the Trash.

About 10 seconds later, RotorFS's background service stops sharing this
Mac's folders and quits, whether or not you empty the Trash. Other Macs that
had those folders open see them disconnect. To undo, choose **Put Back** in
the Trash or install RotorFS again; sharing starts again within a few
seconds, without opening the app.

RotorFS can stay listed in **System Settings → General → Login Items &
Extensions** after you delete it. The entry does nothing without the app.

If you restart or log out while RotorFS is still in the Trash, macOS
sometimes starts its background service from there. It shares nothing and
keeps restarting quietly until you empty the Trash. If you then put RotorFS
back or install it again, open it once to bring sharing back.

Deleting the app keeps RotorFS's configuration: the folders this Mac
shares, its saved connections and the Macs it trusts. To remove it too,
delete these folders after the app:

- `~/Library/Containers/com.dev7a.RotorFS` and the other folders in
  `~/Library/Containers` whose names start with `com.dev7a.RotorFS`
- `~/Library/Group Containers/BV5XC39R5P.com.dev7a.RotorFS.ipc`

Your RotorFS identity stays in the Keychain. On each Mac that trusted this
one, you can click **Remove Trust…** in the details for this Mac.

## Troubleshooting

### A file created on another Mac can't be found

When an app looks for a name on a RotorFS volume and finds nothing, macOS
remembers that the name is missing. So if an app on your Mac looked for a
file or folder before another Mac created it, macOS keeps reporting
`No such file or directory` for that name on your Mac, even though folder
listings show it.

With **Recheck missing items from other Macs** turned on in
**Settings → General**, as it is by default on macOS 27.2 or later, the item
turns up within seconds in any folder below the top level of the share. It
doesn't help in three cases: at the top level of the shared folder, on macOS
versions earlier than 27.2 (where the switch is unavailable), and when you've
turned the switch off. In those cases, eject the volume and click
**Connect**. Clicking **Reconnect** doesn't help, because it resumes the same
volume, and the volume keeps what macOS remembered.

### A name another Mac deleted is still taken

macOS also remembers the item it found at each name. If the sharing Mac
deletes, moves or replaces a file or folder that your Mac has seen, making a
new folder or alias with that name can fail with `File exists`, because
macOS doesn't ask RotorFS before it does that. With
**Watch for items other Macs remove** turned on in **Settings → General**, as
it is by default, RotorFS has macOS forget the old item within about 5
seconds, unless an app on your Mac still has it open. Right after you
connect, and when the other Mac changes thousands of items at once, it can
miss some; those free up as with the switch off. With the switch off,
making a file there still works, and the name frees up for a folder or alias
once something on your Mac looks at the old item, such as `ls -l` of the
name, from about 10 seconds after your Mac last looked at it.

### A folder shows `Stale NFS file handle`

macOS also remembers which folder each name leads to. If the sharing Mac
deletes a folder and makes a new one with the same name, macOS on your Mac
still leads that name to the old folder. With
**Watch for items other Macs remove** on, RotorFS has macOS forget the old
folder within about 5 seconds. Otherwise, or in those first seconds, the
first app that lists the folder or opens something in it gets
`No such file or directory` once: RotorFS then has macOS forget the old
folder, and the next try finds the new one, at the top level of the shared
folder too. If an app keeps getting
`Stale NFS file handle` for the folder instead, eject the volume and click
**Connect**; as above, **Reconnect** doesn't help. The message mentions NFS,
but it's macOS's standard text for this error.

### Copying large files is slow

A copy can't go faster than the slower of two disks: the sharing Mac's disk,
for files that aren't already in its memory, and the disk you copy to. A file
the sharing Mac read recently is usually still in its memory, and then the
disk you copy to sets the speed. In our tests, over two Thunderbolt 5 cables,
copying the way Finder does ran at about 12.7 GB/s from the sharing Mac's
memory, as fast as the receiving Mac's internal SSD could write, and `ditto`
at 10 to 11 GB/s. Files the sharing Mac had to read from its disk copied at
about the speed that disk reads them on the sharing Mac itself.

`cp` is slow on any volume that a file system extension provides, RotorFS
included. It copies a file without the file cache, one 1 MiB piece at a time,
each waiting for the last, and ran at about 2.4 GB/s in the same tests. The
`rsync` that comes with macOS also skips the cache and is slower still, about
0.3 GB/s even between two disks on the same Mac. Use Finder or `ditto` for
large files.
