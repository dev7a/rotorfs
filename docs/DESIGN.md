# RotorFS app design

This document defines the visual and interaction design of the RotorFS macOS
app as it ships. It covers the window and its two views — Map and
Monitoring — their cards, rows, sheets, alerts and popovers, the menu bar
extra, the menus, the app shell, notifications, and Settings. Every string,
size and identifier below is taken from the source files named under
[Source map](#source-map).

The app targets macOS 27 and uses SwiftUI throughout. Custom drawing is limited
to the Map's cards, the link between them, the sparkline, and the Monitoring
gauges and chart. Monitoring is drawn from the Map's own parts rather than from
copies of them, so a tint, a symbol or a spoken prefix has one home and the
two views cannot drift apart.

## Overview

RotorFS has one main window beside the Settings window (⌘,) and the menu bar
extra. The window has two views, switched by a segmented control in the middle
of its toolbar and by View › Map (⌘1) and View › Monitoring (⌘2). The Map is
the window's home: This Mac's card on the left, every other Mac's card on the
right, and the link between them. A Mac's folders are its rows, so there is no
separate page for connections and none for pairing; a Mac's card carries the
link facts that reach it. Monitoring is the link's activity: the aggregate, the
split per Mac, and the sessions. The toolbar carries `Share Folder…` on both
views, and on Monitoring the time range before it.

The menu bar extra is the same inventory in a 340 pt column, grouped per Mac.
It is the app's resident surface: the window can be closed and sharing
continues.

Nothing about the app is arranged by category. The two views draw the same
Macs and the same folders: the Map is where they are acted on, and Monitoring
is what they are doing. There is no wizard and no first-run flow of its own: a
Mac that has just been installed opens on the Map, with a welcome over the
setup checklist on This Mac's card and a dashed invitation where the other Mac
will be.

## Design principles

1. **One Mac, one card.** A card is keyed by the Mac's identity fingerprint,
   so the same Mac keeps the same card whether it is reached through a pairing
   record, a discovery row, or a saved connection under a revoked epoch. Two
   revoked epochs of one Mac do not make two cards.
2. **A connection is Connected or Not Connected, never a switch.** RotorFS
   mounts a volume but never unmounts one, so a folder row's trailing control
   is a verb such as Connect, Reconnect or Show in Finder, never a switch.
   While its volume is mounted, the row's menu states
   `Eject in Finder to disconnect` where a Stop would otherwise be listed.
   Only a folder this Mac shares carries a switch, because starting and
   stopping a share is RotorFS's to do.
3. **One idea per row.** A row has a title, one status line, and a trailing
   control. Further lines appear only when the row's own state calls for them:
   one quiet note in secondary text (an availability, recovery,
   faster-link or more-links statement, or which Mac is using a folder this
   Mac shares, never a fault); and the sentence behind an orange warning glyph
   when the row needs the user. Where the volume is on this Mac is the row's
   tooltip, not a line. After a read & write session was interrupted,
   `Some in-progress changes might not have been saved.` follows as an orange
   line of its own, under the attention sentence or under the available-again
   note. Where the refusal has a one-press recovery, that button sits under
   them, and so does `Forget Connection…` on a row with nothing else left to
   do. Everything else is in the row's `…` menu, which is always drawn and is
   also its context menu.
4. **Controls express state where a control exists.** A shared folder that is
   running is an on switch, not a pill beside a button.
5. **The app does not explain itself inline.** One footer sentence per surface,
   and only where the behavior is not otherwise visible. Longer explanations
   are `.help()` tooltips or are removed. The first-run welcome and the setup
   items' purposes are the exception, and they withdraw once they are done.
6. **Destructive and pairing-changing actions are confirmed in a system alert**
   with the standard button layout, and the window presents one flow at a time.
   The [decision sheet](#request) is the one exception, and carries its own
   reason: it is already showing the code and saying what a mismatch means, so
   the alert its `Decline` would raise would only ask what the sheet asks.
7. **Accessibility labels and identifiers are part of the design.** Every card,
   row, sheet and popover carries a stable identifier. Cards, rows and the Mac
   details popover carry a combined label that reads as a sentence; a sheet and
   Monitoring's Activity card label their parts instead (the code line, the
   Folder row, each gauge and the chart), so their controls stay separately
   reachable.
8. **What is copied is the canonical value, not the displayed one.** A path
   shows abbreviated and copies absolute; a fingerprint shows grouped and
   copies unspaced; a pairing code shows `7K2 · F9Q` and copies `7K2F9Q`; a
   report chip and `Copy Report` copy the report line: the RFS code, the
   sentence and its recovery, then the build, the Mac, the route and the time.
9. **Motion is optional and slow.** The cable's highlight, the node's breath,
   rolling digits, cards and rows that fade in and out, the cable drawing solid
   when two Macs pair and the checkmark after Connect all stop under Reduce
   Motion, and the cable's two stop while the window is not on screen. None is
   the only sign of anything: the words and figures say it too, and nothing
   waits for an animation.

System containers are used where the platform supplies one: alerts,
sheets, popovers, context menus, the window's toolbar and its segmented
switcher, Settings' tabs, Monitoring's sessions table, and grouped `Form`s —
the Share a Folder sheet and Settings' panes. The Map, its cards and its link
are custom drawing, defined here.

## The window

`RotorFSWindowView` is the shell: the selected view, the toolbar's switcher,
and every sheet and alert the app raises. There is no sidebar: two views do not
need a source list, and the 200 pt one took kept the window from sitting beside
another on a laptop's screen.

The scene is `Window("RotorFS", id: RotorFSSceneID.management)`. It keeps
`RotorFS` as its own name — that is what its item in the Window menu is called
and what `openWindow(id:)` targets. The window draws no title: it is not titled
with the app's name, and the switcher already says which view is in front
(`.toolbar(removing: .title)`). It still has one for VoiceOver and the Window
menu, the selected view's name (`.navigationTitle`). Nothing keys off the
title; every window rule reads the tag the root view puts on its window
(`RotorFSWindowTag`).

The window presents every sheet and alert the app raises, whichever view is
selected. The pairing sheet, the decision sheet, Share a Folder and the
confirmations belong to the shell and not to the Map, so a pairing request
that arrives while the reader is on Monitoring is asked there. One flow at a
time, in [One window, one flow](#one-window-one-flow).

The performance model is observed for the window's life rather than the
Map's. The one-second poll therefore runs while Monitoring's history is on
screen, and the minute is one continuous run across a switch between the two
rather than a run that splits wherever the reader changed view.

**The switcher.** Map and Monitoring as a segmented `Picker` in the toolbar's
principal place, where the guidelines allow a segmented control to switch
views. The two segments are equal, 98 pt each, so the longer word sets them.
Its tooltip is `Switch between the Map and Monitoring` and VoiceOver calls it
`View`. The View menu lists the same two views first, with ⌘1 and ⌘2 and a
checkmark on the one in front; the menu and the switcher read and set the key
window's own selection through a focused scene value, so they never disagree,
and a hidden toolbar still leaves both views a shortcut away. With no RotorFS
window key the two items are disabled. Switching views clears the
[selection](#selection-and-the-folder-and-mac-menus).

The window reopens on the view it was left on, as Settings reopens on its
pane: the view is saved as `RotorFSWindowPage` whenever it changes, and a first
launch opens on the Map.

**The toolbar** carries `Share Folder…` on both views, at its trailing edge:
`RotorFSShareFolderToolbarItem`, a `.primaryAction` item running the command
⌘N runs. Its title shows beside the `plus` glyph (`.labelStyle(.titleAndIcon)`),
because a plus alone says add, not what. The toolbar's glass fits an item
closely, so the button's label takes 4 pt a side, as Monitoring's range menu
does. The button is live once the service is reachable and this Mac's identity
exists and the window is not already asking something else; disabled, it
carries the reason as its tooltip, except while the service itself is away,
which This Mac's Background sharing item already says. Each view declares it
last in its own `.toolbar`, so a control that belongs to the view alone sits
before it; declared once on the shell, SwiftUI would put it first. The one such
control is Monitoring's time range, which is also View › Time Range: every
toolbar item is a menu command as well.

**Size and frame.** The scene's default size is 920 by 692 points (640 pt of
page under the 52 pt toolbar), and its minimum is 920 by 600 pt of page, with
`.windowResizability(.contentMinSize)`. The 920 is the Map's three columns —
This Mac's 300 pt card, the 240 pt link and the other Macs' 300 pt cards — and
40 pt either side. There is no narrow layout: a one-column Map was drawn and
dropped as impractical for an app that runs on a Mac. The window remembers its
frame: `RotorFSAppWindows` puts it back where it was left, at the size it was
left, and keeps saving both under `RotorFSWindow`. The saved frame is applied
on the next turn of the main queue, since SwiftUI gives a window its default
size after the view moves into it and would undo a frame restored any earlier.
`.restorationBehavior(.disabled)` stays, so the scene restores nothing by
itself; the window does not open at launch on its own
(`.defaultLaunchBehavior(.suppressed)`) and does not open on a login-item
launch.

**Full screen.** The window goes full screen and into a full-screen tile: its
green button is full screen, and Window › Full Screen Tile is on. SwiftUI sets
a window's full-screen behavior each time it updates the window, from the
scene and the activation policy. Without a role it makes a window the menu bar
label opens a full-screen auxiliary with a Zoom button, so the scene is
`.windowManagerRole(.principal)`. In an accessory app it gives the window none
at all, and keeps that until its next update: a window opened from the menu
bar, back from Hide or back from the Dock. So every presence pass of a regular
app calls `RotorFSAppWindows.allowFullScreen()`, which gives the RotorFS window
the behavior SwiftUI's own update gives it then. Settings keeps what SwiftUI
gives it.

**The Dock.** Open is not the same as on screen. A minimized window is open,
and so is every window of a hidden app: Minimize and Hide are undone from the
Dock and the app switcher, so both keep RotorFS's Dock icon and its Command-Tab
entry (`RotorFSAppPresence`). Only closing the last RotorFS window returns the
app to the menu bar. With `Show in menu bar` off the Dock icon is the one way
back to RotorFS, so the app stays in the Dock whatever is open.

**Drag and drop.** A folder dragged from Finder onto the window starts Share a
Folder with that folder, as `Share Folder…` does with the one its dialog
chooses. The window takes one item, while Share a Folder can begin, and draws a
3 pt frame in the accent, inset 6 pt with 14 pt corners, only for a drop it
will take; any other drag is forbidden and draws no frame
(`RotorFSFolderDropDelegate`). Whether the item is a folder is known only once
it is dropped: one that is not — a file, an app or another package, which is a
directory on disk and a single thing in Finder — is refused with the system's
beep rather than taken and ignored, and so is a folder Share a Folder then
refuses. A folder dropped on RotorFS's Dock icon does the same, in the window,
which comes forward to show it; one dropped while RotorFS is still launching is
held until launch has finished. The Dock takes folders through a document type
that offers RotorFS for nothing else.

The window draws no notice of its own. What the service says about itself
belongs to This Mac's card, in the checklist and its banner; a second notice
row over the columns would say it twice.

### Map

`RotorFSMapView` is one drawing: `RotorFSThisMacColumn`, then the link and
`RotorFSMacColumn`, top-aligned, 40 pt from the window's sides and 24 pt from
its top and bottom. With more than one Mac card the last two become
`RotorFSMapLinkColumn`, a row per card holding its segment and the card — the
same 540 pt, so every x position is where it was.

The drawing sits in the middle of the window while the window has room for it.
Once it does not — a Mac sharing many folders, or more Macs than fit — it
anchors to the top and scrolls as one page under the toolbar's scroll edge
effect (`.defaultScrollAnchor(.center, for: .alignment)` and `.top` for the
initial offset). The columns do not scroll separately, so a segment never
parts from its card and every row stays reachable at the 600 pt minimum height.
Nothing stands in a bar at the bottom of the window: what a first run needs to
be told, This Mac's card says over its checklist. A refresh in flight shows a
mini progress indicator labeled `Refreshing` at the bottom edge, and nothing
else is drawn there.

The Map's one toolbar item is the window's [`Share Folder…`](#the-window).

### Selection and the Folder and Mac menus

A click on a folder row, a shared folder's row or a Mac's own header line
selects it; a click on the page beside the cards selects nothing. A click on a
button inside a row selects that row too, so the menus follow what was last
touched. The selection is drawn as a list draws one: the accent at 0.2 behind
the row, a little wider than its words, grey in a window that is not the active
one, and with a 1 pt edge under Increase Contrast. VoiceOver hears the
selected trait and gets a `Select` action. Switching to Monitoring and closing
the window clear the selection.

The **Folder** menu lists `Connect` (or `Reconnect`), `Use Faster Link`,
`Show in Finder`, `Copy Path`; `Change Access…`, `Stop Sharing` (or
`Start Sharing`); `Forget Connection…`, `Remove Share…`. The **Mac** menu lists
`Pair…`, `Connect All`, `Copy Pairing Code`; `Unpair…`. A folder selected names
its Mac for the Mac menu too. `Pair…` acts on the card's own three cases: a Mac
just found opens the pairing sheet, a Mac asking to pair with this one opens
the [decision sheet](#request), and a pairing this Mac began and can resume
opens the pairing sheet again. Every command is always listed and enabled only
while the selection can take it, by the rule the row or the card applies to its
own button, and it runs through the verb the row or the card uses
(`RotorFSMapCommand`): a menu that hid what it could not do would teach nobody
what RotorFS can do.

## Cards

A card is 300 pt wide, 20 pt corners (`RotorFSCardChrome.cornerRadius`), 18 pt
of padding at the top and sides and 16 pt at the bottom. It fills the level
above the page, `.background.secondary`, as a grouped form's section does, and
draws a hairline round it in `.separator`: half a point, one pixel on every
screen a Mac ships with, and a whole point under Increase Contrast. The fill
alone is a step of a few per cent, which a dim screen or a bright room takes
away. A dashed card draws its dash in the hairline's place: a Mac that is not
paired yet, whose dash is what says so, and
[the waiting card](#the-waiting-card), whose dash makes it recede. For a Mac
that is pending or off the cable its picture is faded to 0.7 opacity and drawn
in grey, and its name is secondary, while its words and fill keep their full
strength (see [Color](#color)). The card is also the container shape of what it
holds, so a surface inside it can draw its corners concentric with the card's.

A card and a row arrive on the Map and leave it with a fade from very slightly
small (0.97), and a list that gains or loses a row moves its other rows
smoothly rather than jumping; under Reduce Motion they change in place.

Both Map cards share one header: the Mac's picture, then a text column whose
first line carries the Mac's name in Title 3, semibold, with the card's
trailing controls at its edge, and whose second line is the subtitle, spanning
the column. The name may wrap to a second line, so it is the line that can
afford to share the row; the subtitle, whose time must not be truncated, gets
the column's full 208 pt.

The header over a card's list is a caption in Callout, semibold and secondary,
in sentence case, as a grouped form writes a section header
(`RotorFSCardCaption`): `Setup` or `Shared from this Mac` on This Mac's card,
`Folders on <Mac>` on another Mac's. The menu bar extra uses the same two
headers for the two kinds of folder.

**A Mac's picture.** The window draws each Mac as Finder pictures its model:
the icon macOS declares for the model code the Mac advertises (`hw.model`,
such as `Mac15,14`), sized to where it stands. It is 44 pt on a card and in
the details popover, 64 pt on the pairing and decision sheets, and 32 pt in
Monitoring's rows. macOS draws these icons ahead at fixed sizes, among them
32 pt and 128 pt, so on a Retina screen a 32 pt row and a 64 pt sheet each take
a drawing pixel for pixel; a 34 pt row would take the 128 pt drawing at about
half size and look softer. A code this Mac's macOS does not declare as a Mac,
such as a newer model or a model name sent in place of a code, draws macOS's
picture of a Mac of no particular model. For a Mac that is away or pending the
picture is drawn in grey and faded, so a full-color model never reads as a Mac
on the link. RotorFS draws no Apple product itself. The menu bar extra's rows
use the family's SF Symbol on a tile: `macstudio`, `macmini`, `macbook` or
`macpro.gen3`, else `desktopcomputer`. The extra is a menu, and the system's
own menus draw devices as symbols.

### This Mac

Header: the Mac's picture, the Mac's name from `Host.current().localizedName`
(or `This Mac` when it has none), the subtitle `This Mac`, and at the trailing
edge a status dot and the headline. The dot and the headline sit on the name's
line, as the other card's shield does, so the two cards' trailing groups share
one baseline across the window.

The body takes one of three modes, decided by the setup checklist and whether
any folder is shared:

| Mode | When | Caption | Headline | Body |
| --- | --- | --- | --- | --- |
| Checklist | No share yet, setup incomplete | `Setup` | `One step left` with one item left, else `Setup`; `Updating` while RotorFS finishes an update and no item waits on the user | The welcome on a Mac never paired, then the three checklist items |
| Sharing | A share exists, setup incomplete | `Shared from this Mac` | `Ready`, `Needs attention` while the orange banner is up, or `Updating` while RotorFS finishes an update and no item waits on the user | The banner, then the shared folders |
| Ready | Setup complete | `Shared from this Mac` | `Ready` | The shared folders |

The status dot is orange while an item waits on the user — in checklist mode
and while the orange banner is up — gray beside `Updating`, and green
otherwise: a green `Ready` never sits above an orange banner, and an update
RotorFS finishes on its own is not setup left to do. An item that needs
approval or failed outranks the update in the headline, the dot and the
banner alike.

After an update the app often cannot tell whether any folder is shared: the
background service from before cannot answer it, so the shares it last knew
are gone with the process that knew them. The card then falls back to
checklist mode, under its `Setup` caption, which names the list beneath it,
and an `Updating` headline with a gray dot, which says what is going on.

**The welcome.** On a Mac being set up for the first time — the checklist is
the card, this Mac has never paired with another, and RotorFS is not merely
finishing an update — `Welcome to RotorFS` (Headline) stands over the
checklist with one sentence in secondary Subheadline: `Set up this Mac, then
join another with a Thunderbolt cable. RotorFS stays in the menu bar and keeps
sharing after you close this window.` It is the one thing about RotorFS a
window cannot show: closing it stops nothing. A Mac merely found on the cable
does not take the welcome away; pairing does
(`showsWelcome(_:hasPairedBefore:)`).

The three items are **Background sharing**, **Finder integration** and
**Identity**. They keep these names, which the error sentences use too. Each is
done (green check), pending (gray clock), updating (gray arrows), needing
approval or failed (orange triangle), with its own detail line and, where one
applies, a remedy button inline: `Open System Settings…` or `Try Again`. While
an item is not done it says what it is for, in secondary Subheadline over its
detail: `Keeps your folders shared after this window closes.`, `Lets folders
from other Macs open in Finder.` and `Lets other Macs recognize this one when
they pair.` A report chip follows the detail of an item that has failed, and of
no item that is merely not done yet. The Finder integration item's button is
not only the checklist's: a folder row whose Connect was refused for that
approval draws the same button under its attention line, so the refusal is
answered where it was raised.

The card's checklist is a body that gives way. It is drawn only while setup is
unfinished and no folder is shared, which on a first launch is the moment
before the first status lands — so the same items, marks and remedies are also
[Settings' Status pane](#status), where they stay whether or not anything is
wrong. Both draw the same rows from the same store, so neither can be stale
beside the other.

Service trouble shows on the Background sharing item. The item is done only
while the service answered *and* has nothing wrong with itself; a service that
answers and then reports an inventory it could not read, or a peer control that
is not listening, leaves the item unfinished with that text as its detail and a
`Try Again` under it. A folder that failed to start, a connection that dropped and
a Start or Stop the Agent refused are not this item's business — those are the
rows' own trouble, said on the rows.

An update RotorFS is finishing is not trouble either. After a new
`RotorFS.app` replaces the one that was running, the background service from
before keeps going until nothing uses it, and the app cannot use it
meanwhile: the connection fails, or the service answers as another build.
While that service's marker says so, the Background sharing item says RFS-375
— `RotorFS is finishing an update.` with what it waits for — with no remedy,
since Try Again would only meet it again. With no volume here and no other Mac
left, it says `Finishing the update…` for the first minute of what the marker
says, and after that, since what is left is not ending on its own, RFS-375
with RFS-366's recovery: `If this continues, turn RotorFS off and on in System
Settings → General → Login Items & Extensions.` The service ends that wait
itself within minutes too. Without the marker the item says RFS-366 or
RFS-321.

A copy of the app that an update replaced while it ran — moved to the Trash or
deleted, with a new one in its place — cannot use the new background service,
and the service cannot help it: only the app is out of date. When the service
fails it and no marker explains why, the app compares the code it launched
with what stands at its place now, and if that is another build, or nothing,
the item says RFS-376, `RotorFS was updated.` with `Quit RotorFS and open it
again.`, in orange and with no remedy, since Try Again and Login Items would
only meet the new service again.

One inventory failure is not answered by `Try Again`: a configuration — the
shares, saved connections and pairings — that RotorFS cannot read at all,
because the file is damaged or a newer RotorFS wrote it. The Agent reports
that state apart from every other failure, and only then the item's remedy
is `Reset RotorFS…`, wherever the item is drawn: the checklist, the banner
and Settings' Status pane. The menu bar's notice says the same sentence and
carries the same button, which brings up the window first. It asks first,
in the window's [Reset RotorFS alert](#alerts).

The reset refuses, and erases nothing, while it could strand something: a
shared folder or a connection still running (RFS-369), or a RotorFS volume
still mounted, whose saved connection would go with the data that lets it
be ejected cleanly (RFS-371). A configuration that only needs its
permissions put back is repaired and kept, and the reset says nothing was
reset (RFS-370). A reset forgets the folders this Mac shares, its saved
connections and the Macs it is paired with. It keeps the shared folders and
their files, this Mac's identity in the Keychain, and RotorFS's preferences.

**The notifications offer.** While macOS has never been asked about RotorFS
notifications, a row closes the card, under its body in every mode: an accent
circle with a bell, `Turn on notifications`, the
sentence `RotorFS notifies you when another Mac asks to pair with this one or
a connection is interrupted.`, and a `Turn On…` button that turns RotorFS's own
`Show notifications` switch on and raises the system's authorization alert. The button
means notifications on, and the alert is only half of it — the Agent reads the
switch before it publishes anything — so a press over a switch somebody had
turned off in Settings turns that switch back on, or `Allow` would be answered
by silence. It is not a fourth setup item. The three items are what `Ready`
means, so an offer nobody has to accept neither holds the headline back nor
raises the approval banner, and it is drawn under the shared folders too — a
Mac with folders and connections is the one an interruption banner is for. The
offer withdraws itself the moment macOS has an answer, whichever answer it is,
and never appears while the Agent has not said what the answer is.

The approval banner is an orange block above the shared folders. It names the
first item that is waiting on the user, not merely the first unfinished one: an
item RotorFS is still checking or creating has nothing to press, so a card
whose only unfinished item is pending carries no banner. Its title is
`<Item> needs your approval` or `<Item> needs attention`; its message is a
failed item's own detail, with its report chip, otherwise what the approval
unlocks. An update RotorFS is finishing takes the same place in blue, with an
`info.circle.fill` rather than a triangle and `Background sharing is updating`
as its title, unless an item waits on the user, which takes the place: the
shared folders below it would otherwise sit under `Ready` while the app cannot
reach its service.

The banner's corners are a fixed 12 pt, continuous, inside the card's 20 pt. A
shape concentric with the card resolves to 2 pt at the card's 18 pt inset, and
the 10 pt minimum asked of `ConcentricRectangle` did not hold there: the banner
drew as a square-cornered box. Its edge is a 1 pt `strokeBorder` in the banner's
tint.

**The shares-empty rule.** A list with no rows draws a line instead of them,
and only an inventory that is current and holds nothing is empty. One the Agent
has not described yet is `Loading…`; one it could not describe is
`Shared folders unavailable.`, with its report chip. A list confirmed empty
says, on this card, `Folders you share appear here.` The accessibility summary
follows the same rule, so it never counts `0 folders shared` through an outage.

`Share Folder…` is not on the card. It is the window's
[toolbar item](#the-window), on both views, as ⌘N is: a command the whole
window offers has one place.

### A paired Mac

Header: the Mac's picture, its name, its subtitle, a green or gray
`checkmark.shield.fill`, and the ⓘ button (`info.circle`, tooltip
`Show details`, a 28 pt target round the 15 pt glyph) that opens the
[Mac details popover](#mac-details). The shield and the button sit on the
name's line, so the subtitle has the card's own column — 208 pt of the 264 pt
of content, the picture and the gap after it taken off — and
`Not connected · Last seen 9:14 AM`, which measures 185 pt, is one line. It is
still allowed two: `yesterday at 9:14 AM` and the full date are past 208 pt
whatever the header does, and they wrap rather than lose the date to a
truncation.

The subtitle is the day the two Macs paired — `Paired since Mar 2` — while the
Mac is online, and `Paired just now` for the first minute, since a date for
something a minute old would be today's and say nothing. Off the cable it is
the state line with when the Mac was last seen: `Not connected · Last seen
9:14 AM` for a Mac seen today, where the time alone already says today, then
`yesterday at 9:14 AM`, then the full date. The route that reaches the Mac is
the link's to name and the details popover's to spell out; the card keeps to
the day. A subtitle is a statement and carries no report chip.

Off the cable is a fact about the scan, not a verdict on the folders. The card's
picture stays faded, the shield stays gray, the subtitle keeps saying
`Not connected`, its cable stays dashed — nothing claims a route that has not
been proved — and its rows keep their verbs all the same, because the press is
what proves one: RotorFS opens a folder over the cable, over Ethernet, over
Wi-Fi, or over a network whose link has no name, and which of them is
available is the Agent's answer a moment later rather than the card's to
guess. A card whose pairing is still being prepared or has been revoked offers
nothing.

Body: the header `Folders on <Mac>` — the folders the Mac the card names
shares; "this Mac" is the one the app runs on, and a header beside `This Mac`
must not use it for the other one — then the folder rows, then one footer
sentence. A paired card shows no pairing code: the code was for the moment the
two Macs were not paired, and it is in the details, behind the ⓘ, for whoever
wants to check it again. Its rows show no `/Volumes` path either; the row's
tooltip and `Copy Path` give it. The Mac's name may take two lines rather than
truncate: a Mac's default name ends in its model, which is what tells two of
one person's Macs apart.

**Connect All** sits beside `Folders on <Mac>` while two or more of the Mac's
folders could be opened and none is open or on its way: the first thing to do
with a Mac just paired, without a press per folder. It runs each row's own
Connect, and is disabled only while the window is asking something else.

The footer says exactly one thing, in this order:

| Card | Footer |
| --- | --- |
| Off the cable, with folders | `Connect tries the cable first, then the network.` |
| Online, with folders | `Eject a folder in Finder to disconnect it.` |
| No folders, catalog read at least once | `<Mac> shares no folders yet.` |
| No folders, catalog never read | `No folders known yet.` |

The last two are different facts. A Mac that is online only because it is
reading a folder this Mac shares may never have been browsed, and its folders
are then unknown, not absent.

The off-cable sentence is not an instruction, because the rows keep their
Connect: it does not ask the reader to go and plug something in before
anything can happen, it says what the press will do. With no rows there is no
press, so a card off the cable and empty says what it knows of the folders
instead.

An online Mac's folder list is the catalog the Agent last fetched, and RotorFS
browses it again at most every 15 seconds while the Mac is online. A folder the
other Mac starts or stops sharing therefore reaches the card within about that;
an interval as long as a minute leaves the card wrong while the reader watches
it, which reads as broken rather than behind.

**Just paired.** When two Macs pair, the sheet that asked closes — pairing ends
on the Map, not in a sheet, since a success message is no reason to hold the
window modal — and the Map says it: the cable draws itself solid out from the
node, the card wears a ring for 8 seconds, a 1.5 pt edge in the cable's
colors with a soft glow, and its subtitle reads `Paired just now` for a
minute. `Connect All` sits beside the folders' header as above. The ring
follows the pairing's own date rather than an event the card would have to
catch, so a card built a second after its Mac was paired still wears it for
what is left of the moment. Under Reduce Motion the ring appears and goes
without a fade and the cable is solid at once.

### A pairing in progress

A pending card's picture is faded and it carries an orange mark. Its one state
line and the mark beside it are both what the pairing record says:

| Record state | Glyph | Line |
| --- | --- | --- |
| `prepared`, the other Mac is asking | `shield.lefthalf.filled` | `Wants to pair with this Mac` |
| `prepared`, this Mac is waiting for the answer | `shield.lefthalf.filled` | `Waiting for <Mac>` |
| `prepared`, nobody is waiting | `shield.lefthalf.filled` | `Pairing incomplete` |
| `activePendingConfirmation` | `clock.badge.exclamationmark` | `Confirming pairing…` |
| `revoking` | `xmark.shield` | `Unpairing…` |
| `revoked` | `xmark.shield.fill` | `Unpaired` |
| unavailable, or a saved connection whose record status does not list | `shield.slash` | `Pairing status unavailable` |

The mark is orange in every one of these states. A state the app cannot read
wears the slashed shield rather than the half-filled one, which is `prepared`'s
and stands in the same place on the same kind of card; the obvious name for an
unknown state, `questionmark.shield`, is not one SF Symbols holds, and a name
the system does not know draws nothing at all — no warning, no placeholder,
just a gap where the shield belonged. The pending row and the pending card both
take the glyph from the state itself, and a record the app has no status for is
the unavailable state to the glyph exactly as it is to the line, so a missing
status and an unreadable one draw one thing.

One `prepared` epoch reads three ways, and the mark status carries on it says
which: the question this Mac owes an answer to, the answer this Mac is waiting
for, and a transaction nobody is waiting on. Each gets the verb it has, beside
the pairing code line `Pairing code 7K2 · F9Q` on the card's last line.
Confirming and Unpairing are the Agent's own work and offer nothing, and
neither does a Mac waiting for the other person's answer — the code stands on
its own there, since the other Mac shows the same one. A Mac asking to pair
with this one puts a prominent `Pair…` beside the code, which opens the
[decision sheet](#request) and is disabled only by a window busy with something
else. A transaction nobody is waiting on is the one pending state the user can
finish — it is the durable first step of a transaction the Agent resumes — so
that card puts a small `Pair…` there instead, which opens the pairing sheet.
With the Mac away that button is disabled and says
`Plug the Macs together to finish pairing.`

A pending card still draws its folder rows, under `Folders on <Mac>`, when it
has any.

### A Mac found on the cable

A discovered card is dashed. Its state line is `On the cable · Not paired yet`,
or `No longer on the cable · Not paired yet` for a row retained after the Mac
left; both fit the column the header gives them. Under the header it says what
pairing is for, in one sentence: `Pair once, and either Mac can open the
folders the other shares.` What else the pairing lets the two Macs do is the
pairing sheet's to say, one click away.

Then a plate the width of the card's content — the quaternary fill at 0.6
under 12 pt corners — holding `Check that both Macs show this code.` over the
code, at the size the pairing sheet draws it: the loudest thing on the card.
Both Macs derive the code from the two fingerprints alone, so it is on both
cards the moment the cable is in — before either person opens a sheet, and
whichever of them opens one — and the two people can read it to each other from
where they already are. The card takes the sheet's own 34 pt unscaled: the
widest code the alphabet can spell measures 239 pt of the card's 264 pt of
content, so the plate takes none of that width. One view draws the code in both
places, so the code compared on the card is the code the sheet then shows, at
one size. A Mac whose own identity has no fingerprint derives no code, and the
card then draws no plate rather than a dash it has no room to explain.

Under the plate, `Pair…` the width of the card, prominent and large: it is the
one thing to do on this card, and under the code rather than beside it, since
the two people compare before either presses and a button on the code's line
reads as its caption. It opens the pairing sheet.

`Pair…` is disabled with a reason whenever the Mac cannot be paired from here:
the service is away, this Mac cannot read its own pairing records, the
Thunderbolt scan has gone stale, the Mac has left the cable
(`Plug the Macs together again to pair them.`, since the state line already says it
left), or the Mac's own mapping refuses. None names a command RotorFS does not
have: it scans again on its own. The window being busy is also a reason, and
says so. The reason is written under the button, centred and without a chip, as
well as into its tooltip: a dimmed button whose explanation is a hover away
leaves the reader with nothing to read. The menu bar's row writes it under its
own `Pair…` for the same reason, and has no tooltip a reader would go looking
for. There the caption is trailing-aligned and held to 150 pt, so a long reason
wraps rather than running wide, and the name column gives up the width the
caption takes; a name too long for what is left truncates in the middle, as
every name in that menu does.

A revoked pairing whose connections stayed saved leaves its rows on the card
that names the same Mac — this one, once that Mac is back on the cable and not
paired — under `Folders on <Mac>`, since the card is the one place they can be
forgotten.

Two Thunderbolt cables to the same Mac are still one Mac and one card. The
card is that Mac's usable contact on this Mac's lowest-numbered port — `en5`
before `en7` before `en10` — and the pairing runs over that port, which the
pairing sheet names.

### Standalone Thunderbolt discovery

An eligible standalone IPv6 port offers the pairing flow above. The found
Mac's card's `Pair…` opens the pairing sheet; `Pair` confirms the code on both
Macs. A port's DNS-SD record is announced on that port alone, so a Mac
with two standalone ports never puts both of them on one cable, and a person
with two cables between the same two Macs sees one card per Mac rather than a
card that cannot say which Mac it is. Unknown or conflicting physical
information withholds pairing and uses the discovery sentences in the copy
inventory above. The app does not show network reconfiguration instructions in
that flow or add an IPv6 setting. Setup, with RDMALink or by hand, and the
bridge-loop explanation remain in
[Thunderbolt connections with IPv6](THUNDERBOLT_IPV6.md).

### One Mac, one card

The Mac column is every non-revoked pairing, then every Mac on the cable that
no pairing record claims, then every saved connection whose pairing record is
revoked or missing from status — in that order, each Mac once. The card's id is
the Mac's fingerprint wherever one is known; `trust-<id>` only for a saved
connection whose record does not list at all, which is the one case with no
fingerprint to key on.

A revoked epoch still names its Mac's fingerprint, so its saved connections
appear on that Mac's card, after the card's own rows, grayed and with Forget as
their only verb. The card is the one place those connections can be forgotten.
Several revoked epochs of one Mac share the one card. Unpairing forgets that
epoch's saved connections, so a revoked epoch normally attaches nothing: what
reaches the card this way is a connection RotorFS could not forget — one whose
volume was still in Finder when the Macs unpaired, until the user ejects it, or
one whose mounts it could not read.

### The waiting card

With no Mac card at all the column draws a dashed placeholder: a
`cable.connector` tile, the title `Pair another Mac`, and
`Join two Macs with a Thunderbolt cable and run RotorFS on both. The other Mac
appears here on its own.` While the service is up and the last scan reported,
it adds a spinner and `Looking on Thunderbolt…`; a scan that failed adds its
reason instead, in primary text behind an orange warning glyph. A Mac card and
the waiting card change places with a fade, so a Mac plugged in is seen to
arrive.

When the pairing inventory itself could not be read, the placeholder has no
ground to say no other Mac is known: the title becomes
`Other Macs unavailable.`, with its report chip, and the sentence becomes
`Paired Macs stay paired. This list returns when RotorFS can read it again.`

## Rows

Both row kinds are shared by the Map's cards and the menu bar extra. They
differ only in vertical padding — 9 pt on a card, 6 pt in the menu — in which
verbs need the window opened first, and in selection: a row in the window
selects on a click, for the [Folder menu](#selection-and-the-folder-and-mac-menus),
and the menu bar extra's rows do not.

### A folder from another Mac

```text
[externaldrive.fill]  Projects                     […] [Show in Finder]
                      Read & write

[externaldrive.fill]  Reports                            […] [Reconnect]
                      Read & write
                      Disconnected unexpectedly. Reconnect to use it again.

[externaldrive.fill]  Renders                             […] [Connect]
                      Read only
                      Disconnected unexpectedly. Connect to open it again.

[externaldrive.fill]  Archive                                      […]
                      Read only
                      No longer shared by MacBook Pro.
                      [Forget Connection…]
```

The title and the status line sit beside the row's `…` and its control, which
are level with them. The longer lines — a quiet note, the attention
sentences — run under all of it, inset 32 pt to start under the words, with the
card's width: beside the control a 300 pt card would leave the words about
120 pt, which wraps an offer onto four lines and leaves the control halfway down
the row. A one-press remedy sits under those lines the same way.

A row draws no path. Where the volume is on this Mac is the row's tooltip —
a path under the home directory abbreviated to `~`, a volume under `/Volumes`
in full — and `Copy Path` in its menu hands it over; `Show in Finder` takes a
reader there. A path under every open folder was a line of type nobody had
asked for.

When a Connect has opened the folder in Finder, the row's tile wears a green
checkmark for 1.6 seconds, so the press is seen to have worked; nothing waits on
it, since `Show in Finder` is already at the row's edge. Under Reduce Motion the
checkmark appears and goes without its transition.

A row's identity is the pairing and the remote share together, so a Mac paired
again under a new epoch and a revoked epoch's saved connection to the same
share are two rows. Revocation forgets the old epoch's connections, so the
second row is there only while RotorFS could not forget that one: its volume
still in Finder, or its mounts unreadable.

**Status vocabulary.** A connection's run state is named
`Connecting…`, `Connected`, `Disconnecting…`, `Not connected`,
`Needs attention` — never Running or Stopped, which belong to shares. The row's
status line prefers the more specific fact when it has one:

| Row | Status line |
| --- | --- |
| Connect in flight | `Connecting…` |
| Reconnect in flight, or RotorFS reconnecting it on its own between attempts | `Reconnecting…` |
| Starting, stopping | `Connecting…`, `Disconnecting…` |
| Mounted and connected | `<access>` alone, the access the volume actually carries; `Show in Finder` says that it is in Finder |
| Mounted, the session ended | `Not connected`: the access alone would read as healthy above the line that says what happened |
| Stopped with the Agent's sentence (a mount directory left behind, a volume left mounted, a stop that ended the connection) | `Not connected`, with that sentence as the row's attention line |
| Listed by the Mac but not served | `Not sharing` for a folder the Mac turned off, with nothing more unless a Connect was refused for that reason (see the available-again note below); otherwise `Unavailable`, with the reason once, as a quiet note — never on the status line and never orange, since nothing about it is this Mac's to fix |
| Otherwise | the access alone |

`Reconnecting…` is the row's own word, and it is not in the connection's
vocabulary: a resume runs under a volume that never left Finder, where the
access says nothing is happening and `Connecting…` would claim a first connect.
The row reads it from the one state that means exactly this — mounted, an
interruption still on it, and either the store's press or the Agent's own
`starting` — so the status line and the trailing spinner give one answer and
the button cannot stay live under a press.

**One connect at a time.** The folders this Mac opens connect one at a time,
whichever Mac they are on. A `Connect` or `Reconnect` pressed while another
folder is connecting waits in the app: its row reads `Connecting…` or
`Reconnecting…` at once, without the last attempt's sentence or `Dismiss
Failure Warning`, and the press reaches the Agent once no folder is `starting`
any more, against the row as it is by then. A Reconnect still names the
interruption its row showed at the press, so a newer one is the Agent's to
refuse. The wait has a bound: the app observes a starting folder for thirty
polls, then follows it through the regular status refresh for up to ninety
seconds more, before the next press goes. Ending that observation fails
nothing: it does not cancel the Agent's attempt, record a connection or open
Finder, and the Agent's later ready or failed status decides the row's result.
A Connect of a
folder this Mac has no saved connection to can also wait behind the pairing
sheet's transaction, which shares the Agent's pairing-verb queue with it. Two
connects that set up their Thunderbolt links in the same moment can fail one of
them, and the same two started one after the other work. This covers the
presses of one Mac; the other Mac connecting in the same moment is not covered
here.

An idle connection reads as its access, not as `Not connected`: the row's
trailing `Connect` already says it is off, and the access is what the reader
does not otherwise know. `Not connected` is written out where it carries a
second fact, which the attention line then states — a stop that left the mount
directory behind — and in accessibility. The status line never carries that
fact itself: `Not connected · Folder preserved` would truncate beside `Connect`
in a Mac card.

A volume that disappears from the mount table — a Finder eject, which is how a
folder is disconnected — ends the connection with no sentence at all. Absence
cannot tell an eject from an extension that stopped, and the common case is the
deliberate one, so the row simply goes back to its access and `Connect`, with no
attention line.

The location is the row's tooltip while a volume is mounted or may still be:
`In Finder at <path>.`, followed by the eject instruction where the row has one
(`locationHelp`). An interruption warning takes the tooltip's place while one
stands. While
a volume is mounted the row's combined label speaks the path; where one may still be in Finder and RotorFS could not prove it,
the label claims no mounted volume, and `Copy Path` in the row's menu is the
path's route. The label names the folder, `from <Mac>`, the status line, then,
while a volume is mounted, `mounted at <path>` (unabbreviated) and the route's
name (`Thunderbolt`, `Ethernet`, `Wi-Fi` or `Network`), then `last known` when
the row is a memory, the eject statement, the available-again line, the
availability note, the faster-link line, the more-links line and the attention
line, each only when the row shows it. `Copy Path` puts the path on the
clipboard.

**The faster link.** While a link faster than the one this folder is running
over reaches its Mac, the row adds one quiet line: `Thunderbolt is available.`
while a current scan has the Mac on the cable and the folder is open over the
network, and `Ethernet is available.` while the folder is running over Wi-Fi
and the Mac's newest authenticated route is a recent Ethernet one. It is a
statement, not an attention line — nothing is wrong with the folder — so it is
drawn in secondary, above the orange line where there is one, and it is in the
row's label after the eject statement. Beside it the row offers
`Use Faster Link`, which upgrades the running folder's connection to that link
without an eject: the Agent hands the volume over and a resume takes it over at
once, choosing its route as any resume does, so an app using the folder meets a
pause rather than an error. With **Upgrade connections automatically** on, which
is the default, the Agent upgrades the connection the same way on its own a few
seconds after the link comes up. While its status says it is about to look, the
row says `Upgrading the connection…` with the spinner instead of the line and
its button, and the Mac details leave that folder out of their sentence: a button that stood for those seconds would only offer the press the
Agent is about to make. Where its looks end without an upgrade — its own
evidence did not find the link the App's did — the line and the button come
back. A card whose pairing is not active offers no press, and neither sentence
is said over a volume waiting on its eject.
The Mac details popover says the same offer under the Mac,
naming the folder and its button where there is one —
`Thunderbolt is available. Click Use Faster Link on “<folder>”.`, since `it`
there would name the link — and `Click Use Faster Link on each folder.` where
there are more.

**More links.** A folder on the cable can also be reading over fewer
Thunderbolt links than now reach its Mac — the second cable plugged in while it
was open, or a reconnect after a pull that came back on one. With "Use multiple
Thunderbolt links" on, the folder running over RDMA on the lanes its session
reported, and more standalone ports to that Mac in the current scan than that
count (up to four), the row adds the same kind of quiet line:
`More Thunderbolt links are available.`, beside `Use Faster Link`. It is an
offer, not a fault — the faster link's shape, as the faster link is one too:
secondary, no code and no Copy, and the bridge never counts, since it is a link
for the Map's label but never a lane. A volume keeps the setting it was
mounted with through every resume, so one mounted while the setting was off
reads over one link however RotorFS reconnects it or upgrades its connection:
for it the line names the remedy that can add links,
`More Thunderbolt links are available. Eject it in Finder, then connect again to use them.`,
and the row offers no press. The Mac details popover says the card's version
as quietly — a note, as the faster-link sentences are there — naming the button
where every such folder can use it, and the eject otherwise.

The cable's sentence wins where both are true. Use Faster Link upgrades the
connection to the fastest route the resume finds either way, and the cable is
the faster of the two, so naming the slower link would undersell the press.

The two rest on different evidence, and each line says only what its own
evidence proves. The cable's halves are the rules the route itself is read by —
a current scan with the Mac on the link, and a live connection over
authenticated TCP — so that line cannot outlive the route it is about: it goes
when the folder runs over the cable, and when the cable is gone.

Nothing scans for Ethernet the way the Thunderbolt scan scans for the cable,
and RotorFS adds no probe and no poll of its own to find one, so Ethernet's
line rests on the pairing's route hints — the newest of them, which is written
wherever a route authenticates. The background catalog browse authenticates one
for each online Mac, at most every 15 seconds as the card's catalog rule above
sets out, over a walk that tries wired routes before wireless ones. So a Mac
whose newest authenticated route is the Ethernet one has answered over Ethernet
more recently than over anything else, and answered a walk that asked the wired
route first. The link a contact records is the one its connection was measured
to run over, not the one the route it followed was last called: a stored host
name is reached by whichever link this Mac has when it is looked up, and a name
that had moved from Ethernet to Wi-Fi is written down as Wi-Fi by the first
browse that reaches it there. The Connect this line asks for orders its own
routes the same way — the cable, then wired Ethernet, then Wi-Fi, then a link
nothing named — so the route that proved the line is the route that press tries
ahead of the Wi-Fi one.

Said plainly: the line does not claim the wired route is up this instant, and
nothing in the App can. It claims that nothing has answered this Mac more
recently than Ethernet did, and that the answer is recent. A wired route that
has died is replaced as the newest by whatever answers instead, one browse
later — but only while the browses are answering at all, so the hint has to be
recent as well as wired: written within three browse intervals of the moment
the snapshot describes, which is one interval for the throttle and two for a
browse that answers slowly. A Mac whose browses have stopped writing newer
hints therefore drops the sentence inside a minute rather than holding it for
ever. The hint reaches the App by the status poll behind the browse: a browse
that answered makes the Agent read its peer list again, so the next status
carries the hint it just recorded, and a browse changes only the catalog on
the App's side, never the route evidence it holds. The folder's own route has
to be Wi-Fi by its own proof as well — a route whose link nothing named reads
`Network`, and Ethernet cannot be called faster than a link nobody named.

**Trailing control.** A Connect the store started shows a mini progress
indicator, and so does a Reconnect: a resume runs under a mounted volume, where
the pending spinner's own rule — nothing on disk yet — would not draw it, and
the button would stay live under the press just made. A Use Faster Link draws
the same spinner, from the press until the resume that takes the volume over
reports ready, and the status line says `Upgrading the connection…` meanwhile.
So does an upgrade the row did not start — the Agent's own, or a press in
another window — for as long as the Agent's status says it is upgrading the
folder's connection, which is from the moment it asks the volume to hand over
until that first resume ends, and the button is withdrawn for as long. The
seconds before the Agent's own upgrade read the same, while its status says it
is about to look and the row sees the faster link. A later attempt on an upgrade
whose resume failed reads `Reconnecting…`, as any reconnect does.
A row that offers Connect
shows `Connect`, held while the window is asking something, since the menu bar
draws the row too. A row whose session ended under a volume RotorFS proved is
still the one it mounted, and which the Agent says it can still resume, shows
`Reconnect` instead, on the same gate: one press resumes that volume where it
stands. The Agent's answer is part of the gate because the mount alone does not
settle it — a volume an Agent restart left behind is exact and present and
resumable by nothing — and a row that offered the press there would be answered
with a refusal. No row offers both, and nothing states
that twice — a mounted connection has already withdrawn Connect. A row that is
starting or stopping shows its progress. A row the Mac has dropped from its
catalog, or one reached through a pairing that has been removed, with no volume
Finder can be pointed at, shows `Forget Connection…` on a line of its own under
the row's sentence, where a remedy button sits. It opens the same confirmation
the menu's `Forget Connection…` does: its verbs went with the pairing, and the one
thing left to do with it is on the row rather than only in its menu. At the
trailing edge of a 300 pt card the title was cut to `Forget Connec…`. Otherwise,
whenever the
connection holds a session or a volume, or a volume may still be there, the
row shows `Show in Finder`, disabled unless Finder can actually be pointed at
it; the app makes itself active if it is not — only the active app can yield —
then yields activation to Finder before asking it to select the folder, so the
menu bar's copy brings Finder forward as the Map's does even when RotorFS was
launched at login and never activated. Nothing else sits where a switch would.

`Show in Finder` gives up the trailing slot on a row that offers `Reconnect`:
the volume it would point at is the one the button resumes, and the row's menu
is where the design puts everything the trailing edge cannot hold. It gives it
up, for the same reason, on a running row that offers `Use Faster Link`: the
note beside the button says why it is there, and `Show in Finder` stays in the
menu. A Use Faster Link the volume refused — it kept its session, or the
connection stopped running — leaves the folder connected where it was, and the
Agent's sentence is the row's attention line while the offer stands.

**Two presses at once.** Every row is pressed on its own and keeps its own
spinner, error and button; what the window holds back is the request behind
some of them. A catalog-only folder's `Connect`, the pairing sheet's
transaction and `Unpair` reach the Agent's one serial queue for pairing verbs, and that
queue's deadline starts when a request is enqueued rather than when it is
attempted, so the second of two presses made together would spend its deadline
waiting its turn and fail without ever reaching the other Mac. The second press
therefore waits here — a row pending, a sheet pairing, an alert's verb still
running — and goes to the Agent when the first has come back, with the whole
deadline for its own attempt; quitting ends one that is still waiting without
its ever reaching the Agent. Presses that pile up go in the order they were
made, because the turn passes from the verb that finishes straight to the one
that has waited longest, and a press canceled as its turn arrives passes that
turn on rather than leaving the rest waiting on a press that has gone. A saved
connection's `Connect`, a `Reconnect`, and every other verb reach their own
queues and wait for nothing.

A folder the other Mac has stopped sharing offers no Connect even when a
connection to it is saved: the catalog is this Mac's current word on what that
Mac serves, and a Connect the peer is bound to refuse is worse than none. With
no Connect and no volume Finder can be pointed at, forgetting the connection is
all that is left to do with the row, so that is what its trailing edge offers; a
dropped row whose volume is still in Finder, or may still be, keeps
`Show in Finder`, because Forget is refused until the volume is ejected — and a
volume RotorFS could not prove absent is exactly the one the reader has to go
and look for.

**The eject statement.** RotorFS never unmounts a volume. A mounted row's
context menu opens with the inert line `Eject in Finder to disconnect` where a
Stop would otherwise be listed, and a row whose volume may still be there
states `If the volume is still in Finder, eject it`. Reconnect does not change
that: a resumed volume is still disconnected by ejecting it, which is why the
row keeps the line and the long interruption sentence says so too.

**The menu**, in order: the eject statement; `Show in Finder`;
`Reconnect Now` while the row reads `Reconnecting…` between RotorFS's own
attempts, which tries at once rather than at the next attempt;
`Dismiss Interruption Warning` while no press can act on the interruption;
`Dismiss Failure Warning` for a start that failed and left nothing behind;
`Dismiss Error` while the row carries the store's own error, except a Connect
refusal a newer catalog has answered while no note stands in its place; a
divider; `Copy Path`, `Copy Connection ID`, `Copy Pairing ID`,
`Copy Report <RFS code>` for the attention line's sentence (the status word and
the offers carry no code); a divider; `Forget Connection…`.

The store's own error leaves a row by itself once it answers a press about
something that is gone: a Reconnect or a Show in Finder refused for a volume the
reader has since ejected, or a dismissal of a warning or failure that is no
longer there. A Reconnect refused while the volume is still in Finder stays, as
`Last reconnect attempt`, however the catalog moves. A Connect the other Mac
refused for not serving the folder stays too, but it is the one error a catalog
can answer: see the available-again note below.

VoiceOver hears the route a mounted folder travels by the name every drawn
surface gives it — `Thunderbolt`, `Ethernet`, `Wi-Fi` or `Network` — not the
protocol. The menu's Mac header reads its rates as `reading <rate>, writing
<rate>` rather than its arrows.

It is reachable two ways with the same items: the row's context menu, and a
visible `…` button at the trailing edge, before the row's own control. The
button is `ellipsis.circle`, the system's "more actions" glyph, borderless and
one step smaller than the card's ⓘ, with the tooltip `More actions`. It is
always drawn: shown only under the pointer, a row gave no sign that it had
commands at all. The context menu is the same menu. A context menu alone is
invisible, and these are the only routes to Copy Path, the dismissals and, for
a row that still has another verb, `Forget Connection…`.
The slot costs the row about 28 pt, which is why a mounted row's
status is the access alone: `In Finder · Read & write` does not fit beside
`Show in Finder` on a 300 pt card, and the row already says it is in Finder
twice.

A dismissal takes a notice away and never a way back. An interruption a
Reconnect can still resume is the record that press acts on, so the row keeps
it and offers the Reconnect and the eject instead — clearing it would leave a
mounted volume with no verb at all, and the eject would be the only way out of
a warning the reader meant only to tidy away — and a row with a resume already
running keeps it for the same reason. The interruptions with no press behind
them are notices and nothing else, and they dismiss: a volume that is gone, one
RotorFS could not prove, one a replacement Agent adopted. The Agent refuses the
presses the row withholds, so a client that offered one anyway is answered
rather than obeyed.

`Forget Connection…` asks in an alert only the window hosts, so from the menu bar
it opens the window first. It is refused while the window is already asking
something, and — because a context menu shows no tooltip — the disabled item is
the whole of the refusal.

**The attention line** is one short sentence in primary text behind an orange
`exclamationmark.triangle.fill`, so it stands out without color alone and keeps
its contrast on a light card. It is chosen in this order: the
store's own error for the row, unless the connection is mounted and running
now or a newer catalog has answered it; `No longer shared by <Mac>.` for a
folder dropped from the catalog; the
catalog's own reason for a folder the Mac lists but is not serving; then what
became of the connection. The attention line is a statement of what happened and
carries no report chip; the row's menu has `Copy Report` for it. The multi-sentence interruption warning stays as help
text and accessibility, where its length costs the row nothing, but the part a
reader must not miss — `Some in-progress changes might not have been saved.`
after a read & write session ended — is an attention line of its own on the
row, under the attention sentence or under the available-again note, where the
keyboard reaches it too.

An accepted Reconnect shows only `Reconnecting…` until it succeeds or fails.
The Agent's temporary `resumable = false` while that attempt owns the session
must not display RFS-113, an old interruption warning, or advice to eject before
reconnecting.

A recent authenticated catalog fetched after the interruption also controls
recovery. A stopped, unavailable, or removed share offers no Reconnect and
explains why; that current explanation supersedes any previous reconnect error
and its remedy. Once the catalog lists it as available, the row says
`The folder is available again. Reconnect to use it.` as a secondary note and
restores Reconnect, unless RotorFS is still reconnecting it on its own, which
the row goes on saying. A previous attempt's error is labeled `Last reconnect
attempt:` so it cannot be mistaken for the peer's current availability.
This is availability, not a claim that the volume resumed.
The volume stays in Finder throughout; ejecting still disconnects it.

A Connect has the same note. The Agent refuses a Connect of a folder that the
catalog it has just fetched lists as not served, and its refusal is that
catalog's reason, word for word: `The other Mac isn't sharing it.` for a folder
the other Mac turned off. For a folder with no saved connection the refusal is
the store's own error. A saved connection's session fails with the same
sentence, so the Agent's failed record says it too. Either way the row shows
the reason once, as its attention line, under `Not sharing` or `Unavailable`;
the quiet note does not repeat it. The refusal is only about the folder's
availability, so a newer catalog can answer it. When a newer catalog lists the
folder as shared, the row drops the refusal, says
`The folder is available again. Connect to use it.` as a secondary note, and
offers Connect. The verb is Connect, not Reconnect, because the folder was
never opened. When a newer catalog gives another reason, the row drops the
refusal too and says what that catalog says. An answered refusal does not come
back, even when the old reason does: the press it answered is over.

The note takes the refusal's place and its lifetime, and it shows only while
the catalog serves the folder. It lasts until the next press or the dismissal
that takes the refusal away: `Dismiss Error` for a folder with no saved
connection, and `Dismiss Failure Warning` for a saved one, whose failed record
carries the answered refusal on its own, so one dismissal is enough. Every
other refusal keeps its sentence across catalog changes: a mount that failed,
for example, stays until the next press or its dismissal.

Catalog browsing continues for an interrupted volume that the Agent can resume,
even when its lost connection was the only live route. It uses the existing
15-second throttle and yields to user actions. Recovery evidence expires after
three browse intervals; absent, old, or future-dated evidence cannot block a
manual retry or announce that the share is available.

An interruption without current catalog evidence names the press the row is
offering, so the mount outcomes read differently. Each sentence opens on what
ended the connection: `<Mac> ended the connection.` where the other Mac closed
it, as its notification says, and `Disconnected unexpectedly.` only where the
link dropped or the cause is unknown — a connection the other Mac closed is not
one that dropped, and calling it unexpected would put a fault on this Mac's
screen for something a person there chose to do. A pairing that is gone keeps
the unexpected form, whose advice is to pair again. The table gives the dropped
form:

| What RotorFS proved of the volume | Attention line | The row offers |
| --- | --- | --- |
| The exact mount is still there, still RotorFS's own, and the Agent can resume it | `Disconnected unexpectedly. Reconnect to use it again.` | `Reconnect` |
| The same, while the Agent is trying to resume it on its own | `Disconnected unexpectedly. RotorFS keeps trying to reconnect it.`, under `Reconnecting…` and the spinner | `Reconnect Now` in the row's menu, to try now |
| The exact mount is still there and no Agent can resume it | `Disconnected unexpectedly. Eject it in Finder, then connect again.` | nothing but the eject |
| The volume is gone | `Disconnected unexpectedly. Connect to open it again.` | `Connect` |
| RotorFS could not tell | `Disconnected unexpectedly. If it is still in Finder, eject it, then connect again.` | nothing but the eject |

The first two rows are the same volume in the same place, and nothing about the
mount tells them apart: what makes a resume possible is a credential broker
session directory that dies with the Agent process that mounted the volume, so
a volume a restarted or crashed Agent adopted is exact, present, and not
resumable. The Agent decides that against the live connection and carries the
answer on every status; the row reads it rather than the mount outcome, and the
press enforces the same answer, so the button and the refusal cannot disagree.
Whether attempts are still coming on their own is the Agent's answer too,
`reconnectsAutomatically` beside `resumable`: true while
**Reconnect folders automatically** is on and the interruption's attempts run
within their hour. Past the hour only a link that comes back starts one, which
RotorFS cannot promise, so the row names the press again. While it is true the
row reads `Reconnecting…` with the spinner, between attempts as during one,
and keeps the attention line that says why, rather than asking for a press
RotorFS is about to make. A newer catalog that lists the folder as available
again changes none of that, since the attempts will take it; one that says the
Mac is not serving the folder says so, as below, since no attempt can bring it
back until it is shared again. `Reconnect Now` in the row's menu tries at once,
for when the next attempt is minutes away late in the hour.

The long form under the first — help text and accessibility — is
`RotorFS Connection Needs Attention. The connection ended and “<name>” is still
mounted. Reconnect to use it again: the volume stays in Finder, and ejecting it
there is still how you disconnect.`, with
` Some in-progress changes might not have been saved.` appended on a read-write
volume. It keeps saying how to disconnect because Reconnect changes nothing
about that: the volume the press resumes is the volume Finder still holds.
While RotorFS is trying on its own, the long form is
`RotorFS Connection Was Interrupted. The connection ended and “<name>” is still
mounted. RotorFS keeps trying to reconnect it: the volume stays in Finder, and
ejecting it there is still how you disconnect.`, with the same write warning;
it opens on `Was Interrupted` because nothing needs the reader yet. The
second's long form is
`RotorFS Connection Needs Attention. The connection ended and “<name>” is still
mounted. Eject it in Finder, then connect again.`, with the same write warning,
and the notification for that volume says the same rather than naming a press
RotorFS would refuse. A volume that is gone has
`RotorFS Connection Was Interrupted. “<name>” is no longer mounted. Connect will
choose its route again.`, and one RotorFS could not tell about has
`RotorFS Connection Needs Attention. The connection ended and RotorFS could not
tell whether “<name>” is still mounted. If it is still in Finder, eject it, then
connect again.`

**When RotorFS restarted.** A replacement Agent that finds a volume still
mounted from the Agent before it — a crash or a restart, which nothing can
tell apart — records the interruption with the cause `agent_restarted`. It is
RotorFS's own event, not an unexpected disconnect, so the row says so, and the
volume is never resumable: the session directory a resume needs died with the
Agent that mounted it.

| What RotorFS proved of the volume | Attention line | Long form |
| --- | --- | --- |
| The exact mount is still there | `RotorFS restarted. Eject it in Finder, then connect again.` | `RotorFS Connection Needs Attention. RotorFS restarted and “<name>” is still mounted. Eject it in Finder, then connect again.` |
| The volume is gone, after the eject | `RotorFS restarted while this folder was open.` | `RotorFS Connection Was Interrupted. RotorFS restarted while “<name>” was open. Connect will choose its route again.` |

After the eject the line keeps reporting the restart, in the past tense and
without an instruction: the row's `Connect` is the way back, and the line does
not repeat it. A volume RotorFS could not read keeps the ordinary sentence, and
a pairing that is gone keeps the pairing's sentence, which names the way back. The
write warning follows both lines on a read-write volume.

RotorFS never unmounts. The Agent reads the mount table once, when the restart
adopts the volume or when a session ends without saying where its volume
stands, and the user's eject in Finder is the only way a volume leaves. A
session that found the connection held by another has mounted nothing, so its
end is answered with a wait (RFS-423) rather than a read.

**When the pairing is gone.** Every verb one of these rows could offer needs an
active pairing: a revoked epoch's card offers none, and the Agent refuses the
presses, the resume among them — so the readiness answer the row reads is false
there, and the `Reconnect` sentence cannot stand beside a pairing that is gone.
While the row's pairing is revoked or being revoked, no sentence names a press
on the row at all. The volume is still the reader's to eject, and what follows
the eject is pairing again, named with the Mac, because the press that restores
it is on that Mac's card:

| What RotorFS proved of the volume | Attention line while the pairing is gone |
| --- | --- |
| The exact mount is still there | `Disconnected unexpectedly. Eject it in Finder; pairing with <Mac> again makes its folders available.` |
| RotorFS could not tell | `Disconnected unexpectedly. If it is still in Finder, eject it; pairing with <Mac> again makes its folders available.` |
| The volume is gone | `Disconnected unexpectedly. Pairing with <Mac> again makes its folders available.` |

Each long form ends the same way in place of its own last sentence, and so does
the Agent, for a `Reconnect` that raced the revocation:
`<Mac> is no longer paired with this Mac, so RotorFS cannot reconnect “<name>”.
Eject it in Finder; pairing with <Mac> again makes its folders available.` The
banner an interruption posted is not rewritten there: it went out when the
connection was interrupted, and it says what the pairing was then — a banner for
an interruption the unpairing itself caused names it in the same words. A
pairing status RotorFS could not read is not a pairing that was removed, and
keeps the sentences every other row has.

**A refusal whose recovery is one press carries that press.** Some refusals ask
for something the reader cannot do from the Map — reach the other Mac, ask its
owner to share the folder again. One does not: a Connect refused because Finder
integration is not enabled asks for a pane RotorFS already opens, from This
Mac's checklist in the other column. That row draws `Open System Settings…`
under its attention line — the same button, the same call, so the two cards do
not describe one pane and press it in different places. It goes under the words
rather than at the trailing edge, where the row's `…` and its own control
already are and where a second button would read as another row verb — and it
takes a line of its own under the row, inset to the words, because the words
column of a 300 pt card has about 120 pt left once the icon, the `…` and
`Connect` have had theirs, which is not enough for the button to say what it
does. Pressing it opens the File System Extensions pane. If macOS declines to
open that pane, RotorFS opens Login Items & Extensions instead and writes the
instruction onto This Mac's checklist item: the instruction is about the pane,
not about who asked for it. The button leaves
with the line it answers — once the extension allows connections the error is
pruned, and a connection that is mounted and running, or a Mac gone offline,
takes the button away with the sentence. The menu bar draws the same row, so the
button is there too. It is the only refusal that carries one.

**The Agent's own words, not its taxonomy.** The Agent reports a configuration
refusal as `Invalid RotorFS configuration: <detail>`. The prefix names the
Agent's error taxonomy, which no reader of a row, a sheet or an alert can act
on, so it is dropped and the detail is capitalized and stopped before it is
shown — most details are written as clause tails to follow that prefix and
would otherwise arrive unfinished. One refusal is renamed outright: the folder
whose Mac has stopped sharing it, where the Agent's sentence describes its own
catalog check rather than the folder the row already names. The row says
`<Mac> no longer shares this folder.` A dropped row offers no Connect at all,
so what reaches this is the narrower race — a catalog this Mac still believes
current that the other Mac has already moved past.

### A folder this Mac shares

```text
[folder.fill]  Projects                                        […]  ( o—)
               Read & write
               MacBook Pro is using it.
               <what the Agent refused, or the share's own failure detail>
```

The switch is the control and the state: on means sharing. It is disabled while
the share transitions, while the service is away, while the share inventory is
not current truth, and while the window is asking something — in that last case
the tooltip says so, because the menu bar's copy of the switch stays clickable
behind the window.

The status line is `Starting…` or `Stopping…` while the share transitions, and
the access otherwise. The share's own run state is named `Sharing`, `Starting`,
`Stopping`, `Not sharing`, `Needs attention`.

**Who is using it.** Under the access, a quiet line names the Mac that has the
folder open — `MacBook Pro is using it.` — or counts them, `2 Macs are using
it.`, from the share's current sessions (`RotorFSUISnapshot.use(of:)`). A Mac
with two sessions is one Mac. It draws nothing while no Mac has the folder open,
and nothing while the session list is not current, which Monitoring's sessions
table says in its own words. It is the only sign on this card that the switch beside it would
interrupt someone.

**The menu**: `Show in Finder`; `Change Access…`; `Dismiss Error` while one
is held; a divider; `Copy Path`, `Copy Share ID`, `Copy Report`; a
divider; `Remove Share…`. Change Access… and Remove Share… ask in the
window's alerts, so from the menu bar both open the window first. As on the folder row,
the same items are on the row's context menu and on a visible `…` button, here
before the switch.

The switch stops sharing; `Remove Share…` removes the saved share, and the
alert it opens says so, leading with who is using the folder. A switch turned
off while a Mac has the folder open asks first, in the window's alert —
`Stop sharing “<share>”?` — and stays on until
the answer; from the menu bar it opens the window first. A running share whose
session list is not current asks too, and says a Mac might be using it: sessions
RotorFS cannot vouch for are not an empty list. A share nobody is using stops
without asking. The alert names who from the snapshot as it stands when the
alert opens, and adds what stopping may cost only when a session can write.

**The attention line** is the store's own error for the share — a refused start,
stop or removal — and the share's failure detail otherwise.

### Row errors and when they clear

A refusal the Agent gave is recorded against the row that asked, in
`folderErrors` keyed by the row and `shareErrors` keyed by the share. It is not
a modal: the row carries it as its attention line and offers `Dismiss Error`.

An error may also carry a remedy: the one button that does what its recovery
sentence asks for, drawn under the line. The remedy follows the line rather
than the record — a row that is not showing the sentence never offers the
button for it — so it goes when the runtime overtakes the error, on a row with
no verb left to press, and when the error is dismissed or pruned. Not every
refusal has one: a Mac that is asleep or on another network is nothing a button
here can fix, so `<Mac> isn’t reachable on the cable or the network.` carries
its recovery sentence — `Check that <Mac> is awake and on this network, or plug
the Macs together, then connect again.` — and no button.

An error clears when the user dismisses it, when the row it belongs to is gone
from the inventory, and when the runtime overtakes it — a folder that is
mounted and running now outranks a Connect error recorded before the Agent
finished, and a share the user asked to start is running (or, for a stop, has
stopped). A saved intent is not proof: a start the Agent persisted whose
runtime then failed to launch leaves the switch on, the share failed, and the
reply's explanation on the row. A refusal of anything else — a removal — stands
until it is dismissed or the share is gone.

A last-known row shows its error and its attention line while its verbs are
live; a row with no verb left keeps the error without showing it, unless a
volume may still need ejecting. The rule follows the press, not the scan: a row
that offers Connect off the cable can be pressed, so the refusal that press
earned is the whole of what happened and swallowing it would answer a press
with silence. A row that can be pressed for nothing says nothing about what
cannot be done until the Mac is back.

## The link

The 240 pt column between This Mac's card and the other Macs': one cable with a
node in the middle — the bolt, or the glyph of whichever link the label names —
a grey dashed line until the two Macs pair and a solid line in the app's own
colors after, with the label and the state under it. With no Mac card, or one,
that is the whole link and the first table below is it: the single link, the
centre of the window. With more than one card it becomes one segment per card,
drawn by the same view over one card's state — the second table.

| State | Cable | Label | Under the label |
| --- | --- | --- | --- |
| No Mac on the cable, nothing live, no Mac ever paired | dashed, grey | `Thunderbolt` | `No Mac on the cable yet` |
| No Mac on the cable, nothing live, a Mac paired before | dashed, grey | `Thunderbolt` | `No Mac on the cable` |
| A Mac on the cable, none paired yet | dashed, grey | `Thunderbolt` | `Cable connected` |
| A paired Mac online | solid | the card's own route: `Thunderbolt`, `Ethernet`, `Wi-Fi`, or `Network` where the link has no name | `No folders open`, `1 folder open`, `<n> folders open`; with none open and a volume still in Finder waiting for its eject, `1 folder to eject` or `<n> folders to eject` |
| A folder connected on either Mac (a mounted connection running over a route nothing current denies, or a current session, bytes or not; `snapshot.hasLiveConnection`) | solid, the highlight travelling and the node breathing while bytes move | the card's own route, and the transport the samples name where those samples carry more than one | the two rates (zero while idle), the history, `Last 60 seconds` |

The label is Callout, semibold, in primary on a solid cable and secondary on a
dashed one; the line under it is secondary Subheadline. Under the label of a
paired Mac whose folders do not all run over the link the Mac is named under, a
second quiet line names the rest by link, best lesser link first: `1 over Wi-Fi`,
or `1 over Ethernet · 1 over Wi-Fi` (`RotorFSMacRoute.lesserLinkLine`). The Map
is the one place that names a Mac's links.

**How many folders are open.** The count under a paired label is the route's
own `openFolders`: one entry per folder that `countsAsLiveConnection(_:)`
passes, which is the population the label itself is chosen from. It is not
every volume the Mac has left in Finder. A volume the Agent has not reaped over
a cable a current scan denies, and a stopped volume waiting on an eject, are
not open, so the label and the count cannot disagree. While none is
open, the label counts instead the volumes nothing serves and nothing can
resume (`foldersToEject`): `1 folder to eject` says there is still something to
do, which `No folders open` would hide — the claim the
label already makes, made by the number beside it too. The Mac details
popover's `Folders open` reads the same route. What counts every mounted row,
revoked epochs included, is `mountedVolumeCount`, and its one question is the
[Unpair alert](#alerts)'s sentence about a folder still in Finder, which
wants exactly that.

**What a connection proves.** `countsAsLiveConnection(_:)` is the one rule, and
every live surface reads it: this link, each segment, `isOnline(_:)` and the
route. A connection counts while the Agent has it running with a volume mounted
and nothing current denies the route it travels. The Thunderbolt scan is the
only witness that can deny one, because the cable is the only route it answers
for, and it speaks only about a Mac it can name: a connection counts while the
scan is stale, a folder open over the network counts while the scan is current,
and an RDMA volume counts while a current scan has its Mac on the link. What is
left is the volume the Agent has not reaped — RDMA to a Mac a current scan has
off the cable — which moves nothing, so it lights no link beside a card that
reads `Not connected`. A last-known connection inventory proves nothing at all.

The paired state reads the card's route as the live one does, and for the same
reason: a folder open over authenticated TCP is not on a cable while it sits
idle, and a label that said `Thunderbolt` there would name a route nothing
travels. The one Mac's route also names the single link while it is live, so a
Mac whose details popover reads `Ethernet` is not labeled `Network` under its
own cable; the samples' own title takes the label back where they carry more
than one transport, which one card's route cannot say, and where the card
names no route at all. A live link with neither a route nor a sample says
`Thunderbolt`, as every state about the cable itself does.

Live wins whatever the cards say: a session over the network is a connection
without a cable. A Mac found on the cable counts as on it whether nothing is
paired yet or a pairing is still being prepared or confirmed, so a pending Mac
keeps the link at `Cable connected` rather than dropping it to
`No Mac on the cable`.

`yet` is a promise about a Mac that has not arrived, so the empty cable keeps it
only until this Mac has recorded a pairing, including one since removed: the
Agent keeps a removed pairing's record, so the word goes with the first Mac and
does not come back while RotorFS holds that record — an outage keeps what it
last read, and only a Map that has never reached the pairing records is waiting
for a first Mac again. A card the Map still draws counts too — a paired or
pending card, or a card that still carries a saved connection's rows. After
that there is nothing left to wait for and the line states the fact.

No speed is claimed for a cable that has carried nothing: discovery reports no
link rate, and the live state's numbers are measured.

### Link colors

The cable, its node and the two series are the app's own, taken from the ring
in its icon: cyan at This Mac, violet at the other. They are the one place
RotorFS does not follow the system accent — under Graphite a grey cable beside
grey tiles left the window with no color at all, and the link is what the
window is about. Switches, selection and folder tiles still follow the system
(see [Color](#color)), and RotorFS still declares no accent color.

Each color has four values — light, dark, and Increase Contrast in each — and
a view takes the set for its own appearance from the environment
(`RotorFSLinkColors`, `\.rotorFSLinkColors`). They are written in code rather
than in a Color Set because the view tests compile without an asset catalog,
and a dynamic `NSColor` behind a SwiftUI `Color` did not draw its
increased-contrast value when measured. Each stands at least 3 to 1 off the
page it is drawn on.

| Color | Light | Dark | Light, Increase Contrast | Dark, Increase Contrast |
| --- | --- | --- | --- | --- |
| Cable at This Mac | `#0C9CC0` | `#4DE3FF` | `#007F9E` | `#8AEEFF` |
| Cable's middle, the node's ring | `#5B8DF0` | `#6FA8FF` | `#2F62D0` | `#9CC3FF` |
| Cable at the other Mac | `#7A64E8` | `#9B84FF` | `#5540C8` | `#BDADFF` |
| The highlight | `#FFFFFF` at 0.5 | `#EBF6FF` at 0.9 | `#FFFFFF` at 0.5 | `#FFFFFF` at 0.9 |
| The node's glyph | `#FFFFFF` | `#0F1633` | `#FFFFFF` | `#000A26` |
| The spine | `#6C8FD8` | `#4F71A5` | `#4A6FC0` | `#86A8DC` |
| Read | `#0A93B8` | `#4DE3FF` | `#006F8F` | `#8AEEFF` |
| Write | `#6B52E0` | `#A995FF` | `#4F36C8` | `#C9BCFF` |

The highlight covers nearly all of the line at its middle on a dark window,
where it reads as light on the cable; on a light window that would read as a
gap in it, so it stops at half there. Read and write never rely on the color
alone: they differ by arrow (`↓ Read`, `↑ Write`) and, wherever a line is
drawn, by dash.

### The cable and the node

A solid cable is one 4 pt line from card to card under the node, a gradient
from the cable's color at This Mac through its middle to its color at the
other Mac, square at both ends. A link made of several Thunderbolt cables is
still one line; its label counts them. A cable nothing is paired on is a 2 pt
dashed line in the tertiary grey either side of an outline node: a 36 pt circle
stroked 1.5 pt in secondary with a 3-and-3 dash, holding an outline `bolt`.

**The node** on a solid cable is a 36 pt disc filled with the cable's gradient,
top-leading to bottom-trailing, with its glyph at 17 pt semibold in the node's
glyph color, and a soft ring in the cable's middle color at 0.18 around it,
48 pt across. The node is laid out at that resting width in every state, so
nothing on the cable moves when the ring does.

**The glyph.** The picture in the node is the link the word under it names, so
the two cannot disagree: the bolt for `Thunderbolt`, the cable connector for
`Ethernet`, the waves for `Wi-Fi`, and the bolt again for `Network` and for
every state that is about the cable itself, which is labeled `Thunderbolt`
whatever is on it. A label that names more than one link — the samples' own
`Thunderbolt + Network` under the single link — keeps the bolt too, since no one
picture is true of it. The Ethernet name is asked of the symbol set this Mac
holds rather than assumed, because a name it does not hold draws nothing at all:
`cable.connector.horizontal`, then `cable.connector`, then `network`.

### Motion

The link moves only while bytes move and the window is on screen, and every
motion stops under Reduce Motion. None is the only sign of anything: the
figures under the cable say it too.

- **The highlight.** While bytes move, a soft streak every 56 pt travels along
  the cable one of those lengths and starts again, so the loop has no seam. It
  travels the way most of the data is going, and it is drawn only where that
  can be told. A read and a write say what was done to a folder, not which way
  its bytes went, and the rates are sums over both, so the direction comes from
  what is open between the two Macs (`RotorFSLinkFlow.basis(for:shares:)`):
  `.serving` while the other Mac has folders of this Mac's open and this Mac
  has none of its, `.opening` the other way round. Serving, reads travel away
  from This Mac and writes towards it; opening, the reverse; as much read as
  written is drawn the way the reads go. With folders open both ways, or
  neither, there is no highlight at all: a streak travelling the wrong way
  would be worse than none. Its pace has three steps rather than a curve, and
  every step is slow: 2.8 seconds per length under 100 MB/s, 2.0 seconds under
  2 GB/s, and 1.4 seconds above. The highlight starts and stops with the bytes
  at once, and takes a new pace or direction only once the new one has held for
  3 seconds (`flowSettleSeconds`, `shownFlow`), so a rate hovering at a step
  does not restart it every second. A highlight handed another direction or
  pace is another highlight, and starts over.
- **The breath.** While the Mac under the cable is moving bytes, the node's
  ring eases out to 54 pt at 0.34 and back to 48 pt at 0.18, over and over, one
  breath every 2.4 seconds. The glyph does not move, and neither does the disc
  it sits on. When the bytes stop the ring is back at rest with nothing to
  finish, and no state but a live cable breathes at all. Under Reduce Motion,
  and while the window is not on screen, the ring is drawn at the breath's
  wide end and held there, still, for as long as the bytes move — the same
  drawing the breath reaches, so the cable says the same thing standing still
  — and there is no highlight at all, since a streak standing still on the
  line would say nothing.
- **Rolling digits.** A rate's digits roll to a new value
  (`.numericText`, a 0.3 second snappy animation); under Reduce Motion the new
  number takes the old one's place.
- **Pairing.** When two Macs pair the solid cable draws itself out from the
  node to both cards over 0.6 seconds; under Reduce Motion it is solid at once.

Whether the window can be seen is the window's own answer: false while it is
minimized, on another Space or behind every other window
(`NSWindow.didChangeOcclusionStateNotification`, carried down as
`\.rotorFSWindowIsOnScreen`).

**Which Mac is moving bytes.** The performance model already answers it — a
sample that moved bytes is `.active` and one that did not is `.idle` — and a
segment asks it of its own Mac: the rate under its own cable, `ratesByTrust`,
the same number printed beside it. So a Mac sitting idle beside a busy one is
still. The single link has no Mac to attribute anything to and takes the
model's own state, which is the aggregate it already draws.

### The single link's figures

With one Mac card, the link is the centre of the window, and its two rates are
the largest type in it: each rate's number in Large Title, rounded and
semibold, in tabular digits, with its unit small beside it in secondary
Subheadline, and under it the arrow in the series color and the word —
`↓ Read`, `↑ Write` — 22 pt apart. Numbers are written at three significant
digits (`17.2 GB/s`, `6.75 GB/s`), which hold across a unit's edge: a value
that would round to a thousand of one unit is written in the next, so
999.5 MB/s is `1.00 GB/s`.

Under the figures, the last 60 seconds in a band 208 by 66, and
`Last 60 seconds` under it. A hairline across the foot of the band is zero —
the separator the card's rows are divided by — and it is drawn whether or not a
sample stands on it, so the minute has a floor. Each series is a 1.5 pt line
with round ends, write dashed 3 and 3.5, over its own tint at 0.28 at the
height that run reached and gone by that baseline, and it ends in a filled
2.5 pt dot on the newest sample, so a line stops at now rather than somewhere
in the middle. The peak sample sits 4 pt below the top edge and the samples
are held 3 pt in from either side, which keeps that dot whole. The runs are
the Monitoring chart's own — split at a gap or an epoch boundary — and an
isolated sample inside the window is a dot on its own.

### A segment, once the column holds more than one card

A Mac that serves two or three others is an ordinary case. One cable cannot say
which of them dropped, or whose bytes are moving, so the link becomes one
segment per card: each aligned to the top of the card it belongs to, with its
own cable, node, label and numbers.

| That card's Mac | Cable | Label | Under the label |
| --- | --- | --- | --- |
| On the cable, not paired yet | dashed, grey | `Thunderbolt` | `Cable connected` |
| Paired and online, nothing of its open | solid | that card's own route: `Thunderbolt`, `Ethernet`, `Wi-Fi`, or `Network` where the link has no name | `No folders open`, `1 folder open`, `<n> folders open`, or `<n> folder(s) to eject` |
| A folder connected with that Mac while that Mac is online (`snapshot.hasLiveConnection(with:)`) | solid, the highlight and the breath while that Mac's own rate moves | its own route | its two rates (zero while idle) |
| Not on the cable and nothing live | dashed, grey | `Thunderbolt` | `Not connected` |

A segment's rates are a size down from the single link's, so three Macs' rates
fit one column: the arrow in front of each number, the number in Title 2,
rounded and semibold, 14 pt apart. A segment draws no history: the Map has no
chart with more than one Mac, and Monitoring has it.

A segment says `Not connected` where the single link says `No Mac on the cable`:
the Mac it speaks for is drawn right beside it, and that card says the same
words. The rest of the rules are the link's, narrowed to one card — live wins
over `Cable connected` and over the folder count, and a Mac being prepared or
confirmed is on the cable like any other.

Live does not win over the card, and that is the one place a segment parts from
the link: a segment may go live only over a route its own card is online
through. `snapshot.hasLiveConnection(with:)` counts a connection by the
aggregate's own `countsAsLiveConnection(_:)` and then asks `isOnline(_:)` — the
same test the card's own state comes from — so a segment can never claim
traffic the aggregate does not count, and a Mac the card calls offline draws
nothing beside it.

Every number beside a segment is its own Mac's, from `ratesByTrust`. A live
segment is labeled with the card's own route rather than with the transport the
samples name, which can read `Thunderbolt + Network` — true of the link, and a
lie under one Mac's cable. A segment carrying no route falls back to
`Thunderbolt` and never to that aggregate, so the words beside a segment speak
for one Mac in every state. A paired segment reads the same route, since an idle
folder open over the network is no more on a cable than a busy one. The states
about the cable itself — no Mac on it, one found on it, one that has left it —
are labeled `Thunderbolt`, as the single link's are.

**How many cables.** Where the label names the cable and the scan has the Mac on
more than one Thunderbolt link now, the label counts them: `Thunderbolt · 2 links`,
`Thunderbolt · 3 links`, a numeral and its noun as `1 folder open` is, so the
count cannot be read as a number of Macs or a speed. VoiceOver hears
`Thunderbolt, 2 links`. The count is the card's `thunderboltLinks`: the scan's own
per-Mac count — the bridge, and each standalone port the Mac answers on — while
the scan is current and has the Mac on the cable, and 1 otherwise, so a Mac
that has left or a stale scan never claims a second cable. Cables that are all
members of the bridge are one link to the scan and read as one. The cable is
drawn once whatever the count: a line per cable would read as a second route,
and the count says the same thing in words. A label that names another transport —
`Ethernet`, `Thunderbolt + Network` — takes no count, since the count is of
Thunderbolt links. The single link counts its one card's links the same way.
How many of them a folder reads over is the folder row's to say, as its
[more-links](#a-folder-from-another-mac) note, when it is fewer than it could
be.

Traffic no single Mac owns lights no segment at all and stays in the aggregate:
a connection whose pairing no live record claims, and a folder with more than
one session open on it. A share's bytes are attributed to the one Mac reading
it and to no Mac otherwise, so a folder two Macs are reading has no rate for
either of them; lighting both their segments would draw two solid cables at
zero, which says less than the paired state it would replace. Monitoring keeps
that aggregate whatever the link draws. What the aggregate does not keep is
traffic the scan denies: a connection the aggregate counts and whose pairing a
live record claims makes that card online by the same rule, so nothing counted
here sits beside a card reading `Not connected`.

**The spine.** The further Macs hang off the first cable: a drop leaves it 10 pt
from This Mac, runs down through the 16 pt row gap, and turns into each further
segment with a 12 pt elbow, the way a tree connector branches, so the picture is
a star from This Mac. The spine is 4 pt, round-capped, in the spine color in
every state — it is structure, not a cable that carries anything. A further
segment's own cable begins at its elbow, so no cable starts in the background;
it is hidden up to the elbow rather than laid out short, so every node sits on
the same vertical line down the column and in the middle of its own label. The
cable sits 40 pt from the top of its row — the padding over the node and half
its resting ring — level with the middle of the picture in the card's header,
and the spine is drawn against that. The last row keeps the corner and lets the
drop end there, so nothing hangs below the bottom card. The column is the same
540 pt the 240 pt link and the 300 pt Mac column take, so the window's content
is one width however many Macs it holds.

A segment counts its folders the way the single link does, from its own card's
route, so the number beside a segment and the Mac details popover's
`Folders open` are one value read twice.

One Mac card keeps the single link and the aggregate beside it.

## Color

A folder tile — a share's row, the Share a Folder sheet — wears Finder's folder
color: Appearance › Folder color is the global preference
`AppleIconAppearanceTintColor`, which any app may read, and
`RotorFSPalette.folderColor(named:)` maps each name the picker offers to its
system color. Automatic leaves the preference unset, and then, as in Finder, the
folder wears the accent. The store re-reads the preference on every refresh, so a
change in Appearance reaches the Map within one poll. The drive tiles and the
selection take the accent — the user's theme color and nothing else, since
Finder colors folders, not volumes. RotorFS declares no accent of its own — no
`NSAccentColorName` in `App/Info.plist`, no AccentColor asset — so under
Multicolor those wear the system blue and under Graphite the same gray. Each
tile's glyph already tells a folder this Mac shares from a folder on another, so
a fixed hue there would say nothing a reader needs and leave RotorFS saturated
beside a Finder gone gray. `RotorFSPalette.accent` is the one name for the accent, so a
theme change reaches all of them at once.

The link is the exception: the cable, its node, the spine and the read and
write series wear the app's own colors under any accent, in
[the four values each](#link-colors) the link's section gives. They name the link
and its data rather than the reader's taste, and a theme color that moved them
would leave the two series with nothing to tell them apart. Green, orange and
the menu notice's blue circle are states — ready, attention, information — and
stay as they are.

The surfaces are the system's, in both appearances: a page paints the window's
own `.background`, and a card fills the level above it,
`.background.secondary`, with its hairline. That is the pair a grouped `Form`
draws its sections on, so Monitoring's cards and the Map's are one surface, and
no gray of RotorFS's own sets one apart from the other. In light the page is
white, `#FFFFFF`, and a card about `#F9F9F9`, a step darker; in dark the page is
about `#282828` and a card about `#303030`, a step lighter, as an off-screen
capture measures them. The view tests measure a card against the page beside it
in each appearance — darker in light, lighter in dark — and the two pages
against each other, which is what proves a capture took the appearance it asked
for.

A Mac that is away or pending fades its picture and never its words, because
secondary text at 70 percent falls under the contrast minimum. Its card and its
menu bar row draw the picture or tile at 0.7 opacity, the picture in grey, and
the name in secondary. The card's fill keeps its full strength: a card faded
into its page reads as a disabled card rather than a Mac that is away. The
first-run waiting card draws no picture and is dashed, which is what makes it
recede; its words keep their contrast.

With Increase Contrast on, the pictures and tiles of a Mac that is away or
pending draw at full strength too; the picture stays grey. The words say the
state either way: the card's subtitle or state line. Increase Contrast also
gives a card's hairline its whole point, the selection an edge, and the link
its increased-contrast colors, which the view tests measure (see
[Verification](#verification)).

## Sheets

### Pairing

The sheet `Pair…` opens, titled `Pair with <Mac>?`. 560 pt wide, at least
360 pt tall — the height of what it says: the code, its instruction and the
buttons — and never taller than 560. The two Macs' 64 pt pictures either side
of the Map's own cable, in the same colors, with the node in the middle; the
six-character pairing code at 34 pt; the instruction; what pairing does —
`<This Mac> and <Mac> will be able to open each other’s shared folders.` —
and the fingerprints one click away behind `Fingerprints`. Its buttons are
`Cancel` and `Pair`, `Try Again` after a failure, and `Close` alone once the
Mac has left the cable.

**The fingerprints expand side by side**, two equal columns in one well, the
Mac's own on the left under its name and this Mac's on the right under
`This Mac`. Stacked, the two four-line grids would grow the sheet past the
window and clip its title and its buttons off both ends; two columns keep the
expanded sheet inside the 560 pt cap, and a 4×4 hex line — nineteen monospaced
characters — still fits a column at that width. Side by side the left column is
titled with the Mac's name rather than `Fingerprint`, which beside `This Mac`
would not say whose it is. Where content does want more than the cap — a long
Agent failure under the expanded fingerprints — the well between the title and
the buttons scrolls, so the cap takes its height from the well rather than
cutting the title and the buttons off both ends.

**What the code proves.** Both Macs derive it from the two SPKI fingerprints
alone, without talking, so it is on both discovered cards before anyone presses
Pair — large on both, which is where the two people read it to each other.
Different codes on the two screens prove the Macs do not hold the same
identity pair. The same code makes that very likely and is not a proof: 30 bits
can be searched by a party that generates its own identity. The code is not a
secret and adds no replay resistance: the cable path is what authorizes the
transaction cryptographically. What the code gates is the confirmation. Nothing
is paired until the person at each Mac has compared it and pressed Pair, so a
mismatch stops the pairing instead of being undone afterwards, and the sheet's
copy says what to do with it: `<Mac> shows the same code while this sheet is
open. Pair only if the codes match.` See [Security model](SECURITY.md).

**Which cable it pairs over.** A Mac on two of this Mac's Thunderbolt ports
has one card, on the lowest-numbered of them, so the sheet is that port's too
and one secondary line under the code says which: `Pairing over
Thunderbolt 4.` — the name System Settings gives the port, or the interface
where macOS gives it none. The line is there while the pairing is live, in
the ready, pairing and waiting phases, and nowhere else: a sheet whose Mac
has gone, or whose pairing failed, has its own message to give instead. With
one cable there is nothing to choose between, so the sheet says nothing.

The line is not a report on the last scan: it is the port the pairing is proved
over, and the request carries exactly what the sheet says. Where there is a
line, Pair sends that port with the discovery ID, and the Agent's own scan
presents the Mac's contact on it, so the proof runs over the cable the two
people are reading about. A Mac that has left that port between the sheet and
the press refuses the request — `The link this sheet named is no longer one
this Mac can pair over.` and `Try again. The next attempt pairs over the link this
Mac has to that Mac now.` — rather than pairing over a cable nobody was shown.
Where there is no line — a Mac on one cable — the request says which link it
expects by saying there was one: the Agent pairs over it only while its own
scan still folds one, and a second cable plugged in between the press and that
scan refuses the request — `A second link to this Mac appeared while the sheet
was open.` and `Try again. The sheet then says which link the pairing runs over.` —
rather than proving one of two cables the press named neither of. Retry
re-reads the card, which now has a line, and the next press names the link the
pairing takes. Either way the proof runs over what the reader was shown, and
neither refusal can follow a sheet that showed something else. A request no
sheet made, such as pair-and-connect, expects no link and takes the card the
scan presents, on the lowest-numbered port.
While the sheet is ready it follows its Mac's card, so a second cable plugged
in under an open sheet, or a Mac that moves to another port, moves the line
before anyone presses Pair; from the press onwards nothing moves it, because
the line is what the request carries. Retry re-reads the card, and the sheet
comes back naming the link the next attempt would take.

A Mac reachable both through the Thunderbolt bridge and on a standalone port
is two links in the same way, and the bridge member is compared with the
standalone ports as the number it is, so the lower of the two presents the
card. Where that is the bridge member the card carries no port name — only a
standalone port is asked what System Settings calls it — and the line falls
back to the member itself: `Pairing over en5.`

**Canonical and display form.** The code is `7K2F9Q` canonically and
`7K2 · F9Q` on screen, the separator dimmed so the two triplets read as two
groups. The sheet shows the code and offers no copy; Copy Pairing Code, in the
Mac details popover, puts the canonical form on the clipboard.

**The sheet follows this Mac's identity.** Opened before the automatic identity
creation has finished, it has no code and no Pair, and says why:
`RotorFS is still creating this Mac's identity. The code appears as soon as it
exists.` The store hands it the fingerprint as soon as readiness, status, or
the creation reports one, and the code and Pair appear without a Cancel and
reopen. An identity the service calls ready but whose fingerprint no code can
be derived from says so instead.

**The other Mac answers.** Pair does not finish the pairing by itself. The
Agent's call runs on past the proof and waits for the person at the other Mac,
and the sheet says so where the instruction was: a spinner and
`Waiting for <Mac> to confirm. Compare the codes.` The code stays on screen
under it, because the other Mac is showing the same one on its own sheet, and
that comparison is what both people are in the middle of. A spinner and
`Pairing…` stand in the same place while the proof itself runs. Pair stays on
the sheet, disabled — the press has been made — and Cancel stays live for the
whole wait. `Decline` there ends this sheet in its failure phase with
`<Mac> did not pair with this Mac.` and `Ask the person at <Mac> and try again.`;
a request nobody answers ends it with `<Mac> did not confirm in time.` and the
same recovery when the transaction's five minutes run out. Both offer `Try Again`,
and neither leaves anything behind on either Mac.

**Cancel cancels a running pairing.** While Pair is running, Cancel does not
simply close the sheet: it cancels the Agent's call, which invalidates the
connection, so a peer that stopped answering ends the request in flight rather
than holding the sheet for the long request timeout. The Agent stops at its
next checkpoint — every turn of the wait above is one — and stops waiting,
keeping the transaction it had prepared: the card goes back to
`Pairing incomplete` with `Pair…`, and Pair from there picks the same request
up rather than starting a second one the other Mac would have to choose
between. It stops asking the other Mac too, and a request nobody has asked
after for fifteen seconds is withdrawn there, so the sheet on that Mac comes
down by itself rather than waiting out the five minutes; a Pair after that
asks it again from the beginning. A stop once the epoch is active leaves the
pairing active on both Macs and the next refresh shows the card.

**Retry.** A failed pairing shows the failure in place — message, then recovery,
with its report chip — and replaces Pair with `Try Again`, which returns the sheet to ready with the code
still shown. Retry re-checks the Mac first: a scan gone stale or a service gone
away turns the sheet into its failure again rather than offering a Pair the
card would refuse.

**A failure takes the explanation off the sheet.** What pairing lets the two
Macs do is a standing sentence, and under a failure and its recovery it reads
as the rest of that message rather than as the sheet's own explanation: two
unrelated paragraphs in one block. It is withheld for as long as the failure
stands and is on the sheet again as soon as the failure clears, whether that is
`Try Again` or the reason going away. Nothing else takes it off: every other phase
says it, whether or not `Pair` can be pressed there.

**A volume from the previous pairing.** Pair is refused before it starts when a
folder from this Mac's removed pairing is still mounted. The sheet shows the
refusal where it shows any other — message, then recovery — and the message
names the volume, so the sentence says what is in the way rather than what a
helper reported. It is refused up front rather than allowed to fail partway
because the failure it would otherwise reach is the RDMA proof's, whose
sentence names no volume and leaves an incomplete pairing on the card. That is
also the limit of the refusal: it belongs to the proof, and only a new epoch
runs one, so a Mac this Mac is already paired with is paired again without it,
however many folders from a removed pairing are still mounted. Retry works as soon as the
volume is ejected in Finder; nothing else has to happen first.

**A Mac that leaves the cable** replaces the instruction with
`<Mac> is no longer on the cable.` and leaves one button, `Close`, since there
is nothing left to cancel.

**Status closes it.** A failure asks status before it is shown: the Agent may
have committed the pairing before the call failed, and status is the authority
on pairing, so a pairing status already lists as active closes the sheet as a
success rather than showing a failure over a paired Mac. Only `active` counts —
`prepared` and a pairing awaiting the other Mac's confirmation leave the sheet
open so Retry can finish the work. A success closes the sheet with nothing to
press: pairing ends on the Map, where the cable draws solid and the card wears
its ring ([Just paired](#a-paired-mac)).

### Request

The same sheet on the other Mac, asking the same question. The pairing sheet's
size: the two Macs' pictures either side of the cable, the code at 34 pt, what
to do with it, what pairing lets both Macs do, and the two fingerprints behind
`Fingerprints`.

**Why there is a sheet at all.** Pairing is a confirmation, and this is where
the second half of it is given. The Mac that pressed Pair is holding its own
sheet open on the same code and waiting; nothing is paired on either Mac until
this one answers. Both Macs derive the code from the two fingerprints alone, so the
two people are reading one value off two screens, and either of them can refuse
it. See [Security model](SECURITY.md).

**It is the gate.** The epoch behind it is prepared and uncommitted: the
responder's Agent refuses the other Mac's commit while the question stands, so
`Decline` leaves nothing to undo. The title asks it outright —
`Pair with <Mac>?` — and the sentence under the code says what a match and a
mismatch mean: `<Mac> shows the same code. Pair only if the codes match.`
The consequence under that is the pairing sheet's own sentence, which is one
pairing and one description of it.

**A volume from the previous pairing withholds `Pair`.** Unpairing keeps a
revoked epoch's saved connection while its volume is still in Finder, and that
leftover endpoint is what makes the new epoch's RDMA proof fail. The Mac that
presses Pair is refused up front, and so is the answer given here: the Agent
refuses `Pair` for a Mac whose revoked epoch still holds a volume on this Mac,
in the same words the pairing sheet shows — `“<Folder>” is still mounted from
the previous pairing.` / `Eject it in Finder, then pair again.` The sheet states
it under the consequence and above the fingerprints, and withholds `Pair` rather
than offering a press that cannot succeed, with the refusal as that button's
tooltip; it is read from status, so the eject gives the press back on the next
one. A press that beat the status to it is refused by the Agent, and the
window's alert carries that refusal's own pair — the eject, not a recovery
about the service. `Decline` is never withheld — refusing removes the
prepared epoch and asks nothing of the mount table. The refusal leaves the
question standing: the request goes on waiting under its own withdrawal and
expiry, the badge goes on counting it, and the other Mac waits as it waits for
any unanswered request.

**Decline, Later and Pair.** Nothing is the default. The sheet can come
up while the reader is typing in another app — a request that arrives with no
window asks for one and activates RotorFS — and a Return meant for that app
must not pair with a Mac whose code nobody has read, so `Pair` is a click, made
after the comparison, and is drawn without the prominent style that would say
Return presses it. `Later` is the sheet's cancel button, and Escape presses
it. `Decline` sits alone at the leading edge, away from `Pair`. It is
destructive and aborts the prepared epoch on both Macs; no alert asks again,
because the sheet already showed the code and said what a mismatch means. It
draws in red — `ButtonRole.destructive` colors a menu item and an alert's
button and nothing else on macOS, and this is the app's one destructive verb
that runs on the first click. Either press closes the sheet at once rather than
at the reply: the question has been answered, and an answer the Agent could not
carry out belongs in the window's alert rather than back on a sheet the reader
has finished with. Such a failure leaves the request pending and the badge
counting it, which is the honest report.

**Later answers nothing.** It closes the sheet, and so does Escape, and the
request stays exactly as it was: still pending, still counted by the badge,
still on the card's `Pair…` and the menu bar's [request line](#menu-bar). The
window does not raise it again by itself — not on the next status, not when it
next opens — because the reader has seen the question and put it off, and a
sheet that came straight back would hold the window until they answered.
Either `Pair…` raises it again. A sheet the window takes down without the
reader — the window closing under it — is not a postponement: the next window
puts the question back, since it is a live question rather than news.

**Pending until it is answered or it expires.** A request has its own five
minutes and needs no record kept for it: while status lists the epoch as
prepared and awaiting the answer here, the question stands, and the moment it
stops — answered, refused, withdrawn by the Mac that stopped asking, or expired
— the sheet comes down with it. Nothing about it is bounded by age, so there is
no window inside which it interrupts and outside which it does not: it
interrupts while it is a question, which is as long as it can still be
answered.

**When it appears.** Only on the RotorFS window — one that is on screen and
presenting nothing else, or one the request asks for — only for a prepared
epoch awaiting the answer here, only where the pair derives a code — the sheet
is the comparison, and without a code it would show a dash and ask for one that
cannot be made — only while the pairing inventory is current, since a status
the Agent could not answer vouches for nothing and takes an open sheet down —
and never for the request that mirrors a Pair this App's own pairing sheet
pressed. That one is approved without being asked again: the person here has
already compared that code and pressed Pair, and two Macs each holding the other's
sheet behind their own would otherwise wait for each other until both requests
expired. The press answers it once. An approve the Agent could not carry out
leaves that request standing for the person to answer on its own sheet, still
counted by the badge, and raises no alert: no alert appears over the pairing
sheet it was answered beneath, and one raised behind it would hold the window
with nothing on screen to read or dismiss. A request that lands while the
window is asking something else — the pairing sheet, the Share a Folder sheet,
the Agent's folder dialog, one of the window's alerts, or a verb one of those
alerts confirmed — waits for that to finish rather than for the next status:
every way one of them ends asks again, so the sheet goes up the moment the
window is free.

"On screen" is the window's own state, not the scene's: a window closed,
miniaturized, or hidden with the app is no window to raise a sheet on, and the
delegate that already recomputes the Dock icon on those transitions is what
tells the store. A request that arrives while there is none asks the App for
one, through the same management request a manual launch and a Dock click make,
so the window opens and the app activates by exactly the launch path — once per
epoch per launch, and never while the window is already asking something else,
which is a Map that could not present the sheet anyway. macOS activation is
cooperative: it may put the window behind whatever is in front, so the badge
and the request line remain the channel that waits — the Agent posts no
`<Mac> Wants to Pair with This Mac` banner for a Mac whose RotorFS is running,
since this sheet is that Mac's channel. What is spent once per epoch is the
sheet going up, not the window opening: a Map closed over that sheet without
answering is not opened again for that request, whether the request opened it
or the reader did, and the badge still carries it. The window going away takes
the sheet with it and answers nothing, so the next window is offered the same
question.

**Nothing is remembered.** There is no record of what has been answered,
because the request itself is the record: it exists on both Macs while it is
unanswered and is gone as soon as it is not. A Mac paired weeks ago has no
pending request and is never badged; a request that arrives while the App is
quit is still pending at the next launch, if it is still inside its five
minutes, and is asked then.

### Share a Folder

Laid out the system way: the title, then a grouped `Form` of one section —
Folder, a `LabeledContent` that ends in `Choose…`, and Access — with the
footnote under its box as the section's footer. The form does not scroll, and
it hides its own background, so the title and the form share the sheet's and
the title does not sit on a band of its own. Cancel and Share — or `Try Again`
in Share's place after a failure — are `ToolbarItem`s with
`.cancellationAction` and `.confirmationAction`, which macOS draws in a bar
along the sheet's bottom edge and binds to Escape and Return. The sheet takes
the form size,
`.presentationSizing(.form.fitted(horizontal: false, vertical: true))`, about
470 pt wide and as tall as its content, rather than a fixed size: two rows and
a sentence need no more.

The pairing sheet and the decision sheet keep their own layout. They lead with
the two Macs' pictures and need 560 pt for the fingerprints side by side, and
the decision sheet must have [no default button](#request), which a
confirmation action would be.

**A folder dropped on the window or the Dock icon** opens the same sheet with
that folder already chosen, as Finder's Service does (see
[The window](#the-window)).

**There is no name field.** The folder dialog is the Agent's own window, so the
grant belongs to the Agent, and the Agent names the share after the folder
under the configuration lock, adding ` 2`, ` 3`, … when that name is taken. The
sheet opens with the dialog already coming up; `Choose…` reopens it, and while
it is up the Folder row reads `Choosing…`. Cancelling the dialog that Share
Folder… opened closes the sheet with it: nothing was chosen, so there is
nothing on it to confirm. Cancelling a dialog opened with `Choose…` leaves the
sheet and whatever it holds as they were.

**Finder can supply the folder.** The `Share with RotorFS…` Service accepts
one selected folder and opens the same sheet. Its Folder row reads
`Preparing…` while the App passes Finder's temporary access bookmark to the
Agent and the Agent creates its own persistent grant. This path opens no
folder dialog. It retains the existing read-only default and Share confirmation;
preparing a folder never creates a share. Files, packages, aliases and symbolic
links are rejected. A second invocation cannot replace an open dialog, and
Cancel discards preparation even if the Agent replies later.

The dialog opens at the folder the user last chose, which RotorFS records for
itself when the choice is made. macOS remembers one too, but an open panel
answers its own constant default before it is shown and never that memory, so
the panel cannot be asked where it would open. Where there is no record — the
first time it is asked — or where the recorded folder no longer resolves,
deleted or on a volume that is gone, the dialog opens at the home folder: the
login account's own, from the password database, not the Agent's sandbox
container, which holds nothing worth sharing.

**Access** is a segmented picker, `Read Only` or `Read & Write` — a control
label takes title-style capitalization where a status line takes sentence
case — with a footnote that states what the choice means for paired Macs and nothing else.
Read & write needs no separate confirmation.

**Retry asks for the same share.** The sheet proposes the share's identifier,
and `addShare(id:name:bookmark:readOnly:)` carries it. An app that lost the
reply cannot tell a commit from a failure, so a retry with a fresh identifier
would export one folder twice under two names and two ports. Asked again with
the same identifier, folder and access, the store returns the share it already
saved; asked with a different folder or access under that identifier, it
refuses the request as conflicting. `Try Again` on a failed sheet is that
retry. A conflicting refusal offers no `Try Again`, since every try fails the
same way: its recovery reads
`Click Cancel, then choose Change Access… on the folder under This Mac.` and
Cancel is the way out.

The bar along the bottom edge holds the actions alone, so while the Agent
creates the share the section's footer adds a small progress indicator and
`Sharing…` under the footnote, and a failure puts its error there too. The
sheet cannot be dismissed by its edge while the Agent is creating the share,
and Cancel waits with it.

## Alerts

The window asks in system alerts. The [decision sheet](#request) is the one
destructive action confirmed by the surface it sits on, because that surface is
the comparison the refusal follows from.

An alert that removes something has no default button: Return must not end a
pairing, a share or a connection, and Cancel is Escape through its role, as the
guidelines ask of an alert people should read before they answer. Change
Access loses nothing and was chosen from a menu, so its verb is the default.
An alert that only states something has `OK` as its default, and adds
`Copy Report` when its message carries a report code; the code is never part
of the title or the message. A title is a sentence that names what it is about
— the folder, or the Mac — so the alert can be answered without looking at what
opened it.

| Alert | Title | Message | Buttons |
| --- | --- | --- | --- |
| Unpair | `Unpair “<Mac>”?` | `Every folder open between the Macs closes, and neither Mac can open the other’s folders until they are paired again.` | Cancel, Unpair (destructive) |
| Unpair, a saved connection to that Mac | `Unpair “<Mac>”?` | the same sentence, then `RotorFS also forgets the saved connections to this Mac’s folders.` | Cancel, Unpair (destructive) |
| Unpair, a volume from that Mac mounted | `Unpair “<Mac>”?` | the same two sentences, then `A folder still in Finder stays, with its saved connection, until you eject it.` | Cancel, Unpair (destructive) |
| Change Access | `Change “<share>” to Read only?` or `Change “<share>” to Read & write?` | `The new access applies to every paired Mac. RotorFS will briefly stop only “<share>” and disconnect every Mac using it. Other shared folders stay connected.` | Cancel, `Change to Read Only` or `Change to Read & Write` (default) |
| Remove Share | `Remove “<share>” from shared folders?` | `RotorFS will stop sharing “<share>” and remove only this saved share. The folder, its files, and the pairing between the Macs remain unchanged.`, led, while a Mac has the folder open or might, by the sentence the stop alert says | Cancel, Remove Share (destructive) |
| Stop sharing a folder a Mac has open | `Stop sharing “<share>”?` | `<Mac> is using this folder and will be disconnected.`, or `<n> Macs are using this folder and will be disconnected.`, or, for a running share whose sessions are not current, `A Mac might be using this folder, and would be disconnected.`; then, when a session can write, `Some in-progress changes might not be saved.` | Cancel, Stop Sharing (destructive) |
| Forget Connection | `Forget the connection to “<share>”?` | `RotorFS will remove only this saved connection. The pairing between the Macs and the remote files remain unchanged.` | Cancel, Forget Connection (destructive) |
| Forget, volume still mounted | `Eject “<share>” first.` | `“<share>” is still mounted. Eject it in Finder, then forget the connection. The pairing between the Macs and the remote files remain unchanged.` (RFS-300) | OK (default, and Escape), `Copy Report` |
| Reset RotorFS | `Reset RotorFS on this Mac?` | `RotorFS will forget the folders this Mac shares, its saved connections, and the Macs it is paired with. Your folders and their files aren’t changed. Before another Mac pairs with this one again, choose Unpair… for this Mac on that Mac.` | Cancel, Reset RotorFS (destructive) |
| Reset RotorFS, a configuration from a newer RotorFS | `Reset RotorFS on this Mac?` | `The configuration on this Mac was saved by a newer version of RotorFS. To keep it, install the latest version instead.`, then the same message | Cancel, Reset RotorFS (destructive) |
| Any of their failures | the error's message as shown — the authored sentence where [Report sentences as shown](#report-sentences-as-shown) gives one | the error's recovery | OK (default, and Escape), `Copy Report` |
| The first Quit with a folder shared or open | `Shared folders stay on after you quit RotorFS.` | `RotorFS’s background service keeps sharing this Mac’s folders and keeps folders from other Macs open. To stop sharing a folder, turn off its switch. To close a folder from another Mac, eject it in Finder.` | Quit (default), Cancel |

**The Quit notice** is an `NSAlert` the app delegate raises from
`applicationShouldTerminate`, once (`RotorFSQuitNotice`, remembered as
`RotorFSQuitNoticeShown`): the first time the person quits RotorFS while a
folder is shared with its switch on or a connection is live. Quitting the app
stops nothing the background service does, and nothing on screen says so at
that moment. It is shown only for RotorFS's own Quit — the menu's, ⌘Q, the
menu bar panel's — which calls terminate with no Apple event in hand. A quit
another process asks for — a logout or restart, the Dock, a script — is never
held up by it: there may be nobody at the screen, and an installer that asks
RotorFS to quit would wait on an alert and spend the notice. RotorFS comes
forward before the alert, since a Quit from the panel with no window open
leaves it behind whatever app is in front, and the notice counts as shown once
it has been answered: an alert nobody saw has told nobody. Every later Quit
quits.

Unpair ends the sessions between the Macs; it does not eject a volume
that is already mounted from that Mac. Such a volume stays in Finder, the
folder's row keeps its eject statement (`Eject in Finder to disconnect`), and
the Agent treats the surviving volume as a fence against reconnecting until the
user ejects it. The alert's first sentence describes the sessions; where the
Mac's card shows a mounted folder, the message adds the last sentence, so the
alert is not contradicted by the Finder window still on screen afterwards. The
count comes from the card as the alert opens.

Unpair also forgets that pairing's saved connections, which is what the
`RotorFS also forgets…` sentence promises. Nothing can be opened through a
revoked epoch, so a record kept behind would only come back as a dead second row
beside the live one once the two Macs pair again. The Agent forgets every
connection of the epoch that holds no session and no mounted volume, on the Mac
that pressed Unpair and on the Mac that receives the revocation alike. A connection whose volume is still in Finder is kept, with its eject
fence and its Forget verb, and goes on its own once the Agent sees the volume
gone — within a revocation maintenance pass of the eject, not at the instant of
it. That kept record is why the mounted sentence names the saved connection as
well as the volume: the row the user is left looking at would otherwise
contradict the sentence before it. While it is kept, pairing with the same Mac
again is refused with the volume's name, so the eject the row asks for is also
what a new pairing waits on. The refusal belongs to the epoch, not to the press,
so it is the same in both directions: `Pair` on this Mac is refused before it
reaches the other one, and `Pair` on the [decision sheet](#request) is refused
when the other Mac asks first. Either refusal leaves the pairing where it was
and names the one volume in the way. The saved-connection count comes from the
card as the alert opens too, but counts only the rows of the card's own pairing,
since those are the connections this Unpair forgets: a Mac paired but never
connected to is never told about connections it does not have, and an older
revoked epoch's row on the same card is not counted as one this Unpair will
take.

An alert whose only affirmative button is guaranteed to fail is a trap, so a
mounted connection offers no Forget until it is ejected: the alert becomes a
statement, with `OK` and the `Copy Report` its code brings.

An alert's dismissal clears the store's state before the confirmed button's
task runs, so each verb takes its Mac, share or connection with it rather than
reading state that is already gone. The failure of a confirmed verb is reported
in the error alert above, because the alert that asked is no longer up.

### One window, one flow

The window presents one thing at a time, whichever view is selected: the
predicate is the shell's, as the sheets and the alerts are. The predicate
covers the pairing sheet, the decision sheet, the Share a Folder sheet, the
Agent's folder dialog in front of it, the window's alerts above, the failure alert
any of them leaves behind, and a verb confirmed in one of those alerts that is
still running.

Every flow that would present a second one waits, and says which case it is in:

- `Finish or cancel the open pairing sheet first.` — Pair… while the pairing
  sheet is open.
- `Finish what the RotorFS window is asking first.` — anything else the window
  is presenting.
- `Wait for the change RotorFS is making to finish.` — a confirmed verb is
  still running, so nothing is on screen to finish.

The [decision sheet](#request) is the one thing the window presents without a
press, so the predicate is read a second way for it: every dismissal that gives
the window back asks a deferred request again, and its sheet goes up then
rather than at the next status. The decision sheet's own exits are the
exception — `Later`, and the window taking the sheet down — since the request
it would ask about is the one just closed; any other waiting request goes up at
the next status.

This is not only the window's own rule. The menu bar extra stays clickable
while the window is modal, and Cmd-N reaches Share Folder… from anywhere, so
Pair…, Connect All, Share Folder…, Change Access…, Unpair…, Remove Share…,
Forget Connection…, Reset RotorFS…, a share's switch, a folder row's `Connect`
and a folder dropped on the window or the Dock all read the same predicate and
all disable by it — on the card, on the row, in the toolbar, in the menu bar
extra, and in the Folder, Mac and File menus — and each verb refuses by it
again.

## Popovers

### Mac details

360 pt wide, anchored to a paired card's ⓘ button: what the card has no room
for.

- Header: the Mac's picture, its name, and
  `Paired since Mar 2, 2026 · Thunderbolt` — the day with its year, then the
  route presented for the Mac. For a Mac that is away, `Last seen 9:14 AM`
  takes the route's place, in the card's wording: the time alone for today,
  then `yesterday at 9:14 AM`, then the full date. `Not connected` stands there
  only when no last-seen time is known. The route is the transport of the Mac's
  current sessions and running mounted connections, RDMA first — the same
  connections that make the Mac online, so a stopped volume still in Finder
  never names a route nothing travels. The route is named by the link this Mac
  reaches the Mac over, so a Mac reached over the office Ethernet reads
  `Ethernet` and one reached over Wi-Fi reads `Wi-Fi`, including a Mac reached
  only through an inbound session reading a folder shared here. The accepted
  connection names that session's local link; unavailable evidence leaves it
  `Network`. The name is the Mac's, not one folder's: where two live routes to
  one Mac disagree, the best-ranked link speaks, so a Mac is named once. The
  route is what the folders travel, so a cable plugged back in under a folder
  running over Ethernet renames nothing: the segment keeps reading `Ethernet`
  above Ethernet's rate until that folder's connection is upgraded to the
  cable, by the Agent on its own or by Use Faster Link, or until an eject and
  a new Connect, and the cable by itself names the route only while nothing is
  open over the network.
  The menu bar's per-Mac route reads the same value.
- While a link faster than the one a folder of this Mac is running over reaches
  it, one line under the route. While a current scan has the Mac on the cable
  and one folder of this Mac is open over the network, it reads
  `Thunderbolt is available. Click Use Faster Link on “<folder>”.`
  When two or more folders are, it reads
  `Thunderbolt is available. Click Use Faster Link on each folder.`
  The Ethernet line reads the same way, for a folder running over Wi-Fi while
  a recent Ethernet route reaches the Mac. It is the offer those folders' rows
  carry, said of the Mac: under a route, `it` would name the link, so the
  folder is named with the button that upgrades its connection. The cable's
  wins where both are true. Quiet, with no code. The rules are the rows'
  own, in [Rows](#a-folder-from-another-mac).
- Under it, in the same quiet style, the card's more-links note while a folder
  reads over fewer Thunderbolt links than reach the Mac:
  `More Thunderbolt links are available. Click Use Faster Link on “<folder>”.`,
  or the each-folder form for two or more; where a folder was mounted to read
  over one link, `More Thunderbolt links are available. Eject “<folder>” in
  Finder, then connect it again to use them.` and its each-folder form. The
  rules are the row's [More links](#a-folder-from-another-mac) note.
- `Pairing code`, with a copy button (`Copy Pairing Code`) that puts the
  canonical form on the clipboard. A paired card doesn't show the code, so
  this is where it is checked again.
- `Folders open`, as `1 of 2`.
- `Fingerprints`, a disclosure closed each time the popover opens: both
  identity fingerprints on the fixed grid — the Mac's, then `This Mac` — and
  `Copy Pairing ID`. They are what the code was derived from, and nobody needs
  64 hexadecimal characters to see how a Mac is doing. Four characters a
  group, four groups a line, so two fingerprints line up column for column.
  Nothing truncates them — a fingerprint that is silently cut cannot be
  compared. Copy Fingerprint puts the unspaced hex on the clipboard.
- Footer: `Unpair…`, which closes the popover as it asks in the window's
  alert. While it cannot be pressed it says why beside it:
  `Available once RotorFS has read this Mac’s paired Macs.` or
  `Available once RotorFS finishes the change in progress.`

The popover never disconnects anything. There is no Disconnect All: a
peer-level stop would leave mounted volumes dead until they were ejected, which
is exactly what "a connection has no Stop" rules out.

### Link telemetry

The link's activity has one full surface, [Monitoring](#monitoring), one click
away in the toolbar's switcher. There is no popover: the Map's cables already
carry each Mac's rates, and the single link its minute.

Every history RotorFS draws — Monitoring's chart and each sparkline — draws
read and write on runs. Samples split into runs at a gap longer than one
missed unobserved check and at an epoch boundary, so a link that dropped and
returned is two runs and not one line across the time it was gone — including
a reconnect that lands in the same one-second bucket as the old epoch's final
sample, whose one point begins the new run and carries the final's own bytes
at the head of it. An isolated sample draws as a dot. Write draws dashed and
read solid, so the two lines are told apart without their colors, and
VoiceOver reads Monitoring's chart as one summary and offers each run of
each series through its chart descriptor, Audio Graphs included, so a gap
the drawing leaves is not interpolated over.

**Per-Mac attribution.** The link's own numbers are the aggregate. The Agent's
performance counters carry a pairing ID, so a rate is attributed to one Mac
exactly when the counter belongs to one: a connection is always its peer's, and
a share's bytes are its peer's only while that share is serving exactly one
session. A share with two or more sessions is unattributed and appears in the
link aggregate alone; a counter whose owner changes between two samples is
re-baselined rather than charged to the survivor, and a sample that lost the
Agent's pending checkpoints — a data plane that did not provide its counters at
a session change, a completion time that was not monotonic, or more of them
than one snapshot carries — re-baselines every source, so an ownership cycle
whose record went with them charges nobody for that one interval; a Mac whose
counter has no delta yet is present at zero, which is why the menu bar's
per-Mac line shows the route alone rather than `↓ 0 B/s`. Three surfaces name
a Mac: the menu bar header, in words; a Map segment, by the card it is aligned
to; and a [Monitoring](#monitoring) `By Mac` row. All three read
`ratesByTrust`. Monitoring reads the Agent's selected-range per-Mac projection
for both its history and its totals, before display reduction. What no Mac owns appears in
the aggregate alone — here and in the first Monitoring card: a share with two
or more sessions, and the bytes every recorded checkpoint closes.

The presentation model is owned by the app, not by a view. It fetches at one second while a
surface is observing it, and at five seconds otherwise; an unobserved model
that is disconnected stops fetching altogether and resumes on the next
observer. The window and the menu bar each begin and end observing as they
appear and disappear; the window observes for its own life and not one view's,
so switching views does not interrupt presentation. Collection belongs to the
Agent and continues every second even when the app is closed.

## Monitoring

The link's activity. `RotorFSMonitoringView` draws three cards in a scroller on
the Map's own margins, 40 pt either side — Activity, By Mac, and the sessions
under `Using this Mac’s folders now`, in that order. Each card is the Map's card
chrome at the page's width. Its toolbar carries the time range, the one control
that is this view's alone, before the window's
[`Share Folder…`](#the-window); the toolbar's switcher and ⌘2 reach the view
itself.

The time range is a native `Menu` holding an inline picker, so it has
standard focus, activation and arrow-key navigation in its menu, which checks
the selected range. Its label is the `clock` glyph and the selected range, as
Share Folder… is its `plus` and its title, since a range alone in the toolbar
does not say what it is the range of. VoiceOver reads it as `Time Range` with
the selected range as its value, and its tooltip is `Choose the range for
history, totals and peak; speeds stay live`. Options are `1 minute` (default),
`5 minutes`, `10 minutes`, `30 minutes`, and `1 hour`. View › Time Range offers
the same choice, enabled while Monitoring is in front. The range is the reader's
and outlives the window: it is saved as `RotorFSMonitoringRangeSeconds`, since
the window does not restore its scene. Choosing a range refreshes the Agent
projection; while it arrives the page says `Loading history…`, without
old-range totals.

The view's title for VoiceOver and the Window menu is `Monitoring`, and the
selection is saved under `RotorFSWindowView.pageKey` (`RotorFSWindowPage`) as
the case's raw value, `monitoring`, so the window reopens on Monitoring when it
was left there.

**The first card** is the link aggregate: the header, the gauges, the chart and
the range's totals. The split it aggregates is the card under it, which says
what of the whole no row claims, so the two read as one claim and its split.

- Header: `Activity` with the link's state line under it — a state dot and
  `<title> · <link>`, from
  `RotorFSPerformanceModel.linkTitle(named:resuming:)`: the transport while
  the link's state is known, `Not connected` once it is known to be down, and
  the telemetry's own state while it is loading, unavailable or stale — so the
  chart needs no caption row. A reconnect, a lost Thunderbolt link's downgrade
  and an upgrade to a faster link all end the session before the next one is
  up, so while nothing is connected and a paired Mac's folder is resuming, the
  line says what that folder's row says, `Reconnecting…` or
  `Upgrading the connection…` (`RotorFSActivityTitle.resumeTitle(cards:)`),
  rather than `Not connected`. The title is `RotorFSActivityTitle.of(cards:)`:
  the name of the one paired Mac that is online or has a folder resuming,
  where there is exactly one, `RotorFS` while none is, else `<n> Macs` (for
  example `2 Macs`). A Mac reconnecting over the network after its last cable
  went out is offline by the cable scan until the new session is up, and keeps
  its name meanwhile.
- Two gauges, `Read` above `Write`, in a 150 pt column beside the chart: three
  quarters of a ring, 104 pt across on a 9 pt round-capped stroke, open at the
  bottom with the direction — its arrow and word and a short line swatch,
  solid for read and dashed for write — sitting in the opening. The ring wears
  the series' [link color](#link-colors) over a quaternary track. Each fills
  towards the most its own direction reached in the range shown, or towards
  the rate itself when it has just passed a peak the history has not caught
  up with, and the line under it says so: `of 18.1 GB/s peak`, or
  `Nothing in this range` when that direction moved nothing. Each has a
  reference of its own rather than the chart's axis, which is a round number
  over both directions: on it a write of 200 MB/s beside a read of 7 GB/s was a
  dot, and the axis read as a limit the link does not have. The ring is empty
  until the range's history has loaded, and the line holds its place blank,
  since the card says that once, under the chart. The rate inside is in Title,
  rounded and semibold, with its unit in secondary Caption under it, at three
  significant digits. VoiceOver hears `Read speed` with the rate and the
  reference as its value.
- The chart takes the rest of the card's width; the gauges and the chart share
  a band 286 pt tall. The scale is written on the trailing axis at round
  ticks — quarters of a 1 or a 2 and fifths of a 5, as `0`, `2.5 GB/s`,
  `5 GB/s` — and the time ticks step in round units, at most six to a window:
  15 s for one minute, 10 min for sixty. The oldest label starts at the plot's
  leading edge and `now` ends at its trailing one. The lines wear the link's
  colors, write dashed 5 and 3, each with a wash of its color under it, gone
  by zero. With the pointer over the plot a rule marks the nearest drawn
  sample and a readout gives its age and both rates, on the side of the rule
  with more room. A click pins the readout to that sample: it stays when the
  pointer leaves, rides its sample as the chart scrolls, and wears a small pin
  beside the age. Another click or Escape lets it go, and so does its sample
  leaving the range. There is no pause: the gauges, totals and sessions stay
  live, and a paused chart beside them would be a second clock on one page.
  The chart takes keyboard focus too: Left and Right move the readout from
  sample to sample, starting at the newest (a pinned readout moves and stays
  pinned), Space or Return pins the sample they chose or lets a pin go, and
  Escape clears it, so neither the readout nor the pin needs a pointer. It
  takes that focus from Tab where Keyboard Navigation is on, and otherwise
  only once it has been clicked: it is the page's one focusable view, so a
  window that opened on Monitoring would otherwise draw the focus ring round
  the chart before anyone had touched it.
  VoiceOver hears the shown sample at the head of the chart's value —
  `Showing 12 s ago, read …, write …` or `Pinned …` — and a pin or release from
  the keyboard is announced. The readout's rows carry the same line swatches as
  the gauges. VoiceOver's chart descriptor has a summary — the chart's type, its
  range and its scale — and reads each sample's age as the readout writes it.
  The chart takes the height, and the cards under it run past the window's
  edge; the page scrolls to them.
- The chart, time axis, byte totals, peaks, and each Mac's history and byte
  totals all use the selected rolling range. Gauges, per-Mac speeds, the
  shared row, and sessions remain live. The Map keeps one minute.
- Under the chart, one sentence: `1.02 TB read and 393 GB written in the last
  minute.` (`the last <n> minutes`, `the last hour`), at three significant
  digits, as every number in the app is. Notes follow only when they apply:
  `Chart shows sampled peaks.` for a range over a minute, and
  `Gaps are times RotorFS has no history for, and the totals leave them out.`
  only when the chart has a hole in it — more than one run of samples in the
  range. While the history cannot be had the sentence is
  `History unavailable. Waiting for RotorFS’s background service…`.
- Long charts show maxima in time bins, at most 241 points per series.
  Reduction never changes totals or the peaks. Totals include only complete
  measured intervals whose start is at or after the range boundary. No partial
  interval is prorated. Missing history remains empty, including the period
  before the Agent started; there is no disk log. Epochs and telemetry gaps
  break the line even after display reduction.

**The second card** is `By Mac`, the parts: a row per Mac, the folders no one
Mac owns, and the sentence that ties them to the total above,
`Traffic that no single Mac owns counts only in the total above.`, which closes
the card under the rows it explains.

- `By Mac`, then one row per Mac the model attributes bytes to: the Mac's
  32 pt picture and name, its route — or `Not connected`, where the model still
  holds a counter for a Mac no current route reaches — its selected range
  against its own peak, its two current rates, and what it moved in the window
  as `Read <bytes>` over `Written <bytes>`, one total to a line so two large
  totals never cut each other short, summed over that Mac's own points by the
  Agent projection before display reduction. The rates are
  `RotorFSRatePair`: the arrow in the series color and the compact rate in
  tabular digits, as the menu bar prints it. Each row passes its own sparkline
  identifier, since two elements cannot answer to one. While the range's
  history loads, the bytes column shows `—`.
- `Shared by two or more Macs`, and one row, drawn only while a share is
  serving two or more Macs: the folder tile, the folders' names, and
  `Serving <n> Macs`, with the one current rate the model keeps for everything
  no Mac owns. No sparkline and no byte totals, because `unattributedRate` is
  a current rate and the model keeps no minute for the remainder; one row for
  all of them and not a row each, because the model keeps one such rate and
  not one per share, so a row per folder would have to invent a split.

**The page promises no sum.** The aggregate is the link's and the rows are what
each Mac owns; what no Mac owns is in the aggregate alone — a folder of this
Mac's that two or more Macs have open at once, and the bytes every recorded
checkpoint closes, which stay in the selected range after the share that moved
them is down to one Mac. The attribution rule is
[Link telemetry](#link-telemetry)'s own and is stated there rather than
restated here. The shared row draws the current part of that remainder, and the
rest of it has already aged out of a rate, which is why the selected-range
totals above the rows can exceed them.

**The third card** is headed `Using this Mac’s folders now`: what this Mac's
folders are serving right now, in four columns — `Folder`, `Mac`, `Access`,
`Link` — and nothing else, because that is everything a session carries. The
`Link` column reads in the Map's words: the session's own link where it names
one, `Ethernet` or `Wi-Fi`, and otherwise `Thunderbolt` or `Network`. There is no
start time and no per-session byte count. It is a system `Table`: rows select,
every column sorts and resizes, and Command-C or the context menu's `Copy`
copies the selected rows, each as its four cells separated by tabs. It opens
sorted by folder, and it is as tall as its rows, so the page's own scroll is the
only vertical one; a column widened past the card scrolls the table sideways. A
session whose Mac no live pairing record claims is dropped rather than named
from a guess. The header says what the table lists, so nothing under the table
says it again.

`RotorFSSessionsTable` chooses between the rows and three state lines, in this
order:

- No share is listed at all: `This Mac shares no folders yet.` where the
  records have been read and hold none, and `Loading…` or
  `Shared folders unavailable.` where that inventory is loading or unreadable
  — the rule the card and the menu already read, so an inventory that could
  not be described is never called "no sessions".
- Session truth itself is not current: the store's own sentence for the failure
  where it has one, and `Sessions unavailable.` where a share is merely stale
  with nothing to say, each with its report chip. The test is
  `RotorFSSharePresentation.hasCurrentRuntimeSessionTruth` and not
  `reportsCurrentSessions`: a stopped share serves nothing and so has no
  sessions to describe, which is not an outage and must not turn the table
  into one. The `Shared by two or more Macs` row reads
  `reportsCurrentSessions` share by share, so a share carried forward through
  a failed refresh contributes no row and no count — but a share that is
  current and serving two Macs still draws that row while another share's
  failure holds the table on its state line.
- Every share's sessions are current and none is open:
  `No other Mac is using this Mac’s folders.`

## Menu bar

`MenuBarExtra` in `.window` style, 340 pt wide, height bounded by the visible
screen. The inventory scrolls once it outgrows what is left after the actions
and the footer, which are measured rather than assumed. Nothing here is capped
or summarized: every Mac and every folder the Map shows is in the menu too.

Order:

1. **A notice, only when the service is not ready.** One line with an orange
   triangle, or a blue circle while RotorFS is still checking or finishing an
   update: `Checking the RotorFS service.`, the update's RFS-375 sentence, or
   what the service reports of itself, each problem as its authored sentence
   ([Report sentences as shown](#report-sentences-as-shown)) before they are
   joined. A
   folder or share that failed badges the menu bar glyph but raises no notice:
   its row says it, once, in RotorFS's words rather than the Agent's. Saved
   data RotorFS cannot read puts `Reset RotorFS…` under the notice, the
   button its sentence names; it opens the window, where the reset asks.
2. **A Mac asking to pair with this one**, leading the inventory: the badge's
   own shield on a tile the size a Mac's glyph wears, then three lines — the
   Mac's name, `Wants to pair with this Mac`, and `Pairing code 7K2 · F9Q` — and
   `Pair…`. The row stands in for that Mac's own row while the question is open,
   so a Mac asking is listed once:
   drawn again in a block of its own, the same Mac said the same sentence twice,
   one under the other. A Mac that still carries folder rows keeps its block,
   since those rows need a name over them. The name leads the row as every Mac's name in this menu
   does, and truncates in the middle as they do, where a name's own ends are
   what tell two Macs apart; what is being asked keeps a line of its own, in
   the words that Mac's own card carries, so a name that does not fit cannot
   take the width from them. Said as one sentence beside the button, neither
   would fit in full, and the state is what would be cut. The whole
   sentence is still what a reader who hears the row is given, as the row's own
   label. The decision sheet is the window's, so the button opens the window
   first and then asks the store for the sheet, and it is disabled by the
   window's own modal reason as the card's `Pair…` is — except over its own sheet,
   where the press only brings the Map forward onto the question it is already
   asking. The line stays until the request is answered or expires — see
   [Request](#request) — and it is what carries one the sheet did not put in
   front of anybody: a request the window was closed on, one that arrived while
   the App was quit, and one whose Map macOS did not bring to the front.
3. **One block per Mac.** A paired Mac leads with its glyph, name, and one
   line: the route while it is online, with the live rate appended when there
   is one — `Thunderbolt · ↓ 5.63 GB/s · ↑ 118 MB/s` — and what the card says
   of an offline Mac otherwise. Then the header `Folders on <Mac>`, the card's
   own, and that
   Mac's folder rows. A Mac with no folders draws
   `<Mac> shares no folders yet.` or `No folders known yet.`, by the same rule
   the card uses. A row whose Connect was refused for a setup reason carries the
   same `Open System Settings…` the card's row does, and from here it opens the
   window first. The remedy opens the File System Extensions pane directly. If
   macOS declines, it opens Login Items instead and writes the rest of the
   instruction onto This Mac's checklist item, which the menu does not draw
   and the window does.
4. **A Mac found on the cable** is one row: glyph, name,
   `On the cable` (or, once it has left, the card's
   `No longer on the cable · Not paired yet`), and `Pair…`. The pairing sheet is
   the window's, so the button opens the window first and then begins pairing.
   A pairing in progress is one faded row with its state line, ending in the
   mark its record state wears — the table under
   [A pairing in progress](#a-pairing-in-progress) — while the Agent confirms or
   removes it; a `prepared` row this Mac started and nobody is waiting on ends
   in the same `Pair…` the card puts on its last line,
   disabled off the cable with the card's reason, while the two halves of a
   confirmation end in the shield: the question this Mac owes leads the menu on
   its own line above, which is that Mac's row unless it has folder rows to
   head, and the Mac waiting for the other person's answer has no
   verb of its own. Either can still carry folder rows, since a revoked pairing's
   saved connections attach to the card that names the same Mac.
5. **With no Mac at all**, one line:
   `No other Mac yet. Plug one in with Thunderbolt.`, or the pairing inventory's
   own placeholder when it could not be read.
6. **`Shared from this Mac`**, the card's own header, and this Mac's share rows, or the placeholder
   line: `Loading…`, `Shared folders unavailable.`, or `No folders shared yet.`
7. **`Share Folder…`** and **`Open RotorFS`**, each a full-width row. `Open
   RotorFS` carries no ellipsis: the window opens and asks nothing more. Share
   Folder… opens the window before it asks, because the Agent's folder dialog
   takes activation and activating afterwards would cancel the yield. Each
   lights under the pointer as a menu's item does — the quaternary fill, the
   tertiary while pressed — and the footer's two buttons do the same.
8. **Footer**: `Settings…` at the left (Cmd-,) and `Quit RotorFS` (Cmd-Q) at the right,
   whose tooltip is `Background sharing stays on`. `Settings…` asks for the
   Settings scene and then activates RotorFS — the order `Open RotorFS` uses —
   rather than being a `SettingsLink`: that link opens nothing from a menu bar
   extra while the app is not active, and a menu bar extra with the Map closed
   — after a login launch, never — is exactly that. The panel closes because
   the app comes to the foreground, which is how `Open RotorFS` and
   `Share Folder…` leave it too.

Each Mac's block is separated from the next, so one Mac's name cannot read as
one more row of the previous Mac's folder list.

**The glyph.** The menu bar item is `MenuBarIcon`, the rotor ring and bolt as a
template image, so the menu bar tints it with everything else. Only a state the
reader must act on adds a badge, inside the glyph's own 18 pt canvas:

| Badge | The state it stands for |
| --- | --- |
| `exclamationmark.circle.fill` | the service needs attention |
| `xmark.circle.fill` | the service is unavailable |
| `shield.lefthalf.filled` | a Mac is asking to pair with this one |

In that order. The canvas holds one badge, and the service comes first: a Mac
whose RotorFS needs attention cannot act on a pairing either. A ready service
with nothing waiting carries no badge, and neither does Checking or an update
RotorFS is finishing. The badge
sits on a punched-out disc, so a ring of bare canvas separates it from the
glyph both tint the same color. The shield is the half-filled one, this app's
own mark for a prepared epoch: nothing is paired yet, and a checkmark would
say it was. A request's badge is spent by `Pair` or `Decline`, and by the
request expiring or being withdrawn — the Map opening onto the decision sheet
does not spend it, since nobody has compared a code yet. The item's
accessibility label is `RotorFS, <health>`, with
`, 1 Mac wants to pair with this Mac` — or `, <n> Macs want to pair with this Mac` —
after it while any request is pending.

## App shell

- **Icon.** `App/AppIcon.icon` is an Icon Composer document: a glass porthole
  on a navy fill. The rotor's three equal arcs, cyan to violet, are the lit
  segments of its rim, and through the glass a cyan-to-indigo view holds the
  floor grid, with the Thunderbolt bolt as its light. The dark appearance keeps
  a deeper navy. The icon is built into both the app and the Agent, on every
  configuration. The Agent posts the notifications, so its banners need the
  icon too. `App/Assets.xcassets` — the template menu bar glyph — is the app's
  alone.
- **Dock icon follows the windows.** `LSUIElement` is false: macOS never
  activates an agent-style app when it launches it, and with the key set the
  window would open behind whatever is in front. A launch the user asked for —
  Spotlight, the Dock, Finder — is therefore an ordinary launch the system
  activates, and the window comes up in front; a login-item launch turns the app
  into an accessory as it finishes launching and shows no window. From then on
  the app is regular — Dock icon, Command-Tab and main menu — exactly while one
  of its own windows is open, and returns to the menu bar alone when the last
  one closes. Open is not the same as on screen: a minimized window is open, and
  so is every window of a hidden app, since Minimize and Hide are undone from
  the Dock and the app switcher (`RotorFSAppPresence`). Hiding orders every
  window off screen without closing it and AppKit then reports each one as it
  reports a closed window, so while the app is hidden the last answer stands.
  Only the RotorFS window and Settings count; the menu bar's own panels do not.
  With `Show in menu bar` off the app stays regular whatever is open.
- The policy is recomputed from window and application notifications and set
  only when it actually changes, so one window opening costs one call. It never
  activates the app while the Agent's folder dialog is coming up, because the
  store has already yielded activation and activating would cancel the yield.
  The same recompute tells the store whether the RotorFS window is on screen,
  which is what the [decision sheet](#request) is raised on: those notifications
  are the only signal that catches a window miniaturized or hidden, both of
  which leave the view in the hierarchy and its `onAppear` unspoken. The store
  answers in the other direction too: a request that arrives with no window asks
  for one through `RotorFSAppLifecycle`'s management request — the request a
  manual launch and `applicationShouldHandleReopen` already make — so the
  window opens and the app activates by exactly the launch path, with no
  second way for a window to appear.
- **The menus.** File carries `Share Folder…` (Cmd-N), added after New: it
  opens the window first, for the same reason the menu bar's copy does, and is
  disabled by the same predicate. **Folder** and **Mac** are the rows' and the
  cards' own commands for the
  [selection](#selection-and-the-folder-and-mac-menus). **View** lists `Map`
  (Cmd-1) and `Monitoring` (Cmd-2), then `Time Range`, ahead of Enter Full
  Screen; the window has no sidebar, so there is no Show Sidebar to list.
  **Window** lists `RotorFS` (Cmd-0), and **Help** the website's two pages.
- **A folder dropped on the Dock icon** arrives as `application(_:open:)` and
  starts Share a Folder with it in the window, which comes forward to show it;
  one folder, as from Finder's Services menu, and nothing else is taken.
- **Cmd-Q** is `Quit RotorFS`, replacing the standard termination item, and the
  menu bar's `Quit RotorFS` carries the same shortcut. The first Quit with a
  folder shared or open raises the [Quit notice](#alerts) once.
- **The Help menu opens the website.** There is no help book, and the default
  item would only say help is unavailable, so `RotorFS Help` (Cmd-?) opens the
  guide and `Troubleshooting` opens the troubleshooting page, each in the
  default browser. The two addresses are `RotorFSHelpLink` in
  `App/RotorFSApp.swift`.
- **Cmd-0** is `RotorFS` in the Window menu, which opens the RotorFS window or
  brings it to the front. SwiftUI lists no item for the scene, so with the
  window closed and the menu bar item off, `Share Folder…` was the only command
  that brought the window back.
- **There is no Refresh command.** The store calls the Agent's `reload()`
  every five seconds, which reconciles the inventory before answering, and a
  Finder eject or mount makes it read `status()` within one round trip through
  an `NSWorkspace` observer, coalesced to 300 ms; the two are distinct XPC
  operations.
- A copy of RotorFS opened from anywhere but `/Applications` refuses to start,
  with a modal alert: `RotorFS isn’t in the Applications folder.`, its sentence
  under it with a report chip, and `Quit`.

## Notifications

Notifications are the Agent's: it posts them, and reads the shared
`notificationsEnabled` preference first. A notification withheld by that
preference completes as a success that posts nothing. Each kind has its own
category, so a banner shown with previews hidden says what it is — `Pairing
request` or `Connection interrupted` — rather than `Notification`.

Nothing asks macOS for authorization at launch. The user consents first —
pressing `Turn On…` on This Mac's card or under the `Show notifications`
switch in Settings, or turning that switch on — and that press asks the Agent to request
it, and only while the authorization is still `notDetermined`. Until someone
opts in, no banner is posted; every event still reaches the row that owns it,
This Mac's card and the menu bar badge, which is where an interruption or an
arriving pairing request is said whether or not a notification was delivered.

`Turn On…` is the whole sentence, not the system half of it: the press sets
`notificationsEnabled` on before it asks macOS anything, so a Mac whose switch
was turned off is publishing again the moment the alert is allowed. Both
surfaces reach that through the store's one call, which writes the preference
whether or not it goes on to raise an alert, and Settings reads the switch back
from the preference so it shows what the press did.

The alert is macOS's own and stands until it is answered, so the request waits
half an hour before it gives up. Giving up is that request's own answer rather
than a service that went away: the card's `Turn On…`, disabled while the
request runs, is available again, so the person can ask again. The offer, the
switch's footer and the rest of the app stay exactly as they were, so an alert
nobody answered never blacks out the service or badges the menu bar.

The Agent's reply carries the answer the user gave, and only the status it
carries is applied. Don't Allow is an answer to a question the user asked for,
so it withdraws the offer, and Settings then says notifications are turned off
for RotorFS in System Settings, with a button that opens them. It stops there:
it does not turn This Mac's Background sharing item orange, raise the menu
bar's notice, or badge the menu bar. A refusal
applied as a refusal would do all three over a notification prompt.

There is one pairing banner, and it announces a question rather than a fact: a
Mac is asking to pair with this one. Nothing is announced when an epoch becomes
active — by then both people have answered, and a banner would tell them what
they just did. A banner cannot carry the two buttons either, since the decision
needs the code beside both fingerprints, so it says where the answer is given.

That banner passes a second gate, and that gate is the app: the banner is the
channel for the Mac whose RotorFS is not running. The Agent knows RotorFS is
there from the app's own poll — the `reload()` under [There is no Refresh
command](#app-shell), and the `status()` a Finder eject makes it read — which
it records before it replies, so no reply carries a request the Agent has not
yet credited to the app. A request proved within fifteen seconds
of a poll from a running app is left to the app, which opens the Map on the
[decision sheet](#request) and badges the menu bar until somebody answers;
fifteen seconds is three polls, so one slow poll costs nobody the same question
asked twice, and an app that has quit has its banners back at once, or within
three polls when it quits with the request in flight.

Left to the app is a bet, not a verdict, and the arrival is too early to settle
it. The Agent stamps a poll before it reads the status that poll is answered
with, so a poll stamped at or after the arrival belongs to a reply that carried
the request — but the app that made it can exit, or let its connection go,
before that reply is delivered, and then nothing announces the request at all.
So the arrival decides one thing only: whether a running app polled inside the
window.
No poll, none inside it, or one whose process has already quit, and the banner
goes out at once; anything else holds it for one window. Somebody who quits
RotorFS a second after a poll would otherwise hear about the request from
nothing at all, and it would expire unanswered.

One window later, a second look asks what that app did with the request, and
withholds the banner for one shape only: a poll stamped at or after the
arrival, from a process that is still running then. That app was answered with
the request and lived to read it, or its next poll carries it — the sheet is
open, the menu bar is badged, and posting a banner too would be the same
question asked twice, with a sound. Everything else posts: an app that stopped
polling, and an app that was stamped and died before its reply left. An app
that read the request and quit inside the same window posts too — nothing here
can tell it from one that never received the reply — and that is the cheaper
mistake, since a banner over a question somebody already answered posts nothing
anyway, while a missed request is a question nobody is ever asked. The look is
one window on, so an app that is still there has polled twice more by the time
it runs. Every road to the banner asks the peer file again and accepts only a
request still awaiting the answer here, so one answered, withdrawn, or expired
in between posts nothing.

A banner announces a question, so it leaves when the question does. A request
that stops awaiting the answer here — paired, declined, withdrawn from under
the reader, or swept by the expiry — takes its banner out of Notification
Center with it, delivered and pending alike, rather than leaving a Mac asking
to pair that nothing is asking for any more. The responder reports each
ending once, and only for a request it announced, so the answer given from the
sheet, from the menu bar, or by nobody at all reaches the banner
the same way. A banner still held for its window is not canceled: the look
that would post it reads the peer file first and posts nothing for a request
that has ended. A banner already being published is the one case the report
cannot reach, since Notification Center has not accepted it yet and there is
nothing to take back; so the ending is written down before the removal runs,
and the publication takes its own banner back the moment the center has it. An
ending from before that publication began is not its own — a Mac that
withdraws and asks again a second later keeps the banner for the second
request.

The gate is presence alone, and the app raises the question only where it can
also derive the pairing code the sheet and the badge are built from, so a
status reply that reaches the app without this Mac's identity leaves the
request on the Mac's card with nothing announced, the banner withheld all the
same, until a reply carries one — and then it is the badge and the request line
that carry the question, not a banner. The interruption banners pass no such
gate: a connection that stopped is a fact about a volume, not a question
waiting for an answer, and the row's own warning is what the app has to say
about it.

Titles do not begin with "RotorFS": macOS shows the app name above every
notification.

| Notification | Title | Subtitle | Body |
| --- | --- | --- | --- |
| A Mac asks to pair with this one | `<Mac> Wants to Pair with This Mac` | `Pairing code 7K2 · F9Q`, absent when this Mac's fingerprint is unavailable | `Open RotorFS to compare the code and decide.` |
| A connection stopped, the volume gone | `Connection Interrupted` | `“<folder>” from <Mac>` | `The volume is no longer mounted. Open RotorFS to connect again.` |
| A connection stopped, volume still mounted and resumable | `Connection Needs Attention` | `“<folder>” from <Mac>` | `The connection ended and the volume is still mounted. Open RotorFS to reconnect it.` |
| The same, while RotorFS is trying to reconnect it on its own | `Connection Interrupted` | `“<folder>” from <Mac>` | `The connection ended and the volume is still mounted. RotorFS keeps trying to reconnect it.` |
| A connection stopped, volume still mounted with nothing kept to resume it | `Connection Needs Attention` | `“<folder>” from <Mac>` | `The connection ended and the volume is still mounted. Eject it in Finder, then connect again.` |
| A connection stopped, cleanup unproved | `Connection Needs Attention` | `“<folder>” from <Mac>` | `The connection ended and RotorFS could not tell whether the volume is still mounted. Open RotorFS for details.` |

A restart is one event, so it is one notification, however many volumes it
left mounted. Titles stay `Connection Needs Attention`; the subtitle is
`“<folder>” from <Mac>` for one volume and `<n> folders` for several; the
thread is the restart's own, `connection-interruption.restart`:

| Volumes the restart found still mounted | Body |
| --- | --- |
| One | `RotorFS restarted and the volume is still mounted. Eject it in Finder, then connect again.` |
| One, its pairing gone | `RotorFS restarted and the volume is still mounted. Eject it in Finder; pairing with <Mac> again makes its folders available.` |
| Several | `RotorFS restarted and the volumes are still mounted. Eject them in Finder, then connect again.` |
| Several, a pairing among them gone | `RotorFS restarted and the volumes are still mounted. Eject them in Finder.` |

The write warning follows when any of them was read-write. A volume whose
reading came back gone or unreadable in the moment between the inventory and
the reading keeps its own notification.

Where the other Mac ended the session, the body says so by name: `The
connection ended` becomes `<Mac> ended the connection`, and a volume that is
gone reads `<Mac> ended the connection. The volume is no longer mounted. …`
(RFS-356 to RFS-361, and RFS-378 while RotorFS keeps trying to reconnect it).
The subtitle names the folder and the Mac, and a Mac's
banners share one thread, so three folders cut off at once group under that
Mac rather than standing as three identical banners.

A read/write mount appends ` Some in-progress changes might not have been
saved.` to the body. Each interruption notification is posted once, for one
interruption event, and is identified by that event.

A banner is written where the event lands and never rewritten, so an unpairing
a minute later leaves the sentence that was true when it was posted.
The other order is a banner's to say: an unpairing that ended the session it
interrupted leaves an epoch the Agent refuses every press on, Connect and
Reconnect alike, so the banner names none of them. The volume is still the
reader's to eject, and what follows the eject is pairing again, named with the
Mac whose card carries the press that restores it — the same sentence the row
reads:

| What RotorFS proved of the volume | Body while the pairing is gone |
| --- | --- |
| The volume is gone | `The volume is no longer mounted. Pairing with <Mac> again makes its folders available.` |
| The volume is still mounted | `The connection ended and the volume is still mounted. Eject it in Finder; pairing with <Mac> again makes its folders available.` |

A volume the Agent could still resume takes that sentence too: the readiness a
banner carries is the durable half of the answer alone — whether a session
directory was kept — and it cannot see a revocation. The one outcome that names
no press keeps its body either way: a cleanup RotorFS could not prove sends
the reader to the row, which carries the whole answer. A pairing status RotorFS
could not read is not a pairing that was removed.

None of them says RotorFS unmounted anything: the body reports only what
RotorFS proved of the volume. The event carries only identifiers, so the Agent
reads the folder and Mac names off the saved connection where the event lands,
and every interruption banner's subtitle shows them as `“<folder>” from <Mac>`.
The one exception is the restart banner for several volumes, whose subtitle
counts them (`<n> folders`). The body names the Mac only where the other Mac
ended the session, or where pairing again is the way back and its card is where
the reader has to go. The row carries the whole answer, and keeps its warning
whether or not a notification was delivered.

The Settings toggle controls all of them — pairing banners and interruption
banners alike.

macOS is the other gate, and the Agent is the bundle it authorizes — which is
why the request goes through the Agent rather than the app. The Agent asks the
notification center before every publication and reports that answer in the
service status, so Settings can say when the system, and not the toggle, is
what stops the banners, and This Mac's card can tell an unasked system from an
answered one. A request records the fresh answer before it replies, so the
reply the app applies already carries it.

## Settings

Settings is a `TabView` of four panes — **General**, **Connections** and
**Advanced**, the switches, and **Status**, this Mac's setup — each a grouped
`Form` 480 pt wide with no inner page title. In a `Settings` scene that
`TabView` resolves to the preference toolbar macOS gives its own settings
windows: the four panes are toolbar items, labeled and drawn with `gearshape`,
`arrow.left.arrow.right`, `gearshape.2` and `checklist`, and the window is
titled after the pane in front rather than after the app. Settings reopens on
the pane it was last left on, saved as `RotorFSSettingsPane`.

Each switch is a section of its own with one or two short sentences under it as
the section's footer: what the switch does, and what it costs or what turning
it off leaves. The three panes of switches are one store-free view
(`RotorFSAppSettingsView`), handed the pane it draws; General takes the one fact
it cannot know, what macOS has answered about notifications, and the view that
joins the panes reads that from the store's snapshot.

### General

- **Open at login**, footer
  `Shared folders and connections keep running even when RotorFS isn't open.`
  The switch's own problems take that footer's place, under the switch they
  are about: while macOS has not approved the login item, RFS-156 and
  `Open Login Items Settings…`; after a change that did not take,
  `RotorFS couldn’t change its login item. Try again, or allow it in Login Items Settings.`
  behind the warning glyph, with the same button. The system's own
  description of the failure is not shown: it is not written for this pane.
- **Show in menu bar**, footer `With it off, RotorFS stays in the Dock.` The
  switch is the menu bar item's `isInserted`, saved as `showsMenuBarExtra`, on
  until the user turns it off. With it off the app keeps its Dock icon whatever
  is on screen, since the Dock is then the one way back to RotorFS; the item's
  label stays alive while it is out, so the window a launch or a pairing
  request asks for still opens.
- **Show notifications**, footer
  `When another Mac asks to pair with this one or a connection is interrupted.`
  The switch is the preference the Agent reads, and it is on until somebody
  turns it off — so on a fresh install turning it on is not a press anyone
  makes, and a switch that only asked when it was turned on would never reach
  macOS at all.
- While macOS has never been asked, that footer is replaced by
  `macOS has not been asked to allow RotorFS notifications yet.` and a
  `Turn On…` button, the same store call This Mac's offer presses and the same
  word its button uses. Turning the switch on presses it too. The store holds
  the rule — it asks only while the answer is `notDetermined`, and it has no
  answer at all until a reply carries one, so nothing in Settings asks before
  the Agent has said what macOS answered. The press also turns the switch on,
  since `Turn On…` means notifications on and the Agent reads the switch before
  it publishes; pressed above a switch somebody had turned off, the footer
  moves that switch, which is why Settings reads the preference back after the
  press.
- While macOS has denied RotorFS notifications, the footer is replaced instead
  by `Notifications are turned off for RotorFS in System Settings.` and an
  `Open System Settings…` button that opens the Notifications pane. The
  switch itself does not move: it is the user's own preference, and it
  applies again the moment the denial is lifted. The Agent posts the
  notifications, so the system authorizes its bundle and not the app's;
  the app learns the denial from `notificationAuthorization` in the
  service status and knows nothing about it until a reply carries one.

### Connections

How a folder from another Mac is reached and kept, each switch on by default.

- **Reconnect folders automatically**, footer
  `When a connection ends and the folder is still in Finder, RotorFS reconnects it. With this off, folders wait for you to click Reconnect.`
  The switch is the preference the Agent reads at every attempt, described in
  [Automatic reconnect](SECURITY.md#automatic-reconnect): within seconds, then
  less often for an hour, and again whenever a cable or network comes back.
- **Upgrade connections automatically**, footer
  `When a faster link to a Mac comes up, RotorFS upgrades the connection to each of its folders. Apps using a folder pause for a few seconds. With this off, click Use Faster Link on the folder.`
  The switch is the preference the Agent reads before every look and again
  before it upgrades a folder's connection. It is a switch of its own, not
  part of the reconnect one, because it has a cost of its own: apps using a
  folder wait while RotorFS upgrades its connection, which nothing has asked
  for.
- **Use multiple Thunderbolt links**, footer
  `Folders from a Mac on more than one Thunderbolt cable use up to four of them at once. Applies after you eject and connect again.`
  In [Multiple Thunderbolt links](#multiple-thunderbolt-links).

### Advanced

What a folder costs this Mac's processor and the other Mac's, each switch on by
default.

- **Use extra processor cores for shared folders**, footer
  `Other Macs read this Mac’s folders faster. Uses up to two more processor cores for each Thunderbolt link while they read.`
  In [Extra processor cores for shared folders](#extra-processor-cores-for-shared-folders).
- **Use an extra processor core for small reads**, footer
  `About 10% faster when an app reads a folder on another Mac in many small pieces. Uses one more processor core for each such folder.`
  In [Extra processor core for small reads](#extra-processor-core-for-small-reads).
- **Recheck missing items from other Macs**, footer
  `Finds an item another Mac adds after an app has looked for it, within seconds, except at the top level of a shared folder. Takes a little extra work on both Macs.`
  Below macOS 27.2 the switch is off and disabled, and its footer begins
  `Requires macOS 27.2 or later.` In
  [New items from other Macs](#new-items-from-other-macs).
- **Watch for items other Macs remove**, footer
  `Forgets an item another Mac deletes, moves or replaces within about 5 seconds, so its name can be used again. Checks every 5 seconds while a folder is connected.`
  In [Items other Macs remove](#items-other-macs-remove).

### Status

The three setup items This Mac's card draws — **Background sharing**,
**Finder integration** and **Identity** — each with its mark, its detail line
and its remedy button, above the identifier of the build that is running.

They are the card's own rows over the card's own model, read from the same
store: the two surfaces cannot disagree while both are on screen, and a remedy
pressed here is the call the card's row makes. That includes the sentence the
Finder integration remedy writes onto its own item when it has to fall back to
Login Items — this pane draws that item, so the instruction lands in front of
whoever pressed the button.

The pane's header is the dot and the word the card's header carries: `Ready`,
`One step left`, `Setup`, `Updating` while RotorFS finishes an update, or
`Needs attention` while a folder is shared and an item waits on the user
(RFS-145). The dot is orange while an item waits on the user, gray beside
`Updating`, and green otherwise. The pane draws the checklist items but not the
card's banner, so the headline is where the pane shows the banner's state. See
[This Mac](#this-mac).

Under it, `Build` is the identifier this copy of RotorFS expects of the Agent,
in monospace with the copy button every technical value in this app carries,
`Copy Build Identifier`. The handshake compares it and refuses a client from
another build, so it is the line a report of an install that replaced one half
carries, to be read against the Agent's own. **About RotorFS** also shows this
identifier as selectable text below the native release version and numeric
build. A handshake that succeeded has already proved the App and Agent
identifiers are equal, which is why only one of them is shown.

The card's offer to turn notifications on does not come here. It is an offer
rather than a setup item, and General already carries the same one under its
`Show notifications` switch — `Turn On…`, the same store call — three tabs
away in the same window.

Settings is one of the app's own windows, so opening it brings the Dock icon
with it, wherever it was opened from: the menu bar's `Settings…` asks for the
scene and then activates RotorFS. That the window is one of the app's own is
read from the tag the scene's root view puts on it, since its title is the
name of the pane in front and no API documents the identifier SwiftUI gives
it.

### Multiple Thunderbolt links

Settings' Connections pane ends with `Use multiple Thunderbolt links`, on by
default: one decision for reads and writes, since a person choosing it wants the cables used, not a
read policy and a write policy. It applies when a folder is newly opened.
Reconnect selects fresh routes under that mount’s retained single-link or
multi-link policy; a changed setting takes effect after Finder eject and a new
Connect. It does not change a healthy running session. The setting allows
using several links rather than requiring it: Connect and Reconnect carry
reads and writes over every distinct Thunderbolt link that proves, up to four,
one included, and with none take the ordinary route walk, network included.
Losing a cable therefore reconnects over the links that remain. A volume takes
the share's own grant, on one link as on four, and keeps it across Reconnect.
Links that prove but disagree about the folder or its access still refuse
(RFS-215).
The failed folder row and the immediate action show the same recovery. They do
not describe this as a Finder-integration failure or expose RDMA proof jargon.

The app reports the selected session's aggregate transport and traffic. Lane
addresses and proof details remain diagnostics, and no surface claims per-lane
traffic. Privileged network setup stays outside Settings, in RDMALink and
[Thunderbolt connections with IPv6](THUNDERBOLT_IPV6.md).

### Extra processor cores for shared folders

Advanced's first switch, `Use extra processor cores for shared folders`, on by default, acts
on this Mac as the serving Mac. When another Mac reads a folder this Mac
shares, each Thunderbolt link's read lane prepares the data it sends (the file
read, the copy into the message and its checksum) on up to two more processor
cores beside its own thread. Off, the lane's thread prepares every message
itself; the messages on the wire are the same either way. The footer says what
the switch costs and when: the cores, and only while another Mac reads. It is
one switch, not a core count or a per-link setting.

The App writes the switch to the App Group suite, and the Agent's read lanes
read it there through `RotorFSFastReadsPreference.isEnabled(inApplicationGroup:)`
(`Service/RotorFSServiceProtocol.swift`) as a lane takes a read while idle,
at most once a second. A change therefore applies to the next read a
second or so later, with no eject or new Connect; a read in progress, and the reads queued
behind it on the same link, keep the setting it started with. The service
tests check that the lanes' read, through CFPreferences, sees what the App
writes through UserDefaults.

### Extra processor core for small reads

Advanced's second switch, `Use an extra processor core for small reads`, on by
default, acts on this Mac as the one that reads another Mac's folders. FSKit
hands every read to the volume one at a time, and a read that finds the
volume's serial executor idle wakes it. While this switch is on and reads come
less than 50 µs apart, the volume's read drain spins up to 50 µs for the next
read instead of ending, so the next read finds it awake and wakes nothing.
Off, the drain ends as soon as it runs out of reads. One read alone never makes it spin; the 1 MiB callbacks
of a large read, which arrive close together, make it spin once at the end of
each burst. Each mounted folder has its own drain, so each folder an app
reads this way can keep one core busy. The footer names the cost and when it
applies: one more core for each such folder, while its small reads stream in.
It is a separate switch from
`Use extra processor cores for shared folders`, because the two trade-offs
apply to different Macs: the sharing Mac's helper cores, and the reading
Mac's spinning drain.

The App writes the switch to the App Group suite under `smallReads`
(`RotorFSSmallReadsPreference` in `Service/RotorFSServiceProtocol.swift`), and
the extension's volumes read it there under `RotorFSVolumeSmallReadsKey` as a
read drain starts, at most once a second. A change therefore applies a second
or so later, with no eject or new Connect. The service tests check that the
extension's read, through CFPreferences, sees what the App writes through
UserDefaults, and the volume tests check that the volume reads it.

### New items from other Macs

Advanced's third switch, `Recheck missing items from other Macs`, on by default
from macOS 27.2 (off and disabled below it, where macOS keeps the missed name
through the clear), acts on this Mac as the one that connects to another
Mac's folders. macOS keeps a lookup that missed and does not ask RotorFS about
that name again (FB24419825), so a file or folder another Mac adds under a name an app
here already looked for stays missing by name. With the switch on, a lookup
that misses in a folder below the top level has the volume check the serving
Mac's change journal, and clear that folder's cached names once a name may
have appeared there. At the top level of the shared folder macOS refuses the
clear (FB25077250), so there the remedy stays an eject and a new Connect; the
footer says the top level is the exception.

The footer says what the switch fixes, where it cannot, and that it costs a
little extra work on both Macs. The work is this Mac's checks for ten minutes
after a lookup that missed; the serving Mac's watch of the shared folder, which
runs until ten minutes after the last check from any Mac, so turning the switch
off does not end it at once; and a slower first look into a refreshed folder,
one whose cached names were cleared. Both costs are small:
a cleared folder costs a little time once for each of its names that is looked
up again, and while a Mac checks, the serving Mac's Agent spends processor time
in proportion to the files created in the shared folder.
Off, a lookup that misses arms nothing, and the volume drops what it had armed
without clearing it and stops checking; the serving Mac's folder watch stops
ten minutes after the last check from any Mac.

The App writes the switch to the App Group suite under `folderUpdates`, which
`Core/RotorFSCore.h` names as `RotorFSVolumeFolderUpdatesKey`, and each
mounted volume reads it there at most once a second, at a lookup that missed
and at each check. A change therefore applies with no eject or new Connect:
turned off, at the volume's next check; turned on, at its next lookup that
misses. The service tests check
that the key the App writes through UserDefaults is the one the extension
reads through CFPreferences, and the volume tests turn the switch off under
the extension's own reader.

### Items other Macs remove

Advanced's fourth switch, `Watch for items other Macs remove`, on by default,
acts on this Mac as the one that connects to another Mac's folders. macOS
also keeps the item it found at a name, and asks RotorFS nothing about that
name before it makes a folder or a symbolic link there, so once the serving
Mac deletes, moves away or replaces an item this Mac has seen, a new folder
with that name fails with `File exists`, and a replaced folder at the top
level can answer `Stale NFS file handle` (FB25243414), until an operation
that reaches RotorFS finds the item gone and has macOS forget it. With the
switch on, each mounted folder checks the serving Mac's change journal
every 5 seconds for as long as it is connected, and has macOS forget each
item it holds where the journal says one went away, once the serving Mac
confirms it is gone and unless an app here still has it open.

The footer says what the switch fixes and what it costs: a check every 5
seconds while a folder from another Mac is connected. The serving Mac watches
the shared folder for as long as a Mac checks, which is a little work on both
Macs. It is a separate switch
from `Recheck missing items from other Macs`, because the costs differ: that
one checks only for ten minutes after a lookup that missed, this one for as
long as a folder is connected. Off, the volume's next check drops the
checks it had queued and ends checking, unless a lookup that missed still
has it checking for the other switch.

The App writes the switch to the App Group suite under `removals`
(`RotorFSRemovalsPreference` in `Service/RotorFSServiceProtocol.swift`),
which `Core/RotorFSCore.h` names as `RotorFSVolumeRemovalsKey`, and each
mounted volume reads it there at most once a second, at each check and as
an operation ends while no check is due. A change therefore applies with no
eject or new Connect: turned off, at the volume's next check; turned on, at its
next operation.
The service tests check that the key the App writes through UserDefaults is
the one the extension reads through CFPreferences, and the volume tests turn
the switch off and on again under the extension's own reader.

## Copy table

Every user-facing sentence cited above, quoted from the source.

### The window

| Where | Copy |
| --- | --- |
| Toolbar switcher, in the middle of the toolbar | `Map`, `Monitoring` — label `View`, tooltip `Switch between the Map and Monitoring` |
| Window title | none drawn; for VoiceOver and the Window menu, the selected view's own word: `Map`, `Monitoring` |
| Scene name, and its item in the Window menu | `RotorFS` ⌘0 |
| App menu | `About RotorFS` (credits `Build identifier` and the identifier), `Quit RotorFS` ⌘Q |
| File menu | `Share Folder…` ⌘N |
| View menu | `Map` ⌘1, `Monitoring` ⌘2, then `Time Range`: `1 minute`, `5 minutes`, `10 minutes`, `30 minutes`, `1 hour` — enabled only while Monitoring is in front |
| Folder menu | `Connect` (`Reconnect` for a folder that offers it), `Use Faster Link`, `Show in Finder`, `Copy Path`; `Change Access…`, `Stop Sharing` (`Start Sharing` for a share whose switch is off); `Forget Connection…`, `Remove Share…` — every item always listed, enabled only while the selection can take it |
| Mac menu | `Pair…`, `Connect All`, `Copy Pairing Code`; `Unpair…` — the same rule |
| Help menu | `RotorFS Help` ⌘?, `Troubleshooting` — the website's guide and troubleshooting pages |

### Map

| Where | Copy | Code |
| --- | --- | --- |
| Toolbar, on both views | `Share Folder…` |  |
| Toolbar, disabled without an identity | `Share Folder needs this Mac's identity first.` | RFS-102 |
| A Finder Services request with no single folder in it | `Select one folder in Finder to share with RotorFS.` |  |
| A Finder Services request while a dialog is open | `Finish or cancel the open RotorFS dialog, then try again.` |  |

### This Mac

| Where | Copy | Code |
| --- | --- | --- |
| Subtitle, and the fallback name | `This Mac` |  |
| Headline | `Ready`, `One step left`, `Setup`, `Updating`, `Needs attention` | RFS-145 |
| First run, over the checklist | `Welcome to RotorFS` / `Set up this Mac, then join another with a Thunderbolt cable. RotorFS stays in the menu bar and keeps sharing after you close this window.` — while no Mac has ever been paired and RotorFS is not finishing an update |  |
| Card headers | `Setup` over the checklist, `Shared from this Mac` over the shares — drawn as written, in semibold |  |
| Items | `Background sharing`, `Finder integration`, `Identity` |  |
| What each item is for, while it is not done | `Keeps your folders shared after this window closes.`, `Lets folders from other Macs open in Finder.`, `Lets other Macs recognize this one when they pair.` |  |
| Background sharing details | `Allowed in Login Items`, `Not allowed yet`, `Checking…` — the code chip only under a step that failed, not one merely not done | RFS-147 |
| Finder integration details | `Allowed`, `Not allowed yet`, `Checking…` | RFS-147 |
| Identity details | `Created for this user`, `Creating…`, `Checking…` |  |
| Remedies | `Open System Settings…`, `Try Again`, `Reset RotorFS…` |  |
| Background sharing details, a configuration RotorFS can’t read | `RotorFS can’t read its configuration on this Mac.` / `Click Reset RotorFS… to start over. Your folders and files aren’t changed.` | RFS-367 |
| Background sharing details, a configuration from a newer RotorFS | `The configuration on this Mac was saved by a newer version of RotorFS.` / `Install the latest version of RotorFS, or click Reset RotorFS… to start over.` | RFS-368 |
| Background sharing details, RotorFS finishing an update | `RotorFS is finishing an update.` / `Eject RotorFS volumes in Finder. RotorFS finishes the update when they’re ejected.` while a RotorFS volume is mounted here, else `Another Mac is using a folder this Mac shares. RotorFS finishes the update when that Mac ejects it.` while another Mac is, else `Finishing the update…` for a minute, then `If this continues, turn RotorFS off and on in System Settings → General → Login Items & Extensions.` | RFS-375 |
| Background sharing details, a copy of the app an update replaced | `RotorFS was updated.` / `Quit RotorFS and open it again.` | RFS-376 |
| Banner titles | `<Item> needs your approval`, `<Item> needs attention`, `<Item> is updating` |  |
| Banner, background sharing | `Sharing keeps working after this window closes once it is allowed.` |  |
| Banner, Finder integration | `Folders from other Macs can open once it is allowed.` |  |
| Finder integration details, a module registered elsewhere | `macOS registered a different copy of RotorFS on this Mac. Remove the other copies — an old build, or one on a mounted disk image — then retry.` — what FSKit lists a RotorFS module for, with none of them this app's own | RFS-101 |
| Banner, identity | `Other Macs can pair with this Mac once its identity exists.` |  |
| Shared from this Mac, confirmed empty | `Folders you share appear here.` |  |
| Notifications offer | `Turn on notifications` / `RotorFS notifies you when another Mac asks to pair with this one or a connection is interrupted.` / `Turn On…` |  |

### The Mac column

| Where | Copy | Code |
| --- | --- | --- |
| Placeholder title | `Pair another Mac` |  |
| Placeholder body | `Join two Macs with a Thunderbolt cable and run RotorFS on both. The other Mac appears here on its own.` |  |
| Placeholder, still scanning | `Looking on Thunderbolt…` |  |
| Placeholder, scan refused Local Network access, whether macOS is still asking or the person declined | `RotorFS is waiting for Local Network permission.` |  |
| Placeholder title, inventory unreadable | `Other Macs unavailable.` | RFS-103 |
| Placeholder body, inventory unreadable | `Paired Macs stay paired. This list returns when RotorFS can read it again.` |  |
| Card header over a Mac's folders | `Folders on <Mac>` — drawn as written, in semibold |  |
| Connect All, beside that header while two or more folders could be opened and none is open or on its way | `Connect All` — label `Connect all folders on <Mac>`, hint `Opens each folder in Finder.` |  |
| Paired, online | `Paired just now` for the first minute, then `Paired since Mar 2`; `Paired` where no date is known |  |
| Paired, off the cable | `Not connected`, `Not connected · Last seen 9:14 AM`, `Not connected · Last seen yesterday at 9:14 AM` |  |
| Pending | `Wants to pair with this Mac`, `Waiting for <Mac>`, `Pairing incomplete`, `Confirming pairing…`, `Unpairing…`, `Unpaired`, `Pairing status unavailable` | RFS-146, RFS-143 |
| Discovered | `On the cable · Not paired yet`, `No longer on the cable · Not paired yet` |  |
| Discovered body | `Pair once, and either Mac can open the folders the other shares.` |  |
| Discovered, over the code on its plate | `Check that both Macs show this code.` |  |
| Discovered, code | `7K2 · F9Q` |  |
| Buttons | `Pair…` — the card's width on a discovered card, beside the code on a pending card whose pairing can be resumed, and on the card of a Mac asking to pair with this one; label `Pair with <Mac>` |  |
| Pairing code line, pending only | `Pairing code 7K2 · F9Q` — a paired card shows no code; the Mac details do |  |
| Footer, off the cable with folders | `Connect tries the cable first, then the network.` |  |
| Footer, folders listed | `Eject a folder in Finder to disconnect it.` |  |
| Footer, catalog read, none served | `<Mac> shares no folders yet.` |  |
| Footer, catalog never read | `No folders known yet.` |  |
| Pair… refused, Mac away | `Plug the Macs together to finish pairing.` — under the button and in its tooltip, without the code | RFS-104 |
| Pair… refused, stale scan | `Thunderbolt scan results are stale. Wait for RotorFS to scan again.` | RFS-105 |
| Pair… refused, service away | `RotorFS's background service is not available. Pairing needs it.` | RFS-106 |
| Pair… refused, pairing records unreadable | `RotorFS cannot read this Mac's paired Macs right now. Wait for it to read them again.` | RFS-107 |

### Rows

| Where | Copy | Code |
| --- | --- | --- |
| Connection states | `Connecting…`, `Connected`, `Disconnecting…`, `Not connected`, `Needs attention` | RFS-145 |
| Reconnect in flight, or RotorFS reconnecting it on its own between attempts | `Reconnecting…` |  |
| Use Faster Link in flight | `Upgrading the connection…`, from the press, or from the moment the Agent says it is about to look for a faster link the row sees, until the resume that takes the volume over reports ready |  |
| Share states | `Sharing`, `Starting`, `Stopping`, `Not sharing`, `Needs attention` | RFS-310, RFS-145 |
| Access | `Read only`, `Read & write` |  |
| Mounted and connected | `Read & write` (the access alone) |  |
| Mounted, the session ended | `Not connected`, with the row's attention line saying what happened |  |
| Stopped, directory kept | `Not connected` |  |
| Catalog says the Mac turned it off | `Not sharing`, with no note and no attention line: it was the other Mac's choice. Only a Connect the Mac refused adds a line, as described below |  |
| Catalog says the Mac is not serving it | `Unavailable`, with the reason as a quiet note: `The other Mac is starting to share it.`, `The other Mac isn't serving it right now.`, `The other Mac is stopping sharing it.`, `The other Mac isn't sharing it right now.`, `The other Mac couldn't start sharing it.`, `Sharing isn't available on the other Mac right now.` |  |
| Status words | drawn without a report code: codes belong to the sentences that report a problem |  |
| A sentence that reports a problem | the sentence, then the report code under it as a small grey chip that copies the report — tooltip and label `Copy report RFS-nnn`, a checkmark for a moment after the click, and VoiceOver hears `Report copied`. Never part of the sentence. A row's attention line carries no chip; the row's menu has `Copy Report` | the sentence's own |
| Folder row buttons | `Connect`, `Reconnect`, `Use Faster Link`, `Show in Finder`, `Forget Connection…` |  |
| Connect accessibility | label `Connect <name>`, hint `Opens the folder in Finder.`, and `Connecting <name>` on the spinner |  |
| Reconnect accessibility | label `Reconnect <name>`, hint `Opens the folder in Finder again.`, and `Reconnecting <name>` on the spinner |  |
| Use Faster Link accessibility | label `Use a faster link for <name>`, hint `Upgrades the connection to the faster link without ejecting the folder.`, and `Upgrading the connection to <name>` on the spinner |  |
| Eject statements | `Eject in Finder to disconnect`, `If the volume is still in Finder, eject it` |  |
| Cable there, folder on the network | `Thunderbolt is available.`, beside `Use Faster Link` — an offer, a quiet note with no code |  |
| Ethernet answered last and recently, folder over Wi-Fi | `Ethernet is available.`, beside `Use Faster Link` — the cable's sentence wins where both are true |  |
| The same, said of a Mac with two or more such folders | `Thunderbolt is available. Click Use Faster Link on each folder.`, `Ethernet is available. Click Use Faster Link on each folder.` — one `it` would name neither folder |  |
| The same, said of a Mac with one such folder (Mac details) | `Thunderbolt is available. Click Use Faster Link on “<folder>”.`, and the Ethernet form — on a surface about the Mac, `it` would name the link, so the folder is named |  |
| More standalone Thunderbolt links reach the Mac than the folder reads over | `More Thunderbolt links are available.`, beside `Use Faster Link`; of a Mac with one such folder `More Thunderbolt links are available. Click Use Faster Link on “<folder>”.`; with two or more `More Thunderbolt links are available. Click Use Faster Link on each folder.` — the faster link's shape, a quiet note, no code |  |
| The same, the volume mounted to read over one link | `More Thunderbolt links are available. Eject it in Finder, then connect again to use them.`, with no button; of a Mac `More Thunderbolt links are available. Eject “<folder>” in Finder, then connect it again to use them.` and `More Thunderbolt links are available. Eject each folder in Finder, then connect it again to use them.` |  |
| Use Faster Link refused | the Agent's own sentence on the connected row, kept while the offer stands — the volume kept its session, the connection is not running, already being upgraded or paused, a volume the Agent could not resume, a Mac no longer paired, a session that ended before it handed the volume over | RFS-427, RFS-428, RFS-429, RFS-430, RFS-431, RFS-432, RFS-433 |
| Interrupted, the exact volume still there and resumable | `Disconnected unexpectedly. Reconnect to use it again.` | RFS-112 |
| The same, while RotorFS is trying to reconnect it on its own — the switch on and its attempts within their hour | `Disconnected unexpectedly. RotorFS keeps trying to reconnect it.`, under `Reconnecting…` and the spinner; `Reconnect Now` in the row's menu tries now | RFS-166 |
| Interrupted, the exact volume still there and no Agent can resume it | `Disconnected unexpectedly. Eject it in Finder, then connect again.` | RFS-113 |
| Interrupted, the volume gone | `Disconnected unexpectedly. Connect to open it again.` | RFS-114 |
| Interrupted, the volume unproved | `Disconnected unexpectedly. If it is still in Finder, eject it, then connect again.` | RFS-115 |
| Any of those five, the other Mac ended the connection and the pairing stands | `<Mac> ended the connection.` in place of `Disconnected unexpectedly.`, the rest unchanged: `<Mac> ended the connection. Reconnect to use it again.`, `<Mac> ended the connection. RotorFS keeps trying to reconnect it.`, `<Mac> ended the connection. Eject it in Finder, then connect again.`, `<Mac> ended the connection. Connect to open it again.`, `<Mac> ended the connection. If it is still in Finder, eject it, then connect again.` — not a fault, so no code |  |
| RotorFS restarted, the exact volume still there | `RotorFS restarted. Eject it in Finder, then connect again.` | RFS-162 |
| RotorFS restarted, the volume gone after the eject | `RotorFS restarted while this folder was open.` | RFS-163 |
| Interrupted, the Macs unpaired | `Disconnected unexpectedly. Eject it in Finder; pairing with <Mac> again makes its folders available.`, with `If it is still in Finder, eject it;` in place of the eject for an unproved volume, and `Disconnected unexpectedly. Pairing with <Mac> again makes its folders available.` for a volume that is gone — `Disconnected unexpectedly.` whoever ended it | RFS-148, RFS-149, RFS-150 |
| Interruption warning, the exact volume still there and resumable | `RotorFS Connection Needs Attention. The connection ended and “<name>” is still mounted. Reconnect to use it again: the volume stays in Finder, and ejecting it there is still how you disconnect.` | RFS-301 |
| The same, while RotorFS is trying to reconnect it on its own | `RotorFS Connection Was Interrupted. The connection ended and “<name>” is still mounted. RotorFS keeps trying to reconnect it: the volume stays in Finder, and ejecting it there is still how you disconnect.` | RFS-167 |
| Interruption warning, the exact volume still there and unresumable | `RotorFS Connection Needs Attention. The connection ended and “<name>” is still mounted. Eject it in Finder, then connect again.` | RFS-302 |
| Restart warning, the exact volume still there | `RotorFS Connection Needs Attention. RotorFS restarted and “<name>” is still mounted. Eject it in Finder, then connect again.` | RFS-164 |
| Restart warning, the volume gone after the eject | `RotorFS Connection Was Interrupted. RotorFS restarted while “<name>” was open. Connect will choose its route again.` | RFS-165 |
| Reconnect refused | the Agent's own sentence — the Macs no longer paired, the volume ejected meanwhile, a press answering a stale interruption, a previous session still ending; a volume no Agent can resume is withheld from the row rather than refused at the press | RFS-402, RFS-410, RFS-416, RFS-423 |
| Reconnect that failed while resuming | the session's own sentence — the exact mount gone, the mounted folder never asking — with `Review the folder's status, then reconnect.` | RFS-417, RFS-418, RFS-419, RFS-420 |
| Reconnect still starting after the observation window | `Reconnecting…` continues until the Agent reports its result; no timeout alarm |  |
| Reconnect with no ready or starting status at the observation limit | `RotorFS started the reconnect but did not report the folder ready in time.` / `Review the folder's status before reconnecting. The volume stays in Finder.` | RFS-116 |
| Connect with no ready or starting status at the observation limit | `RotorFS saved the connection but did not report the folder ready in time.` / `Review the folder's status before connecting again.` | RFS-117 |
| Connect or Reconnect stopped before ready | the Agent's detail, or `The connection stopped before the folder was ready.` / `Review the folder's status before connecting again.` | RFS-118 |
| Connect or Reconnect whose session found the connection held — a previous session still ending | `The previous session for “<name>” is still ending. Wait a moment, then reconnect.` — the Agent's answer; the session mounted nothing, so nothing new is recorded, published or fenced, and a Reconnect keeps its interruption | RFS-423 |
| Connect, the Mac unreachable | `<Mac> isn’t reachable on the cable or the network.` / `Check that <Mac> is awake and on this network, or plug the Macs together, then connect again.` — no button | RFS-119 |
| Folder row menu | `Show in Finder`, `Reconnect Now`, `Dismiss Interruption Warning`, `Dismiss Failure Warning`, `Dismiss Error`, `Copy Path`, `Copy Connection ID`, `Copy Pairing ID`, `Copy Report <RFS code>`, `Forget Connection…` — the menu button is always drawn |  |
| Row menu button | label `Actions for <name>`, tooltip `More actions` |  |
| Dropped from the catalog | `No longer shared by <Mac>.` | RFS-120 |
| Connect refused, the Mac stopped sharing it | `<Mac> no longer shares this folder.` / `Ask <Mac> to share the folder again, or forget this saved connection.` | RFS-121 |
| Connect refused, the catalog lists the folder as not served | the reason the other Mac's catalog gives, word for word, as the attention line and not again as the note: `The other Mac isn't sharing it.` for a folder it turned off, otherwise one of the reasons under `Unavailable` above. A saved connection's failed session says the same sentence. It lasts until the next press, its dismissal, or a newer catalog that no longer gives that reason |  |
| The same folder, listed as shared again | `The folder is available again. Connect to use it.` — a quiet note in the refusal's place, with `Connect`, until the next press or the refusal's dismissal (`Dismiss Error`, or `Dismiss Failure Warning` for a saved connection), and only while the catalog serves the folder |  |
| Interrupted and resumable, the catalog lists it as available again | `The folder is available again. Reconnect to use it.` — a quiet note, with `Reconnect`; an earlier refusal reads `Last reconnect attempt: <sentence>`; while RotorFS is still reconnecting it on its own, the row reads `Reconnecting…` instead |  |
| Connect without Finder integration | `RotorFS Finder integration is not enabled.` / `Open System Settings, enable RotorFS in File System Extensions, then retry.` / button `Open System Settings…` | RFS-122 |
| Share row menu | `Show in Finder`, `Change Access…`, `Dismiss Error`, `Copy Path`, `Copy Share ID`, `Copy Report`, `Remove Share…` — the menu button is always drawn |  |
| Share row, a Mac has the folder open | `<Mac> is using it.`, or `<n> Macs are using it.` — a quiet line under the access |  |
| Switch help | `Share <name>`, `Stop sharing <name>`; while the service is away, `Sharing is unavailable until RotorFS’s background service is ready.` A modal reason from the window (the sheet or alert it is presenting) is shown instead of any of these while it applies |  |

### The link

| Where | Copy |
| --- | --- |
| Label | `Thunderbolt`, `Ethernet`, `Wi-Fi`, or `Network` — the card's own route wherever a paired Mac is named, live or idle, and on a live segment; `Network` only where nothing named the link, including a Mac online only by reading a folder this Mac shares when its accepted connection names no link; the samples' transport while the single link carries more than one, or while it carries samples and the card names no route; `Thunderbolt` for the states about the cable itself; `Thunderbolt · <n> links` where that label names the cable and the scan has the Mac on `<n>` links now (spoken `Thunderbolt, <n> links`) |
| Under the label, folders on a lesser link than the one it names | `1 over Wi-Fi`, `1 over Ethernet · 1 over Wi-Fi` — best lesser link first |
| Nothing on the cable, nothing ever paired | `No Mac on the cable yet` |
| Nothing on the cable, a Mac paired before | `No Mac on the cable` |
| A segment whose Mac is not on the cable | `Not connected` |
| A Mac on the cable, not paired | `Cable connected` |
| Paired | `No folders open`, `1 folder open`, `<n> folders open`, `1 folder to eject`, `<n> folders to eject` |
| Live, one Mac | the rate over `↓ Read` and `↑ Write`, then `Last 60 seconds` under the chart; spoken `Reading <rate>`, `Writing <rate>` |
| Live, several Macs | `↓ <rate>` and `↑ <rate>` beside each Mac's cable, no chart |

### Sheets

| Where | Copy | Code |
| --- | --- | --- |
| Pairing title | `Pair with <Mac>?` |  |
| Pairing message | `<This Mac> and <Mac> will be able to open each other’s shared folders.` |  |
| Code instruction | `<Mac> shows the same code while this sheet is open. Pair only if the codes match.` |  |
| Consequence | `Both Macs can open each other’s shared folders, now and later. Each folder keeps its own Read only or Read & write setting.` — withheld while the sheet presents a failure, back as soon as it clears |  |
| No identity yet | `RotorFS is still creating this Mac's identity. The code appears as soon as it exists.` | RFS-123 |
| Identity a code cannot use | `This Mac's identity is not in a form a pairing code can be derived from. Cancel and check Identity on This Mac.` | RFS-124 |
| Mac gone | `<Mac> is no longer on the cable.`, with `Close` in place of `Cancel` | RFS-125 |
| Pairing refused, a volume from the previous pairing | `“<Folder>” is still mounted from the previous pairing.` / `Eject it in Finder, then pair again.` | RFS-126 |
| Pairing failed, the Thunderbolt check failed | the check's own sentence / `Try again. If it keeps failing, check the Thunderbolt cable between the two Macs.` | RFS-312, RFS-314, RFS-315 |
| Pairing failed, the Thunderbolt check could not run | the check's own sentence / `Try again in a few minutes. If it still fails, turn RotorFS off and on in System Settings → General → Login Items & Extensions.` | RFS-311, RFS-313 |
| Pairing sheet, more than one link | `Pairing over Thunderbolt 4.` |  |
| Pairing refused, the link the sheet named has gone | `The link this sheet named is no longer one this Mac can pair over.` / `Try again. The next attempt pairs over the link this Mac has to that Mac now.` | RFS-127 |
| Pairing refused, a second link appeared under a sheet with no line | `A second link to this Mac appeared while the sheet was open.` / `Try again. The sheet then says which link the pairing runs over.` | RFS-128 |
| Waiting for the other Mac | `Waiting for <Mac> to confirm. Compare the codes.` |  |
| The other Mac refused | `<Mac> did not pair with this Mac.` / `Ask the person at <Mac> and try again.` | RFS-129 |
| Nobody answered in time | `<Mac> did not confirm in time.` / `Ask the person at <Mac> and try again.` | RFS-130 |
| Pairing buttons and states | `Fingerprints`, `Pairing…`, `Cancel`, `Pair`, `Try Again` |  |
| Request title | `Pair with <Mac>?` |  |
| Request instruction | `<Mac> shows the same code. Pair only if the codes match.` |  |
| Request consequence | the pairing sheet's, unchanged — the one string is written for both; a refusal under it withholds `Pair`, not the sentence |  |
| Request refused, a volume from the previous pairing | the pairing sheet's pair, unchanged: `“<Folder>” is still mounted from the previous pairing.` / `Eject it in Finder, then pair again.`, with `Pair` withheld until a status shows the volume gone | RFS-126 |
| Request buttons | `Fingerprints`, `Decline` (red), `Later`, `Pair` |  |
| Fingerprint column titles | `<Mac>`, `This Mac` |  |
| Fingerprint copy command | `Copy Fingerprint` alone, `Copy <column> Fingerprint` where two columns sit together |  |
| Share sheet title | `Share a Folder` |  |
| Share sheet rows | `Folder`, `Access`, `Choose…`, `Choosing…`, `Preparing…`, `No folder chosen` |  |
| Folder dialog message | `RotorFS shares the folder you choose with paired Macs.` |  |
| Access segments | `Read Only`, `Read & Write` — control labels, in title style |  |
| Read only footnote | `Paired Macs can open files in this folder but can’t change them.` |  |
| Read & write footnote | `Paired Macs can change and delete files in this folder. You can switch to Read only at any time.` |  |
| Share sheet buttons | `Cancel`, `Share`, `Try Again` |  |
| Share sheet, creating the share | `Sharing…` |  |

### Alerts

| Where | Copy | Code |
| --- | --- | --- |
| Unpair | `Unpair “<Mac>”?` / `Every folder open between the Macs closes, and neither Mac can open the other’s folders until they are paired again.` / `Cancel`, `Unpair` (no default button) |  |
| Unpair, a saved connection to that Mac | the same message, then `RotorFS also forgets the saved connections to this Mac’s folders.` |  |
| Unpair, a volume mounted | the same two sentences, then `A folder still in Finder stays, with its saved connection, until you eject it.` |  |
| Change Access | `Change “<share>” to Read only?` or `Change “<share>” to Read & write?` / `The new access applies to every paired Mac. RotorFS will briefly stop only “<share>” and disconnect every Mac using it. Other shared folders stay connected.` / `Cancel`, `Change to Read Only` or `Change to Read & Write` (default) |  |
| Remove Share | `Remove “<share>” from shared folders?` / `RotorFS will stop sharing “<share>” and remove only this saved share. The folder, its files, and the pairing between the Macs remain unchanged.`, after the Stop Sharing sentence below while a Mac has the folder open / `Remove Share` |  |
| Stop Sharing, the switch turned off while a Mac has the folder open | `Stop sharing “<share>”?` / `<Mac> is using this folder and will be disconnected.`, `<n> Macs are using this folder and will be disconnected.` or `A Mac might be using this folder, and would be disconnected.`, then when a session can write `Some in-progress changes might not be saved.` / `Stop Sharing` |  |
| Forget Connection | `Forget the connection to “<share>”?` / `RotorFS will remove only this saved connection. The pairing between the Macs and the remote files remain unchanged.` / `Forget Connection` |  |
| Forget, still mounted | `Eject “<share>” first` / `“<share>” is still mounted. Eject it in Finder, then forget the connection. The pairing between the Macs and the remote files remain unchanged.` / `OK`, `Copy Report` | RFS-300 |
| Reset RotorFS | `Reset RotorFS on this Mac?` / `RotorFS will forget the folders this Mac shares, its saved connections, and the Macs it is paired with. Your folders and their files aren’t changed. Before another Mac pairs with this one again, choose Unpair… for this Mac on that Mac.`, led for a configuration from a newer RotorFS by `The configuration on this Mac was saved by a newer version of RotorFS. To keep it, install the latest version instead.` / `Cancel`, `Reset RotorFS` (no default button) |  |
| A verb's failure, after its alert has closed | the failure's sentence as the title / its recovery as the message / `OK`, `Copy Report` | the failure's own |
| Window already asking | `Finish what the RotorFS window is asking first.` | RFS-131 |
| Pairing sheet open | `Finish or cancel the open pairing sheet first.` | RFS-132 |
| Confirmed verb running | `Wait for the change RotorFS is making to finish.` | RFS-133 |

### Popovers

| Where | Copy | Code |
| --- | --- | --- |
| Mac details button | tooltip `Show details`, label `Details for <Mac>` |  |
| Mac details header | `Paired since Mar 2, 2026 · Thunderbolt`; for a Mac that is away `Paired since Mar 2, 2026 · Last seen 9:14 AM`, or `· Not connected` when no last-seen time is known |  |
| Mac details rows | `Pairing code` (with `Copy Pairing Code`), `Folders open` (`1 of 3`) |  |
| Mac details, fingerprints | a closed `Fingerprints` disclosure holding `<Mac>`, `This Mac` and `Copy Pairing ID` |  |
| Mac details, cable there and unused | `Thunderbolt is available. Click Use Faster Link on “<folder>”.`, or the plural form |  |
| Mac details, Ethernet there and unused | `Ethernet is available. Click Use Faster Link on “<folder>”.`, or the plural form |  |
| Mac details, more Thunderbolt links than a folder reads over | `More Thunderbolt links are available. Click Use Faster Link on “<folder>”.`, or the plural form; for a volume mounted to read over one link, `More Thunderbolt links are available. Eject “<folder>” in Finder, then connect it again to use them.`, or its plural |  |
| Mac details button | `Unpair…` (red) |  |
| Unpair… waiting, in its tooltip | `Available once RotorFS has read this Mac’s paired Macs.`, `Available once RotorFS finishes the change in progress.` |  |

### Monitoring

| Where | Copy | Code |
| --- | --- | --- |
| Card header | `Activity`, and the link's state line: `<Mac> · Thunderbolt`, `<n> Macs · Thunderbolt + Network`, `<Mac> · Reconnecting…` or `<Mac> · Upgrading the connection…` while a folder's connection is resumed, `RotorFS · Not connected`, or the telemetry's own state |  |
| Gauges | `Read`, `Write` (live, three significant digits), and under each `of <rate> peak` — the most that direction reached in the range shown, e.g. `of 18.1 GB/s peak` — or `Nothing in this range` |  |
| History | `Time Range`, a toolbar menu: `1 minute`, `5 minutes`, `10 minutes`, `30 minutes`, `1 hour` — remembered |  |
| Value axis | `0`, then round rates without trailing zeros: `2.5 GB/s`, `500 MB/s` |  |
| Time axis | `60 s ago`, `45 s`, `30 s`, `15 s`, `now` for one minute; whole minutes for longer ranges, the oldest with `ago`: `60 min ago` … `10 min`, `now` |  |
| Pointer readout | `<n> s ago` or `<n> min ago` (or `now`), after a pin glyph while pinned; `Read <rate>`, `Write <rate>` |  |
| Under the chart | `1.02 TB read and 393 GB written in the last minute.` (`in the last <n> minutes.`, `in the last hour.`) |  |
| Notes, only where they apply | `Chart shows sampled peaks.` for ranges over a minute; `Gaps are times RotorFS has no history for, and the totals leave them out.` only while the chart has a gap |  |
| Live meaning | `Time Range` help, in the toolbar: `Choose the range for history, totals and peak; speeds stay live`; closing the By Mac card, under its rows, only while some traffic is no one Mac's: `Traffic that no single Mac owns counts only in the total above.` |  |
| Loading or failed refresh | `Loading history…` / `History unavailable. Waiting for RotorFS’s background service…` |  |
| Card headers | `By Mac`, `Shared by two or more Macs`, `Using this Mac’s folders now` — drawn as written, in semibold |  |
| A Mac's row | its route — `Thunderbolt`, `Ethernet`, `Wi-Fi`, `Network`, or `Not connected` where the Mac has a live counter and no current route — and `Read <bytes>` over `Written <bytes>`, one to a line, three significant digits |  |
| Shared row | the folders' names, and `Serving <n> Macs` |  |
| Sessions column heads | `Folder`, `Mac`, `Access`, `Link` |  |
| Sessions cells | `Read only` / `Read & write`, and `Thunderbolt` / `Network`; the context menu's `Copy` |  |
| Sessions, every share current and none open | `No other Mac is using this Mac’s folders.` |  |
| Sessions, session truth not current | the store's own sentence for the failure, else `Sessions unavailable.` | RFS-142 |
| Sessions, no share to serve one | `This Mac shares no folders yet.`, with `Loading…` and `Shared folders unavailable.` where that inventory is not the truth | RFS-141 |

### Menu bar

| Where | Copy | Code |
| --- | --- | --- |
| Card headers | `Folders on <Mac>`, `Shared from this Mac` |  |
| Menu bar item, for VoiceOver | `RotorFS, <status>`, `RotorFS, <status>, 1 Mac wants to pair with this Mac`, `RotorFS, <status>, <n> Macs want to pair with this Mac` |  |
| A Mac asking to pair with this one, listed once | `<Mac>` / `Wants to pair with this Mac` / `Pairing code 7K2 · F9Q`, and `<Mac> wants to pair with this Mac, pairing code 7K2 · F9Q` as the row's label; `Pair…` |  |
| Mac line | `Thunderbolt · ↓ 5.63 GB/s · ↑ 118 MB/s`, `Not connected` |  |
| Discovered line | `On the cable`, `No longer on the cable · Not paired yet`; `Pair…` |  |
| Placeholders | `Loading…`, `Shared folders unavailable.`, `No folders shared yet.`, `Other Macs unavailable.`, `No other Mac yet. Plug one in with Thunderbolt.`, `No folders known yet.`, `<Mac> shares no folders yet.` | RFS-141, RFS-103 |
| Notice while checking | `Checking the RotorFS service.` |  |
| Notice while RotorFS finishes an update | the Background sharing item's sentence | RFS-375 |
| Notice, a copy of the app an update replaced | the Background sharing item's sentence | RFS-376 |
| Notice, a configuration RotorFS can’t read | the Background sharing item's sentence, and `Reset RotorFS…` under it | RFS-367, RFS-368 |
| Actions | `Pair…`, `Share Folder…`, `Open RotorFS`, `Settings…`, `Quit RotorFS` |  |
| Quit help | `Background sharing stays on` |  |

### App shell, notifications, Settings

| Where | Copy | Code |
| --- | --- | --- |
| Wrong install location | `RotorFS isn’t in the Applications folder` / `Quit RotorFS, move it to <installed path>, eject the disk image, and open the installed copy.` from a disk image, `Quit RotorFS, move it to <installed path>, and open the installed copy.` (RFS-355) from anywhere else, where the path is `/Applications/RotorFS.app` in the shipping build / `Copy Report`, `Quit` | RFS-309 |
| First Quit while a folder is shared or open | `Shared folders stay on after you quit RotorFS.` / `RotorFS’s background service keeps sharing this Mac’s folders and keeps folders from other Macs open. To stop sharing a folder, turn off its switch. To close a folder from another Mac, eject it in Finder.` / `Quit`, `Cancel` — once, for RotorFS's own Quit only, never for a quit another process asks for |  |
| Pairing request notification | `<Mac> Wants to Pair with This Mac` / `Pairing code 7K2 · F9Q` / `Open RotorFS to compare the code and decide.`; with previews hidden, `Pairing request` |  |
| Interruption notifications, subtitle | `“<name>” from <Mac>`; for a restart with several volumes, `<n> folders` |  |
| Interruption, unmounted | `Connection Interrupted` / `The volume is no longer mounted. Open RotorFS to connect again.` | RFS-304 |
| Interruption, still mounted | `Connection Needs Attention` / `The connection ended and the volume is still mounted. Open RotorFS to reconnect it.` | RFS-303 |
| Interruption, still mounted, RotorFS trying to reconnect it on its own | `Connection Interrupted` / `The connection ended and the volume is still mounted. RotorFS keeps trying to reconnect it.` — posted only once the first automatic attempt has failed or a minute has passed, and at once for a volume that drops again within ten minutes of coming back | RFS-377 |
| Interruption, still mounted, nothing kept to resume it | `Connection Needs Attention` / `The connection ended and the volume is still mounted. Eject it in Finder, then connect again.` | RFS-305 |
| Interruption, unproved | `Connection Needs Attention` / `The connection ended and RotorFS could not tell whether the volume is still mounted. Open RotorFS for details.` | RFS-306 |
| Any of those, the other Mac ended the connection | `<Mac> ended the connection` in place of `The connection ended`, and `<Mac> ended the connection. The volume is no longer mounted. Open RotorFS to connect again.` for a volume that is gone | RFS-356, RFS-357, RFS-358, RFS-359, RFS-378 |
| RotorFS restarted, one volume still mounted | `Connection Needs Attention` / `RotorFS restarted and the volume is still mounted. Eject it in Finder, then connect again.` | RFS-362 |
| RotorFS restarted, several volumes still mounted | `Connection Needs Attention` / `RotorFS restarted and the volumes are still mounted. Eject them in Finder, then connect again.` | RFS-363 |
| RotorFS restarted, the Macs unpaired | `RotorFS restarted and the volume is still mounted. Eject it in Finder; pairing with <Mac> again makes its folders available.` for one, `RotorFS restarted and the volumes are still mounted. Eject them in Finder.` for several | RFS-364, RFS-365 |
| Interruption, the Macs unpaired | `The volume is no longer mounted. Pairing with <Mac> again makes its folders available.` for a volume that is gone, and `The connection ended and the volume is still mounted. Eject it in Finder; pairing with <Mac> again makes its folders available.` for one that is still there, each led by `<Mac> ended the connection` where that Mac ended it | RFS-307, RFS-308, RFS-360, RFS-361 |
| Read & write suffix | ` Some in-progress changes might not have been saved.` |  |
| A sentence the background service wrote for a log | the authored sentence from "Report sentences as shown" in its place, wherever it is drawn | the sentence's own |
| Standalone Thunderbolt discovery, more than one Mac | `More than one Mac was found on this Thunderbolt port.` | RFS-134 |
| Standalone Thunderbolt discovery, inconsistent records | `The connection information for this Mac is inconsistent.` | RFS-135 |
| Standalone Thunderbolt discovery, incompatible build | `This Mac needs a compatible version of RotorFS.` | RFS-136 |
| Thunderbolt IPv6 pairing unavailable on the bridge | `This Thunderbolt connection is not ready for pairing.` | RFS-137 |
| Where those four reasons are said | under `Pair…` on the card and on the menu bar's row, not only in the button's tooltip, without the code |  |
| Settings tabs | `General`, `Connections`, `Advanced`, `Status` |  |
| General | `Open at login` / `Shared folders and connections keep running even when RotorFS isn't open.` |  |
| | `Show in menu bar` / `With it off, RotorFS stays in the Dock.` |  |
| | `Show notifications` / `When another Mac asks to pair with this one or a connection is interrupted.` |  |
| General, macOS never asked | `macOS has not been asked to allow RotorFS notifications yet.` / `Turn On…` |  |
| General, notifications denied by macOS | `Notifications are turned off for RotorFS in System Settings.` / `Open System Settings…` | RFS-140 |
| General, approval under Open at login | `macOS has not approved RotorFS to show its menu bar app at login. Background sharing continues even when the menu bar app is closed.` / `Open Login Items Settings…` | RFS-156 |
| General, login item change failed | `RotorFS couldn’t change its login item. Try again, or allow it in Login Items Settings.` / `Open Login Items Settings…` |  |
| Connections | `Reconnect folders automatically` (on by default) / `When a connection ends and the folder is still in Finder, RotorFS reconnects it. With this off, folders wait for you to click Reconnect.` |  |
| | `Upgrade connections automatically` (on by default) / `When a faster link to a Mac comes up, RotorFS upgrades the connection to each of its folders. Apps using a folder pause for a few seconds. With this off, click Use Faster Link on the folder.` |  |
| | `Use multiple Thunderbolt links` (on by default) / `Folders from a Mac on more than one Thunderbolt cable use up to four of them at once. Applies after you eject and connect again.` |  |
| Advanced | `Use extra processor cores for shared folders` (on by default) / `Other Macs read this Mac’s folders faster. Uses up to two more processor cores for each Thunderbolt link while they read.` |  |
| | `Use an extra processor core for small reads` (on by default) / `About 10% faster when an app reads a folder on another Mac in many small pieces. Uses one more processor core for each such folder.` |  |
| | `Recheck missing items from other Macs` (on by default) / `Finds an item another Mac adds after an app has looked for it, within seconds, except at the top level of a shared folder. Takes a little extra work on both Macs.`; below macOS 27.2 off and disabled, the footer starting `Requires macOS 27.2 or later.` |  |
| | `Watch for items other Macs remove` (on by default) / `Forgets an item another Mac deletes, moves or replaces within about 5 seconds, so its name can be used again. Checks every 5 seconds while a folder is connected.` |  |
| Connect, links disagree about the folder or access | `The Thunderbolt links could not connect to the same folder with the same access.` / `Check the Thunderbolt links, or turn off “Use multiple Thunderbolt links” in Settings → Connections, then connect again.` | RFS-215 |
| Reconnect, links inconsistent | the Connect sentence / `Check the Thunderbolt links. To change the multi-link setting, eject the folder in Finder, change “Use multiple Thunderbolt links” in Settings → Connections, then connect again.` | RFS-215 |
| Reconnect, original mount policy unavailable | `The mounted folder's original multi-link settings are unavailable. Eject it in Finder, then Connect again.` | RFS-138 |
| Connect, multi-link pairing unavailable | `Pair with the other Mac before connecting through multiple Thunderbolt links.` / `Review the pairing on the Mac's card, then connect again.` | RFS-139 |
| Settings Status pane | the checklist's own words — the headline, the three items, their details and their remedies, all under **This Mac** — then `Build` and `Copy Build Identifier` |  |

### Report codes

A code is never part of a sentence. Where a surface reports a problem — an
outage in a list's place, a failed setup item, a setup banner, an error under
a sheet — the code follows the sentence as a chip: a small grey capsule with
the code in it, which copies the report when clicked and says so in its
tooltip (`Copy report RFS-nnn`). A sentence that states a condition or the
reason a button is disabled carries no chip, though it may have a code: the
card's subtitle, the reason under `Pair…`, a tooltip, a setup item that is
simply not done yet. A row's menu and an alert keep `Copy Report` as a
command, and a notification carries the sentence alone.

Codes are permanent and are never reassigned: a code leaves the table with its
sentence, and its number joins [Reserved report codes](#reserved-report-codes).
The table lists the codes in numeric order. It is the source of the generated
catalog. Display keeps the existing sentence, unless
[Report sentences as shown](#report-sentences-as-shown) gives the code another;
reports use the authored template for private substitutions
(such as `<Folder>`). Reports contain only code, message/recovery, build, Mac,
route and time. Raw Agent diagnostics never enter a report.

| Code | Message | Recovery |
| --- | --- | --- |
| RFS-101 | `macOS registered a different copy of RotorFS on this Mac. Remove the other copies — an old build, or one on a mounted disk image — then retry.` | — |
| RFS-102 | `Share Folder needs this Mac's identity first.` | — |
| RFS-103 | `Other Macs unavailable.` | `Paired Macs stay paired. This list returns when RotorFS can read it again.` |
| RFS-104 | `Plug the Macs together to finish pairing.` | — |
| RFS-105 | `Thunderbolt scan results are stale. Wait for RotorFS to scan again.` | — |
| RFS-106 | `RotorFS's background service is not available. Pairing needs it.` | — |
| RFS-107 | `RotorFS cannot read this Mac's paired Macs right now. Wait for it to read them again.` | — |
| RFS-112 | `Disconnected unexpectedly. Reconnect to use it again.` | — |
| RFS-113 | `Disconnected unexpectedly. Eject it in Finder, then connect again.` | — |
| RFS-114 | `Disconnected unexpectedly. Connect to open it again.` | — |
| RFS-115 | `Disconnected unexpectedly. If it is still in Finder, eject it, then connect again.` | — |
| RFS-116 | `RotorFS started the reconnect but did not report the folder ready in time.` | `Review the folder's status before reconnecting. The volume stays in Finder.` |
| RFS-117 | `RotorFS saved the connection but did not report the folder ready in time.` | `Review the folder's status before connecting again.` |
| RFS-118 | `The connection stopped before the folder was ready.` | `Review the folder's status before connecting again.` |
| RFS-119 | `<Mac> isn’t reachable on the cable or the network.` | `Check that <Mac> is awake and on this network, or plug the Macs together, then connect again.` |
| RFS-120 | `No longer shared by <Mac>.` | — |
| RFS-121 | `<Mac> no longer shares this folder.` | `Ask <Mac> to share the folder again, or forget this saved connection.` |
| RFS-122 | `RotorFS Finder integration is not enabled.` | `Open System Settings, enable RotorFS in File System Extensions, then retry.` |
| RFS-123 | `RotorFS is still creating this Mac's identity. The code appears as soon as it exists.` | — |
| RFS-124 | `This Mac's identity is not in a form a pairing code can be derived from. Cancel and check Identity on This Mac.` | — |
| RFS-125 | `<Mac> is no longer on the cable.` | — |
| RFS-126 | `“<Folder>” is still mounted from the previous pairing.` | `Eject it in Finder, then pair again.` |
| RFS-127 | `The link this sheet named is no longer one this Mac can pair over.` | `Try again. The next attempt pairs over the link this Mac has to that Mac now.` |
| RFS-128 | `A second link to this Mac appeared while the sheet was open.` | `Try again. The sheet then says which link the pairing runs over.` |
| RFS-129 | `<Mac> did not pair with this Mac.` | `Ask the person at <Mac> and try again.` |
| RFS-130 | `<Mac> did not confirm in time.` | `Ask the person at <Mac> and try again.` |
| RFS-131 | `Finish what the RotorFS window is asking first.` | — |
| RFS-132 | `Finish or cancel the open pairing sheet first.` | — |
| RFS-133 | `Wait for the change RotorFS is making to finish.` | — |
| RFS-134 | `More than one Mac was found on this Thunderbolt port.` | — |
| RFS-135 | `The connection information for this Mac is inconsistent.` | — |
| RFS-136 | `This Mac needs a compatible version of RotorFS.` | — |
| RFS-137 | `This Thunderbolt connection is not ready for pairing.` | — |
| RFS-138 | `The mounted folder's original multi-link settings are unavailable. Eject it in Finder, then Connect again.` | — |
| RFS-139 | `Pair with the other Mac before connecting through multiple Thunderbolt links.` | `Review the pairing on the Mac's card, then connect again.` |
| RFS-140 | `Notifications are turned off for RotorFS in System Settings.` | `Open System Settings…` |
| RFS-141 | `Shared folders unavailable.` | — |
| RFS-142 | `Sessions unavailable.` | — |
| RFS-143 | `Pairing status unavailable` | — |
| RFS-144 | `Unavailable` | — |
| RFS-145 | `Needs attention` | — |
| RFS-146 | `Pairing incomplete` | — |
| RFS-147 | `Not allowed yet` | — |
| RFS-148 | `Disconnected unexpectedly. Eject it in Finder; pairing with <Mac> again makes its folders available.` | — |
| RFS-149 | `Disconnected unexpectedly. If it is still in Finder, eject it; pairing with <Mac> again makes its folders available.` | — |
| RFS-150 | `Disconnected unexpectedly. Pairing with <Mac> again makes its folders available.` | — |
| RFS-151 | `Not available` | — |
| RFS-152 | `Session status unavailable` | — |
| RFS-153 | `Identity status unavailable` | — |
| RFS-154 | `The connection could not be resumed.` | `Review the folder's status, then reconnect.` |
| RFS-155 | `The saved connection could not mount.` | `Confirm Finder integration, then connect again.` |
| RFS-156 | `macOS has not approved RotorFS to show its menu bar app at login. Background sharing continues even when the menu bar app is closed.` | `Open Login Items Settings…` |
| RFS-157 | `RotorFS Connection Needs Attention. The connection ended and RotorFS could not tell whether “<name>” is still mounted. If it is still in Finder, eject it, then connect again.` | — |
| RFS-158 | `RotorFS Connection Was Interrupted. “<name>” is no longer mounted. Connect will choose its route again.` | — |
| RFS-159 | `RotorFS Connection Needs Attention. The connection ended and “<name>” is still mounted. Eject it in Finder; pairing with <Mac> again makes its folders available.` | — |
| RFS-160 | `RotorFS Connection Needs Attention. The connection ended and RotorFS could not tell whether “<name>” is still mounted. If it is still in Finder, eject it; pairing with <Mac> again makes its folders available.` | — |
| RFS-161 | `RotorFS Connection Was Interrupted. “<name>” is no longer mounted. Pairing with <Mac> again makes its folders available.` | — |
| RFS-162 | `RotorFS restarted. Eject it in Finder, then connect again.` | — |
| RFS-163 | `RotorFS restarted while this folder was open.` | — |
| RFS-164 | `RotorFS Connection Needs Attention. RotorFS restarted and “<name>” is still mounted. Eject it in Finder, then connect again.` | — |
| RFS-165 | `RotorFS Connection Was Interrupted. RotorFS restarted while “<name>” was open. Connect will choose its route again.` | — |
| RFS-166 | `Disconnected unexpectedly. RotorFS keeps trying to reconnect it.` | — |
| RFS-167 | `RotorFS Connection Was Interrupted. The connection ended and “<name>” is still mounted. RotorFS keeps trying to reconnect it: the volume stays in Finder, and ejecting it there is still how you disconnect.` | — |
| RFS-215 | `The Thunderbolt links could not connect to the same folder with the same access.` | `Check the Thunderbolt links, or turn off “Use multiple Thunderbolt links” in Settings → Connections, then connect again.` |
| RFS-300 | `“<Folder>” is still mounted. Eject it in Finder, then forget the connection. The pairing between the Macs and the remote files remain unchanged.` | — |
| RFS-301 | `RotorFS Connection Needs Attention. The connection ended and “<name>” is still mounted. Reconnect to use it again: the volume stays in Finder, and ejecting it there is still how you disconnect.` | — |
| RFS-302 | `RotorFS Connection Needs Attention. The connection ended and “<name>” is still mounted. Eject it in Finder, then connect again.` | — |
| RFS-303 | `The connection ended and the volume is still mounted. Open RotorFS to reconnect it.` | — |
| RFS-304 | `The volume is no longer mounted. Open RotorFS to connect again.` | — |
| RFS-305 | `The connection ended and the volume is still mounted. Eject it in Finder, then connect again.` | — |
| RFS-306 | `The connection ended and RotorFS could not tell whether the volume is still mounted. Open RotorFS for details.` | — |
| RFS-307 | `The volume is no longer mounted. Pairing with <Mac> again makes its folders available.` | — |
| RFS-308 | `The connection ended and the volume is still mounted. Eject it in Finder; pairing with <Mac> again makes its folders available.` | — |
| RFS-309 | `Quit RotorFS, move it to <installed path>, eject the disk image, and open the installed copy.` | — |
| RFS-310 | `Not sharing` | — |
| RFS-311 | `RotorFS couldn’t finish the Thunderbolt check with the other Mac.` | `Try again in a few minutes. If it still fails, turn RotorFS off and on in System Settings → General → Login Items & Extensions.` |
| RFS-312 | `The Thunderbolt check with the other Mac returned an unexpected result: <detail>` | `Try again. If it keeps failing, check the Thunderbolt cable between the two Macs.` |
| RFS-313 | `RotorFS couldn’t start the Thunderbolt check: <detail>` | `Try again in a few minutes. If it still fails, turn RotorFS off and on in System Settings → General → Login Items & Extensions.` |
| RFS-314 | `The Thunderbolt check with the other Mac failed: <detail>` | `Try again. If it keeps failing, check the Thunderbolt cable between the two Macs.` |
| RFS-315 | `The Thunderbolt check with the other Mac didn’t finish: <detail>` | `Try again. If it keeps failing, check the Thunderbolt cable between the two Macs.` |
| RFS-316 | `Move RotorFS to <detail>, eject the disk image, and open the installed copy before enabling its service.` | — |
| RFS-319 | `The RotorFS service status lists one share twice.` | — |
| RFS-320 | `The RotorFS service returned an invalid response.` | — |
| RFS-321 | `RotorFS’s background service is from a different version of RotorFS.` | `Eject RotorFS volumes in Finder, then turn RotorFS off and on in System Settings → General → Login Items & Extensions.` |
| RFS-322 | `The discovered peer is disabled: <detail>` | — |
| RFS-323 | `The remote peer rejected the request: <detail>` | — |
| RFS-324 | `The authenticated peer ended the control connection early.` | — |
| RFS-325 | `The authenticated peer returned an invalid response: <detail>` | — |
| RFS-326 | `The exact peer trust transaction was not found.` | — |
| RFS-328 | `The Thunderbolt bridge interface bridge0 is unavailable.` | — |
| RFS-329 | `Native RotorFS DNS-SD discovery failed with code <detail>.` | — |
| RFS-330 | `RotorFS could not read required network state with <detail>.` | — |
| RFS-331 | `This Mac’s RotorFS identity isn’t set up.` | `Wait for RotorFS to set up this Mac’s identity, then try again.` |
| RFS-332 | `The peer fingerprint must be exactly 64 hexadecimal characters.` | — |
| RFS-333 | `The RotorFS identity key is not a P-256 key.` | — |
| RFS-334 | `The RotorFS identity certificate is invalid or does not match its key.` | — |
| RFS-335 | `This copy of RotorFS is missing the shared identity Keychain entitlement.` | — |
| RFS-336 | `RotorFS identity is inaccessible: <detail>` | — |
| RFS-337 | `Invalid name '<detail>'. Use 1–64 letters A–Z, numbers, spaces, dots, dashes, or underscores, starting with a letter or number.` | — |
| RFS-338 | `Invalid directory path: <detail>` | — |
| RFS-339 | `Invalid IPv4 or scoped link-local IPv6 address: <detail>` | — |
| RFS-340 | `A definition named '<detail>' already exists.` | — |
| RFS-341 | `Port <detail> is already assigned to another share.` | — |
| RFS-342 | `No definition named '<detail>' exists.` | — |
| RFS-343 | `Invalid RotorFS configuration: <detail>` | — |
| RFS-344 | `The RotorFS configuration change was not committed at <detail>` | — |
| RFS-345 | `The RotorFS configuration commit is ambiguous after <detail>` | — |
| RFS-346 | `Peer-control server configuration failed: <detail>` | — |
| RFS-347 | `Peer-control server configuration failed: the standalone Thunderbolt port <detail> has no interface scope` | — |
| RFS-348 | `Peer-control ingress was rejected: <detail>` | — |
| RFS-349 | `Peer-control listener failed: <detail>` | — |
| RFS-350 | `Peer-control transport failed: <detail>` | — |
| RFS-351 | `Peer-control authorization failed: <detail>` | — |
| RFS-352 | `Pinned TLS configuration failed: <detail>` | — |
| RFS-353 | `Pinned TLS connection failed: <detail>` | — |
| RFS-354 | `Pinned TLS transport failed: <detail>` | — |
| RFS-355 | `Quit RotorFS, move it to <installed path>, and open the installed copy.` | — |
| RFS-356 | `<Mac> ended the connection. The volume is no longer mounted. Open RotorFS to connect again.` | — |
| RFS-357 | `<Mac> ended the connection and the volume is still mounted. Open RotorFS to reconnect it.` | — |
| RFS-358 | `<Mac> ended the connection and the volume is still mounted. Eject it in Finder, then connect again.` | — |
| RFS-359 | `<Mac> ended the connection and RotorFS could not tell whether the volume is still mounted. Open RotorFS for details.` | — |
| RFS-360 | `<Mac> ended the connection. The volume is no longer mounted. Pairing with <Mac> again makes its folders available.` | — |
| RFS-361 | `<Mac> ended the connection and the volume is still mounted. Eject it in Finder; pairing with <Mac> again makes its folders available.` | — |
| RFS-362 | `RotorFS restarted and the volume is still mounted. Eject it in Finder, then connect again.` | — |
| RFS-363 | `RotorFS restarted and the volumes are still mounted. Eject them in Finder, then connect again.` | — |
| RFS-364 | `RotorFS restarted and the volume is still mounted. Eject it in Finder; pairing with <Mac> again makes its folders available.` | — |
| RFS-365 | `RotorFS restarted and the volumes are still mounted. Eject them in Finder.` | — |
| RFS-366 | `RotorFS’s background service isn’t responding.` | `If this continues, turn RotorFS off and on in System Settings → General → Login Items & Extensions.` |
| RFS-367 | `RotorFS can’t read its configuration on this Mac.` | `Click Reset RotorFS… to start over. Your folders and files aren’t changed.` |
| RFS-368 | `The configuration on this Mac was saved by a newer version of RotorFS.` | `Install the latest version of RotorFS, or click Reset RotorFS… to start over.` |
| RFS-369 | `RotorFS is still using a shared folder or a connection, so it can’t reset now.` | `Eject RotorFS volumes in Finder, then turn RotorFS off and on in System Settings → General → Login Items & Extensions.` |
| RFS-370 | `RotorFS can read its configuration again, so nothing was reset.` | — |
| RFS-371 | `A RotorFS volume is still mounted, so RotorFS can’t reset now.` | `Eject RotorFS volumes in Finder, then reset RotorFS again.` |
| RFS-372 | `RotorFS didn’t finish resetting in time.` | `Check This Mac’s card. If Reset RotorFS… is still offered, try again.` |
| RFS-373 | `RotorFS couldn’t reset on this Mac.` | `Try again. If it keeps failing, turn RotorFS off and on in System Settings → General → Login Items & Extensions.` |
| RFS-374 | `RotorFS can’t read this Mac’s configuration right now.` | `Wait a few seconds for RotorFS to update, then try again.` |
| RFS-375 | `RotorFS is finishing an update.` | `Eject RotorFS volumes in Finder. RotorFS finishes the update when they’re ejected.` |
| RFS-376 | `RotorFS was updated.` | `Quit RotorFS and open it again.` |
| RFS-377 | `The connection ended and the volume is still mounted. RotorFS keeps trying to reconnect it.` | — |
| RFS-378 | `<Mac> ended the connection and the volume is still mounted. RotorFS keeps trying to reconnect it.` | — |
| RFS-400 | `The Mac at this connection is no longer the one this code describes.` | `Click Try Again to see the new code, then compare it on both Macs.` |
| RFS-401 | `The connection is saved, but the folder did not mount.` | `Connect again. RotorFS keeps the saved connection.` |
| RFS-402 | `These Macs are no longer paired.` | `Open the Mac’s details from its card to review the pairing before reconnecting.` |
| RFS-403 | `RotorFS is busy with another change.` | `Wait for that change to finish, then try again.` |
| RFS-404 | `RotorFS did not confirm that “<detail>” stopped.` | `Wait for RotorFS to update its status, then retry.` |
| RFS-405 | `Could not configure the connection control channel: <detail>` | — |
| RFS-406 | `Could not read the connection control channel: <detail>` | — |
| RFS-407 | `The connection control channel exceeded its bounded input limit.` | — |
| RFS-408 | `Only a prepared or pending peer trust activation can be aborted.` | — |
| RFS-409 | `The folder couldn’t be mounted: <detail>` | — |
| RFS-410 | `The saved connection has no interruption to reconnect.` | — |
| RFS-411 | `Connection <detail> was stopped.` | — |
| RFS-412 | `Timed out while pausing connection '<detail>' for <detail>.` | — |
| RFS-413 | `The connection was stopped while synchronizing access.` | — |
| RFS-414 | `RotorFS couldn’t prepare the folder for Finder.` | — |
| RFS-415 | `The connection was stopped while mounting.` | — |
| RFS-416 | `RotorFS couldn’t resume this connection. Reconnect to try again.` | — |
| RFS-417 | `The connection was stopped while reconnecting.` | — |
| RFS-418 | `The mounted folder did not ask RotorFS to reconnect it.` | — |
| RFS-419 | `The mounted folder did not say whether it reconnected.` | — |
| RFS-420 | `The mounted folder ended its session instead of reconnecting.` | — |
| RFS-421 | `RotorFS’s background service sent an unexpected reply about this connection.` | — |
| RFS-423 | `The previous session for “<name>” is still ending. Wait a moment, then reconnect.` | — |
| RFS-424 | `“<name>” is still mounted from an earlier session. Eject it in Finder, then connect again.` | — |
| RFS-425 | `The volume did not finish mounting in time.` | — |
| RFS-426 | `“<name>” finished mounting after the connection stopped waiting for it. Eject it in Finder, then connect again.` | — |
| RFS-427 | `RotorFS could not upgrade the connection to “<name>” right now. The folder stays connected as it was.` | — |
| RFS-428 | `“<name>” is not connected right now, so there is no connection to upgrade.` | — |
| RFS-429 | `RotorFS is already upgrading the connection to “<name>”.` | — |
| RFS-430 | `“<name>” is paused. Resume it before upgrading its connection.` | — |
| RFS-431 | `RotorFS cannot upgrade the connection to “<name>” while the folder stays connected. Eject it in Finder, then connect again.` | — |
| RFS-432 | `<Mac> is no longer paired with this Mac, so RotorFS cannot upgrade the connection to “<name>”.` | — |
| RFS-433 | `The connection to “<name>” ended before RotorFS could upgrade it.` | — |

### Reserved report codes

No sentence carries these codes, and their numbers are never given to one: the
catalog generator refuses a table row that reuses a reserved code.

- RFS-108
- RFS-109
- RFS-110
- RFS-111
- RFS-214
- RFS-317
- RFS-318
- RFS-327
- RFS-422

### Report recovery variants

These existing recovery sentences may accompany a code when the operation
requires a different next step (for example, Reconnect rather than Connect).
Only these authored templates and the catalog recoveries can be copied.

| Recovery |
| --- |
| `Check the Thunderbolt links. To change the multi-link setting, eject the folder in Finder, change “Use multiple Thunderbolt links” in Settings → Connections, then connect again.` |
| `Review the folder's status, then reconnect.` |
| `Review the folder's status, then connect again.` |
| `Resolve the Finder integration issue, then connect again.` |
| `Open System Settings, enable RotorFS in File System Extensions, then retry.` |
| `Click Try Again to see the new code, then compare it on both Macs.` |
| `Try choosing the folder again.` |
| `Connect again. RotorFS keeps the saved connection.` |
| `Resolve the service issue, then connect again.` |
| `Open the Mac’s details from its card to review the pairing before reconnecting.` |
| `Review the folder's status before connecting again.` |
| `Confirm the Thunderbolt cable and the code on the other Mac, then try again.` |
| `Wait for RotorFS's background service, then answer the request again from the menu bar.` |
| `Resolve the issue and retry sharing the folder.` |
| `Click Cancel, then choose Change Access… on the folder under This Mac.` |
| `Try creating the identity again.` |
| `Wait for RotorFS to update its status, then confirm this share's current state before retrying.` |
| `Wait for that change to finish, then try again.` |
| `Open the Mac’s details from its card, then try unpairing again.` |
| `Connect this folder again. If a previous volume is still in Finder, eject it first.` |
| `Wait for RotorFS to update its status, then retry.` |
| `Check that the other Mac is awake and connected, then try again.` |
| `Update RotorFS on both Macs and retry.` |
| `Another Mac is using a folder this Mac shares. RotorFS finishes the update when that Mac ejects it.` |

### Report sentences as shown

Some sentences are the background service's own description of a failure:
they name its parts, and end in a detail meant for a log. The table above
keeps them, because they are what is matched and what a report quotes. A
person is shown the sentence below in their place, with its report chip under
it where the surface reports a problem, and the detail stays in the log. A sentence here takes no substitution.

| Code | Shown as |
| --- | --- |
| RFS-320 | `RotorFS’s background service sent an answer the app couldn’t read. Try again.` |
| RFS-322 | `The other Mac isn’t ready on this link yet.` |
| RFS-323 | `The other Mac refused the request.` |
| RFS-324 | `The other Mac closed the connection before it answered.` |
| RFS-325 | `The other Mac sent an answer RotorFS couldn’t read.` |
| RFS-326 | `RotorFS can’t find this pairing request any more. Start pairing again.` |
| RFS-328 | `This Mac’s Thunderbolt Bridge isn’t available.` |
| RFS-329 | `RotorFS couldn’t look for other Macs on the network.` |
| RFS-330 | `RotorFS couldn’t read this Mac’s network settings.` |
| RFS-332 | `The other Mac’s identity isn’t in a form RotorFS can read.` |
| RFS-333 | `This Mac’s RotorFS identity is of a kind RotorFS can’t use.` |
| RFS-334 | `This Mac’s RotorFS identity is damaged.` |
| RFS-335 | `This copy of RotorFS isn’t allowed to reach its identity in the Keychain.` |
| RFS-336 | `RotorFS can’t reach this Mac’s identity in the Keychain.` |
| RFS-338 | `RotorFS can’t use that folder.` |
| RFS-339 | `RotorFS was given a network address it can’t use.` |
| RFS-340 | `That name is already used by another shared folder or connection.` |
| RFS-341 | `RotorFS couldn’t give this folder a network port of its own.` |
| RFS-342 | `RotorFS no longer has a saved item with that name.` |
| RFS-343 | `RotorFS can’t read its saved settings.` |
| RFS-344 | `RotorFS couldn’t save the change.` |
| RFS-345 | `RotorFS can’t tell whether the change was saved.` |
| RFS-346 | `RotorFS couldn’t start listening for other Macs.` |
| RFS-347 | `RotorFS couldn’t start listening for other Macs on this Thunderbolt port.` |
| RFS-348 | `RotorFS turned away a connection from another Mac.` |
| RFS-349 | `RotorFS stopped listening for other Macs.` |
| RFS-350 | `The connection to the other Mac failed.` |
| RFS-351 | `RotorFS couldn’t confirm the other Mac’s identity.` |
| RFS-408 | `This pairing can’t be cancelled any more.` |

## Accessibility identifiers

Every identifier the shipped UI sets, and nothing else.

| Identifier | Element |
| --- | --- |
| `page-switcher` | the Map and Monitoring segmented control in the middle of the window's toolbar |
| `page-map`, `page-monitoring` | its two segments |
| `share-folder-button` | Share Folder… at the trailing edge of the window's toolbar, in both views |
| `map-window` | the Map |
| `this-mac-column` | the left column, This Mac's card |
| `this-mac-card` | This Mac's card |
| `this-mac-headline` | its status dot and headline |
| `this-mac-welcome` | `Welcome to RotorFS` and its sentence, over the checklist on a first run |
| `setup-checklist` | the three setup items, on the card and again in Settings' Status pane |
| `setup-item-background-sharing`, `setup-item-finder-integration`, `setup-item-identity` | one item, in either place |
| `setup-banner` | the banner over the shared folders while a setup item is still missing |
| `notifications-offer` | the card's offer to turn notifications on |
| `report-chip-<code>` | a report code's chip under a sentence, which copies the report; `<code>` is the code, as in `RFS-215` |
| `mac-column` | the right column; once it holds more than one card it carries the segments too |
| `mac-column-placeholder` | the dashed waiting card |
| `mac-column-scan-failure` | why the last Thunderbolt scan could not report |
| `mac-card-<id>` | one Mac's card; `<id>` is the fingerprint, or `trust-<uuid>` |
| `pairing-code-<id>` | the card's code: the line on a card waiting on a pairing, the plate on a Mac found on the cable |
| `connect-mac-<id>` | Pair… on the card of a Mac found on the cable, and on a card whose pairing can be resumed |
| `connect-disabled-reason-<id>` | why that Pair… is disabled, under the button |
| `trust-request-mac-<id>` | Pair… on the card of a Mac asking to pair with this one |
| `connect-all-<id>` | Connect All beside `Folders on <Mac>` |
| `mac-details-button-<id>` | the ⓘ button on a paired Mac's card |
| `folder-row-<trust>-<share>` | one folder on another Mac, both UUIDs lowercased, whatever verb it is offering, on the card and in the menu bar panel |
| `folder-row-menu-<trust>-<share>` | that row's `…` menu button |
| `folder-row-remedy-<trust>-<share>` | `Open System Settings…` under a refused row's attention line |
| `folder-row-forget-<trust>-<share>` | `Forget Connection…` under a dropped row's sentence |
| `share-row-<id>` | one folder this Mac shares, the UUID lowercased, on the card and in the menu bar panel |
| `share-row-menu-<id>` | that row's `…` menu button |
| `link-view` | the single cable between the columns |
| `link-rates` | its two live rates |
| `performance-sparkline` | its last 60 seconds, under the rates |
| `link-segment-<id>` | one card's own segment, once the column holds more than one card; `<id>` is the card's, as in `mac-card-<id>` |
| `link-rates-<id>` | that segment's two live rates |
| `link-lesser` | the line under a link's name that counts the folders running over a lesser link, such as `1 over Wi-Fi`, on the single cable or on a segment |
| `mac-details-popover` | the Mac details popover |
| `mac-details-folders-open` | its folders-open count |
| `mac-details-fingerprints` | its `Fingerprints` disclosure, which holds the two fingerprints and `Copy Pairing ID` |
| `mac-details-remove-trust` | its `Unpair…` button |
| `monitoring-page` | the Monitoring view |
| `monitoring-time-range` | the Time Range menu and its selected value, in Monitoring's toolbar |
| `monitoring-link` | the Activity card's state line |
| `monitoring-range-summary` | the sentence under the chart that totals the selected range, and the notes under it |
| `monitoring-row-<trustID>` | one `By Mac` row, the UUID lowercased |
| `monitoring-sparkline-<trustID>` | that row's selected range |
| `monitoring-shared-row` | the `Shared by two or more Macs` row |
| `sessions-table` | the `Using this Mac’s folders now` table |
| `session-row-<shareID>-<trustID>` | one session's Folder cell, both UUIDs lowercased |
| `sessions-state` | the line the table draws instead of rows |
| `pairing-sheet` | the sheet that pairs with a Mac found on the cable |
| `pairing-code`, `pairing-code-notice` | the code, and why there is none; the decision sheet's code carries `pairing-code` too |
| `pairing-link-line` | which of two or more links the pairing runs over |
| `pairing-progress`, `pairing-waiting`, `pairing-peer-disappeared`, `pairing-error` | its phases |
| `pairing-fingerprints-toggle`, `pairing-fingerprints` | the fingerprints behind their button |
| `pairing-trust`, `pairing-retry` | `Pair` and `Try Again`, its affirmative buttons |
| `trust-request-sheet` | the decision sheet, for a Mac asking to pair with this one |
| `trust-request-message` | what to do with the code |
| `trust-request-refusal` | why `Pair` is withheld |
| `trust-request-fingerprints-toggle`, `trust-request-fingerprints` | its fingerprints behind their button |
| `trust-request-decline`, `trust-request-not-now`, `trust-request-approve` | `Decline`, `Later` and `Pair` |
| `share-folder-sheet` | the Share a Folder sheet |
| `share-folder-choose`, `share-folder-access`, `share-folder-footnote` | its rows, and the footnote in the section's footer |
| `share-folder-share`, `share-folder-retry`, `share-folder-error` | its buttons and failure |
| `menu-bar-extra` | the menu bar panel |
| `menu-notice-reset` | `Reset RotorFS…` under the panel's notice that the configuration cannot be read |
| `menu-pending-trust-<id>` | one Mac asking to pair with this one, by its pairing's UUID, lowercased |
| `menu-trust-request-<id>` | Pair… on that line |
| `menu-mac-<id>` | one Mac's header or row in the panel; `<id>` is the card's, as in `mac-card-<id>` |
| `menu-connect-mac-<id>` | Pair… on a Mac's row in the panel |
| `menu-connect-disabled-reason-<id>` | why that Pair… is disabled, under the button |
| `menu-action-share-folder`, `menu-action-open-window` | Share Folder… and Open RotorFS |
| `menu-settings`, `menu-quit` | its footer |
| `settings-status` | Settings' Status pane |
| `settings-status-headline` | its status dot and headline |

`Reconnect` adds no identifier of its own. It sits where `Connect` sits, on the
row that already has one, and it is found by its label — as `Connect`,
`Use Faster Link` and `Show in Finder` are. Their labels name the folder:
`Connect <folder>`, `Reconnect <folder>`, `Use a faster link for <folder>` and
`Show <folder> in Finder`.

Some identifiers can be on screen twice at once. `setup-checklist` and the
three `setup-item-…` identifiers are drawn by the Map's card and by Settings'
Status pane; the `folder-row-…` and `share-row-…` identifiers are drawn by the
Map's cards and by the menu bar panel; and `report-chip-<code>` is on every
chip that shows that code. A query for one of them has to name the window it
means; scoped to the application it matches whichever is open, or each of
them. `link-lesser` is on every link that draws the line, so a query for it
starts from the `link-view` or `link-segment-<id>` it means.

Rows and cards also carry a combined accessibility label that reads as a
sentence. A folder row is `<name>, from <Mac>, <status>[, mounted at <path>,
<route>][, last known][, eject statement][, available-again line][,
availability note][, faster-link line][, more-links line][, attention]`; the
path is the full one the drawn line abbreviates. A row this Mac shares is
`<name>, shared by this Mac, <state>, <access>[, <failure>][, <who is using
it>][, <error>]`. This Mac's card is `<Mac>, this Mac, <headline>[, <n> folders
shared]`, the count once the card lists folders instead of the checklist, and
a setup item is `<item>, <what it is for> <detail>` until it is done and
`<item>, <detail>` after. A Mac's card is `<Mac>, <state>[, <n> folders][,
pairing code <code>]`: the state is `Paired` or `Not connected` on a paired
card, the pending line on a card waiting on a pairing, and `On the cable, not
paired yet` on a Mac just found; only a paired card counts its folders; and the
code, spelled out, ends the label of a found or pending card where the Mac has
one. A paired card draws no code and speaks none: the code is read where it is
drawn, in the details popover. A report chip is
`Copy report <code>`.

A link is `<label>[, <lesser-link line>], reading <rate>, writing <rate>`
while bytes move, and `<label>[, <lesser-link line>][, <second line>]`
otherwise, where the label is the drawn one with the middle dot spoken as a
comma (`Thunderbolt, 2 links`). A segment puts its Mac in front,
`<Mac>, <label>, …`, since a segment names its Mac by the card it is drawn
beside and nothing in the label would say so aloud. The single link keeps the
label without a Mac in front of it.

In the menu bar panel a paired Mac's header is `<Mac>, <route>[, reading
<rate>, writing <rate>]` while the Mac is online, the rates only while bytes
move, and `<Mac>, <state line>` while it is not. A Mac found on the cable, or
waiting on a pairing, reads as its card does, and a Mac asking to pair is
`<Mac> wants to pair with this Mac, pairing code <code>`.

A Monitoring `By Mac` row is `<Mac>, <route>, reading <rate>, writing <rate>,
read <bytes> and written <bytes> in the last minute` (`the last <n> minutes`,
`the last hour`, following the Time Range, as the sentence under the chart
does), where the route is `Not connected` while none reaches the Mac. It
carries the `Reading` and `Writing` prefixes the rates speak under the link,
and the range the sparkline and the bytes column draw. While the selected
range's history loads, the bytes column shows `—` and the label ends at
`writing <rate>`. The shared row is `<folders>, serving <n> Macs, reading
<rate>, writing <rate>`. A session row is a table row with no label of its
own: VoiceOver reads its four cells, Folder, Mac, Access and Link.

## Source map

| File | What it holds |
| --- | --- |
| `App/RotorFSApp.swift` | the scenes — menu bar extra, Settings, the RotorFS window with its default size and roles — the app delegate, the activation policy, the Quit notice it raises, a folder dropped on the Dock icon, the menus — About, File's `Share Folder…`, the Folder and Mac menus, View's views and time range, the Window menu's `RotorFS` item, the Help menu's two items and their addresses (`RotorFSHelpLink`), Cmd-Q — the install-location alert, and the menu bar label, which draws the item's glyph and holds the window a launch asked for |
| `App/RotorFSLaunchLifecycle.swift` | launch mode, the window request a manual launch, a Dock click and a pairing request all make, the Quit notice's rule and words (`RotorFSQuitNotice`), and `RotorFSAppPresence`, the pure rule the activation policy reads, under which Minimize and Hide keep the Dock icon |
| `App/UI/RotorFSWindowView.swift` | the shell: the two views (`RotorFSWindowPage`), the toolbar's switcher, the window title that follows it, the View menu's view and time-range items and the focused value they set, the Folder and Mac menus' items (`RotorFSMapCommands`), the drop of a folder on the window, the performance observation held for the window's life, whether the window is on screen, the Share Folder… toolbar item each view declares last in its own toolbar, every sheet and alert the window presents, the frame the window remembers, and the tag each scene's root view puts on its window, which tells RotorFS's windows from the menu bar's |
| `App/UI/RotorFSMapView.swift` | the Map: one drawing of This Mac's card, the link and the other Macs' cards, centred while it fits and scrolling as one page, the click beside the cards that clears the selection, and the refresh indicator |
| `App/UI/RotorFSMonitoringView.swift` | the Monitoring view: the time range menu in its toolbar, the Activity card — its gauges and its chart with the value axis and the pointer readout — the `By Mac` card with the shared row in it, and the sessions card with its table and its states |
| `App/UI/RotorFSThisMacCard.swift` | This Mac's column and card, the welcome, the checklist with each item's purpose and the headline that sums it up — both shared with Settings' Status pane — its remedies, the remedy button shared with the folder row, the approval banner, and the offer to turn notifications on |
| `App/UI/RotorFSMacCard.swift` | one Mac's card — its header and subtitle, `Connect All`, the pairing code plate and `Pair…`, the ring after pairing — the Mac column, and the waiting placeholder |
| `App/UI/RotorFSRows.swift` | the palette — the accent and Finder's folder color; the surfaces are the system's — the card chrome with its hairline, the card caption, the selection's ground and traits, the arrival transition, a Mac's picture and its symbol tile, the folder row with its checkmark after Connect, the share row with who is using it, the destructive-confirmation alert, and `RotorFSDateText`, the short date and last-seen wording the card and the popover share |
| `App/UI/RotorFSLinkView.swift` | the link's state, the cable and its highlight (`RotorFSLinkFlow` and its basis, the settled `shownFlow`), the node with its glyph and its breath, the rate figures (`RotorFSRateFigure`) and `RotorFSRatePair`, which Monitoring draws too, whether the window is on screen as the environment carries it, and the segment-per-card column with its spine |
| `App/UI/RotorFSPairingSheet.swift` | the pairing sheet with its waiting phase, the decision sheet drawn from it, the two Macs joined by the cable, and the pairing code text |
| `App/UI/RotorFSShareFolderSheet.swift` | the Share a Folder sheet |
| `App/UI/RotorFSMacDetailsPopover.swift` | the Mac details popover, with its `Fingerprints` disclosure |
| `App/UI/RotorFSMenuBarView.swift` | the menu bar extra, the menu bar item's glyph and its badge, the pairing request line, the height measurement, the action rows and footer buttons that light under the pointer, and the headers and placeholders |
| `App/UI/RotorFSPerformanceView.swift` | the display state's dot and name, the Monitoring state line (`linkTitle(named:)`), the history geometry the Monitoring chart plots from, the link's colors (`RotorFSLinkColors`) and the environment value that hands them out, and the sparkline |
| `Shared/RotorFSPerformanceModel.swift` | the shared performance reducer and app-side presentation model, and the three-significant-digit number format (`threeDigits`); the Agent owns sampling, per-Mac attribution and retained history, while the app polls its projections |
| `App/UI/RotorFSAppSettingsView.swift` | Settings' General, Connections and Advanced panes, store-free, their footers, and the menu bar's Settings item |
| `App/UI/RotorFSSettingsContent.swift` | the Settings window's four tabs, the Status pane, and the one place the store reaches Settings |
| `App/UI/RotorFSActionErrorView.swift` | one failed action as the sheets report it |
| `App/UI/RotorFSFingerprintText.swift` | the fingerprint grid and its row |
| `App/UI/RotorFSCopyableValue.swift` | the pasteboard, the copy button, a value that copies its canonical form, the report text with its chip (`RotorFSReportText`, `RotorFSReportChip`), `Copy Report` for menus and alerts, and the attention line |
| `App/UI/RotorFSUIModels.swift` | the whole presentation model, on Foundation and UniformTypeIdentifiers alone: the Mac family a model code names, cards, rows, the checklist and its items' purposes, the sheet states, the alert states, `RotorFSMacRoute` — the link a Mac is named under, the folders it carries and the lesser-link line — who is using a share, the shared-folder row, the sessions table, `RotorFSActivityTitle`, the rule Monitoring names its link by, and every sentence they carry |
| `App/UI/RotorFSUIStore.swift` | the `@MainActor @Observable` truth for inventory and actions: polling, the mount observer, the modal predicate, the selection and the Folder and Mac menus' commands (`RotorFSMapCommand`), the pending pairing requests and the badge they decide, the two answers to them, the Map it asks the App for when a request arrives with no window, and every verb the surfaces call — Connect and Reconnect share one per-row task key, so a row can never have both in flight (`RotorFSPerformanceModel` is the second observable source, for the link, the sparkline and Monitoring) |
| `Shared/RotorFSReportCode.swift` | the report codes as shown: a sentence's code, the authored sentence that stands in for a service's own, the interruption sentences, and the report line a chip copies |
| `App/AppIcon.icon` | the app icon, built into both the app and the Agent |
| `App/Assets.xcassets` | the template menu bar glyph, in the app alone |
| `Agent/RotorFSTrustNotificationPublisher.swift` | the notification descriptors, the preference gate, the request the user's own press starts, the authorization macOS last reported — a request records the answer it was given before it completes, so the reply carries it — the record of the app's own polls that decides whether an arriving pairing request is announced by a banner, left to the app, or held until the app stops polling, and the removal that takes a banner back once its request has been answered or has gone, with the bounded record of endings that lets a publication still in flight take its own banner back |

## Verification

`script/test.sh` runs four suites over this design.

`Tests/RotorFSUITests.swift` compiles `App/UI/RotorFSUIModels.swift` with four
Shared files (the app's and peer control's wire contracts, the report code and its
generated catalog) and nothing else — the presentation model needs only
Foundation and UniformTypeIdentifiers, so it builds without AppKit, SwiftUI or
the store — and checks the model's rules and vocabulary directly. The Mac
families resolve through the types the host's macOS declares for each model
code.

`Tests/RotorFSAppLifecycleTests.swift` compiles `App/RotorFSLaunchLifecycle.swift`,
the presentation model and the Settings switch panes over the Service layer. It
checks launch mode, including the login marker in the open event; the window
request that a manual launch, a reopen, and a pairing request arriving with no
window open each make (`handleTrustRequest`); the activation policy's `resolve`,
under which an open window makes RotorFS regular, Hide and Minimize keep the
Dock icon, closing the last window leaves RotorFS in the menu bar, and the Dock
icon stays while the menu bar item is off; the installation fence and the login
item's registration changes; the Notifications preference; and the Quit notice
(`checkQuitNotice`), which is due once, for RotorFS's own Quit with something
still shared or open, never for a quit another process asks for, and is marked
shown once answered. That Settings' General, Connections and
Advanced panes build with no store in the binary is proved by the binary
compiling, which is what their being store-free is worth. Their drawing is
proved by the off-screen hosts in the view suite, since `ImageRenderer` reports
an image for a grouped `Form` whether or not it drew.

`Tests/RotorFSPerformanceViewTests.swift` compiles `App/UI/RotorFSPerformanceView.swift`
with the performance model and covers the history geometry the Monitoring chart
and the sparklines share — runs, gaps, epochs and lone markers, the time axis,
the pointer readout and its pin, and the peak — the sparkline's own drawing
numbers, an empty history drawn as the baseline alone, the Monitoring state
line, a Mac's minute totals, and the accessibility series, which break where
the chart breaks.

`Tests/RotorFSUIViewTests.swift` compiles every file in `App/UI` with the
Service layer and does four things:

1. **Store and model behavior.** The Connect gate, the pairing sheet's rules,
   pairing requests and the window they ask for, one modal flow at a time, the
   catalog refresh's throttle and fairness, the share retry, pairing authority,
   the Folder and Mac menus acting on the selection, `Pair…` among them, on a
   Mac found, asking, or resumable (`testMenusActOnTheSelection`), a dropped
   folder from Finder, the first five minutes — the welcome shown until this
   Mac has paired, each setup item's purpose, `Paired just now` and Connect All
   (`testFirstFiveMinutes`) — the cable's highlight, which runs only on a
   serving or opening basis and settles before it changes, and three
   significant digits across a unit's edge (`testTheLinkIsTheMapsCentre`), the
   gauges' peaks, asking macOS about
   notifications, the configuration reset, and the presentation of each
   inventory state.
2. **Off-screen renders.** A surface is hosted in an off-screen `NSHostingView`
   and captured, and the check is that it resolves to structured drawing rather
   than a blank or uniform bitmap. States nothing compares are laid out instead
   — every body evaluated at the width the surface takes — and captures taken
   only for design review are written under `ROTORFS_UI_CAPTURE_DIR` when that
   is set and otherwise only laid out.
   Captured and checked on every run with graphic access: the Map online and
   offline at 920 by 640, the Map with fourteen shares and with three Macs at
   the 920 by 600 minimum, the discovered Mac's card with its pairing code and
   without one, the window over the Map, and Monitoring on its own; each of
   these in both appearances. Captured once each: the two live segments beside
   their cards, the link's node at rest and held, the pairing sheet with one
   cable and with two, the decision sheet's refusal, Share a Folder's failure,
   the Mac details popover with and without its line about an unused cable or
   a wired link, the menu bar extra's request row under a long name, folder
   rows in their states, Settings' Notifications footer under each answer
   macOS can give, the Status pane over failed, waiting and still-being-read
   items, and Monitoring's sessions card while its session truth is stale.
   For review, in both appearances: the single-Mac Map with its large rates and
   its minute (`map-single-live-dark`, `map-single-live-light`), the first-run
   Map, its welcome, a Mac found on the cable, a paired Mac with Connect All,
   the pairing sheet waiting for the other Mac (`trust-waiting-…`), the
   decision sheet (`trust-request-…`), the menu bar extra with a paired Mac
   live and with a Mac asking to pair, the menu bar item's badge, Settings'
   General, Connections and Advanced panes, and the window over Monitoring.
   The two-Mac Maps, the menu bar extra's other eight states, ten in all, and
   Monitoring's sessions table and no-share page are captured for
   review in one appearance.
   Some captures are measured rather than merely counted. The Map and
   Monitoring each paint their own ground at full alpha, and a card is sampled
   against it in each appearance, which is how a card is proven to stand off
   its ground as a grouped form's section does — darker in light, lighter in
   dark — and an offline card proven to keep its fill. The dark ground is
   measured against the light one on the Map, on Monitoring and in the window,
   since every other measurement compares a capture with itself and would pass
   on two captures of the same appearance. The cable is read 20 pt from each
   end of an idle paired link, which is how it is proven to run from the app's
   cyan at This Mac to its violet at the other Mac rather than wear the
   accent. Each of the link's colors (`RotorFSLinkColors`) has its own value
   in light, in dark and under Increase Contrast in both, stands 3 to 1 off the
   page under each, and a view drawn under each of the four appearances draws
   its own. Kept on screen and read again and again, the cable's highlight
   travels away from This Mac while it serves a read and towards it while it
   reads, and the node's ring breathes while its Mac moves bytes, stands at its
   wide end under Reduce Motion, and stops when the motion changes under it.
   This Mac's card starts low on a Map that fits the window and near the top
   of one that does not, which is how the Map is proven to sit in the middle
   until it scrolls.
   Some layouts are measured too. The Map with fourteen shares, and the Map
   with three Macs, ask for more than 600 pt at 920 pt wide and still take
   less, which is how the Map is proven to scroll as one page, segments with
   their cards; This Mac's column is its card and no scroller of its own. A
   segment and its card take the 520 pt the link and the Mac column take
   apart, and a further segment draws everything past its elbow where the
   first one does, so every bolt sits on one line. The single link is taller
   than a segment by at least its minute, since a segment draws its two rates
   alone. A paired Mac's card off the cable lays out no taller than the same
   card whose subtitle is the state word alone, which is how its state line and
   the time on it are proven to be one line, and the line itself is measured
   against the column the header gives it. The widest pairing code fits the
   card at the pairing sheet's size, a Mac row's totals fit Monitoring's
   column, Settings' panes each fit a small screen without scrolling, and the
   window, hosted for real, stops at the page's 920 pt and holds no sidebar.
   A capture cannot show the scroll, since the bar's soft edge is the window's
   to draw and off screen a card cut by the bar looks the same as one spilling
   past it. Where a surface reports a problem, the text Vision reads off its
   capture holds the sentence whole and the report code as its chip, or, on a
   folder row, the sentence without the code.
   **The limits are real.** These are renders at the default text size. They do
   not cover large Dynamic Type, and Increase Contrast only for the link's
   colors; and they do not compare against a reference image, so they catch a
   view that fails to draw, a layout that outgrows what it is measured
   against, and a surface that inverts against its ground — not a visual
   regression. Every render check skips when the session has no graphic
   access, which is every run over SSH, and the text checks skip on a virtual
   Mac, where Vision cannot read.
3. **Source contracts.** Literal pins over the App sources, read without their
   whitespace, for the facts a compiler cannot check and no capture can see:
   that nothing on the decision sheet is the default and Later is its cancel;
   that the destructive confirmation and the Reset RotorFS alert have no
   default button; that Settings and the RotorFS window tag their windows, and
   the RotorFS window alone goes full screen; that the View menu lists the two
   pages ahead of Enter Full Screen, the Window menu opens the RotorFS window
   and Help opens the guide; that the shell presents the window's sheets and
   alerts, so no page or card carries one; that Forget Connection… sits under
   a folder row's words; that a share's switch asks first while the share is in
   use; that the App launches as an ordinary app and declares no accent of its
   own; and that every step a verb can fail at has a title. A renamed or
   deleted pinned file fails the suite in the same commit as the rename.
   `script/test.sh` pins the App's own hookups the same way, among them that
   nothing asks for notification authorization at launch and that the link's
   motion holds under Reduce Motion and while the window is not on screen.
4. **Symbols.** Every SF Symbol the App names is resolved through
   `NSImage(systemSymbolName:)` and has to exist. The names come from both of
   the places the App writes them: the literals at its call sites, gathered by
   walking each call from its argument label to the parenthesis that closes it,
   so a name on the far arm of a ternary counts too; and the vocabularies the
   model chooses from, which never reach a call site — the link node's glyph, a
   pairing state's shield, a setup row's mark, a Mac's hardware family, and the
   menu bar's badge. A name the system does not know draws nothing and says
   nothing about it: `questionmark.shield`, the obvious name for a pairing the
   app cannot read, would stand in the App as a blank where a shield is meant
   to be. This check needs no graphic access and runs on every run.

## Design canvas

The artboards are PNG renders in `docs/design/renders/`, one per board. Each
render comes from an HTML source in `docs/design/`, one `.dc.html` per board,
laid out by `canvas.json`. `gen_screens.py` writes the sources and
`canvas.json`, and `render.sh` renders every artboard `canvas.json` lists
through WebKit (`render.swift`) at twice its size. Run both after any change,
so the sources and the renders stay in step:

```sh
cd docs/design && python3 gen_screens.py && ./render.sh
```

Everything the artboards show about a Mac is illustrative: the names, folders,
dates, pairing codes, rates and byte counts are made-up fixtures chosen to show
each state, not a record of real Macs or a measurement. The Mac pictures are
stand-ins; the app draws the pictures macOS supplies.

`gen_screens.py` holds one palette in two columns, dark and light, and builds
every board from the same pieces — the toolbar with its switcher, a card, a
row, the cable, the node, the figures — so every board draws a card, a row or
the cable the same way. `Main` and `MapLight` are the same call under the two
palettes. The cable, the node, the spine and the two series are drawn in the
link's own colors, the dark and light values of [the link's
colors](#link-colors); the boards draw no Increase Contrast variant. The highlight
travels and the node breathes by CSS keyframes, each board's own, and both stop
under Reduce Motion.

| Artboard | Screen | Source |
| --- | --- | --- |
| ![Main](design/renders/Main.png) | The Map with one paired Mac moving bytes: This Mac's card with two shared folders and who is using them, the single link on two Thunderbolt cables with its large rates and its last 60 seconds, and the other Mac's card with a folder open and one to connect | `Main.dc.html` |
| ![MapLight](design/renders/MapLight.png) | The same Map in the light appearance | `MapLight.dc.html` |
| ![MapThree](design/renders/MapThree.png) | A Mac that serves three others: a segment per card with its own link name and smaller rates, the spine joining them, and no history on the Map | `MapThree.dc.html` |
| ![Monitoring](design/renders/Monitoring.png) | Monitoring: the two gauges, each against its own peak, beside the chart, the totals sentence, `By Mac`, and the sessions table under `Using this Mac’s folders now` | `Monitoring.dc.html` |
| ![NewMac](design/renders/NewMac.png) | A Mac found on the cable: the dashed card, its sentence, the code on its plate and `Pair…` the width of the card, with the dashed grey link | `NewMac.dc.html` |
| ![Paired](design/renders/Paired.png) | Just paired: the solid cable, the card's ring, `Paired just now`, and `Connect All` beside `Folders on MacBook Pro` | `Paired.dc.html` |
| ![Icon](design/renders/Icon.png) | The app icon, drawn from `App/AppIcon.icon` itself: a glass porthole whose rim is the rotor, with the Thunderbolt bolt inside | `Icon.dc.html` |

A window artboard is 900 pt wide, a little under the window's 920 pt minimum,
and as tall as its board needs: 520 pt for the Maps with one Mac, 580 pt for
three, 730 pt for Monitoring. The boards draw the toolbar 52 pt tall with the
switcher in its middle and `Share Folder…` at its trailing edge, and
Monitoring's time range before it, as the shipped toolbar does; there is no
drawn title. The window's other surfaces — the sheets, the popover, the menu
bar extra, Settings — have no board: the view tests' off-screen captures show
them as they ship (see [Verification](#verification)).

An artboard is held to the shipped app where it can be: its strings are the
app's, and no board prints a number the Agent cannot measure. The single
link's history is drawn in its 208 by 66 band.
