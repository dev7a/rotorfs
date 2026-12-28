# RotorFS user guide

This guide covers what the [README](../README.md) leaves out: the window,
pairing in detail, sharing, routes, settings, the `rotorfs` command, updates
and troubleshooting. Start with the README for the requirements, installation
and a quick start.

As in the README, the **sharing Mac** has the folder and **your Mac** opens
it. A Mac can be either one, depending on the folder.

## The window

RotorFS has one main window, a Settings window (⌘,), described in the
[Settings](#settings) section, and a [menu bar item](#menu-bar). The window
has two views, **Connections** and **Monitoring**. To switch, click the
control in the middle of the toolbar, or choose **View → Connections** (⌘1)
or **View → Monitoring** (⌘2). **Share Folder…** is at the end of the toolbar in
both views.

The window opens at the size and place you left it, on the view you left.
Closing it returns RotorFS to the menu bar, and your shares and open folders
keep working. Hiding or minimizing the window keeps RotorFS in the Dock. To
open the window again, click **Open RotorFS** in the menu bar item or
RotorFS's icon in the Dock, or choose **Window → RotorFS** (⌘0).

### The Connections view

The Connections view draws this Mac and every Mac RotorFS knows in three
dimensions, each looking like its Mac model, with every Thunderbolt cable
between the two ports it is plugged into. The sidebar on the right is where
you work with this Mac. To use folders from another Mac, you open that Mac on
the stage, the picture beside the sidebar.

The sidebar has three parts:

- **This Mac**, at the top, has the name of this Mac and whether setup is
  done.
  It holds the setup checklist until every item on it is done. The first
  time you set up RotorFS on a Mac, **Welcome to RotorFS** above the
  checklist says what to do next, and each item says what it's for until
  it's done. Once setup is done, it lists the folders this Mac shares, under
  **Shared from this Mac**, each with a switch that turns sharing on and off.
  While another Mac has a folder open, the folder's row says so, for example
  **MacBook Pro is using it.** For a moment after the window opens, it says
  **Checking…** while RotorFS reads its state.
  If a setup item needs you again later, see
  [When the checklist comes back](#when-the-checklist-comes-back) below.
- **Ports** lists the Thunderbolt ports on this Mac, each with what its cable
  goes to, such as **To Mac Studio · carrying folders**, and a **Use for
  RotorFS** switch. It is the same switch as the one for the port in
  **Settings → Connections**, described under
  [Connections settings](#connections).
- **Other computers** has a row for each other Mac: its name, a line that
  says how it's reached and how many of its folders are open, and, while
  folders are open in either direction, its read (↓) and write (↑) rates. The
  line says, for example, **Thunderbolt · 1 of 2 folders open**, **Not connected
  · Last seen 9:14 AM** or **On the cable, not paired**. While two cables carry
  folders, the line starts with **Thunderbolt · 2 links**. Until another Mac
  appears, this part says how to add one.

On the stage, each Mac has its name over it, with the same line and rates
under the name. The cables say what they're doing, and a legend along the
bottom of the stage names the kinds drawn now:

- A cable that carries folders is solid. While its Mac reads or writes, the
  cable brightens in steps as the rates go up, except in Low Power Mode.
- A cable whose port is off for RotorFS at either end is gray. Click its port
  to see which Mac has it off.
- A cable to a Mac that isn't paired is dashed gray, and a cable whose
  connection is coming back is dashed orange.
- A Mac reached over Ethernet or Wi-Fi has a dotted line on the floor to
  this Mac. While it's reached over Ethernet, a cable also runs from the
  Ethernet port on this Mac.
- A Mac that RotorFS can't reach right now is drawn faint.

To open another Mac, click it, its name or its row in **Other computers**.
From the keyboard, press Tab until the stage is selected, move from Mac to
Mac with the Left and Right Arrow keys, then press Return. The view turns to
that Mac and its panel opens at the top left of the stage:

- **The panel for a paired Mac** lists the folders that Mac shares, under
  **Folders on** and its name, each with **Connect**, or **Show in Finder**
  once it's open, and a **…** button. **Connect All** opens them all while
  two or more can be opened and none is open yet. **Details…** shows when
  the two computers were paired and the route to that Mac, the pairing code,
  how many of its folders you have open and the **Unpair…** button. Click
  **Fingerprints** there to see the identity fingerprint of each Mac and
  **Copy Pairing ID**.
- **The panel for a Mac on the cable that isn't paired yet** shows the
  pairing code for the two computers and a **Pair…** button. For the steps, see
  [Pair two Mac computers](#pair-two-mac-computers) below.

To close the panel, press Esc, click its **×** or click the empty floor.
While a panel is open, the Left and Right Arrow keys open the next Mac in its
place. Clicking this Mac turns the view to its ports.

Click a port on the stage, or its row under **Ports**, to open that port's
panel in the same place. It says what the port is doing and where the
other end of its cable is, with the rates while it carries folders. For a
port on this Mac, it also has the **Use for RotorFS** switch. Ports on
another Mac have no switch here: each Mac sets its own. Where the other Mac
hasn't said which of its ports a cable is in, the cable is drawn to a free
port on it. That is so for a cable on the Thunderbolt Bridge and for a Mac
with an earlier version of RotorFS.

Drag the stage to turn it and scroll to zoom, or press Option-Left Arrow or
Option-Right Arrow to turn it a step at a time. To move it across the window,
drag with two fingers pressed on the trackpad, with a mouse's right button, or
with Shift held. The Fit button, at the bottom of the stage beside the
sidebar, or **View → Fit All Computers**, brings every Mac back into view;
while a Mac is open, it fits that Mac. With two or more desktop computers,
**View → Stack Desktop Computers**, or the button beside Fit, draws
Mac Studio and Mac mini computers on top of each other, as they are often
kept.
A Mac that RotorFS has no drawing for stands as a plain slab with no ports on
it; the sidebar still lists the ports on this Mac with their switches. With
**Reduce Motion** turned on in macOS, the view goes to a Mac without gliding.

The **Folder** and **Mac** menus act on the Mac whose panel is open and on
the folder you click in it, or on a folder you click under **This Mac**:

- **Folder** has **Connect** or **Reconnect**, **Use Faster Link**, **Show in
  Finder**, **Copy Path**, **Change Access…**, **Stop Sharing** or **Start
  Sharing**, **Forget Connection…** and **Remove Share…**.
- **Mac** has **Pair…**, **Connect All**, **Copy Pairing Code** and
  **Unpair…**.

Every command is always listed, and a command that doesn't apply to the
selection is dimmed. Each folder's row also has a **…** button with that
folder's commands, and Control-clicking the row opens the same menu.

### When the checklist comes back

The checklist returns whenever a setup item is no longer done, and stays
until it is done again. The most common case is an update: macOS turns
Finder integration off whenever the app is replaced, so **This Mac** in the
sidebar shows the checklist with **Finder integration** waiting for you.

While the checklist is up:

- The folders this Mac shares stay shared, and other computers keep using
  them. The sidebar doesn't list them, so in the window you can't turn a
  share on or off, change its access or remove it until setup is done. The
  menu bar still lists them with their switches.
- You can't share another folder. **Share Folder…** is dimmed in the toolbar,
  the **File** menu and the menu bar, and the window doesn't accept a dropped
  folder. If you send a folder from the **Services** menu in Finder or drop
  it on the Dock icon, the **Share a Folder** sheet says why you can't share
  it. Hold the pointer over the dimmed button to see which setup item is
  unfinished.
- Each Mac you've paired with stays in the Connections view with its
  folders. While **Finder integration** isn't on, **Connect**, **Connect All**
  and **Reconnect** are dimmed, because this Mac can't open a folder in Finder
  without it. Hold the pointer over the button to see the reason; VoiceOver
  reads it as the button's hint, and the menu bar shows it as a notice with
  an **Open System Settings…** button. **Use Faster Link** still works,
  because its folder is already open.

Finish the item the checklist shows, and the sidebar goes back to your
shared folders.

One item can stay unfinished even though sharing is running. RotorFS needs
the Local Network permission to find and reach other computers, over
Thunderbolt too. Without it, once the computers are paired or joined by a
cable, **Background sharing** says RotorFS is waiting for Local Network
permission. Click **Open System Settings…** under it and turn
**RotorFSAgent**, the name RotorFS has in that list, on in **Privacy &
Security → Local Network**. RotorFS notices the change by itself: the
checklist goes away and the computers find each other a few seconds later.
Before the first cable goes in, **This Mac** can say **Ready** without the
permission, so if the other Mac doesn't appear, check **System Settings →
Privacy & Security → Local Network**.

If **Background sharing** says **Not allowed yet**, click **Open System
Settings…**, scroll to **Background App Activity** and turn RotorFS on. Until
you do, **Finder integration** and **Identity** may say **Waiting for
Background sharing**, and **Other computers** in the sidebar says **Turn on
Background sharing to find other computers.**

### Monitoring

**Monitoring** shows read and write activity over a time range from one
minute to an hour. Choose the range from the menu in the toolbar or from
**View → Time Range**; RotorFS remembers it.

- Two gauges show the current **Read** and **Write** rates. The **Read** gauge
  fills toward the highest read rate in the range, and the **Write** gauge
  toward the highest write rate. Each shows that peak under it, for example
  **of 18.1 GB/s peak**.
- The chart beside the gauges draws both rates over the range. One sentence
  under it gives the totals, for example **1.02 TB read and 393 GB written
  in the last minute.** For a range longer than a minute, the chart shows
  sampled peaks, and a note says so.
- **By Mac** has a row for each paired Mac that moved data in the range, with
  its link, its current rates and what it read and wrote.
- **Using folders on this Mac now** lists the computers that have folders
  from this Mac open, in four columns: **Folder**, **Mac**, **Access** and
  **Link**, which says **Thunderbolt** or **Network**.

### Report codes

Where RotorFS reports a problem, such as a setup step that failed or a
pairing that didn't complete, a small gray chip under the sentence shows the
problem's report code, which starts with `RFS-`. Click the chip to copy a
report: the code, the sentence, the RotorFS build, the name of the Mac, the
route and the time. For a problem on a folder's row, the folder's **…** menu has
**Copy Report**, and so do alerts that report a problem. Paste the report
when you ask for help. The [`rotorfs` command](#use-rotorfs-from-terminal)
prints the code in parentheses after the sentence it reports.

## Pair two Mac computers

You pair two computers once, over a Thunderbolt cable. Pairing covers both
directions and every share, and each share keeps its own access.

When you plug the cable in with RotorFS running on both computers, each Mac
shows the other in the Connections view, joined by a dashed cable, with **On
the cable, not paired** under its name. Click the other Mac to open its
panel, which shows a six-character pairing code over a **Pair…** button.
Both computers work out the code from their two identities, so the same two
computers always get the same code. Comparing the codes is how you check that
you're pairing with the right Mac: matching codes make a mix-up very unlikely.
If the codes don't match, the Mac on the cable isn't the one you expect, so
click **Cancel** on the Mac that asked and **Decline** on the other.

1. On either Mac, click **Pair…** in the panel for the other Mac. A sheet
   asks whether to pair with that Mac and shows the code again. Compare it
   with the code on the other Mac, then click **Pair**.
2. The other Mac shows the request with the same code. If RotorFS is running
   on that Mac, the request appears in its window, which opens if it was
   closed. If RotorFS isn't running there, a notification announces the
   request, as long as notifications are on.
3. On the other Mac, compare the code and click **Pair**. The two computers
   are paired.

The person at the other Mac can answer in three ways:

- **Pair** completes the pairing.
- **Later** puts the question off. The sheet closes, but on that Mac the
  request keeps waiting in the panel for the Mac that asked and in the menu
  bar until someone answers it or it expires; click **Pair…** in either place
  to bring it back.
- **Decline** refuses the request. The Mac that asked shows the refusal, and
  neither Mac keeps any record of the request.

A request expires after five minutes. If it's refused or expires, click
**Try Again** on the Mac that asked. If you change your mind while waiting,
click **Cancel** on the Mac that asked. RotorFS withdraws the request from
the other Mac within about fifteen seconds, and you can click **Pair…**
again whenever you're ready.

Once the two computers are paired, the sheet closes and the cable between
them turns solid. The panel for the other Mac is outlined for a few seconds
and lists the folders that Mac shares. Click **Connect** next to a folder to
open it.
When two or more folders can be opened and none is open yet, **Connect All**
above the list opens them all.

When two computers are joined by more than one cable, the Connections view
draws every cable but lists the other Mac once, and the sheet names the port
the pairing runs over.

### Unpair a Mac

To unpair a Mac, open it in the Connections view, click **Details…** in its
panel, then click **Unpair…** and confirm. You can also choose **Mac →
Unpair…** while its panel is open. The connections between the two computers
end, both forget their saved connections to each other's folders, and
neither can open the other's folders until you pair them again. No folder or
file is deleted, and a volume that's still in Finder stays there until you eject
it. If the other Mac is offline, RotorFS tells it later.

If you unpaired a Mac earlier and one of its folders is still in Finder,
eject that folder before you pair the two computers again, because RotorFS won't
pair with that Mac again while the volume is still mounted.

## Share folders

The README's [Quick start](../README.md#quick-start) and
[Share from Finder](../README.md#share-from-finder) sections show how to share
a folder. You can start from **Share Folder…** in the RotorFS window's toolbar
or in the menu bar, or choose **File → Share Folder…** (⌘N). You can also drag
a folder from Finder onto the RotorFS window or onto RotorFS's icon in the
Dock: the **Share a Folder** sheet opens with that folder chosen. Drag one
folder at a time; an app or another package doesn't count as a folder. A share
is named after its folder, with a number added if another share already uses
that name. Several paired computers can have the same share open at once. You
can share a folder only after setup is done: see
[When the checklist comes back](#when-the-checklist-comes-back).

### Access

Each share is **Read Only** or **Read & Write**, and the setting applies to
every paired Mac; you can't set access per Mac. Other computers can open
the files in a read-only share but not change them, and can change and delete
the files in a read-and-write share.

To change access, click the **…** button next to the folder under **This
Mac** in the sidebar and choose **Change Access…**, then confirm.
Control-clicking the
folder opens the same menu, and **Folder → Change Access…** does the same
for the folder you selected. RotorFS briefly stops that share and
disconnects every Mac using it; computers using your other shares stay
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

The steps are in the README, under
[Stop sharing or remove a share](../README.md#stop-sharing-or-remove-a-share).
You can also turn a share's switch off in the menu bar or choose **Folder →
Stop Sharing** for the folder you selected. While the switch is off, other
computers see the folder as not being shared, and every Mac that had it open
is disconnected. The share stays off, even after you log in again, until you
turn the switch back on.

While another Mac has the folder open, the share's row says so:
**MacBook Pro is using it.** for one Mac, or **3 computers are using it.**
for several. Turning the switch off then asks first. The alert says which
Mac, or how many computers, will be disconnected and, when one of them can write
to the folder, that changes in progress might not be saved. Click **Stop
Sharing** to go ahead or **Cancel** to leave the share on. A share that no Mac
is using stops without asking.

### Remove a share

Removing a share with **Remove Share…** disconnects every Mac that has it
open and forgets the share; the folder, its files and your pairings are
unchanged. RotorFS always asks first, and the alert says which Mac, or how
many computers, it will disconnect. A Mac that had opened the folder can then
clear its saved connection; see
[Forget a saved connection](#forget-a-saved-connection) below.

## Open folders from another Mac

When you click **Connect** next to a folder in the panel for the sharing Mac,
RotorFS mounts the folder, opens it in Finder and saves the connection, so
the folder stays in the panel until you forget it. The folder's row then
offers **Show in Finder**, and **Copy Path** in the folder's **…** menu
copies where the volume is on your Mac.

Apps use the volume as they would a local disk. They can list folders, read
file information and free space, create, delete, truncate and atomically
rename files, and use symbolic links. The README lists the exceptions under
[Limitations](../README.md#limitations).

The first time a folder uses Thunderbolt RDMA (on connect, reconnect or an
upgrade to RDMA; never over TCP) while **Read ahead in large files** is on,
macOS asks once whether RotorFS may access files on a network volume. Click
**Allow** so RotorFS can read large memory-mapped files ahead in parallel (on
Read Only folders, and on Read & Write folders for files your Mac doesn't have
open for writing; after your Mac writes a file, read-ahead resumes for it once
macOS closes its cached handle, or after you eject and connect the folder
again). If you decline, folders still mount and read normally; you can allow
it later under **System Settings → Privacy & Security → Files & Folders →
RotorFS → Network Volumes**, then eject the folder and connect it again. To
skip both read-ahead and the prompt, turn off **Read ahead in large files** in
**Settings → Advanced** before you connect.

**Connect**, **Connect All** and **Reconnect** need Finder integration. While
it isn't on, they're dimmed. To turn Finder integration back on, see
[When the checklist comes back](#when-the-checklist-comes-back).

### Which route a folder takes

When you click **Connect**, RotorFS first tries the RDMA routes over the
Thunderbolt cable, one at a time. If none answers, it tries the TCP routes at
the same time, preferring the cable, then wired Ethernet, then Wi-Fi, then
any other network. So if the two computers can reach each other only over
the network, the folder opens over the network. If RotorFS can't reach the
sharing Mac at all, check that it's awake and on the same network as your
Mac, or connect the two computers with a cable.

macOS gives each Thunderbolt port three RDMA connections, shared by all the
apps on a Mac. RotorFS uses one RDMA connection per cable, and it counts
against the port at each end. All the folders that the two computers open
from each other over that cable share it, in both directions. RotorFS closes it
once no folder uses the cable. If other apps that use RDMA hold all of a
port's connections, that cable's RDMA route doesn't answer, and the folder
opens over another route; see
[A folder can't use RDMA although the cable is plugged in](#a-folder-cant-use-rdma-although-the-cable-is-plugged-in).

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
connections automatically** in **Settings → Connections**. The same applies to
extra cables you plug in after a folder opened, if **Use multiple Thunderbolt
links** was on when the folder opened and is still on. If the folder opened
with it off and it's on now, the row asks you to eject the folder in Finder
and click **Connect**. While it's off, the row doesn't mention the extra
cables.

With two to four cables on standalone ports (Thunderbolt ports taken out of
the Thunderbolt Bridge) and **Use multiple Thunderbolt links** turned on,
RotorFS reads and writes the folder over every cable whose RDMA route answers.
The folder still opens if only one of them does. Reads get faster with each
cable. Writes gain less: in tests, four files written at once went about 25%
faster over two cables than over one, and a single file a little faster. To
set up the ports, see the guide to
[Thunderbolt connections with IPv6](THUNDERBOLT_IPV6.md).

If one of those cables loses its link while the folder is open, RotorFS
immediately downgrades the folder's connection to the cables still up, without
a notification, even with **Reconnect folders automatically** turned off. The
folder's row says **Reconnecting…** meanwhile, and apps wait a few seconds
rather than getting an error: a read in flight runs again, and a write in
flight fails. When the cable comes back, RotorFS upgrades the connection
again, as for any faster link. A file an app has open after it was deleted, or
after the other Mac moved or replaced it, doesn't carry over to the downgraded
connection: the app's next use of it fails. If RotorFS can't downgrade the
connection to the cables still up, the folder is interrupted; see
[When a connection is interrupted](#when-a-connection-is-interrupted).

### When a connection is interrupted

If a folder loses its route, its volume stays in Finder, and RotorFS says on
the folder's row what happened and what to do next. The row says that the
other Mac ended the connection when that Mac closed it, for example by
turning the share off, and **Disconnected unexpectedly.** when the link
dropped. For a read-and-write folder, RotorFS also warns that changes in
progress might not have been saved.

RotorFS offers **Reconnect** when all of these are true:

- The volume is still mounted, and it's still the one RotorFS mounted.
- The background service that mounted it is still running.
- The two computers are still paired.

Clicking **Reconnect** resumes that same volume over whichever route works
now, so a folder opened over Thunderbolt comes back over the network when the
cable is out. The volume keeps its place in Finder, its name and its files;
only the route under it changes. A file that an app has open after it was
deleted, or after the other Mac moved or replaced it, can't come back: the
app's next use of it fails.

With **Reconnect folders automatically** turned on in
**Settings → Connections**, as it is by default, RotorFS does the same by
itself. It tries within seconds, then less often, up to every five minutes,
for an hour, and again whenever a cable or network comes back. Meanwhile the
folder's row says **Reconnecting…**, between attempts too. To try right
away, click the **…** button next to the folder and choose **Reconnect
Now**. RotorFS waits up to a minute for its first attempt to reconnect before
it notifies you that a connection was interrupted, so you aren't notified when
a connection comes back within seconds. If a connection drops again within ten
minutes of coming back, RotorFS notifies you at once. After the hour, or with
the switch off, the row asks you to click **Reconnect**.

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
RotorFS won't forget a connection while its volume is mounted. Then click
the **…** button next to the folder in the panel for the sharing Mac, choose
**Forget Connection…** and confirm. **Folder → Forget Connection…** does the
same for the folder you selected. Only the saved connection goes: the
computers stay paired, and the files on the sharing Mac are untouched.

If the sharing Mac removes a share you had opened, eject the volume, then
click **Forget Connection…** on the folder's row to clear it.

## Settings

Settings (⌘,) has four tabs: **General**, **Connections**, **Advanced** and
**Status**. It opens on the tab you left. In Settings, one or two sentences
under each switch say what it does; the tables here say more.

### General

| Switch | Default | What it does | Cost | When a change applies |
|---|---|---|---|---|
| **Open at login** | Off | Opens RotorFS in the menu bar, without its window, when you log in. Sharing doesn't depend on it, because the background service starts at login by itself. If macOS hasn't approved the login item, click **Open Login Items Settings…** under the switch to allow it. | — | At your next login |
| **Show in menu bar** | On | Shows the RotorFS menu bar item. With it off, RotorFS stays in the Dock, so you can always get back to it. | — | Right away |
| **Show notifications** | On | Lets RotorFS notify you when another Mac asks to pair with this one or a connection is interrupted. macOS also has to allow them: the first time, click **Turn On…** under **This Mac** in the window's sidebar or under the switch. If macOS blocks them, for example because you declined its prompt, click **Open System Settings…** under the switch and allow RotorFS notifications there. | — | Right away |

### Connections

These switches apply on your Mac, to the folders it opens from other
computers.

| Switch | Default | What it does | Cost | When a change applies |
|---|---|---|---|---|
| **Reconnect folders automatically** | On | When a connection ends and its volume is still in Finder, RotorFS tries to reconnect it by itself. See [When a connection is interrupted](#when-a-connection-is-interrupted). With it off, a folder waits for you to click **Reconnect**, except that when one of a folder's several cables loses its link, RotorFS still downgrades the folder's connection to the others. | — | From the next attempt |
| **Upgrade connections automatically** | On | When a faster route to the sharing Mac comes up, such as the cable while the folder uses the network, another cable, or Ethernet while it uses Wi-Fi, RotorFS upgrades the folder's connection to it without ejecting the folder. See [Which route a folder takes](#which-route-a-folder-takes). With it off, click **Use Faster Link** on the folder's row. | Apps using a folder wait a few seconds while RotorFS upgrades its connection | From the next connection upgrade |
| **Use multiple Thunderbolt links** | On | When the two computers are joined by two to four cables on standalone ports, RotorFS reads and writes folders over all of them at once. | — | After you eject the folder in Finder and connect again: a folder that RotorFS reconnects, or whose connection RotorFS upgrades to a faster link, keeps the setting it opened with, except that while this switch is off, cables you plug in don't join a folder that's open |

Under them, **Thunderbolt ports RotorFS can use** has one switch for each
Thunderbolt port of your Mac, all on by default. A port is named by where it
is, such as **Back, far left**, and says **Cable connected** while a cable to
another Mac is in it. Turn a port off to leave its cable to another app that
uses RDMA:

- A cable carries folders only if both computers have its port on. Each Mac
  sets its own ports.
- A port that is off still finds the Mac on the other end of its cable and
  pairs with it.
- A folder your Mac opened that was using the port keeps running. RotorFS
  downgrades its connection to the cables that are left, or to the network
  when that was its only cable, and apps that are reading or writing it wait
  for a moment. A folder whose connection can't be downgraded that way is
  interrupted after about twenty seconds, and reconnects like any other.
- Paired computers tell each other which of their ports are off, as soon as
  one changes. On the other Mac, the folders from your Mac that
  use Thunderbolt keep running the same way: each connection is chosen
  again without that cable, and apps wait for a moment. The other Mac stops offering that cable, and
  uses it again once you turn the port back on, if **Upgrade connections
  automatically** is on there.
- A Mac that can't be reached when the port changes, or has an earlier
  version of RotorFS, isn't told. Its folders that were using the cable
  keep running for about twenty seconds. They are then interrupted, and
  reconnect over another cable or the network if **Reconnect folders
  automatically** is on; with it off, click **Reconnect**. Its folders may
  go on saying **Thunderbolt is available.**, and **Use Faster Link** there
  finds nothing faster until you turn the port back on.
- For a cable that is part of the Thunderbolt Bridge, the other Mac can't
  tell which of its cables the port is on, and goes on offering it.
- When every cable to a Mac is on a port that is off, its folders use the
  network, and each folder's row says
  **The cable is on a Thunderbolt port that is off for RotorFS in Settings.**
  When the port that is off is on the other Mac, the row says
  **The cable is on a Thunderbolt port that is off for RotorFS on the other
  Mac.**
- Turning a port back on is like plugging its cable in: RotorFS upgrades the
  connection of each folder that can use it, if **Upgrade connections
  automatically** is on.

A change applies within about ten seconds, and nothing has to be ejected.

### Advanced

These switches trade processor time or background work for speed, or for
seeing other computers and their changes sooner.

| Switch | Default | What it does | Cost | When a change applies |
|---|---|---|---|---|
| **Use extra processor cores for shared folders** | On | On the sharing Mac: uses up to two more processor cores per Thunderbolt link to speed up reads from other computers. | More processor time on the sharing Mac, only while another Mac reads | Right away; a read already in progress finishes with the old setting |
| **Use an extra processor core for small reads** | On | On your Mac: speeds up apps that read many small pieces of a file, by about 10%. | One more core on your Mac for each folder an app reads this way, while those reads are coming in | Right away |
| **Read ahead in large files** | On | On your Mac: speeds up large memory-mapped (and cached sequential) reads, such as loading AI models over Thunderbolt RDMA from a Read Only folder, or from a Read & Write folder for files your Mac doesn't have open for writing. | Extra processor time while scanning, and macOS asks once for Network Volumes access the first time a folder uses Thunderbolt RDMA (on connect, reconnect or a faster-link upgrade; never over TCP) | Turning off pauses read-ahead on connected folders within about a second; turning back on resumes within about a second on folders where read-ahead was already running, and takes effect on connect or resume for folders connected while it was off |
| **Recheck missing items from other computers** | On from macOS 27.2; off and unavailable before it | On your Mac: lets an app find a file or folder within seconds when another Mac created it after the app first looked for it, except at the top level of a shared folder. See [Troubleshooting](#a-file-created-on-another-mac-cant-be-found). | A little extra work on both computers, and the first look into a folder after a recheck takes a little longer | Right away |
| **Watch for items removed on other computers** | On | On your Mac: when another Mac deletes, moves or replaces a file or folder, macOS on your Mac forgets the old one within about 5 seconds, so you can make a new one with that name. See [Troubleshooting](#a-name-another-mac-deleted-is-still-taken). | A check every 5 seconds while a folder from another Mac is connected, a little work on both computers | Right away |
| **Look for paired computers on the network** | On | On your Mac: shows a paired Mac that is on Ethernet or Wi-Fi as online in the Connections view before any of its folders is open. With it off, such a Mac is online while one of its folders is open, and you can still connect its folders from its panel. | RotorFS checks once a minute for each paired Mac that is not online, which may wake a Mac that is asleep | From the next check |

### Status

**Status** always shows the setup checklist, while **This Mac** in the
window's sidebar shows it only until every item is done. **Status** also shows
the identifier of the build that's running. Include that identifier when you
report a problem.

## Menu bar

The menu bar item has every Mac and folder the Connections view has, so you
can open folders from other computers and turn shares on and off without
opening the window. **Share Folder…** and **Pair…** start from the menu bar too,
then open the window for the folder dialog or the pairing code. A Mac that's
asking to pair with this one is listed first, with its pairing code; click
**Pair…** next to it to answer in the window. **Open RotorFS** opens the
window. While Finder integration isn't on, a notice at the top of the menu
says so, with an **Open System Settings…** button, and **Connect** is
dimmed.

Next to the name of each paired Mac you'll see the route and, while data is
moving, the read (↓) and write (↑) rates for that Mac. When two or more
computers have the same folder from this Mac open at once, RotorFS can't tell
their traffic apart, so that traffic counts only in the totals in
**Monitoring**.

A badge on the menu bar icon means the background service needs attention
or is unavailable, or a Mac is asking to pair with this one.

Quitting RotorFS closes the app but leaves background sharing on. The first
time you quit while a folder is shared or open, an alert says so, once:
shared folders stay on, and folders from other computers stay open. Click
**Quit** to quit, or **Cancel** to go back. To stop sharing a folder, turn
off its switch; to close a folder from another Mac, eject it in Finder.

## Use RotorFS from Terminal

The `rotorfs` command connects a folder and ejects its volume from Terminal or
over SSH, for a Mac you reach without its screen, such as a Mac mini in a rack.
It does the everyday steps only: pairing, sharing a folder and settings stay
in the app.

The command is inside the app, at
`/Applications/RotorFS.app/Contents/Helpers/rotorfs`. Run it by that path, or
link it into a folder on your path yourself.

To run it as `rotorfs` without a link of your own, install RotorFS with
[Homebrew](https://brew.sh), which installs the app from the release's disk
image and links the command onto your path:

```sh
brew install --cask dev7a/tap/rotorfs
```

If you installed RotorFS from the disk image, first remove that copy with
steps 1 to 3 of [Uninstall](#uninstall), because Homebrew doesn't replace a
copy that it didn't install. Your shares, saved connections and pairings carry
over. In a one-line SSH command, give the full path, as in
`ssh mini /opt/homebrew/bin/rotorfs list`, because Homebrew's folder is on your
path only in a login shell.

| Command | What it does |
|---|---|
| `rotorfs list [--refresh] [--json]` | Lists each paired Mac, the folders it shares, which of them are connected and where their volumes are. The folders are the ones the background service listed last; `--refresh` asks each paired Mac for its folders first. |
| `rotorfs connect <folder> [--from <mac>] [--timeout <seconds>]` | Connects the folder as **Connect** does, waits until its volume is mounted and prints the volume's path. If no folder the background service listed has that name, the command asks each paired Mac for its folders once and looks again. An interrupted folder whose volume is still mounted is reconnected. A folder whose volume is still mounted from an earlier session has to be ejected first, and the command says so. While another folder is still connecting, the command waits for it first. It waits 60 seconds unless `--timeout` sets another limit. |
| `rotorfs eject <folder> [--from <mac>] [--force] [--timeout <seconds>]` | Ejects the folder's volume, as an eject in Finder does. `<folder>` can also be the path where the volume is mounted. The command ejects only volumes that RotorFS mounted for this user. If processes have files open on the volume, the command names them and stops: quit them, or add `--force` to eject anyway, which makes them lose those files and can lose changes not yet sent to the sharing Mac. The command names itself when it holds the volume, for example when its output goes to a file on the volume. The check for open files and the eject take 30 seconds at most, unless `--timeout` sets another limit; when the check doesn't finish in that time, the command stops with status 6, unless you add `--force`. The command then checks, for up to 10 seconds more, that macOS has unmounted the volume, and says it is ejected once macOS doesn't list it. |
| `rotorfs status [--json]` | Shows the build of the background service, and each saved connection with its state and where its volume is. It also says when RotorFS is still waiting to open a volume. |
| `rotorfs help` | Lists the commands. |
| `rotorfs --version` | Shows the version and build of the command. |

`<folder>` is the folder's name as RotorFS shows it. When two paired Mac
computers share folders with the same name, add `--from` with the name of the
Mac. Messages go to standard error, and `--json` prints one JSON object on
standard output, for scripts. On a terminal, a control character in a name,
which the paired Mac chooses, shows as the replacement character �, and
`--json` writes it as a `\u` escape. Control-C stops the command and cancels
its request, and so does closing the SSH session. A folder that has already
started connecting goes on connecting, and `rotorfs status` shows it. A signal
the command was started to ignore stays ignored, so `nohup rotorfs connect …`
keeps waiting after the SSH session closes. After `rotorfs eject`, RotorFS
keeps the saved connection, as after an eject in Finder, so the folder stays
listed and `rotorfs connect` or **Connect** opens it.

The command has these requirements and limits:

- **Someone logged in at the screen.** The command talks to the background
  service, which runs only while its user is logged in at the screen of the
  Mac. Over SSH, log in as that user. With nobody logged in at the screen, the
  command reports that the background service isn't running. On a Mac
  without a display, turn on automatic login for the account that uses
  RotorFS; macOS allows automatic login only while FileVault is off.
- **Setup happens at the screen.** Turning on Finder integration, allowing
  background sharing, the permission prompts at the first mount and pairing
  all need someone at the screen. Use Screen Sharing for these once, and
  again for Finder integration after every update, because replacing the app
  turns Finder integration off.
- **Open RotorFS after you install or update it.** The first time a new copy
  of RotorFS starts, macOS can ask at the screen whether to open it. Until
  someone answers, the command waits and prints nothing, and `--timeout`
  doesn't end the wait. macOS can ask even if you haven't opened RotorFS,
  because its background service can start by itself. So open RotorFS once, at
  the screen or through Screen Sharing, and answer macOS before you use the
  command over SSH.
- **Answer the network volume prompt first.** The first time a folder uses
  Thunderbolt RDMA, macOS asks at the screen whether RotorFS may access files
  on a network volume. The folder works in the meantime, but macOS can't eject
  its volume until someone answers. `rotorfs connect` and `rotorfs status` say
  when RotorFS is waiting, and `rotorfs eject` stops with status 4, even with
  `--force`. Answer the prompt at the screen or through Screen Sharing; macOS
  asks once. To avoid the prompt, turn off **Read ahead in large files** in
  **Settings → Advanced** before you connect.
- **Ejecting over SSH needs an administrator account.** macOS asks a standard
  account for an administrator's password before it ejects the volume, and an
  SSH session can't show that prompt, so the command stops with status 5.
- **Eject before you update.** On a Mac you reach over SSH, eject each
  volume with `rotorfs eject` before you replace the app. If you installed
  RotorFS with Homebrew, `brew upgrade` replaces RotorFS too: eject every
  RotorFS volume and quit RotorFS before you run it.
- **The same build as the background service.** The command works only with
  the background service of its own build, so use the one inside the installed
  app. A copy of the command from another build of RotorFS, such as the one on
  a newer disk image, reports that the background service is from a different
  version and stops with status 3.
  While RotorFS is [finishing an update](#finishing-an-update), the command
  reports that the background service isn't running or isn't responding, or
  that it is from a different version, and stops with status 3; try again
  once the update finishes.
- **Turn RotorFS off and on after the first update with the command.** After
  you update from a version of RotorFS without the `rotorfs` command, the
  command stops with status 3 and says that the background service started
  before RotorFS was updated. When no volume is mounted on this Mac and no
  other computer is using its folders, turn RotorFS off and on in
  **System Settings → General → Login Items & Extensions**, and the command
  works. Logging out of the Mac and back in, or restarting it, works too.

The command exits with status 0 when it succeeds. The design of the
[command-line tool](COMMAND_LINE_TOOL.md#exit-status) lists the other exit
statuses, such as 3 when the background service isn't running and 4 when the
volume is busy, and explains how the command reaches the background service.

## Update, reset or remove RotorFS

### Finishing an update

The README's [Update](../README.md#update) section has the steps. On a Mac
you reach over SSH, eject each volume with
[`rotorfs eject`](#use-rotorfs-from-terminal) before you replace the app. Your
shares, saved connections and pairings carry over, and RotorFS updates them
for you if a new release stores them differently. While you update a Mac,
other computers that have its folders open keep using them: the background
service from the old copy keeps those folders available until the other
computers eject them, then restarts as the new version on its own. A RotorFS
volume still mounted on this Mac holds the update the same way. A shared
folder that no other Mac is using doesn't hold the update up, and other work
in progress, such as a pairing or an access change, holds it for six minutes
at most.

Until the old background service stops, RotorFS on this Mac says it's
finishing an update: **This Mac** in the sidebar reads **Updating** over the
setup checklist, and **Background sharing** says what the update is waiting
for. Meanwhile, you can't open folders from other computers, change what
this Mac shares or pair with another Mac. Updating the other computers ends
the wait, because their first update step ejects their RotorFS volumes.

After the update, the sidebar keeps showing the checklist until you turn
Finder integration back on. For what has to wait until then, see
[When the checklist comes back](#when-the-checklist-comes-back).

If RotorFS keeps saying it's finishing an update when no volume is mounted
on this Mac and no other Mac is using its folders, turn RotorFS off and on in
**System Settings → General → Login Items & Extensions**, as the app
suggests.

If a copy of RotorFS was still open when the new one replaced it, that copy
asks you to quit it and open RotorFS again.

### Reset RotorFS

RotorFS offers a reset only when it can't read its saved configuration on this
Mac. The README explains why that happens and how to keep a configuration that
a newer release saved; see
[RotorFS offers to reset itself](../README.md#rotorfs-offers-to-reset-itself).
Until you decide, RotorFS leaves the file as it is, and puts **Reset
RotorFS…** under **This Mac** in the window's sidebar, in the menu bar and in
**Settings → Status**.

A reset forgets the folders this Mac shares, its saved connections and the
computers it is paired with. It keeps your folders and their files, your
RotorFS identity in the Keychain and your RotorFS preferences. Before you
reset, eject every RotorFS volume in Finder; RotorFS won't reset while one is
mounted. Afterwards, each Mac that was paired with this one has to unpair
from it before the two computers can pair again: on that Mac, click **Unpair…**
in the details for this Mac.

### Uninstall

1. Eject every RotorFS volume in Finder. A volume opened from another Mac
   stays mounted once RotorFS is gone but stops working, and changes it
   hasn't sent yet are lost.
2. Quit RotorFS. Finder doesn't move an app that's open to the Trash.
3. Drag RotorFS from **Applications** to the Trash. If you installed RotorFS
   with Homebrew, run `brew uninstall --cask rotorfs` instead: it deletes the
   app and the `rotorfs` link Homebrew made.

About 10 seconds later, RotorFS's background service stops sharing the
folders on this Mac and quits, whether or not you empty the Trash. Other
computers that had those folders open see them disconnect. To undo, choose **Put
Back** in the Trash or install RotorFS again; sharing starts again within a few
seconds, without opening the app. If you installed it again, macOS can first
ask whether to open RotorFS: answer at the screen or through Screen Sharing.

RotorFS can stay listed in **System Settings → General → Login Items &
Extensions** after you delete it. The entry does nothing without the app.

If you restart or log out while RotorFS is still in the Trash, macOS
sometimes starts its background service from there. It shares nothing and
keeps restarting quietly until you empty the Trash. If you then put RotorFS
back or install it again, open it once to bring sharing back.

Deleting the app keeps RotorFS's configuration: the folders this Mac
shares, its saved connections and the computers it is paired with. To remove it
too, delete these folders after the app:

- `~/Library/Containers/com.dev7a.RotorFS` and the other folders in
  `~/Library/Containers` whose names start with `com.dev7a.RotorFS`
- `~/Library/Group Containers/BV5XC39R5P.com.dev7a.RotorFS.ipc`
- `~/Library/Group Containers/BV5XC39R5P.rotorfs`

Your RotorFS identity stays in the Keychain. On each Mac that was paired
with this one, you can click **Unpair…** in the details for this Mac.

## Troubleshooting

### A folder can't use RDMA although the cable is plugged in

If other apps that use RDMA hold all of a Thunderbolt port's RDMA connections
on your Mac, RotorFS opens the folder over a slower TCP route instead. The
folder's row says **Another app is using all the RDMA connections this
Thunderbolt port allows, so RotorFS can't use the faster link.** Quit the app
that uses RDMA on that port, then click **Use Faster Link** to upgrade the
connection, or keep using the slower one. If the folder couldn't connect at
all, quit that app, then click **Connect**.

If the full port is on the sharing Mac, your Mac can't tell, and the
folder's row says only **Thunderbolt is available.** Quit the app that uses
RDMA on the sharing Mac, then click **Use Faster Link**.

### A file created on another Mac can't be found

When an app looks for a name on a RotorFS volume and finds nothing, macOS
remembers that the name is missing. So if an app on your Mac looked for a
file or folder before another Mac created it, macOS keeps reporting
`No such file or directory` for that name on your Mac, even though folder
listings show it.

With **Recheck missing items from other computers** turned on in
**Settings → Advanced**, as it is by default on macOS 27.2 or later, the item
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
**Watch for items removed on other computers** turned on in
**Settings → Advanced**, as it is by default, RotorFS has macOS forget the old
item within about 5 seconds, unless an app on your Mac still has it open. Right
after you connect, and when the other Mac changes thousands of items at once, it
can miss some; those free up as with the switch off. With the switch off,
making a file there still works, and the name frees up for a folder or alias
once something on your Mac looks at the old item, such as `ls -l` of the
name, from about 10 seconds after your Mac last looked at it.

### A folder shows `Stale NFS file handle`

macOS also remembers which folder each name leads to. If the sharing Mac
deletes a folder and makes a new one with the same name, macOS on your Mac
still leads that name to the old folder. With
**Watch for items removed on other computers** on, RotorFS has macOS forget the
old folder within about 5 seconds. Otherwise, or in those first seconds, the
first app that lists the folder or opens something in it gets
`No such file or directory` once: RotorFS then has macOS forget the old
folder, and the next try finds the new one, at the top level of the shared
folder too. If an app keeps getting
`Stale NFS file handle` for the folder instead, eject the volume and click
**Connect**; as above, **Reconnect** doesn't help. The message mentions NFS,
but it's the standard macOS text for this error.

### Copying large files is slow

A copy can't go faster than the slower of two disks: the disk of the sharing
Mac, for files that aren't already in its memory, and the disk you copy to. A
file the sharing Mac read recently is usually still in its memory, and then
the disk you copy to sets the speed. In our tests, over two Thunderbolt 5
cables, copying the way Finder does ran at about 12.7 GB/s from memory on the
sharing Mac, as fast as the internal SSD of the receiving Mac could write,
and `ditto` at 10 to 11 GB/s. Files the sharing Mac had to read from its disk
copied at about the speed that disk reads them on the sharing Mac itself.

`cp` is slow on any volume that a file system extension provides, RotorFS
included. It copies a file without the file cache, one 1 MiB piece at a time,
each waiting for the last, and ran at about 2.4 GB/s in the same tests. The
`rsync` that comes with macOS also skips the cache and is slower still, about
0.3 GB/s even between two disks on the same Mac. Use Finder or `ditto` for
large files.
