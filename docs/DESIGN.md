# RotorFS app design

This document defines the visual and interaction design of the RotorFS macOS
app as it ships. It covers the window and its two views — the Connections view and
Monitoring — their cards, rows, sheets, alerts and popovers, the menu bar
extra, the menus, the app shell, notifications, and Settings. Every string,
size and identifier below is taken from the source files named under
[Source map](#source-map).

The app targets macOS 27 and uses SwiftUI throughout. Custom drawing is limited
to the stage of the Connections view, which RealityKit renders, the sparkline, and the
Monitoring gauges and chart. The two views take the read and write colors from
one place, `RotorFSLinkColors`, so a tint has one home and the two views cannot
drift apart.

## Overview

RotorFS has one main window beside the Settings window (⌘,) and the menu bar
extra. The window has two views, switched by a segmented control in the middle
of its toolbar and by View › Connections (⌘1) and View › Monitoring (⌘2). The
Connections view is the window's home: a stage that draws this Mac and every
other Mac in three dimensions, with the cables between their ports, and a
sidebar that holds the work of this Mac. The folders on another Mac are the rows
of the panel a click on that Mac opens on the stage, so there is no separate
page for connections and none for pairing; the line under the name of each Mac
says how it is reached. Monitoring is
the link's activity: the aggregate, the split per Mac, and the sessions. The
toolbar carries `Share Folder…` on both views, and on Monitoring the time range
before it.

The menu bar extra is the same inventory in a 340 pt column, grouped per Mac.
It is the app's resident surface: the window can be closed and sharing
continues.

Nothing about the app is arranged by category. The two views draw the same
computers and the same folders: the Connections view is where they are acted on, and
Monitoring is what they are doing. There is no wizard and no first-run flow of
its own: a Mac that has just been installed opens in the Connections view, with a
welcome over the setup checklist at the top of the sidebar and a dashed
invitation under `Other computers`.

## Design principles

1. **One Mac, one card.** A card is keyed by the identity fingerprint of the Mac,
   so the same Mac keeps the same card whether it is reached through a pairing
   record, a discovery row, or a saved connection under a revoked epoch. Two
   revoked epochs of one Mac do not make two cards.
2. **A connection is Connected or Not Connected, never a switch.** The app
   and the Agent mount a volume but never unmount one, so a folder row's
   trailing control is a verb such as Connect, Reconnect or Show in Finder,
   never a switch.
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
5. **The app stays brief about itself.** Outside Settings, surfaces carry at
   most one footer sentence, and only where the behavior is not otherwise
   visible; longer explanations are `.help()` tooltips or are removed. The
   first-run welcome and the setup items' purposes withdraw once they are
   done. In Settings, related switches share grouped cards, with a few short
   description sentences inline under each switch's title; only Connections'
   Thunderbolt ports card uses a section-wide footer, because one explanation
   covers every port row.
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
9. **Motion is optional and slow.** The camera's glide to a Mac and back, a
   panel sliding in, rows that fade in and out, the ring after pairing and the
   checkmark after Connect all stop under Reduce Motion, and the stage draws
   nothing while the window is not on screen. Nothing travels along a cable: a
   busy one steps brighter, at most once a second. None is the only sign of
   anything: the words and figures say it too, and nothing waits for an
   animation.

System containers are used where the platform supplies one: alerts,
sheets, popovers, context menus, the window's toolbar and its segmented
switcher, Settings' tabs, Monitoring's sessions table, and grouped `Form`s —
the Share a Folder sheet and Settings' panes. The stage of the Connections view and
the panels docked on it are custom drawing, defined here.

## The window

`RotorFSWindowView` is the shell: the selected view, the toolbar's switcher,
and every sheet and alert the app raises. There is no source list: two views do
not need one. The sidebar of the Connections view shows this Mac, not a list of views.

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
confirmations belong to the shell and not to the Connections view, so a pairing
request that arrives while the reader is on Monitoring is asked there. One flow
at a time, in [One window, one flow](#one-window-one-flow).

The performance model is observed for the window's life rather than the
Connections view's. The one-second poll therefore runs while Monitoring's
history is on screen, and the minute is one continuous run across a switch
between the two rather than a run that splits wherever the reader changed view.

**The switcher.** `Connections` and `Monitoring` as a segmented `Picker` in the
toolbar's principal place, where the guidelines allow a segmented control to
switch views. The two segments are equal, 98 pt each, so the longer word sets
them. Its tooltip is `Switch between Connections and Monitoring` and VoiceOver calls it
`View`. The View menu lists the same two views first, with ⌘1 and ⌘2 and a
checkmark on the one in front; the menu and the switcher read and set the key
window's own selection through a focused scene value, so they never disagree,
and a hidden toolbar still leaves both views a shortcut away. With no RotorFS
window key the two items are disabled. Switching views clears the
[selection](#selection-and-the-folder-and-mac-menus).

The window reopens on the view it was left on, as Settings reopens on its
pane: the view is saved as `RotorFSWindowPage` whenever it changes, and a first
launch opens in the Connections view.

**The toolbar** carries `Share Folder…` on both views, at its trailing edge:
`RotorFSShareFolderToolbarItem`, a `.primaryAction` item running the command
⌘N runs. Its title shows beside the `plus` glyph (`.labelStyle(.titleAndIcon)`),
because a plus alone says add, not what. The toolbar's glass fits an item
closely, so the button's label takes 4 pt a side, as Monitoring's range menu
does. The button is live once the service is reachable and the identity of this Mac
exists and the window is not already asking something else; disabled, it
carries the reason as its tooltip, except while the service itself is away,
which the Background sharing item on the This Mac card already says. Each view
declares it last in its own `.toolbar`, so a control that belongs to the view alone sits
before it; declared once on the shell, SwiftUI would put it first. The one such
control is Monitoring's time range, which is also View › Time Range: every
toolbar item is a menu command as well.

**Size and frame.** The scene's default size is 920 by 692 points (640 pt of
page under the 52 pt toolbar), and its minimum is 920 by 600 pt of page, with
`.windowResizability(.contentMinSize)`. The 920 is the 280 pt sidebar of the
Connections view with its margins and a stage with room for a docked panel and the Mac
it opens beside it. There
is no narrow layout. The window remembers its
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
the behavior the SwiftUI update gives it then. Settings keeps what SwiftUI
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
belongs to the This Mac card, in the checklist; a second notice row over the
stage would say it twice.

### Connections view

The Connections view has two places for the two things RotorFS does. The sidebar holds
the work of this Mac: its setup, the folders it shares and its ports. The stage
is where other computers are reached: a Mac is opened by pointing at it, the camera
turns to it, and its panel docks over the stage. `RotorFSPortsView` reads the
store and hands `PortsPageView` what to draw: the stage, across the whole page,
and the 280 pt sidebar floating over its trailing edge, 12 pt in from the
page's edges on the panel's glass with 14 pt corners. The camera frames the
stage in what the sidebar leaves; a Mac moved under the sidebar shows through
it, except under Reduce Transparency or Increase Contrast, where its glass is
opaque, and no name shows from under it. Nothing on the stage is the only way
to do anything: the sidebar reaches every Mac and port with plain controls, and
the panel holds every verb.

**The sidebar** (`RotorFSPortsSidebar`) scrolls on its own, 16 pt in from its
sides and top and 20 pt from its foot, with 20 pt between its three parts:

- The This Mac card, without card chrome: the header, the welcome and the setup
  checklist until setup is done, the folders this Mac shares with their
  switches and menus after that, and the notifications offer
  ([This Mac](#this-mac)).
- `Ports`: a row per Thunderbolt port of this Mac, with its name, one caption
  line in the words of [A port's panel](#a-ports-panel), and, for a port the
  registry lists, its switch, which is the one Settings has and the Agent
  reads at its next poll. The name and the line are one button that opens the
  port's panel on the stage, as Return does while the row has focus; its
  VoiceOver hint is `Shows the port on the stage.` The switch is a control of
  its own, so a press on the row never turns the port off.
- `Other computers`: a row per other Mac on the stage, with its name (secondary
  while it is away), the line its label on the stage says, and its rate while
  it moves bytes. A click, Return or Space opens the panel for the Mac, as a click
  on the Mac does; Up and Down Arrow move along the list and stop at its ends.
  To VoiceOver the row is one button that reads as the label of the Mac does, and
  is selected while its panel is open. While there is no other Mac,
  [the waiting card](#the-waiting-card) stands here instead.

The row whose panel is open wears the selection's ground.

**The stage** draws this Mac and every Mac the store lists, cabled between
their real receptacles ([The stage](#the-stage)). Over each Mac its label is a
button: the name in semibold Caption (secondary while the Mac is away), `This
Mac` beside the name of this Mac, and under it in secondary Caption 2 the line
the Connections view says of that Mac (`PortsMacState.line`), led by the
network's symbol for a Mac the network reaches, then its read and write rates
while it moves bytes. The label stands on top of the Mac as it is seen from
wherever the camera is, or beside its leading edge for a Mac another stands on.
Where the camera puts two labels in one place, one is drawn there: the label of
the open Mac, then the one
the arrow keys are on, then the label of the nearer Mac. The other fades out
over 0.15 s until the camera moves them apart; its Mac stays in Other computers
and on the arrow keys. A label the docked panel would cover fades out the same way, so
none shows from under the panel. Its tooltip is
`Open <Mac>`, and `Show the ports on this Mac` on this Mac.

**Opening a Mac.** A click on another Mac, or on its label or its Other computers
row, glides the camera for 0.4 s to that Mac, from above and three quarters on
to the face its cables plug into, and centres it in the part of the stage the
panel and the sidebar leave. The other computers are drawn whole, inside the window
and clear of the sidebar, with room above each for its name: the camera first
moves up or down as little as that takes, keeping the opened Mac in the window,
and then stands back as far as it must, within the zoom's range. Of the two
three-quarter views, it takes the one that keeps the Mac nearer, or of two
alike, the one nearer where it was. Its panel docks at the stage's
top-leading corner, sliding in from the leading edge. Escape, the panel's ×, or a click on the empty floor
closes it, and the camera glides back to where it was before the first Mac
opened; opening another Mac from an open one glides on from there. A click on a
receptacle, or on a port's row, docks the port's panel in the same place and
turns the camera to the face the port is on; it never turns the port's switch,
so a stray click while turning the stage cannot downgrade a folder's
connection. A click on this Mac centres it, seen from the side its cables
leave, with no panel. Opening this Mac with Return or Space also moves
keyboard focus to its first port in the sidebar. A resize keeps an open Mac
in the middle of what the panel and the sidebar leave, seen from the same
side. Under Reduce Motion the camera cuts
instead of gliding, and the panel appears in place.

**The panel** (`PortsPanel`) is 320 pt wide, and 272 pt while what the
sidebar leaves of the stage is narrower than 720 pt, as it is in a window
under 1,024 pt wide, so the Mac it opens keeps room beside it. It sits 12 pt in from the stage's edges on clear Liquid Glass
(`portsGlass`), which lets the computers behind it show through and draws its own
edge and depth, with 14 pt corners. Under Reduce Transparency or Increase
Contrast it is on regular glass, which turns opaque: clear glass turns a mid
grey there in the light appearance, where dark text cannot be read. It stops
44 pt above the stage's foot, clear of the legend and the buttons;
what it holds scrolls inside it. Its header is the name of the Mac in Headline,
under it the same line as its label in secondary Subheadline and its rates
while it moves bytes, and a 22 pt × at the trailing edge (tooltip and label
`Close`). Under the header is the card for the Mac, without its own header or chrome:
its folders and their verbs, `Connect All`, the footer, the pairing code and
`Pair…` for a Mac not paired, and `Details…` for a paired one
([A paired Mac](#a-paired-mac)). A port's panel holds the port's state
instead ([A port's panel](#a-ports-panel)).

**Moving the stage.** A drag turns the stage about its middle. A drag with the
secondary button — two fingers pressed on a trackpad, or a mouse's right
button — or a Shift-drag moves the stage across the view with the pointer,
until its middle reaches the view's edge, and the stage then turns and zooms
about the place it was moved to; Shift can be pressed or let go during a drag.
The scroll wheel over the stage zooms; over the sidebar or the panel it
scrolls them. Opening a Mac brings it to the middle of what its panel and the
sidebar leave, and closing it puts the stage back where it was. The stage's
bottom-trailing corner, beside the sidebar, holds two small round buttons: Fit
(`arrow.up.left.and.arrow.down.right`, tooltip `Fit all computers`, or `Fit the
open Mac` while one is open), which frames the whole stage again in the
middle, or the open Mac, in 0.6 s; and, while two or more desktop computers are on
the stage, the **Stack Desktop Computers** toggle (`square.stack.3d.up`, tooltip
`Stack desktop computers`), saved as `RotorFSPortsStacksDesktops`. The View menu
lists both after the views: `Fit All Computers`, or `Fit the Open Mac` while one is
open, and `Stack Desktop Computers`, each enabled only while the Connections view is in
front. Fit has no key of its own: ⌘0 is the Window menu's. The bottom-leading
corner holds the legend, which names only the line styles drawn now: `Carrying
folders`, `Off for RotorFS`, `Not paired`, `Reconnecting`, `Network`. The
top-trailing corner, beside the sidebar, holds a mini progress indicator
labeled `Refreshing` while a refresh is in flight; the panel owns the
top-leading one.

**Keyboard and VoiceOver.** The stage takes keyboard focus. Left and Right
Arrow move from Mac to Mac in the order the stage shows them, left to right and
round again, with a 2 pt accent ring on the label of that Mac; with the panel
of another Mac open, the next Mac opens in its place. Option-Left and Option-Right Arrow
turn the stage by 22.5°. Return or Space opens the Mac the arrows are on, and
Escape closes the panel and leaves the arrows on its Mac. The labels take no
focus of their own, so Tab does not walk every Mac on the stage. To VoiceOver
the stage is one container, `Mac computers, in three dimensions`, with the hint
`Left and Right Arrow move between computers. Return opens one.` Each label in it is
a button read as `<Mac>[, this Mac], <line>[, reading <rate>, writing <rate>]`,
the line's middle dots spoken as commas (`PortsStageMetrics.spokenLabel`),
with the hint `Opens its folders.`, or `Turns the stage to the ports on this Mac.`
The legend is hidden from it: the labels say what each line says. The
sidebar's rows are the path that never needs the stage.

**What the stage says of the window.** While the background service is
unavailable the stage keeps the last layout under the page's ground at 0.55,
and the sidebar's checklist says why. While a setup item is not done this Mac
reads `Setting up` and stands faint. The rate of a Mac and the brightness of its
cables are its own, from `ratesByTrust`, and appear only while it moves bytes; traffic
no single Mac owns lights nothing on the stage and stays in Monitoring's
aggregate.

**Size.** At the window's 920 by 600 pt minimum the sidebar and its margins
leave 616 pt of the stage, and the panel takes 272 pt of it; every row
of the sidebar and the panel stays reachable by its own scroll. Nothing stands
in a bar at the bottom of the window. The one toolbar item of the Connections view is
the window's [`Share Folder…`](#the-window).

**The line under the name of a Mac** is what the Connections view says of the
Mac, the same on its label, its Other computers row and its panel:

| The Mac | Line |
| --- | --- |
| Paired and reached | its link, then its folders: `1 folder needs attention` or `<n> folders need attention`; else, with none open and a volume still in Finder that nothing serves or can resume (`foldersToEject`), `1 folder to eject` or `<n> folders to eject`; else `No folders shared` once its catalog has been read and lists none, `No folders open`, `1 folder open`, `<n> folders open` or `<open> of <n> folders open`; `Paired` where there is nothing to say — as in `Thunderbolt · 2 of 3 folders open` |
| Paired, a folder resuming | the folder row's own words: `Reconnecting…` or `Upgrading the connection…` |
| Paired, nothing reaches it | `Not connected · Last seen 9:14 AM`, then `yesterday at 9:14 AM`, then the full date; `Not connected` where no time is known |
| On the cable, not paired | `On the cable, not paired`; `No longer on the cable` once it has left |
| A pairing under way | the pending line of [A pairing in progress](#a-pairing-in-progress) |
| This Mac | nothing once setup is done; `Setting up` before |

The link is the route the open folders of the Mac travel, and with none open the
cable while one carries folders, else the network that reaches it: `Ethernet`,
`Wi-Fi`, or `Network` for a link nothing named. A folder open over the network
is not on a cable while it sits idle, so a cable plugged back in under it
renames nothing until its connection is upgraded. Where the route is the cable
and the scan has the Mac on more than one Thunderbolt link now, it reads
`Thunderbolt · 2 links`, a numeral and its noun as `1 folder open` is, so the
count cannot be read as a number of computers or a speed. The count is the card's
`thunderboltLinks`: the scan's own per-Mac count — the bridge, and each
standalone port the Mac answers on — while the scan is current and has the Mac
on the cable, and 1 otherwise; cables that are all members of the bridge are
one link to the scan. The open count is the route's own `openFolders`, one
entry per folder `countsAsLiveConnection(_:)` passes, which is the population
the route is chosen from, so the link and the count cannot disagree, and the
Mac details popover's `Folders open` reads the same value. A connection counts
while the Agent has it running with a volume mounted and nothing current
denies the route it travels. The Thunderbolt scan is the only witness that can
deny one, and only for a Mac it can name; a last-known connection inventory
proves nothing.

### The stage

`PortsTopology.build` describes what the stage draws from what RotorFS knows
and nothing else. The Thunderbolt ports of this Mac are the registry's
(`RotorFSThunderboltPorts.read`), each matched by its place to the receptacle
the catalogue draws there, with the switch the user set
(`RotorFSPortPreference`). The other computers are every Mac the store lists —
paired, pending, found on the cable, away — each drawn as the chassis its model
code names. A cable is one link of the scan's entry for that Mac
(`RotorFSPeerLink`): its near end is the port its interface names, and its far
end is the receptacle the port list of the other Mac gives for it. A far end
that Mac did not name, as on a link through the Thunderbolt Bridge or to a Mac
on an earlier version, is drawn into the port in the same place as the end on
this Mac, where that Mac has one free, and otherwise into a free Thunderbolt port of
that Mac. These cables are placed after the cables whose ends are known have
taken theirs, and so is an end it named that its chassis has no port for. Two
contacts of one Mac on one port are one cable. Whether a cable carries is read
from the switch on this Mac, which the sidebar changes at once, and from the far
port's state; the scan, which the Agent takes a poll to bring up to date, says
only where the ends are. A cable to a Mac that is not paired carries nothing,
whatever its switches say. A Mac the catalogue cannot draw, this Mac included,
is a plain slab with no receptacle on it, and its ports are the sidebar's, by
number; so is a port of a drawn Mac whose place the registry does not give.

**Floor.** The computers stand on a grid (`makeFloor`): a line every 10 cm, on the
same marks however the stage grows, reaching 60 cm past the stage and fading
from a third of the way out to nothing at its edge. It is unlit: white at 6 %
in the dark appearance and black at 14 % in the light, twice that under
Increase Contrast, so it reads as ground and scale and not as a pattern. It
turns and moves with the stage, and the clear glass of the sidebar and the
panel bends it, which shows their edges in either appearance. A click on it
is a click on the empty floor.

**Cables.**

| Cable | Drawn |
| --- | --- |
| Carrying folders | solid, in a cable's mid grey, stepping towards a pale cyan in three steps with the busier direction of the traffic of its Mac: any, 500 MB/s, 4 GB/s |
| Off for RotorFS at either end | matte, in the stage's own grey at 0.55 |
| To a Mac that is not paired, or whose pairing is under way | dashed, light grey |
| To a Mac a folder of which is reconnecting | dashed, orange |
| To a paired Mac the network reaches and no carrying cable does | no cable: a dotted line on the floor from the edge of this Mac to the edge of that Mac, to no port |

A cable steps no faster than the rates are read, once a second, and not at all
in Low Power Mode, where the rates stay as text. Nothing travels along it. A
cabled receptacle has the plug in it and a ring that says whether its cable
carries; the receptacle whose panel is open and the one under the pointer wear
rings of their own. While a Mac is reached over Ethernet, the Ethernet port
of this Mac has a cable too: thinner, out of the port, down to the floor and away,
thinning to nothing, and as bright as the traffic of the computers reached over
it. It is drawn to no Mac, because it goes to a switch or a router this Mac knows nothing of;
Wi-Fi has no cable, and the network has no switch in the Connections view. A Mac
nothing reaches and no cable goes to is drawn faint, at 0.28, where it would
stand.

**Layout.** The chassis, the receptacles and their rings are RDMALink's stage,
copied into `App/Ports/Stage` and `App/Ports/Catalogue` and trimmed to what
RotorFS draws: there is no shared package, by decision. `PortsStageScene`
places this Mac in the middle and each other Mac on the side its cables leave
this Mac from, turned so its cabled side faces in. Computers on one side fan out,
the lowest in the middle; a Mac no cable goes to takes the middle of the
widest gap the others leave, or the back of this Mac when it is the first;
and two that would stand in each other are turned apart. A Mac with as many
cables on one face as on another is turned by the face cables usually go into.
Each cable is a tube out of its two plugs, down to the floor and across; a plug
that faces away from the other end would take the tube under its own Mac, so
the tube goes round the side of that Mac first (`floorRoute`). With **Stack
Desktop Computers** on, desktop computers stand two high in columns with their backs in
one plane, and a cable between two of them loops out of the back. The camera
rests on the side of this Mac the others are on, from above and off square to
it, so the scene reads as solid and not as an elevation. The three lights turn
with the camera, so no side of a Mac is unlit from any angle.

**When it draws.** `PortsStageSurfaceView` renders a `RealityRenderer` into a
`CAMetalLayer` a frame at a time. Its display link runs only while the camera
moves — a glide, a turn, a drag, a zoom — and pauses on the frame the scene
settles, and while the window cannot be seen. Input, a resize, the window
coming back, or a change to anything the scene reads from the model draws a
frame again, so a busy stage draws about one a second. Monitoring in front has
no surface at all. Where RealityKit makes no renderer the stage is blank, and
the sidebar and the Other computers rows still reach everything.

### A port's panel

A port's panel is headed by the port's name, with `This Mac` or the name of its Mac
under it. It says what the port's cable does in a sentence; while it carries,
`With <Mac>:` and the rates of that Mac; on this Mac, the `Use for RotorFS` switch;
and, under a divider, `Other end`, with `<Mac> · <port>` and that port's line,
and `Show <Mac>` (`Show This Mac`), which opens the Mac at the cable's other
end. A port's line — its row in the sidebar, or under `Other end` — and its
panel's sentence say what the cable does and whose switch has it off.
`<other>` is the Mac at the cable's other end, and `<Mac>` the port's own; the switch on
this Mac is named first, since it is the one the panel offers:

| State | Line | Sentence |
|---|---|---|
| No cable | `No cable` | `No cable to another Mac.` |
| No cable, off on this Mac | `No cable · off for RotorFS` | `Off for RotorFS. No cable to another Mac.` |
| Carrying | `To <other> · carrying folders` | `Carrying folders to and from <other>.` |
| Not paired, a port on this Mac | `To <other> · not paired` | `A cable to <other>, which is not paired with this Mac.` |
| Not paired, a port on another Mac | `To <other> · not paired` | `<Mac> is not paired with this Mac.` |
| Off on this Mac | `To <other> · off for RotorFS` | `Off for RotorFS. Other apps can use this cable.` |
| Off on the other Mac, a port on this Mac | `To <other> · off at the other end` | `<other> has this cable’s port off for RotorFS.` |
| Off there, a port on another Mac | `Off for RotorFS` | `Off for RotorFS on <Mac>.` |
| Off on this Mac, a port on another Mac | `Off at the other end` | `This cable’s port is off for RotorFS on this Mac.` |
| Not Thunderbolt | `USB only` | `This port carries USB only.` |

The switch is `Use for RotorFS` in the panel and `Use <port> for RotorFS` to
VoiceOver in the sidebar.

### Selection and the Folder and Mac menus

Opening the panel for a Mac selects that Mac for the Mac menu, and a click on a
folder row in the panel selects the folder, which names its Mac for the Mac
menu too. A click on a shared folder's row in the sidebar selects that share. A
click on a button inside a row selects that row too, so the menus follow what
was last touched. Closing the panel — or opening a port or this Mac in its
place — clears a Mac or folder selection, so the menus never act on a row
nobody can see; a share selected in the sidebar stays selected. The selection
is drawn as a list draws one: the accent at 0.2 behind the row, a little wider
than its words, grey in a window that is not the active one, and with a 1 pt
edge under Increase Contrast. VoiceOver hears the selected trait and gets a
`Select` action. Switching to Monitoring and closing the window clear the
selection.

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

A card is what the window says of one Mac: the This Mac card at the top of the
sidebar in the Connections view, and the card for another Mac in the panel a
click on that Mac docks on the stage.
Neither draws card chrome: the sidebar and the panel's glass are their ground.
The chrome (`RotorFSCardChrome`) is Monitoring's cards' and
[the waiting card](#the-waiting-card)'s: 20 pt corners, 18 pt of padding at the
top and sides and 16 pt at the bottom, the level above the page,
`.background.secondary`, as a grouped form's section fills it, and a hairline
round it in `.separator`: half a point, one pixel on every screen a Mac ships
with, and a whole point under Increase Contrast. The fill alone is a step of a
few per cent, which a dim screen or a bright room takes away. The waiting card
draws a dash in the hairline's place, which makes it recede. The chrome is also
the container shape of what it holds, so a surface inside it can draw its
corners concentric with the card's.

A row arrives and leaves with a fade from very slightly small (0.97), and a
list that gains or loses a row moves its other rows smoothly rather than
jumping; under Reduce Motion they change in place.

The This Mac card has a header: the picture of the Mac, then a text column whose
first line carries its name in Title 3, semibold, with the status dot and the
headline at its edge, and whose second line is `This Mac`. The name may wrap to
a second line rather than truncate: the default name of a Mac ends in its
model, which is what tells apart two computers that belong to one person. The
card for another Mac has no header of its own: the panel's header is its name and line
([Connections view](#connections-view)).

The header over a card's list is a caption in Callout, semibold and secondary,
in sentence case, as a grouped form writes a section header
(`RotorFSCardCaption`): `Setup` or `Shared from this Mac` on the This Mac card,
`Folders on <Mac>` on the card for another Mac. The menu bar extra uses the same two
headers for the two kinds of folder.

**The picture of a Mac.** The window draws each Mac as Finder pictures its model:
the icon macOS declares for the model code the Mac advertises (`hw.model`,
such as `Mac15,14`), sized to where it stands. It is 44 pt in the header of the
This Mac card and in the details popover, 64 pt on the pairing and decision sheets,
and 32 pt in Monitoring's rows. macOS draws these icons ahead at fixed sizes,
among them 32 pt and 128 pt, so on a Retina screen a 32 pt row and a 64 pt
sheet each take a drawing pixel for pixel; a 34 pt row would take the 128 pt
drawing at about half size and look softer. A code the version of macOS on
this Mac does not declare as a Mac, such as a newer model or a model name sent
in place of a code, draws the picture macOS has for a Mac of no particular
model. On the stage a Mac is its chassis, drawn from the port catalogue ([The stage](#the-stage)). The
menu bar extra's rows
use the family's SF Symbol on a tile: `macstudio`, `macmini`, `macbook` or
`macpro.gen3`, else `desktopcomputer`. The extra is a menu, and the system's
own menus draw devices as symbols.

### This Mac

Header: the picture of the Mac, its name from `Host.current().localizedName`
(or `This Mac` when it has none), the subtitle `This Mac`, and at the trailing
edge a status dot and the headline, on the name's line. The card is the top of
the sidebar in the Connections view and draws no chrome of its own.

The body takes one of two setup states, decided by the setup checklist: the
checklist until every setup item is done, and the shared folders from then
on. A third, brief mode, `Checking…`, stands in while the answer is not known.
A shared folder never brings the list back while an item is not done.

| Mode | When | Caption | Headline | Body |
| --- | --- | --- | --- | --- |
| Checking | Before the service's first answer, or on a Mac in use whose unfinished items are all pending | none | `Checking…` | Empty |
| Checklist | A setup item is not done | `Setup` | `One step left` with one item left, else `Setup`; `Updating` while RotorFS finishes an update and no item waits on the user | The welcome on a Mac that never paired and shares no folder, then the three checklist items, then `Your folders stay shared during setup.` on a Mac that shares folders |
| Ready | Every setup item is done | `Shared from this Mac` | `Ready` | The shared folders |

**Folders keep sharing while the checklist is up.** A Mac that already shares
folders and loses a setup item — an update turns Finder integration off, or
the background service reports trouble — goes back to the checklist. Its
folders stay shared and other computers keep using them, and the menu bar still
lists them with their switches. In the window their rows are not drawn, and
one secondary Subheadline line under the checklist says so: `Your folders stay
shared during setup.` (`sharingContinuesLine`, also in the card's accessibility
summary). Nothing about them is changed there until setup is done: the Folder menu's
commands for a share are unavailable, and so is sharing a new folder, by every
way in. The toolbar's `Share Folder…`, the File menu's command, the menu bar's
item and a folder dropped on the window are unavailable, with the unfinished
item's sentence as the tooltip; a folder sent from the Services menu in Finder or
dropped on the Dock icon opens the Share a Folder sheet with that sentence as
its failure (`share_not_ready`). The tooltip is RFS-102 while the identity is
missing, and the sheet keeps its own not-ready sentence while the service or
the identity is missing. Otherwise both say the sentence of the first item
that waits on the user, failed or is updating (`blockingItem`): RFS-122 when
that item is Finder integration awaiting approval, and the item's detail in
every other case. An item RotorFS is only checking or creating holds nothing
up, so a sheet can open then, or while setup is done, and still be open when
the checklist comes up. `Share` on the sheet therefore reads setup again and
fails the sheet with the same sentence and the recovery `Finish setting up
RotorFS, then click Try Again.`; `Try Again` shares the folder once setup is
done.

The checklist stays up for as long as an item is not done, and one kind of
trouble does not clear with `Try Again`: a Local Network permission that was
denied leaves the background service running and waiting. RotorFS needs that
permission on a Thunderbolt cable too: without it this Mac finds no other
Mac, pairs with none and cannot be reached. Background sharing therefore
needs approval, not a retry, until RotorFS is allowed in System Settings. Its
detail is `RotorFS is waiting for Local Network permission. Click Allow when
macOS asks, or turn RotorFSAgent on in System Settings > Privacy & Security >
Local Network.`, which holds while macOS is still asking and after the person
declined and names RotorFS as that list does, by its background service, and
its button is `Open System Settings…`, which opens Privacy &
Security > Local Network. The checklist keeps its three items: the permission
is a step of Background sharing, not a fourth item.

The App learns of the refusal from two places, and either one raises the step
(`awaitsLocalNetworkPermission`). The Agent's status carries it for a
listener the refusal keeps unannounced. On macOS 27 such a listener is ready
and its socket listens; macOS refuses only the DNS-SD record, reports that to
nobody, and does not register the record when the permission is given later.
The peer-control server therefore watches each ready listener's record: three
seconds without one, it asks macOS whether the local network is refused,
reports the refusal, and keeps asking. The Thunderbolt scan the App asks for
on every refresh reports the refusal too (`local_network_access_denied`), and
it is the only word there is on a Mac with no listener at all, which would
otherwise read `Ready` while it could see nobody. Once macOS allows RotorFS
the server replaces each listener that waited, the new listener registers its
record, the Agent drops the guidance from its status while the same server
keeps running (`localNetworkPermissionRestored`), the next scan runs, and the
next status the App reads brings the shared folders back. With several
listeners waiting, the guidance stays until the last one is announced or
gone, and a listener replaced while it waits hands its wait to the new one.

The scan's word lasts until a scan returns a result. A scan that fails for
another reason says nothing about the permission and leaves the step as it
was. A scan that finds no Thunderbolt interface to browse lowers it, since
with no listener nothing could then say the permission was given, and a step
that stays after the person took it is worse than one that returns with the
cable. One gap follows from this: a Mac that is not paired and has no cable
in, whose prompt was declined, reads `Ready` until the cable goes in, because
nothing on it has asked macOS anything since. The public guides therefore
also name the page in System Settings.

Where the step is the reason `Share Folder…` is dimmed, the tooltip is the
first sentence alone, `RotorFS is waiting for Local Network permission.`:
what to click when macOS asks is no reason for a button to be dimmed.

A registration that was just allowed keeps what approval left in the snapshot
until the service's first answer replaces it. `registrationNeedsApproval` is
raised as soon as the registration says so and lowered only beside that
answer, or its failure: the scan and the reload take a second or more, and
lowering the flag first would show the approval's own snapshot as an outage
right after the person turned the switch on.

**Before the first answer.** Until the background service has answered or
failed for the first time, nothing about setup is known, and a checklist drawn
from unknowns would show a Mac in use for months an orange `Setup` and the
welcome for a moment at every launch. The card is then its header alone: the
headline reads `Checking…` beside a gray dot, with no caption, no checklist,
no welcome and no notifications offer. The sidebar's `Other computers` waits on the
same fact before it draws its waiting card
(see [The waiting card](#the-waiting-card)). A service
that never answers ends the wait as a failure, and the checklist comes up
with Background sharing failed and its `Try Again`.

The same quiet state covers one more moment. The service's answer and Finder
integration's answer arrive in either order, so a Mac that is fully set up
passes through "service answered, Finder integration still being checked" at
every launch. On a Mac in use — it shares a folder or has paired with another
Mac — a checklist whose unfinished items are all pending stays on `Checking…`
rather than flashing. A Mac being set up for the first time keeps its
checklist with the pending rows: the person has just allowed background
sharing and is reading it. An item that needs approval, failed or is updating always
brings the checklist up (`RotorFSSetupChecklist.init(items:awaitingService:isInUse:)`).

The status dot is orange while the checklist is up and an item waits on the
user, gray beside `Updating` and `Checking…`, and green beside `Ready`. An
update RotorFS finishes on its own is not setup left to do. An item that needs
approval or failed outranks the update in the headline and the dot.

After an update the background service from before cannot answer, so the
card is the checklist, under its `Setup` caption, which names the list beneath
it, and an `Updating` headline with a gray dot, which says what is going on.
The Background sharing item's detail says what the update waits for.

**The welcome.** On a Mac being set up for the first time — the checklist is
the card, which it is not before the service has answered, this Mac has never
paired with another and shares no folder, and RotorFS is not merely
finishing an update — `Welcome to RotorFS` (Headline) stands over the
checklist with one sentence in secondary Subheadline: `Set up this Mac, then
join another with a Thunderbolt cable. RotorFS stays in the menu bar and keeps
sharing after you close this window.` It is the one thing about RotorFS a
window cannot show: closing it stops nothing. A Mac merely found on the cable
does not take the welcome away; pairing or sharing a folder does
(`showsWelcome(_:isInUse:)`).

The three items are **Background sharing**, **Finder integration** and
**Identity**. They keep these names, which the error sentences use too. Each is
done (green check), pending (gray clock), updating (gray arrows), needing
approval or failed (orange triangle), with its own detail line and, where one
applies, a remedy button inline: `Open System Settings…` or `Try Again`.

An item that waits on System Settings says where the switch is, since the
button can only open the page. Background sharing reads `Not allowed yet. In
System Settings, scroll to Background App Activity and turn on RotorFS.`: its
button opens Login Items & Extensions at the top, and on macOS 27 the switch
is further down, under Background App Activity. Finder integration reads `Not
allowed yet. Turn on RotorFS in File System Extensions.` Finder integration
and the identity are read only once macOS allows background sharing, so
while that approval is owed the two items say `Waiting for Background
sharing` in place of `Checking…` and `Creating…`. They stay pending, with a
gray clock and nothing to press; an answer Finder integration has already
given keeps its own detail. While
an item is not done it says what it is for, in secondary Subheadline over its
detail: `Keeps your folders shared after this window closes.`, `Lets folders
from other computers open in Finder.` and `Lets other computers recognize this
one when they pair.` A report chip follows the detail of an item that has failed, and of
no item that is merely not done yet. The Finder integration item's button is
not only the checklist's: a folder row whose Connect was refused for that
approval draws the same button under its attention line, and the menu bar's
Finder integration notice draws it too, so the refusal is answered where it
was raised.

The card's checklist is a body that gives way. It is drawn only while a setup
item is not done — so the same items, marks and remedies are also
[Settings' Status pane](#status), where they stay whether or not anything is
wrong. Both draw the same rows from the same store, so neither can be stale
beside the other.

Service trouble shows on the Background sharing item. The item is done only
while the service answered *and* has nothing wrong with itself; a service that
answers and then reports an inventory it could not read, or a peer control that
is not listening, leaves the item unfinished with that text as its detail and a
`Try Again` under it. The card is then the checklist, not the shared folders,
until the trouble is gone. A folder that failed to start, a connection that
dropped and a Start or Stop the Agent refused are not this item's business —
those are the rows' own trouble, said on the rows, and the shared folders stay
on the card.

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
is `Reset RotorFS…`, wherever the item is drawn: the checklist and Settings'
Status pane. The menu bar's notice says the same sentence and
carries the same button, which brings up the window first. It asks first,
in the window's [Reset RotorFS alert](#alerts).

The reset refuses, and erases nothing, while it could strand something: a
shared folder or a connection still running (RFS-369), or a RotorFS volume
still mounted, whose saved connection would go with the data that lets it
be ejected cleanly (RFS-371). A configuration that only needs its
permissions put back is repaired and kept, and the reset says nothing was
reset (RFS-370). A reset forgets the folders this Mac shares, its saved
connections and the computers it is paired with. It keeps the shared folders and
their files, the identity of this Mac in the Keychain, and RotorFS's preferences.

**The notifications offer.** While macOS has never been asked about RotorFS
notifications, a row closes the card, under the checklist and under the shared
folders alike, and not while the card reads `Checking…`: an accent
circle with a bell, `Turn on notifications`, the
sentence `RotorFS notifies you when another Mac asks to pair with this one or
a connection is interrupted.`, and a `Turn On…` button that turns RotorFS's own
`Show notifications` switch on and raises the system's authorization alert. The button
means notifications on, and the alert is only half of it — the Agent reads the
switch before it publishes anything — so a press over a switch somebody had
turned off in Settings turns that switch back on, or `Allow` would be answered
by silence. It is not a fourth setup item. The three items are what `Ready`
means, so an offer nobody has to accept neither holds the headline back nor
keeps the checklist up, and it is drawn under the shared folders too — a
Mac with folders and connections is the one an interruption notification is
for. The
offer withdraws itself the moment macOS has an answer, whichever answer it is,
and never appears while the Agent has not said what the answer is.

**The shares-empty rule.** A list with no rows draws a line instead of them,
and only an inventory that is current and holds nothing is empty. One the Agent
has not described yet is `Loading…`; one it could not describe is
`Shared folders unavailable.`, with its report chip. A list confirmed empty
says, on this card, `Folders you share appear here.` While background sharing
waits on approval the menu bar panel's list says
`Turn on Background sharing to share folders.` instead; the card draws the checklist
then, and Monitoring's sessions table, which lists no folders, keeps
`Shared folders unavailable.` The accessibility summary
follows the same rule, so it never counts `0 folders shared` through an outage.

`Share Folder…` is not on the card. It is the window's
[toolbar item](#the-window), on both views, as ⌘N is: a command the whole
window offers has one place.

### A paired Mac

The panel's header is the name of the Mac and its line: its link and how many
of its folders are open while it is reached, and off the cable the state with
when the Mac was last seen, `Not connected · Last seen 9:14 AM` for a Mac seen
today, where the time alone already says today, then `yesterday at 9:14 AM`,
then the full date ([The line under the name of a Mac](#connections-view)). The
line is a statement and carries no report chip.

Off the cable and not reached over the network
([Online over the network](#a-paired-mac)) is a fact about what has
answered, not a verdict on the folders. The Mac stands faint on the stage with
no cable drawn to it and its line keeps saying `Not connected` — nothing claims
a route that has not been proved — and its rows keep their verbs all the same,
because the press is what proves one: RotorFS opens a folder over the cable,
over Ethernet, over Wi-Fi, or over a network whose link has no name, and which
of them is available is the Agent's answer a moment later rather than the
card's to guess. A card whose pairing is still being prepared or has been
revoked offers nothing.

Body: the header `Folders on <Mac>` — the folders the Mac the card names
shares; "this Mac" is the one the app runs on, and the header must not use it
for the other one — then the folder rows, then one footer sentence, then
`Details…`, a small button (tooltip
`Show the pairing code, fingerprints and Unpair`, label `Details for <Mac>`)
that opens the [Mac details popover](#mac-details) with its arrow on the
trailing edge. A paired card shows no pairing code: the code was for the moment
the two computers were not paired, and it is in the details for whoever wants to
check it again. Its rows show no `/Volumes` path either; the row's tooltip and
`Copy Path` give it.

**Connect All** sits beside `Folders on <Mac>` while two or more of its
folders could be opened and none is open or on its way: the first thing to do
with a Mac just paired, without a press per folder. It runs each row's own
Connect, and is disabled when a row's Connect is: while the window is asking
something else, and while Finder integration is not on (see
[Connecting waits for Finder integration](#connecting-waits-for-finder-integration)).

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

The folder list of an online Mac is the catalog the Agent last fetched, and RotorFS
browses it again at most every 15 seconds while the Mac is online. A folder the
other Mac starts or stops sharing therefore reaches the card within about that;
an interval as long as a minute leaves the card wrong while the reader watches
it, which reads as broken rather than behind.

**Online over the network.** A paired Mac is online while a current scan has it
on the cable, while a folder is open with it in either direction, or while a
route to it over the network answered a moment ago
(`RotorFSUISnapshot.networkProof(_:)`). The last is how a Mac on Ethernet or
Wi-Fi is online with no folder open: its line reads `Ethernet · No folders
open`, `Wi-Fi · …` or `Network · …`, and the stage joins it to this Mac with a
dotted line on the floor. The evidence
is the pairing's newest route hint, which is written where a route
authenticates, so the Mac proved its identity on that link. The hint must be
for a network link and no older than three browse intervals by the snapshot's
own moment, and the pairing records must be current. A hint for the cable is
not read, because the scan answers for the cable, and a cable just pulled out
must not keep its Mac online for the age of a hint.

Nothing scans Ethernet or Wi-Fi as the Thunderbolt scan scans the cable, so
the browse is also what finds such a Mac. A paired Mac that is not online is
browsed once every 60 seconds (`presenceProbeInterval`), after the ones that
are online, since a Mac that is away costs the Agent's peer queue a whole
failed walk. That walk can take most of the 45 seconds a hint is recent for, so
before each such browse the computers that are online by a hint alone are browsed
again, due or not: their hints are new when the walk starts and outlast it. A
browse that finds no Mac is not a failure and writes nothing to Activity. One that reaches the Mac writes the hint, the next status puts the
Mac online, and from then on it is browsed every 15 seconds as any online Mac
is. When it stops answering, the hint ages and the Mac is offline again within
45 seconds.

The look costs something nobody asked for: a failed walk on the Agent's peer
queue for each Mac that is away, once a minute, and an attempt that a sleeping
Mac may wake for. So it is a switch, **Look for paired computers on the network**
in Settings → Advanced (`RotorFSNetworkPresencePreference`), on by
default, which the app reads before each look. With it off no Mac that is not
online is browsed. A Mac that a Connect just reached still has a fresh hint
and is online for its 45 seconds, but the background browse does not count
that hint (`isOnline(_:countingNetworkProof:)`), so it does not browse the Mac
and renew it: the Mac is online while a folder is open and for 45 seconds
after.

**Just paired.** When two computers pair, the sheet that asked closes — pairing ends
in the Connections view, not in a sheet, since a success message is no reason to hold
the window modal — and the Connections view says it: the dashed cable to the Mac turns
solid, and its panel wears a ring for 8 seconds after the pairing, a 1.5 pt
edge in the cable's [link colors](#link-colors) with a soft glow, round the
panel's glass.
`Connect All` sits beside the folders' header as above. The ring follows the
pairing's own date rather than an event the card would have to catch, so a
panel opened a second after its Mac was paired still wears it for what is left
of the moment. Under Reduce Motion the ring appears and goes without a fade.

### A pairing in progress

The cables to a pending Mac are dashed, and its line on the stage, in its row and on
its panel is what the pairing record says. The menu bar's row draws an orange
mark beside it, from the same state:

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
and stands in the same place on the same kind of row; the obvious name for an
unknown state, `questionmark.shield`, is not one SF Symbols holds, and a name
the system does not know draws nothing at all — no warning, no placeholder,
just a gap where the shield belonged. The pending row takes the glyph from the
state itself, and a record the app has no status for is
the unavailable state to the glyph exactly as it is to the line, so a missing
status and an unreadable one draw one thing.

One `prepared` epoch reads three ways, and the mark status carries on it says
which: the question this Mac owes an answer to, the answer this Mac is waiting
for, and a transaction nobody is waiting on. Each gets the verb it has, beside
the pairing code line `Pairing code 7K2 · F9Q` at the foot of the panel.
Confirming and Unpairing are the Agent's own work and offer nothing, and
neither does a Mac waiting for the other person's answer — the code stands on
its own there, since the other Mac shows the same one. A Mac asking to pair
with this one puts a prominent `Pair…` beside the code, which opens the
[decision sheet](#request) and is disabled only by a window busy with something
else. A transaction nobody is waiting on is the one pending state the user can
finish — it is the durable first step of a transaction the Agent resumes — so
that card puts a small `Pair…` there instead, which opens the pairing sheet.
With the Mac away that button is disabled and says
`Plug the two computers together to finish pairing.`

A pending card still draws its folder rows, under `Folders on <Mac>`, when it
has any.

### A Mac found on the cable

A Mac found on the cable is drawn with dashed grey cables. Its line on the
stage, in its row and on its panel is `On the cable, not paired`, or
`No longer on the cable` for a Mac retained after it left; the menu bar's row
says `On the cable · Not paired yet` and `No longer on the cable · Not paired
yet`. Under the panel's header the card says what pairing is for, in one
sentence: `Pair once, and either Mac can open the folders the other shares.`
What else the pairing lets the two computers do is the pairing sheet's to say, one
click away.

Then a plate the width of the panel's content — the quaternary fill at 0.6
under 12 pt corners — holding `Check that both computers show this code.` over the
code, at the size the pairing sheet draws it: the loudest thing in the panel.
Both computers derive the code from the two fingerprints alone, so both have
it the moment the cable is in — before either person opens a sheet, and
whichever of them opens one — and the two people can read it to each other from
where they already are. The panel takes the sheet's own 34 pt unscaled: the
widest code the alphabet can spell measures 239 pt, inside the 244 pt the
narrower panel leaves inside its padding, so the plate takes none of that
width. One view draws the code in both places, so the code compared on the
panel is the code the sheet then shows, at one size. A Mac whose own identity
has no fingerprint derives no code, and the card then draws no plate rather
than a dash it has no room to explain.

Under the plate, `Pair…` the width of the panel, prominent and large: it is the
one thing to do on this card, and under the code rather than beside it, since
the two people compare before either presses and a button on the code's line
reads as its caption. It opens the pairing sheet.

`Pair…` is disabled with a reason whenever the Mac cannot be paired from here:
the service is away, this Mac cannot read its own pairing records, the
Thunderbolt scan has gone stale, the Mac has left the cable
(`Plug the two computers together again to pair them.`, since the state line already says it
left), or the mapping of that Mac refuses. None names a command RotorFS does not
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

Two Thunderbolt cables to the same Mac are still one Mac and one card, though
the stage draws each cable. The card is the usable contact of that Mac on the
lowest-numbered port of this Mac — `en5` before `en7` before `en10` — and the
pairing runs over that port, which the pairing sheet names.

### Standalone Thunderbolt discovery

An eligible standalone IPv6 port offers the pairing flow above. On the card
for the found Mac, `Pair…` opens the pairing sheet; `Pair` confirms the code on
both computers. A port's DNS-SD record is announced on that port alone, so a Mac
with two standalone ports never puts both of them on one cable, and a person
with two cables between the same two computers sees one card per Mac rather than a
card that cannot say which Mac it is. Unknown or conflicting physical
information withholds pairing and uses the discovery sentences in the copy
inventory above. The app does not show network reconfiguration instructions in
that flow or add an IPv6 setting. Setup, with RDMALink or by hand, and the
bridge-loop explanation remain in
[Thunderbolt connections with IPv6](THUNDERBOLT_IPV6.md).

### One Mac, one card

The other computers — on the stage, in the sidebar's `Other computers` and in their
panels — are every non-revoked pairing, then every Mac on the cable that no
pairing record claims, then every saved connection whose pairing record is
revoked or missing from status — in that order, each Mac once. The card's id is
the fingerprint of the Mac wherever one is known; `trust-<id>` only for a saved
connection whose record does not list at all, which is the one case with no
fingerprint to key on.

A revoked epoch still names the fingerprint of its Mac, so its saved
connections appear on the card for that Mac, after the card's own rows, grayed
and with Forget as their only verb. The card is the one place those connections can be forgotten.
Several revoked epochs of one Mac share the one card. Unpairing forgets that
epoch's saved connections, so a revoked epoch normally attaches nothing: what
reaches the card this way is a connection RotorFS could not forget — one whose
volume was still in Finder when the two computers unpaired, until the user ejects it, or
one whose mounts it could not read.

### Connecting waits for Finder integration

A paired Mac is drawn whatever the setup of this Mac says: the computers this
one is paired with stand on the stage and in the sidebar under the checklist, and
their panels hold their folders. What opens a folder in Finder needs Finder
integration, so `Connect`, `Reconnect` and the row menu's `Reconnect Now` are
unavailable while it is not on, in the panel and in the menu bar alike, and so
are the panel's `Connect All`, the Folder
menu's `Connect` and the Mac menu's `Connect All`. The menu bar has no
`Connect All`. Each button says why twice: as its
tooltip, and as its VoiceOver hint in place of what the press would do, since
a tooltip is not read to someone who cannot hover. The reason is RFS-122,
`RotorFS Finder integration is not enabled.`, while the approval is owed, and
Finder integration's own detail while it is unavailable for another reason
(`folderConnectDisabledReason`). The window's own asking comes first, as on
every other button.

While Finder integration is still being checked, a moment after launch, the
buttons are not dimmed: there is nothing true to say yet, and dimming every
row for that moment at each launch would flicker. A press then starts nothing
and records nothing.

`Use Faster Link` is not held: its folder is already in Finder, and upgrading
the connection needs nothing from Finder integration. `Pair…` is not held
either.

In the window the reason has its remedy in the sidebar, on the This Mac
checklist.
The menu bar draws no checklist, so it says the reason in its notice, with the
item's own button (see [Menu bar](#menu-bar)).

### The waiting card

The waiting card is not drawn until the background service has answered or
failed for the first time. Before that the paired computers have not been read, and
a Mac paired for months would be invited to pair another for a moment at
every launch. `Other computers` holds nothing under its caption meanwhile, and a
Mac already found on the cable is still listed. It is the fact the This Mac card
waits on before it draws its checklist (`serviceHealth == .checking`), so the
two appear together.

With no other Mac at all the sidebar draws, under `Other computers`, a dashed card
as wide as the sidebar's content (`RotorFSOtherMacsPlaceholder`): a
`cable.connector` tile, the title `Pair another Mac`, and
`Join two Mac computers with a Thunderbolt cable and run RotorFS on both. The other Mac
appears here on its own.` While the service is up and the last scan reported,
it adds a spinner and `Looking on Thunderbolt…`; a scan that failed adds its
reason instead, in primary text behind an orange warning glyph. The stage
meanwhile shows this Mac alone, from the side its ports are on.

When the pairing inventory itself could not be read, the placeholder has no
ground to say no other Mac is known: the title becomes
`Other computers unavailable.`, with its report chip, and the sentence becomes
`Paired computers stay paired. This list returns when RotorFS can read it again.`

Background sharing that macOS has not been told to allow is neither of those
states. Nothing has been read and nothing has failed, so the card reports no
outage, and it cannot invite a pairing: a Mac paired for months whose switch
was turned off reads the same card. The title is a plain `Other computers`, with no
report chip, and the sentence is
`Turn on Background sharing to find other computers.` There is no spinner and no warning line; the This Mac
checklist asks for the step (`registrationNeedsApproval`). A service that
fails for any other reason keeps `Other computers unavailable.`

A scan that Local Network permission refused adds `Open System Settings…`
under its warning line, the button of the checklist item on the This Mac card:
this is the card a person looks at when pairing.

## Rows

Both row kinds are shared by the Connections view — the sidebar's shares and the
panel's folders — and the menu bar extra. They differ only in vertical padding
— 9 pt in the window, 6 pt in the menu — in which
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
row's width: beside the control the panel or the sidebar would leave the words
too little room, which wraps an offer onto four lines and leaves the control
halfway down the row. A one-press remedy sits under those lines the same way.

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
| Listed by the Mac but not served | `Not sharing` for a folder the Mac turned off, with nothing more unless a Connect was refused for that reason (see the available-again note below); otherwise `Unavailable`, with the reason once, as a quiet note — never on the status line and never orange, since nothing about it is for this Mac to fix |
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
and the newest authenticated route to the Mac is a recent Ethernet one. It is a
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
for the line under the name of a Mac but never a lane. A volume keeps the
setting it was mounted with through every resume, so one mounted while the setting was off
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
and this line adds no probe and no poll of its own to find one, so it rests on
the pairing's route hints — the newest of them, which is written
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
whose resume failed reads `Reconnecting…`, as any reconnect does. A row that
offers Connect shows `Connect`, held while the window is asking something, since
the menu bar draws the row too. A row whose session ended under a volume RotorFS
proved is still the one it mounted, and which the Agent says it can still
resume, shows `Reconnect` instead, on the same gate: one press resumes that
volume where it stands. The Agent's answer is part of the gate because the mount
alone does not settle it — a volume an Agent restart left behind is exact and
present and resumable by nothing — and a row that offered the press there would
be answered with a refusal. No row offers both, and nothing states that twice —
a mounted connection has already withdrawn Connect. A row that is starting or
stopping shows its progress. A row the Mac has dropped from its catalog, or one
reached through a pairing that has been removed, with no volume Finder can be
pointed at, shows `Forget Connection…` on a line of its own under the row's
sentence, where a remedy button sits. It opens the same confirmation the menu's
`Forget Connection…` does: its verbs went with the pairing, and the one thing
left to do with it is on the row rather than only in its menu. At the trailing
edge of a row the title would be cut to `Forget Connec…`. Otherwise, whenever
the connection holds a session or a volume, or a volume may still be there, the
row shows `Show in Finder`, disabled unless Finder can actually be pointed at
it; the app makes itself active if it is not — only the active app can yield —
then yields activation to Finder before asking it to select the folder, so the
menu bar's copy brings Finder forward as the one in the Connections view does even
when RotorFS was launched at login and never activated. Nothing else sits where
a switch would.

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
connection to it is saved: the catalog is the current word this Mac has on what that
Mac serves, and a Connect the peer is bound to refuse is worse than none. With
no Connect and no volume Finder can be pointed at, forgetting the connection is
all that is left to do with the row, so that is what its trailing edge offers; a
dropped row whose volume is still in Finder, or may still be, keeps
`Show in Finder`, because Forget is refused until the volume is ejected — and a
volume RotorFS could not prove absent is exactly the one the reader has to go
and look for.

**The eject statement.** The app and the Agent never unmount a volume: the
user ejects it in Finder, or with `rotorfs eject`, which the
[command-line tool](COMMAND_LINE_TOOL.md#eject) describes. A mounted row's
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
at 13 pt, with the tooltip `More actions`. It is
always drawn: shown only under the pointer, a row gave no sign that it had
commands at all. The context menu is the same menu. A context menu alone is
invisible, and these are the only routes to Copy Path, the dismissals and, for
a row that still has another verb, `Forget Connection…`.
The slot costs the row about 28 pt, which is why a mounted row's
status is the access alone: `In Finder · Read & write` does not fit beside
`Show in Finder` in the panel, and the row already says it is in Finder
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
one that dropped, and calling it unexpected would put a fault on the screen of
this Mac for something a person there chose to do. A pairing that is gone keeps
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

The Agent never unmounts. It reads the mount table once, when the restart
adopts the volume or when a session ends without saying where its volume
stands, and the user's eject, in Finder or with `rotorfs eject`, is the only
way a volume leaves. A session that found the connection held by another has
mounted nothing, so its end is answered with a wait (RFS-423) rather than a
read.

**When the pairing is gone.** Every verb one of these rows could offer needs an
active pairing: a revoked epoch's card offers none, and the Agent refuses the
presses, the resume among them — so the readiness answer the row reads is false
there, and the `Reconnect` sentence cannot stand beside a pairing that is gone.
While the row's pairing is revoked or being revoked, no sentence names a press
on the row at all. The volume is still the reader's to eject, and what follows
the eject is pairing again, named with the Mac, because the press that restores
it is on the card for that Mac:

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
for something the reader cannot do from the Connections view — reach the other Mac,
ask its owner to share the folder again. One does not: a Connect refused because
Finder integration is not enabled asks for a pane RotorFS already opens, from
the This Mac checklist in the sidebar. `Connect` is unavailable while Finder
integration is off, so this refusal reaches a row only when Finder integration
is turned off between the press and the connection — a press that was waiting
its turn behind another folder. That row draws `Open System Settings…` under
its attention line — the same button, the same call, so the two cards do
not describe one pane and press it in different places. It goes under the words
rather than at the trailing edge, where the row's `…` and its own control
already are and where a second button would read as another row verb — and it
takes a line of its own under the row, inset to the words, because the words
column has too little left once the icon, the `…` and `Connect` have had theirs
for the button to say what it does. Pressing it opens the File System Extensions
pane. If macOS declines to open that pane, RotorFS opens Login Items &
Extensions instead and writes the instruction onto the checklist item on the
This Mac card:
the instruction is about the pane, not about who asked for it. The button leaves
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
folder open — `MacBook Pro is using it.` — or counts them, `2 computers are using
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
the two computers together, then connect again.` — and no button.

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

## Color

A folder tile — a share's row, the Share a Folder sheet — wears the Finder folder
color: Appearance › Folder color is the global preference
`AppleIconAppearanceTintColor`, which any app may read, and
`RotorFSPalette.folderColor(named:)` maps each name the picker offers to its
system color. Automatic leaves the preference unset, and then, as in Finder, the
folder wears the accent. The store re-reads the preference on every refresh, so a
change in Appearance reaches the Connections view within one poll. The drive tiles and
the selection take the accent — the user's theme color and nothing else, since
Finder colors folders, not volumes. RotorFS declares no accent of its own — no
`NSAccentColorName` in `App/Info.plist`, no AccentColor asset — so under
Multicolor those wear the system blue and under Graphite the same gray. Each
tile's glyph already tells a folder this Mac shares from a folder on another, so
a fixed hue there would say nothing a reader needs and leave RotorFS saturated
beside a Finder gone gray. `RotorFSPalette.accent` is the one name for the accent, so a
theme change reaches all of them at once.

The link colors are the exception: the read and write series, the pairing
sheet's cable and its node, and the ring a panel wears after pairing wear the
app's own colors under any accent, in [the four values each](#link-colors)
below. They name the link and its data rather than the reader's taste, and a
theme color that moved them would leave the two series with nothing to tell
them apart. Green, orange and the menu notice's blue circle are states — ready,
attention, information — and stay as they are. The stage draws in its own
palette (`StagePalette`), chosen for the appearance, Increase Contrast and
Reduce Transparency: a cable is grey, as cables are, and what it is doing is
said by its brightness, its dashes and the rings at its ends.

The surfaces are the system's, in both appearances: a page paints the window's
own `.background`, and a card fills the level above it,
`.background.secondary`, with its hairline. That is the pair a grouped `Form`
draws its sections on, so Monitoring's cards and the waiting card are one
surface, and no gray of RotorFS's own sets one apart from the other. In light
the page is white, `#FFFFFF`, and a card about `#F9F9F9`, a step darker; in
dark the page is about `#282828` and a card about `#303030`, a step lighter, as
an off-screen capture measures them. The view tests measure a card against the
page beside it in each appearance — darker in light, lighter in dark — and the
two pages against each other, which is what proves a capture took the
appearance it asked for.

A Mac that is away or pending fades its picture and never its words, because
secondary text at 70 percent falls under the contrast minimum. Its menu bar row
draws the tile at 0.7 opacity and the name in secondary; on the stage a Mac
nothing reaches stands at 0.28 and its name is secondary, while the line under
the name keeps its strength. The waiting card draws no picture and is dashed,
which is what makes it recede; its words keep their contrast.

With Increase Contrast on, the tiles of a Mac that is away or pending draw at
full strength too. The words say the state either way: the line under the
name of the Mac, or its state line in the menu. Increase Contrast also gives a
card's hairline its whole point, the selection an edge, and the link colors
their increased-contrast values.

### Link colors

The link colors are the app's own, taken from the ring in its icon: cyan at
This Mac, violet at the other. They are the one place RotorFS does not follow
the system accent — under Graphite a grey cable beside grey tiles would leave
the pairing sheet with no color at all. Switches, selection and folder tiles
still follow the system, and RotorFS still declares no accent color.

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
| The node's glyph | `#FFFFFF` | `#0F1633` | `#FFFFFF` | `#000A26` |
| Read | `#0A93B8` | `#4DE3FF` | `#006F8F` | `#8AEEFF` |
| Write | `#6B52E0` | `#A995FF` | `#4F36C8` | `#C9BCFF` |

Read and write never rely on the color alone: they differ by arrow (`↓`, `↑`)
and, wherever a line is drawn, by dash.

## Sheets

### Pairing

The sheet `Pair…` opens, titled `Pair with <Mac>?`. 560 pt wide, at least
360 pt tall — the height of what it says: the code, its instruction and the
buttons — and never taller than 560. The 64 pt pictures of the two computers
either side of a 4 pt cable 96 pt long in the [link colors](#link-colors), a
gradient from the end at this Mac to the other end, with a node in the middle
(`RotorFSPairingLinkNode`):
a 36 pt disc in the cable's gradient wearing the `bolt.fill` glyph at 17 pt
semibold in the node's glyph color, in a 48 pt ring of the cable's middle color
at 0.18; the six-character pairing code at 34 pt; the instruction; what pairing does —
`<This Mac> and <Mac> will be able to open each other’s shared folders.` —
and the fingerprints one click away behind `Fingerprints`. Its buttons are
`Cancel` and `Pair`, `Try Again` after a failure, and `Close` alone once the
Mac has left the cable.

**The fingerprints expand side by side**, two equal columns in one well: the
fingerprint of the other Mac on the left under its name, and the one for this
Mac on the right under `This Mac`. Stacked, the two four-line grids would grow
the sheet past the window and clip its title and its buttons off both ends; two columns keep the
expanded sheet inside the 560 pt cap, and a 4×4 hex line — nineteen monospaced
characters — still fits a column at that width. Side by side the left column is
titled with the name of the Mac rather than `Fingerprint`, which beside `This Mac`
would not say whose it is. Where content does want more than the cap — a long
Agent failure under the expanded fingerprints — the well between the title and
the buttons scrolls, so the cap takes its height from the well rather than
cutting the title and the buttons off both ends.

**What the code proves.** Both computers derive it from the two SPKI fingerprints
alone, without talking, so it is on both discovered cards before anyone presses
Pair — large on both, which is where the two people read it to each other.
Different codes on the two screens prove the computers do not hold the same
identity pair. The same code makes that very likely and is not a proof: 30 bits
can be searched by a party that generates its own identity. The code is not a
secret and adds no replay resistance: the cable path is what authorizes the
transaction cryptographically. What the code gates is the confirmation. Nothing
is paired until the person at each Mac has compared it and pressed Pair, so a
mismatch stops the pairing instead of being undone afterwards, and the sheet's
copy says what to do with it: `<Mac> shows the same code while this sheet is
open. Pair only if the codes match.` See [Security model](SECURITY.md).

**Which cable it pairs over.** A Mac on two of the Thunderbolt ports of this Mac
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
presents the contact of the Mac on it, so the proof runs over the cable the two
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
While the sheet is ready it follows the card for its Mac, so a second cable plugged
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

**The sheet follows the identity of this Mac.** Opened before the automatic identity
creation has finished, it has no code and no Pair, and says why:
`RotorFS is still creating the identity of this Mac. The code appears as soon
as it exists.` The store hands it the fingerprint as soon as readiness, status, or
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
pairing active on both computers and the next refresh shows the card.

**Retry.** A failed pairing shows the failure in place — message, then recovery,
with its report chip — and replaces Pair with `Try Again`, which returns the sheet to ready with the code
still shown. Retry re-checks the Mac first: a scan gone stale or a service gone
away turns the sheet into its failure again rather than offering a Pair the
card would refuse.

**A failure takes the explanation off the sheet.** What pairing lets the two
computers do is a standing sentence, and under a failure and its recovery it reads
as the rest of that message rather than as the sheet's own explanation: two
unrelated paragraphs in one block. It is withheld for as long as the failure
stands and is on the sheet again as soon as the failure clears, whether that is
`Try Again` or the reason going away. Nothing else takes it off: every other phase
says it, whether or not `Pair` can be pressed there.

**A volume from the previous pairing.** Pair is refused before it starts when a
folder from a pairing this Mac removed is still mounted. The sheet shows the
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
`prepared` and a pairing awaiting confirmation from the other Mac leave the sheet
open so Retry can finish the work. A success closes the sheet with nothing to
press: pairing ends in the Connections view, where the cable to the Mac turns
solid and its panel wears its ring ([Just paired](#a-paired-mac)).

### Request

The same sheet on the other Mac, asking the same question. The pairing sheet's
size: the pictures of the two computers either side of the cable, the code at
34 pt, what to do with it, what pairing lets both computers do, and the two
fingerprints behind `Fingerprints`.

**Why there is a sheet at all.** Pairing is a confirmation, and this is where
the second half of it is given. The Mac that pressed Pair is holding its own
sheet open on the same code and waiting; nothing is paired on either Mac until
this one answers. Both computers derive the code from the two fingerprints
alone, so the two people are reading one value off two screens, and either of them can refuse
it. See [Security model](SECURITY.md).

**It is the gate.** The epoch behind it is prepared and uncommitted: the
responder's Agent refuses the commit from the other Mac while the question stands, so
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
destructive and aborts the prepared epoch on both computers; no alert asks again,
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
already compared that code and pressed Pair, and two computers each holding the other's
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
which is a window that could not present the sheet anyway. macOS activation is
cooperative: it may put the window behind whatever is in front, so the badge
and the request line remain the channel that waits — the Agent posts no
`<Mac> Wants to Pair with This Mac` banner for a Mac whose RotorFS is running,
since this sheet is the channel for that Mac. What is spent once per epoch is the
sheet going up, not the window opening: a window closed over that sheet without
answering is not opened again for that request, whether the request opened it
or the reader did, and the badge still carries it. The window going away takes
the sheet with it and answers nothing, so the next window is offered the same
question.

**Nothing is remembered.** There is no record of what has been answered,
because the request itself is the record: it exists on both computers while it is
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
the pictures of the two computers and need 560 pt for the fingerprints side by
side, and the decision sheet must have [no default button](#request), which a
confirmation action would be.

**A folder dropped on the window or the Dock icon** opens the same sheet with
that folder already chosen, as the Service in Finder does (see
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
`Preparing…` while the App passes the temporary access bookmark from Finder to
the Agent and the Agent creates its own persistent grant. This path opens no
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
case — with a footnote that states what the choice means for paired computers and nothing else.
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
| Unpair | `Unpair “<Mac>”?` | `Every folder open between the two computers closes, and neither Mac can open the other’s folders until they are paired again.` | Cancel, Unpair (destructive) |
| Unpair, a saved connection to that Mac | `Unpair “<Mac>”?` | the same sentence, then `RotorFS also forgets the saved connections to folders on this Mac.` | Cancel, Unpair (destructive) |
| Unpair, a volume from that Mac mounted | `Unpair “<Mac>”?` | the same two sentences, then `A folder still in Finder stays, with its saved connection, until you eject it.` | Cancel, Unpair (destructive) |
| Change Access | `Change “<share>” to Read only?` or `Change “<share>” to Read & write?` | `The new access applies to every paired Mac. RotorFS will briefly stop only “<share>” and disconnect every Mac using it. Other shared folders stay connected.` | Cancel, `Change to Read Only` or `Change to Read & Write` (default) |
| Remove Share | `Remove “<share>” from shared folders?` | `RotorFS will stop sharing “<share>” and remove only this saved share. The folder, its files, and the pairing between the two computers remain unchanged.`, led, while a Mac has the folder open or might, by the sentence the stop alert says | Cancel, Remove Share (destructive) |
| Stop sharing a folder a Mac has open | `Stop sharing “<share>”?` | `<Mac> is using this folder and will be disconnected.`, or `<n> computers are using this folder and will be disconnected.`, or, for a running share whose sessions are not current, `A Mac might be using this folder, and would be disconnected.`; then, when a session can write, `Some in-progress changes might not be saved.` | Cancel, Stop Sharing (destructive) |
| Forget Connection | `Forget the connection to “<share>”?` | `RotorFS will remove only this saved connection. The pairing between the two computers and the remote files remain unchanged.` | Cancel, Forget Connection (destructive) |
| Forget, volume still mounted | `Eject “<share>” first.` | `“<share>” is still mounted. Eject it in Finder, then forget the connection. The pairing between the two computers and the remote files remain unchanged.` (RFS-300) | OK (default, and Escape), `Copy Report` |
| Reset RotorFS | `Reset RotorFS on this Mac?` | `RotorFS will forget the folders this Mac shares, its saved connections, and the computers it is paired with. Your folders and their files aren’t changed. Before another Mac pairs with this one again, choose Unpair… for this Mac on that Mac.` | Cancel, Reset RotorFS (destructive) |
| Reset RotorFS, a configuration from a newer RotorFS | `Reset RotorFS on this Mac?` | `The configuration on this Mac was saved by a newer version of RotorFS. To keep it, install the latest version instead.`, then the same message | Cancel, Reset RotorFS (destructive) |
| Any of their failures | the error's message as shown — the authored sentence where [Report sentences as shown](#report-sentences-as-shown) gives one | the error's recovery | OK (default, and Escape), `Copy Report` |
| The first Quit with a folder shared or open | `Shared folders stay on after you quit RotorFS.` | `RotorFS’s background service keeps sharing the folders on this Mac and keeps folders from other computers open. To stop sharing a folder, turn off its switch. To close a folder from another Mac, eject it in Finder.` | Quit (default), Cancel |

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

Unpair ends the sessions between the two computers; it does not eject a volume
that is already mounted from that Mac. Such a volume stays in Finder, the
folder's row keeps its eject statement (`Eject in Finder to disconnect`), and
the Agent treats the surviving volume as a fence against reconnecting until the
user ejects it. The alert's first sentence describes the sessions; where the
card for the Mac shows a mounted folder, the message adds the last sentence, so the
alert is not contradicted by the Finder window still on screen afterwards. The
count comes from the card as the alert opens.

Unpair also forgets that pairing's saved connections, which is what the
`RotorFS also forgets…` sentence promises. Nothing can be opened through a
revoked epoch, so a record kept behind would only come back as a dead second row
beside the live one once the two computers pair again. The Agent forgets every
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

360 pt wide, anchored to `Details…` at the foot of the panel for a paired Mac,
its arrow on the trailing edge: what the panel has no room for.

- Header: the picture of the Mac, its name, and
  `Paired since Mar 2, 2026 · Thunderbolt` — the day with its year, then the
  route presented for the Mac. For a Mac that is away, `Last seen 9:14 AM`
  takes the route's place, in the card's wording: the time alone for today,
  then `yesterday at 9:14 AM`, then the full date. `Not connected` stands there
  only when no last-seen time is known. The route is the transport of the current
  sessions and running mounted connections with the Mac, RDMA first — the same
  connections that make the Mac online, so a stopped volume still in Finder
  never names a route nothing travels. The route is named by the link this Mac
  reaches the Mac over, so a Mac reached over the office Ethernet reads
  `Ethernet` and one reached over Wi-Fi reads `Wi-Fi`, including a Mac reached
  only through an inbound session reading a folder shared here. The accepted
  connection names that session's local link; unavailable evidence leaves it
  `Network`. The name belongs to the Mac, not to one folder: where two live routes to
  one Mac disagree, the best-ranked link speaks, so a Mac is named once. The
  route is what the folders travel, so a cable plugged back in under a folder
  running over Ethernet renames nothing: the line for the Mac in the Connections view
  keeps reading `Ethernet` until that folder's connection is upgraded to the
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
  identity fingerprints on the fixed grid — the one for the Mac, then
  `This Mac` — and
  `Copy Pairing ID`. They are what the code was derived from, and nobody needs
  64 hexadecimal characters to see how a Mac is doing. Four characters a
  group, four groups a line, so two fingerprints line up column for column.
  Nothing truncates them — a fingerprint that is silently cut cannot be
  compared. Copy Fingerprint puts the unspaced hex on the clipboard.
- Footer: `Unpair…`, which closes the popover as it asks in the window's
  alert. While it cannot be pressed it says why beside it:
  `Available once RotorFS has read which computers this Mac is paired with.` or
  `Available once RotorFS finishes the change in progress.`

The popover never disconnects anything. There is no Disconnect All: a
peer-level stop would leave mounted volumes dead until they were ejected, which
is exactly what "a connection has no Stop" rules out.

### Link telemetry

The link's activity has one full surface, [Monitoring](#monitoring), one click
away in the toolbar's switcher. There is no popover: the Connections view writes the
rates of each Mac under its name, and Monitoring has the history.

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
a Mac: the menu bar header, in words; the Connections view, under the name of the Mac
on the stage, in its `Other computers` row and on its panel; and a
[Monitoring](#monitoring) `By Mac` row. All three read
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

The link's activity. `RotorFSMonitoringView` draws three cards in a scroller,
40 pt in from either side — Activity, By Mac, and the sessions under
`Using folders on this Mac now`, in that order. Each card wears the
[card chrome](#cards) at the page's width. Its toolbar carries the time range, the one control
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
  up, so while nothing is connected and a folder on a paired Mac is resuming, the
  line says what that folder's row says, `Reconnecting…` or
  `Upgrading the connection…` (`RotorFSActivityTitle.resumeTitle(cards:)`),
  rather than `Not connected`. The title is `RotorFSActivityTitle.of(cards:)`:
  the name of the one paired Mac that is online or has a folder resuming,
  where there is exactly one, `RotorFS` while none is, else `<n> computers` (for
  example `2 computers`). A Mac reconnecting over the network after its last cable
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
  the gauges. The chart descriptor for VoiceOver has a summary — the chart's
  type, its range and its scale — and reads each sample's age as the readout
  writes it.
  The chart takes the height, and the cards under it run past the window's
  edge; the page scrolls to them.
- The chart, time axis, byte totals, peaks, and the history and byte totals
  of each Mac all use the selected rolling range. Gauges, per-Mac speeds, the
  shared row, and sessions remain live. The Connections view draws no history.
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

- `By Mac`, then one row per Mac the model attributes bytes to: its
  32 pt picture and name, its route — or `Not connected`, where the model still
  holds a counter for a Mac no current route reaches — its selected range
  against its own peak, its two current rates, and what it moved in the window
  as `Read <bytes>` over `Written <bytes>`, one total to a line so two large
  totals never cut each other short, summed over the points of that Mac alone by the
  Agent projection before display reduction. The rates are
  `RotorFSRatePair`: the arrow in the series color and the compact rate in
  tabular digits, as the menu bar prints it. Each row passes its own sparkline
  identifier, since two elements cannot answer to one. While the range's
  history loads, the bytes column shows `—`.
- `Used by two or more computers`, and one row, drawn only while a share is
  serving two or more computers: the folder tile, the folders' names, and
  `Serving <n> computers`, with the one current rate the model keeps for everything
  no Mac owns. No sparkline and no byte totals, because `unattributedRate` is
  a current rate and the model keeps no minute for the remainder; one row for
  all of them and not a row each, because the model keeps one such rate and
  not one per share, so a row per folder would have to invent a split.

**The page promises no sum.** The aggregate is the link's and the rows are what
each Mac owns; what no Mac owns is in the aggregate alone — a folder on this
Mac that two or more computers have open at once, and the bytes every recorded
checkpoint closes, which stay in the selected range after the share that moved
them is down to one Mac. The attribution rule is
[Link telemetry](#link-telemetry)'s own and is stated there rather than
restated here. The shared row draws the current part of that remainder, and the
rest of it has already aged out of a rate, which is why the selected-range
totals above the rows can exceed them.

**The third card** is headed `Using folders on this Mac now`: what the folders
on this Mac are serving right now, in four columns — `Folder`, `Mac`, `Access`,
`Link` — and nothing else, because that is everything a session carries. The
`Link` column reads in the words of the Connections view: the session's own link where
it names one, `Ethernet` or `Wi-Fi`, and otherwise `Thunderbolt` or `Network`.
There is no start time and no per-session byte count. It is a system `Table`:
rows select, every column sorts and resizes, and Command-C or the context
menu's `Copy` copies the selected rows, each as its four cells separated by
tabs. It opens sorted by folder, and it is as tall as its rows, so the page's
own scroll is the only vertical one; a column widened past the card scrolls the
table sideways. A session whose Mac no live pairing record claims is dropped
rather than named from a guess. The header says what the table lists, so
nothing under the table says it again.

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
  into one. The `Used by two or more computers` row reads
  `reportsCurrentSessions` share by share, so a share carried forward through
  a failed refresh contributes no row and no count — but a share that is
  current and serving two computers still draws that row while another share's
  failure holds the table on its state line.
- Every share's sessions are current and none is open:
  `No other Mac is using folders on this Mac.`

## Menu bar

`MenuBarExtra` in `.window` style, 340 pt wide, height bounded by the visible
screen. The inventory scrolls once it outgrows what is left after the actions
and the footer, which are measured rather than assumed. Nothing here is capped
or summarized: every Mac and every folder the Connections view shows is in the menu
too.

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
   While background sharing waits on approval the notice names the switch,
   under Background App Activity, and carries the Background sharing item's
   `Open System Settings…`, which opens Login Items & Extensions: the menu
   draws no checklist, so the sentence alone would name a heading and offer
   no way to its page.
   While RotorFS waits on Local Network permission the notice is the
   Background sharing item's sentence, with that item's `Open System
   Settings…` under it.
   While the service is ready and Finder integration is not on, the notice is
   the reason `Connect`, `Reconnect` and `Reconnect Now` are dimmed on the rows
   below it — RFS-122, or Finder integration's own detail — with the Finder
   integration item's remedy under it: `Open System Settings…`, which opens
   the window first, or `Try Again`. The window says this on the This Mac
   checklist; the menu draws no checklist, so without the notice its dimmed
   buttons would have only a tooltip.
2. **A Mac asking to pair with this one**, leading the inventory: the badge's
   own shield on a tile the size the glyph of a Mac wears, then three lines —
   the name of the Mac, `Wants to pair with this Mac`, and
   `Pairing code 7K2 · F9Q` — and `Pair…`. The row stands in for the row that
   Mac would otherwise have while the question is open,
   so a Mac asking is listed once:
   drawn again in a block of its own, the same Mac said the same sentence twice,
   one under the other. A Mac that still carries folder rows keeps its block,
   since those rows need a name over them. The name leads the row as the name
   of every Mac in this menu does, and truncates in the middle as they do, where a name's own ends are
   what tell two computers apart; what is being asked keeps a line of its own, in
   the words the card for that Mac carries, so a name that does not fit cannot
   take the width from them. Said as one sentence beside the button, neither
   would fit in full, and the state is what would be cut. The whole
   sentence is still what a reader who hears the row is given, as the row's own
   label. The decision sheet is the window's, so the button opens the window
   first and then asks the store for the sheet, and it is disabled by the
   window's own modal reason as the card's `Pair…` is — except over its own sheet,
   where the press only brings the window forward onto the question it is already
   asking. The line stays until the request is answered or expires — see
   [Request](#request) — and it is what carries one the sheet did not put in
   front of anybody: a request the window was closed on, one that arrived while
   the App was quit, and one whose window macOS did not bring to the front.
3. **One block per Mac.** A paired Mac leads with its glyph, name, and one
   line: the route while it is online, with the live rate appended when there
   is one — `Thunderbolt · ↓ 5.63 GB/s · ↑ 118 MB/s` — and what the card says
   of an offline Mac otherwise. Then the header `Folders on <Mac>`, the card's
   own, and the
   folder rows of that Mac. A Mac with no folders draws
   `<Mac> shares no folders yet.` or `No folders known yet.`, by the same rule
   the card uses. `Connect` and `Reconnect` are unavailable here as on the
   card while Finder integration is not on. A row whose Connect was refused
   for a setup reason carries the
   same `Open System Settings…` the card's row does, and from here it opens the
   window first. The remedy opens the File System Extensions pane directly. If
   macOS declines, it opens Login Items instead and writes the rest of the
   instruction onto the checklist item on the This Mac card, which the menu
   does not draw and the window does.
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
   its own line above, which is the row for that Mac unless it has folder rows to
   head, and the Mac waiting for the other person's answer has no
   verb of its own. Either can still carry folder rows, since a revoked pairing's
   saved connections attach to the card that names the same Mac.
5. **With no Mac at all**, one line:
   `No other Mac yet. Plug one in with Thunderbolt.`, or the pairing inventory's
   own placeholder when it could not be read. While background sharing waits
   on approval the line is the card's:
   `Turn on Background sharing to find other computers.`
6. **`Shared from this Mac`**, the card's own header, and the share rows of this Mac, or the placeholder
   line: `Loading…`, `Shared folders unavailable.`, or `No folders shared yet.`
   While background sharing waits on approval and no share is listed, it is
   `Turn on Background sharing to share folders.`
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
   extra while the app is not active, and a menu bar extra with the window closed
   — after a login launch, never — is exactly that. The panel closes because
   the app comes to the foreground, which is how `Open RotorFS` and
   `Share Folder…` leave it too.

The block for each Mac is separated from the next, so the name of one Mac
cannot read as one more row in the folder list of the Mac before it.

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
request expiring or being withdrawn — the window opening onto the decision sheet
does not spend it, since nobody has compared a code yet. The item's
accessibility label is `RotorFS, <health>`, with
`, 1 Mac wants to pair with this Mac` — or `, <n> computers want to pair with this Mac` —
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
  [selection](#selection-and-the-folder-and-mac-menus). **View** lists `Connections`
  (Cmd-1) and `Monitoring` (Cmd-2), then `Time Range`, ahead of Enter Full
  Screen; the window has no sidebar, so there is no Show Sidebar to list.
  **Window** lists `RotorFS` (Cmd-0), and **Help** the website's two pages.
- **A folder dropped on the Dock icon** arrives as `application(_:open:)` and
  starts Share a Folder with it in the window, which comes forward to show it;
  one folder, as from the Services menu in Finder, and nothing else is taken.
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
pressing `Turn On…` on the This Mac card or under the `Show notifications`
switch in Settings, or turning that switch on — and that press asks the Agent to request
it, and only while the authorization is still `notDetermined`. Until someone
opts in, no banner is posted; every event still reaches the row that owns it,
the This Mac card and the menu bar badge, which is where an interruption or an
arriving pairing request is said whether or not a notification was delivered.

`Turn On…` is the whole sentence, not the system half of it: the press sets
`notificationsEnabled` on before it asks macOS anything, so a Mac whose switch
was turned off is publishing again the moment the alert is allowed. Both
surfaces reach that through the store's one call, which writes the preference
whether or not it goes on to raise an alert, and Settings reads the switch back
from the preference so it shows what the press did.

The alert comes from macOS itself and stands until it is answered, so the request waits
half an hour before it gives up. Giving up is that request's own answer rather
than a service that went away: the card's `Turn On…`, disabled while the
request runs, is available again, so the person can ask again. The offer, the
switch's detail and the rest of the app stay exactly as they were, so an alert
nobody answered never blacks out the service or badges the menu bar.

The Agent's reply carries the answer the user gave, and only the status it
carries is applied. Don't Allow is an answer to a question the user asked for,
so it withdraws the offer, and Settings then says notifications are turned off
for RotorFS in System Settings, with a button that opens them. It stops there:
it does not turn the Background sharing item on the This Mac card orange,
raise the menu bar's notice, or badge the menu bar. A refusal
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
of a poll from a running app is left to the app, which opens the window on the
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
status reply that reaches the app without the identity of this Mac leaves the
request on the card for the Mac with nothing announced, the banner withheld all the
same, until a reply carries one — and then it is the badge and the request line
that carry the question, not a banner. The interruption banners pass no such
gate: a connection that stopped is a fact about a volume, not a question
waiting for an answer, and the row's own warning is what the app has to say
about it.

Titles do not begin with "RotorFS": macOS shows the app name above every
notification.

| Notification | Title | Subtitle | Body |
| --- | --- | --- | --- |
| A Mac asks to pair with this one | `<Mac> Wants to Pair with This Mac` | `Pairing code 7K2 · F9Q`, absent when the fingerprint of this Mac is unavailable | `Open RotorFS to compare the code and decide.` |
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
The subtitle names the folder and the Mac, and the
banners for one Mac share one thread, so three folders cut off at once group under that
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
what stops the banners, and the This Mac card can tell an unasked system from an
answered one. A request records the fresh answer before it replies, so the
reply the app applies already carries it.

## Settings

Settings is a `TabView` of four panes — **General**, **Connections** and
**Advanced**, the switches, and **Status**, the setup of this Mac — each a grouped
`Form` 480 pt wide with no inner page title. In a `Settings` scene that
`TabView` resolves to the preference toolbar macOS gives its own settings
windows: the four panes are toolbar items, labeled and drawn with `gearshape`,
`arrow.left.arrow.right`, `gearshape.2` and `checklist`, and the window is
titled after the pane in front rather than after the app. Settings reopens on
the pane it was last left on, saved as `RotorFSSettingsPane`.

All three switch panes group related switches inside `.formStyle(.grouped)`
`Section` cards, with a few short sentences per switch rendered inline under
its title in secondary `.subheadline` text (`switchLabel`): what the switch
does, and what it costs or what turning it off leaves. Only Connections'
Thunderbolt ports card uses a section-wide footer, because one explanation
covers every port row. The three panes of switches are one store-free view
(`RotorFSAppSettingsView`), handed the pane it draws; General takes the one
fact it cannot know, what macOS has answered about notifications, and the view
that joins the panes reads that from the store's snapshot.

### General

One grouped card for the app's own switches; dynamic login-item and
notification states sit inline under their switch's title.

- **Open at login**, detail
  `Shared folders and connections keep running even when RotorFS isn't open.`
  The switch's own problems take that detail's place, inline under the switch
  they are about: while macOS has not approved the login item, RFS-156 and
  `Open Login Items Settings…`; after a change that did not take,
  `RotorFS couldn’t change its login item. Try again, or allow it in Login Items Settings.`
  behind the warning glyph, with the same button. The system's own
  description of the failure is not shown: it is not written for this pane.
- **Show in menu bar**, detail `With it off, RotorFS stays in the Dock.` The
  switch is the menu bar item's `isInserted`, saved as `showsMenuBarExtra`, on
  until the user turns it off. With it off the app keeps its Dock icon whatever
  is on screen, since the Dock is then the one way back to RotorFS; the item's
  label stays alive while it is out, so the window a launch or a pairing
  request asks for still opens.
- **Show notifications**, detail
  `When another Mac asks to pair with this one or a connection is interrupted.`
  The switch is the preference the Agent reads, and it is on until somebody
  turns it off — so on a fresh install turning it on is not a press anyone
  makes, and a switch that only asked when it was turned on would never reach
  macOS at all.
- While macOS has never been asked, that detail is replaced by
  `macOS has not been asked to allow RotorFS notifications yet.` and a
  `Turn On…` button, the same store call the offer on the This Mac card presses
  and the same word its button uses. Turning the switch on presses it too. The store holds
  the rule — it asks only while the answer is `notDetermined`, and it has no
  answer at all until a reply carries one, so nothing in Settings asks before
  the Agent has said what macOS answered. The press also turns the switch on,
  since `Turn On…` means notifications on and the Agent reads the switch before
  it publishes; pressed under a switch somebody had turned off, the button
  moves that switch, which is why Settings reads the preference back after the
  press.
- While macOS has denied RotorFS notifications, the detail is replaced instead
  by `Notifications are turned off for RotorFS in System Settings.` inside the
  switch's label, with an `Open System Settings…` button that opens the
  Notifications pane and the `RFS-140` report chip sitting next to that
  button, outside the **Show notifications** switch, so VoiceOver reaches the
  two separately. The switch itself does not move: it is the user's own
  preference, and it applies again the moment the denial is lifted. The Agent
  posts the notifications, so the system authorizes its bundle and not the
  app's; the app learns the denial from `notificationAuthorization` in the
  service status and knows nothing about it until a reply carries one.

### Connections

One grouped card for how a folder from another Mac is reached and kept (each
switch on by default), followed by the Thunderbolt ports card when ports are
present.

- **Reconnect folders automatically**, detail
  `When a connection ends and the folder is still in Finder, RotorFS reconnects it. With this off, folders wait for you to click Reconnect.`
  The switch is the preference the Agent reads at every attempt, described in
  [Automatic reconnect](SECURITY.md#automatic-reconnect): within seconds, then
  less often for an hour, and again whenever a cable or network comes back.
- **Upgrade connections automatically**, detail
  `When a faster link to a Mac comes up, RotorFS upgrades the connection to each of its folders. Apps using a folder pause for a few seconds. With this off, click Use Faster Link on the folder.`
  The switch is the preference the Agent reads before every look and again
  before it upgrades a folder's connection. It is a switch of its own, not
  part of the reconnect one, because it has a cost of its own: apps using a
  folder wait while RotorFS upgrades its connection, which nothing has asked
  for.
- **Use multiple Thunderbolt links**, detail
  `Folders from a Mac on more than one Thunderbolt cable use up to four of them at once. Applies after you eject and connect again.`
  In [Multiple Thunderbolt links](#multiple-thunderbolt-links).
- **Thunderbolt ports RotorFS can use**, a section with one switch for each
  Thunderbolt port of this Mac, footer
  `A cable carries folders only if both computers have its port on. With a port off, RotorFS leaves its cable to other apps, and still finds and pairs with the Mac on its other end.`
  A port is named by where it is on the chassis, such as `Back, far left`,
  on a Mac whose model the port catalogue knows and whose registry says where
  each port is, and `Port 3`, by its receptacle number, on any other. A port
  with a cable to another Mac up says `Cable connected` beside its name. The
  section is absent on a Mac whose ports cannot be read. The three ports of a
  notebook keep the pane within the screen of a small MacBook; the six on a
  Mac Studio make it taller.

  A switch is stored against the port's receptacle number, which the hardware
  fixes, in the App Group defaults beside the other switches, and not against
  the port's `enN` name, which macOS may hand out differently after a
  restart. The Agent reads the preference each time the App polls it and the
  registry only when the preference or the interfaces changed, and turns the
  receptacles into the names of the moment.

  A port that is off carries no folder, and that is all it does not do. The
  Agent leaves it out where a folder's route is chosen: it is no live port
  for a saved route, no port the Mac is looked for on, its RDMA device does
  not count, and the scan's count of the links that can be lanes leaves it
  out, so no faster link is offered or looked for on it. The core is told
  the port's RDMA device: it names no route on it in a route list, makes no
  queue pair for a link hello or a route proof that names one all the same,
  makes no link from it and finds no link on it. The links that are up on
  it are not retired at once. The Agent first hands over each folder of
  this Mac that runs over the port, as a press of Use Faster Link does:
  the volume holds what apps ask of it, and the resume chooses the folder's
  lanes again, over the other cables or the network, so an app meets a
  pause and no error. A folder that was resuming, or had not chosen its
  lanes yet, is asked at a later look of the same wait. The core then
  retires the port's links, once none is up on it any more (a link goes
  with its last channel) or twenty seconds after the ports last changed,
  whichever comes first. Until then the share server refuses a new channel
  on such a link without retiring it. A folder still on one
  then, whose volume kept its session or did not answer, meets what it
  meets when a cable goes: the retirement is recorded as a link that
  ended, in the Agent alone, so the Agent downgrades the folder's
  connection at once, but the extension, which decides how long a volume
  holds what apps ask, saw no cable go and holds for the settling second
  only. The other Mac is told at once (below) and hands its own folders
  over in the same way, so the links are usually left well before the
  twenty seconds are up. Folders of a Mac that could not be told, or is on
  an earlier version, keep running for those twenty seconds, are then
  interrupted, and reconnect by the ordinary route walk, on which this Mac
  now names no route for the port. Discovery, the peer-control
  listeners and pairing read the interface inventory, which is not filtered,
  so a Mac is still found and paired on a port that is off.

  One route is not covered. A folder's TCP fallback is chosen by address,
  and an address that does not say which port it leaves by can still cross
  the cable of a port that is off: one on the Thunderbolt Bridge, reached
  through `bridge0`, which does not say which member carried a connection,
  or a name that resolves to a port's own address. A saved route scoped to
  the port itself is skipped, as on a port with no cable. RDMA cannot cross
  it: the port's RDMA device is refused whichever interface a query arrived
  on.

  Paired computers tell each other their ports. The catalog a Mac serves under
  an active pairing carries a list of its Thunderbolt ports, one row a
  port: the receptacle number, the side of the chassis and the place along
  it, the port's hardware address, and whether the port is off. A port is
  off in the list once the core makes no new use of it, and not as soon as
  the switch is turned: the other Mac hands its folders over when it reads
  that a port went off, and a handover that came before the core refused
  the port would land on the same cable again. The catalog
  asked for with no pairing named, which the cable allows before there is
  one, carries no list, and no discovery record carries any of it. The list
  is an optional field, so the peer-control version does not change: a Mac
  on an earlier version sends none and ignores one, and a Mac that has sent
  none is taken to have every port on. The list is an extra, and a list
  that breaks its bounds costs nothing but itself: the frame's own checks
  do not read it, the sender leaves out one it could not vouch for, and the
  reader takes one that fails its check for none, so the folders the same
  frame lists still arrive. The Agent keeps the last list from each Mac in memory,
  with its catalog's freshness, for as long as the Mac stays paired, and
  stores none of it. A list that differs from the last starts the looks
  for a faster link, as an interface change does: a port that came on at
  the other Mac is a link that came up.

  A list travels the other way too. A catalog request that names its
  pairing carries the list of the Mac that asks, in a field with the same
  bounds and the same leniency, and the Mac that answers keeps it as it
  keeps one from a catalog, under the fingerprint TLS authenticated. A Mac
  whose ports changed asks each Mac it is paired with for its catalog at
  once, so the other Mac hears of the change in that request and does not
  wait for its own next reading. A list in which a port went off since
  the last list from that Mac hands over every folder from that Mac that runs over RDMA, on whichever cable:
  the list does not say which link of this Mac ends in the port for a
  cable on the bridge, the resume asks that Mac for its routes again, and
  it names none on the port. A Mac on an earlier version does not read the
  field, and is in the position of a Mac that could not be told.

  The address is what ties a cable's two ends together. The scan reads, on
  each standalone port of this Mac, the hardware address of the port at
  the other end, which that port's own pairing record carries; the list from
  the other Mac says which of its receptacles that address is. The scan's card
  keeps each usable link's two ends, and a link whose far port is off is
  counted as one whose near port is: it is no lane and no folder link, so
  no faster link is offered or looked for on it. The far end of a link
  through the Thunderbolt Bridge is left unnamed, and so taken to be on:
  the bridge may show its own address in place of a member's, and a guess
  could turn off a link that works. A folder's session does not leave such
  a port out of its own route walk either. The other Mac names no route
  there and refuses one, so what the list changes is what is offered, not
  what is allowed; and since the address and the fingerprint the match
  reads come from a pairing record, which is not authenticated, a Mac on
  the cable that copied them could at most withdraw an offer.

  A folder open over the network while every link to its Mac is on a port
  that is off says
  `The cable is on a Thunderbolt port that is off for RotorFS in Settings.`
  on its row, in place of the cable's offer, and
  `The cable is on a Thunderbolt port that is off for RotorFS on the other Mac.`
  where every such port is on the other Mac, since Settings on this Mac then
  have nothing to change. It is a user's own choice and not a fault, so
  like the offers it carries no report code.

### Advanced

Two grouped cards — **Read speed** above and **Folders and network** below —
for what a folder costs the processors of this Mac and the other Mac, each
switch on by default.

**Read speed**

- **Use extra processor cores for shared folders**, detail
  `Other computers read folders from this Mac faster. Uses up to two more processor cores for each Thunderbolt link while they read.`
  In [Extra processor cores for shared folders](#extra-processor-cores-for-shared-folders).
- **Use an extra processor core for small reads**, detail
  `About 10% faster when an app reads a folder on another Mac in many small pieces. Uses one more processor core for each such folder.`
  In [Extra processor core for small reads](#extra-processor-core-for-small-reads).
- **Read ahead in large files**, detail
  `Faster memory-mapped reads over Thunderbolt RDMA. Uses processor time and asks once for Network Volumes. Starts on connect.`
  In [Read ahead in large files](#read-ahead-in-large-files).

**Folders and network**

- **Recheck missing items from other computers**, detail
  `Finds an item another Mac adds after an app has looked for it, within seconds, except at the top level of a shared folder. Takes a little extra work on both computers.`
  Below macOS 27.2 the switch is off and disabled, and its detail begins
  `Requires macOS 27.2 or later.` In
  [New items from other computers](#new-items-from-other-computers).
- **Watch for items removed on other computers**, detail
  `Forgets an item another Mac deletes, moves or replaces within about 5 seconds, so its name can be used again. Checks every 5 seconds while a folder is connected.`
  In [Items removed on other computers](#items-removed-on-other-computers).
- **Look for paired computers on the network**, detail
  `Looks on Ethernet or Wi-Fi once a minute, which may wake a sleeping Mac.`
  The switch is the preference the app reads before each look, described
  under [A paired Mac](#a-paired-mac).

### Status

The three setup items the This Mac card draws — **Background sharing**,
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
`Checking…` until the service has answered for the first time. The dot is
orange while an item waits on the user, gray beside `Updating` and
`Checking…`, and green beside `Ready`. See [This Mac](#this-mac).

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
itself; the messages on the wire are the same either way. The detail says what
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
default, acts on this Mac as the one that reads folders on another Mac. FSKit
hands every read to the volume one at a time, and a read that finds the
volume's serial executor idle wakes it. While this switch is on and reads come
less than 50 µs apart, the volume's read drain spins up to 50 µs for the next
read instead of ending, so the next read finds it awake and wakes nothing.
Off, the drain ends as soon as it runs out of reads. One read alone never makes it spin; the 1 MiB callbacks
of a large read, which arrive close together, make it spin once at the end of
each burst. Each mounted folder has its own drain, so each folder an app
reads this way can keep one core busy. The detail names the cost and when it
applies: one more core for each such folder, while its small reads stream in.
It is a separate switch from
`Use extra processor cores for shared folders`, because the two trade-offs
apply to different computers: the helper cores on the sharing Mac, and the
spinning drain on the reading Mac.

The App writes the switch to the App Group suite under `smallReads`
(`RotorFSSmallReadsPreference` in `Service/RotorFSServiceProtocol.swift`), and
the extension's volumes read it there under `RotorFSVolumeSmallReadsKey` as a
read drain starts, at most once a second. A change therefore applies a second
or so later, with no eject or new Connect. The service tests check that the
extension's read, through CFPreferences, sees what the App writes through
UserDefaults, and the volume tests check that the volume reads it.

### Read ahead in large files

Advanced's third switch, `Read ahead in large files`, on by default, acts on
this Mac as the one that connects to **Read Only** folders on another Mac, or
**Read & Write** folders for files your Mac doesn't have open for writing,
over Thunderbolt RDMA. When an app scans a large memory-mapped or cached file
sequentially, the extension detects the scan (only while this Mac does not
have the file open for writing and it has no buffered or unsynchronized
writes) and the Agent's read-ahead worker asks macOS (`F_RDADVISE`) to bring
upcoming blocks in parallel, avoiding the serialized one-megabyte page-in
path in macOS. The first time a folder uses Thunderbolt RDMA (on connect, reconnect or
a faster-link upgrade; never over TCP), macOS asks once for Network Volumes
access; declining leaves folders working normally without read-ahead, and
turning the switch off skips both the worker and the prompt.

The App writes the switch to the App Group suite under `readAhead`
(`RotorFSReadAheadPreference` in `Service/RotorFSServiceProtocol.swift`). The
Agent checks it through `RotorFSReadAheadStartGate` when a folder connects or
resumes, and a running worker polls `isEnabled(inApplicationGroup:)` via
`CFPreferencesAppSynchronize` about once a second. Turning the switch off
therefore pauses read-ahead hints on connected folders within about a second;
turning it back on resumes within about a second on folders whose worker is
already running, and takes effect on connect or resume for folders connected
while it was off. The service tests check the App Group round-trip and the
start gate's truth table.

### New items from other computers

Advanced's fourth switch, `Recheck missing items from other computers`, on by default
from macOS 27.2 (off and disabled below it, where macOS keeps the missed name
through the clear), acts on this Mac as the one that connects to folders
on another Mac. macOS keeps a lookup that missed and does not ask RotorFS about
that name again (FB24419825), so a file or folder another Mac adds under a name an app
here already looked for stays missing by name. With the switch on, a lookup
that misses in a folder below the top level has the volume check the change
journal of the serving Mac, and clear that folder's cached names once a name may
have appeared there. At the top level of the shared folder macOS refuses the
clear (FB25077250), so there the remedy stays an eject and a new Connect; the
detail says the top level is the exception.

The detail says what the switch fixes, where it cannot, and that it costs a
little extra work on both computers. The work is the checks this Mac makes for
ten minutes after a lookup that missed; the watch the serving Mac keeps on the
shared folder, which
runs until ten minutes after the last check from any Mac, so turning the switch
off does not end it at once; and a slower first look into a refreshed folder,
one whose cached names were cleared. Both costs are small:
a cleared folder costs a little time once for each of its names that is looked
up again, and while a Mac checks, the Agent on the serving Mac spends processor time
in proportion to the files created in the shared folder.
Off, a lookup that misses arms nothing, and the volume drops what it had armed
without clearing it and stops checking; the folder watch on the serving Mac stops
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

### Items removed on other computers

Advanced's fifth switch, `Watch for items removed on other computers`, on by default,
acts on this Mac as the one that connects to folders on another Mac. macOS
also keeps the item it found at a name, and asks RotorFS nothing about that
name before it makes a folder or a symbolic link there, so once the serving
Mac deletes, moves away or replaces an item this Mac has seen, a new folder
with that name fails with `File exists`, and a replaced folder at the top
level can answer `Stale NFS file handle` (FB25243414), until an operation
that reaches RotorFS finds the item gone and has macOS forget it. With the
switch on, each mounted folder checks the change journal of the serving Mac
every 5 seconds for as long as it is connected, and has macOS forget each
item it holds where the journal says one went away, once the serving Mac
confirms it is gone and unless an app here still has it open.

The detail says what the switch fixes and what it costs: a check every 5
seconds while a folder from another Mac is connected. The serving Mac watches
the shared folder for as long as a Mac checks, which is a little work on both
computers. It is a separate switch
from `Recheck missing items from other computers`, because the costs differ: that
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
| Toolbar switcher, in the middle of the toolbar | `Connections`, `Monitoring` — label `View`, tooltip `Switch between Connections and Monitoring` |
| Window title | none drawn; for VoiceOver and the Window menu, the selected view's own word: `Connections`, `Monitoring` |
| Scene name, and its item in the Window menu | `RotorFS` ⌘0 |
| App menu | `About RotorFS` (credits `Build identifier` and the identifier, then the trademark notice of the website's footer), `Quit RotorFS` ⌘Q |
| File menu | `Share Folder…` ⌘N |
| View menu | `Connections` ⌘1, `Monitoring` ⌘2; `Fit All Computers` (`Fit the Open Mac` while one is open) and `Stack Desktop Computers` — enabled only while the Connections view is in front; then `Time Range`: `1 minute`, `5 minutes`, `10 minutes`, `30 minutes`, `1 hour` — enabled only while Monitoring is in front |
| Folder menu | `Connect` (`Reconnect` for a folder that offers it), `Use Faster Link`, `Show in Finder`, `Copy Path`; `Change Access…`, `Stop Sharing` (`Start Sharing` for a share whose switch is off); `Forget Connection…`, `Remove Share…` — every item always listed, enabled only while the selection can take it |
| Mac menu | `Pair…`, `Connect All`, `Copy Pairing Code`; `Unpair…` — the same rule |
| Help menu | `RotorFS Help` ⌘?, `Troubleshooting` — the website's guide and troubleshooting pages |

### Connections view

| Where | Copy | Code |
| --- | --- | --- |
| Toolbar, on both views | `Share Folder…` |  |
| Toolbar, disabled without an identity | `Share Folder needs the identity of this Mac first.` | RFS-102 |
| Toolbar, disabled while a setup item is not done | The unfinished item's sentence: `RotorFS Finder integration is not enabled.` while Finder integration is not allowed, otherwise the item's own detail. A folder sent from the Services menu in Finder or dropped on the Dock icon is answered with the same sentence on the Share a Folder sheet, with `Finish setting up RotorFS, then choose Share with RotorFS again in Finder.` `Share` on a sheet already open is answered with it too, with `Finish setting up RotorFS, then click Try Again.` | RFS-122 |
| A Finder Services request with no single folder in it | `Select one folder in Finder to share with RotorFS.` |  |
| A Finder Services request while a dialog is open | `Finish or cancel the open RotorFS dialog, then try again.` |  |
| Sidebar captions | `Ports`, `Other computers` — drawn as written, in semibold |  |
| A port's switch, to VoiceOver | `Use <port> for RotorFS`; the row's button has the hint `Shows the port on the stage.` |  |
| The stage, to VoiceOver | `Mac computers, in three dimensions`, hint `Left and Right Arrow move between computers. Return opens one.` |  |
| The label of a Mac | `<Mac>`, with `This Mac` beside the name of this Mac; tooltip `Open <Mac>`, or `Show the ports on this Mac`; hint `Opens its folders.`, or `Turns the stage to the ports on this Mac.` |  |
| Under the name of a paired Mac | `<link> · <folders>`: the link `Thunderbolt`, `Thunderbolt · <n> links`, `Ethernet`, `Wi-Fi` or `Network`; the folders `1 folder needs attention`, `<n> folders need attention`, `1 folder to eject`, `<n> folders to eject`, `No folders shared`, `No folders open`, `1 folder open`, `<n> folders open`, `<open> of <n> folders open`; `Paired` with nothing to say |  |
| Under the name of a paired Mac, a folder resuming | `Reconnecting…`, `Upgrading the connection…` |  |
| Under the name of a paired Mac, nothing reaching it | `Not connected`, `Not connected · Last seen 9:14 AM`, `Not connected · Last seen yesterday at 9:14 AM` |  |
| Under the name of a Mac found on the cable | `On the cable, not paired`, `No longer on the cable` |  |
| Under the name of this Mac during setup | `Setting up` |  |
| The rates of a Mac | `↓ <rate>` and `↑ <rate>` in the read and write colors, spoken `Reading <rate>, writing <rate>` — only while it moves bytes |  |
| Legend | `Carrying folders`, `Off for RotorFS`, `Not paired`, `Reconnecting`, `Network` — only the styles drawn now |  |
| Stage buttons | Fit: tooltip `Fit all computers` or `Fit the open Mac`, label `Fit All Computers` or `Fit the Open Mac`; the stack toggle: tooltip `Stack desktop computers`, label `Stack Desktop Computers` |  |
| Panel | `Close` — the ×'s tooltip and label |  |
| Port panel | the sentence in [A port's panel](#a-ports-panel), `With <Mac>:` before the rates, `Use for RotorFS`, `Other end`, `<Mac> · <port>`, `Show <Mac>` or `Show This Mac` |  |
| Stage, top-trailing corner beside the sidebar | `Refreshing` — the spinner's label |  |

### This Mac

| Where | Copy | Code |
| --- | --- | --- |
| Subtitle, and the fallback name | `This Mac` |  |
| Headline | `Ready`, `One step left`, `Setup`, `Updating`, `Checking…` |  |
| First run, over the checklist | `Welcome to RotorFS` / `Set up this Mac, then join another with a Thunderbolt cable. RotorFS stays in the menu bar and keeps sharing after you close this window.` — while no Mac has ever been paired, no folder is shared and RotorFS is not finishing an update |  |
| Card headers | `Setup` over the checklist, `Shared from this Mac` over the shares — drawn as written, in semibold |  |
| Items | `Background sharing`, `Finder integration`, `Identity` |  |
| What each item is for, while it is not done | `Keeps your folders shared after this window closes.`, `Lets folders from other computers open in Finder.`, `Lets other computers recognize this one when they pair.` |  |
| Background sharing details | `Allowed in Login Items`, `Not allowed yet. In System Settings, scroll to Background App Activity and turn on RotorFS.`, `Checking…` — the code chip only under a step that failed, not one merely not done | RFS-147 |
| Finder integration details | `Allowed`, `Not allowed yet. Turn on RotorFS in File System Extensions.`, `Checking…`; `Waiting for Background sharing` while that approval is owed and Finder integration has not answered | RFS-147 |
| Identity details | `Created for this user`, `Creating…`, `Checking…`; `Waiting for Background sharing` while that approval is owed |  |
| Remedies | `Open System Settings…`, `Try Again`, `Reset RotorFS…` |  |
| Background sharing details, a configuration RotorFS can’t read | `RotorFS can’t read its configuration on this Mac.` / `Click Reset RotorFS… to start over. Your folders and files aren’t changed.` | RFS-367 |
| Background sharing details, a configuration from a newer RotorFS | `The configuration on this Mac was saved by a newer version of RotorFS.` / `Install the latest version of RotorFS, or click Reset RotorFS… to start over.` | RFS-368 |
| Background sharing details, RotorFS finishing an update | `RotorFS is finishing an update.` / `Eject RotorFS volumes in Finder. RotorFS finishes the update when they’re ejected.` while a RotorFS volume is mounted here, else `Another Mac is using a folder this Mac shares. RotorFS finishes the update when that Mac ejects it.` while another Mac is, else `Finishing the update…` for a minute, then `If this continues, turn RotorFS off and on in System Settings → General → Login Items & Extensions.` | RFS-375 |
| Background sharing details, a copy of the app an update replaced | `RotorFS was updated.` / `Quit RotorFS and open it again.` | RFS-376 |
| Background sharing details, Local Network permission not given, whether macOS is still asking or the person declined | `RotorFS is waiting for Local Network permission. Click Allow when macOS asks, or turn RotorFSAgent on in System Settings > Privacy & Security > Local Network.` / `Open System Settings…` — the item needs approval, the checklist stays up until it is allowed, and goes by itself once it is |  |
| Under the checklist, on a Mac that shares folders | `Your folders stay shared during setup.` |  |
| Finder integration details, a module registered elsewhere | `macOS registered a different copy of RotorFS on this Mac. Remove the other copies — an old build, or one outside Applications — then retry.` — what FSKit lists a RotorFS module for, with none of them this app's own | RFS-101 |
| Shared from this Mac, confirmed empty | `Folders you share appear here.` |  |
| Notifications offer | `Turn on notifications` / `RotorFS notifies you when another Mac asks to pair with this one or a connection is interrupted.` / `Turn On…` |  |

### Other computers and their panels

| Where | Copy | Code |
| --- | --- | --- |
| Waiting card title | `Pair another Mac` |  |
| Waiting card body | `Join two Mac computers with a Thunderbolt cable and run RotorFS on both. The other Mac appears here on its own.` |  |
| Waiting card, still scanning | `Looking on Thunderbolt…` |  |
| Waiting card, scan refused Local Network access, whether macOS is still asking or the person declined | `RotorFS is waiting for Local Network permission.` / `Open System Settings…` |  |
| Waiting card title, background sharing not allowed yet | `Other computers` |  |
| Waiting card body, background sharing not allowed yet | `Turn on Background sharing to find other computers.` |  |
| Waiting card title, inventory unreadable | `Other computers unavailable.` | RFS-103 |
| Waiting card body, inventory unreadable | `Paired computers stay paired. This list returns when RotorFS can read it again.` |  |
| Header over the folders on a Mac | `Folders on <Mac>` — drawn as written, in semibold |  |
| Connect All, beside that header while two or more folders could be opened and none is open or on its way | `Connect All` — label `Connect all folders on <Mac>`, hint `Opens each folder in Finder.` |  |
| Pending | `Wants to pair with this Mac`, `Waiting for <Mac>`, `Pairing incomplete`, `Confirming pairing…`, `Unpairing…`, `Unpaired`, `Pairing status unavailable` | RFS-146, RFS-143 |
| Discovered body | `Pair once, and either Mac can open the folders the other shares.` |  |
| Discovered, over the code on its plate | `Check that both computers show this code.` |  |
| Discovered, code | `7K2 · F9Q` |  |
| Buttons | `Pair…` — the panel's width for a Mac found on the cable, beside the code for a pending pairing that can be resumed, and for a Mac asking to pair with this one; label `Pair with <Mac>` |  |
| Pairing code line, pending only | `Pairing code 7K2 · F9Q` — the panel for a paired Mac shows no code; the Mac details do |  |
| Footer, off the cable with folders | `Connect tries the cable first, then the network.` |  |
| Footer, folders listed | `Eject a folder in Finder to disconnect it.` |  |
| Footer, catalog read, none served | `<Mac> shares no folders yet.` |  |
| Footer, catalog never read | `No folders known yet.` |  |
| Pair… refused, Mac away | `Plug the two computers together to finish pairing.` — under the button and in its tooltip, without the code | RFS-104 |
| Pair… refused, stale scan | `Thunderbolt scan results are stale. Wait for RotorFS to scan again.` | RFS-105 |
| Pair… refused, service away | `RotorFS's background service is not available. Pairing needs it.` | RFS-106 |
| Pair… refused, pairing records unreadable | `RotorFS cannot read which computers this Mac is paired with right now. Wait for it to read them again.` | RFS-107 |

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
| Catalog says the Mac turned it off | `Not sharing`, with no note and no attention line: the other Mac chose it. Only a Connect the Mac refused adds a line, as described below |  |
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
| Interrupted, the two computers unpaired | `Disconnected unexpectedly. Eject it in Finder; pairing with <Mac> again makes its folders available.`, with `If it is still in Finder, eject it;` in place of the eject for an unproved volume, and `Disconnected unexpectedly. Pairing with <Mac> again makes its folders available.` for a volume that is gone — `Disconnected unexpectedly.` whoever ended it | RFS-148, RFS-149, RFS-150 |
| Interruption warning, the exact volume still there and resumable | `RotorFS Connection Needs Attention. The connection ended and “<name>” is still mounted. Reconnect to use it again: the volume stays in Finder, and ejecting it there is still how you disconnect.` | RFS-301 |
| The same, while RotorFS is trying to reconnect it on its own | `RotorFS Connection Was Interrupted. The connection ended and “<name>” is still mounted. RotorFS keeps trying to reconnect it: the volume stays in Finder, and ejecting it there is still how you disconnect.` | RFS-167 |
| Interruption warning, the exact volume still there and unresumable | `RotorFS Connection Needs Attention. The connection ended and “<name>” is still mounted. Eject it in Finder, then connect again.` | RFS-302 |
| Restart warning, the exact volume still there | `RotorFS Connection Needs Attention. RotorFS restarted and “<name>” is still mounted. Eject it in Finder, then connect again.` | RFS-164 |
| Restart warning, the volume gone after the eject | `RotorFS Connection Was Interrupted. RotorFS restarted while “<name>” was open. Connect will choose its route again.` | RFS-165 |
| Reconnect refused | the Agent's own sentence — the two computers no longer paired, the volume ejected meanwhile, a press answering a stale interruption, a previous session still ending; a volume no Agent can resume is withheld from the row rather than refused at the press | RFS-402, RFS-410, RFS-416, RFS-423 |
| Reconnect that failed while resuming | the session's own sentence — the exact mount gone, the mounted folder never asking — with `Review the folder's status, then reconnect.` | RFS-417, RFS-418, RFS-419, RFS-420 |
| Reconnect still starting after the observation window | `Reconnecting…` continues until the Agent reports its result; no timeout alarm |  |
| Reconnect with no ready or starting status at the observation limit | `RotorFS started the reconnect but did not report the folder ready in time.` / `Review the folder's status before reconnecting. The volume stays in Finder.` | RFS-116 |
| Connect with no ready or starting status at the observation limit | `RotorFS saved the connection but did not report the folder ready in time.` / `Review the folder's status before connecting again.` | RFS-117 |
| Connect or Reconnect stopped before ready | the Agent's detail, or `The connection stopped before the folder was ready.` / `Review the folder's status before connecting again.` | RFS-118 |
| Connect or Reconnect whose session found the connection held — a previous session still ending | `The previous session for “<name>” is still ending. Wait a moment, then reconnect.` — the Agent's answer; the session mounted nothing, so nothing new is recorded, published or fenced, and a Reconnect keeps its interruption | RFS-423 |
| Connect, the Mac unreachable | `<Mac> isn’t reachable on the cable or the network.` / `Check that <Mac> is awake and on this network, or plug the two computers together, then connect again.` — no button | RFS-119 |
| Folder row menu | `Show in Finder`, `Reconnect Now`, `Dismiss Interruption Warning`, `Dismiss Failure Warning`, `Dismiss Error`, `Copy Path`, `Copy Connection ID`, `Copy Pairing ID`, `Copy Report <RFS code>`, `Forget Connection…` — the menu button is always drawn |  |
| Row menu button | label `Actions for <name>`, tooltip `More actions` |  |
| Dropped from the catalog | `No longer shared by <Mac>.` | RFS-120 |
| Connect refused, the Mac stopped sharing it | `<Mac> no longer shares this folder.` / `Ask <Mac> to share the folder again, or forget this saved connection.` | RFS-121 |
| Connect refused, the catalog lists the folder as not served | the reason the catalog of the other Mac gives, word for word, as the attention line and not again as the note: `The other Mac isn't sharing it.` for a folder it turned off, otherwise one of the reasons under `Unavailable` above. A saved connection's failed session says the same sentence. It lasts until the next press, its dismissal, or a newer catalog that no longer gives that reason |  |
| The same folder, listed as shared again | `The folder is available again. Connect to use it.` — a quiet note in the refusal's place, with `Connect`, until the next press or the refusal's dismissal (`Dismiss Error`, or `Dismiss Failure Warning` for a saved connection), and only while the catalog serves the folder |  |
| Interrupted and resumable, the catalog lists it as available again | `The folder is available again. Reconnect to use it.` — a quiet note, with `Reconnect`; an earlier refusal reads `Last reconnect attempt: <sentence>`; while RotorFS is still reconnecting it on its own, the row reads `Reconnecting…` instead |  |
| Connect without Finder integration | `RotorFS Finder integration is not enabled.` / `Open System Settings, enable RotorFS in File System Extensions, then retry.` / button `Open System Settings…` | RFS-122 |
| `Connect`, `Connect All`, `Reconnect`, `Reconnect Now` unavailable while Finder integration is not on | `RotorFS Finder integration is not enabled.` as the tooltip and the VoiceOver hint, and as the menu bar's notice with `Open System Settings…`; Finder integration's own detail while it is unavailable for another reason | RFS-122 |
| Share row menu | `Show in Finder`, `Change Access…`, `Dismiss Error`, `Copy Path`, `Copy Share ID`, `Copy Report`, `Remove Share…` — the menu button is always drawn |  |
| Share row, a Mac has the folder open | `<Mac> is using it.`, or `<n> computers are using it.` — a quiet line under the access |  |
| Switch help | `Share <name>`, `Stop sharing <name>`; while the service is away, `Sharing is unavailable until RotorFS’s background service is ready.` A modal reason from the window (the sheet or alert it is presenting) is shown instead of any of these while it applies |  |

### Sheets

| Where | Copy | Code |
| --- | --- | --- |
| Pairing title | `Pair with <Mac>?` |  |
| Pairing message | `<This Mac> and <Mac> will be able to open each other’s shared folders.` |  |
| Code instruction | `<Mac> shows the same code while this sheet is open. Pair only if the codes match.` |  |
| Consequence | `Both computers can open each other’s shared folders, now and later. Each folder keeps its own Read only or Read & write setting.` — withheld while the sheet presents a failure, back as soon as it clears |  |
| No identity yet | `RotorFS is still creating the identity of this Mac. The code appears as soon as it exists.` | RFS-123 |
| Identity a code cannot use | `The identity of this Mac is not in a form a pairing code can be derived from. Cancel and check Identity on This Mac.` | RFS-124 |
| Mac gone | `<Mac> is no longer on the cable.`, with `Close` in place of `Cancel` | RFS-125 |
| Pairing refused, a volume from the previous pairing | `“<Folder>” is still mounted from the previous pairing.` / `Eject it in Finder, then pair again.` | RFS-126 |
| Pairing failed, the Thunderbolt check failed | the check's own sentence / `Try again. If it keeps failing, check the Thunderbolt cable between the two computers.` | RFS-312, RFS-314, RFS-315 |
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
| Folder dialog message | `RotorFS shares the folder you choose with paired computers.` |  |
| Access segments | `Read Only`, `Read & Write` — control labels, in title style |  |
| Read only footnote | `Paired computers can open files in this folder but can’t change them.` |  |
| Read & write footnote | `Paired computers can change and delete files in this folder. You can switch to Read only at any time.` |  |
| Share sheet buttons | `Cancel`, `Share`, `Try Again` |  |
| Share sheet, creating the share | `Sharing…` |  |

### Alerts

| Where | Copy | Code |
| --- | --- | --- |
| Unpair | `Unpair “<Mac>”?` / `Every folder open between the two computers closes, and neither Mac can open the other’s folders until they are paired again.` / `Cancel`, `Unpair` (no default button) |  |
| Unpair, a saved connection to that Mac | the same message, then `RotorFS also forgets the saved connections to folders on this Mac.` |  |
| Unpair, a volume mounted | the same two sentences, then `A folder still in Finder stays, with its saved connection, until you eject it.` |  |
| Change Access | `Change “<share>” to Read only?` or `Change “<share>” to Read & write?` / `The new access applies to every paired Mac. RotorFS will briefly stop only “<share>” and disconnect every Mac using it. Other shared folders stay connected.` / `Cancel`, `Change to Read Only` or `Change to Read & Write` (default) |  |
| Remove Share | `Remove “<share>” from shared folders?` / `RotorFS will stop sharing “<share>” and remove only this saved share. The folder, its files, and the pairing between the two computers remain unchanged.`, after the Stop Sharing sentence below while a Mac has the folder open / `Remove Share` |  |
| Stop Sharing, the switch turned off while a Mac has the folder open | `Stop sharing “<share>”?` / `<Mac> is using this folder and will be disconnected.`, `<n> computers are using this folder and will be disconnected.` or `A Mac might be using this folder, and would be disconnected.`, then when a session can write `Some in-progress changes might not be saved.` / `Stop Sharing` |  |
| Forget Connection | `Forget the connection to “<share>”?` / `RotorFS will remove only this saved connection. The pairing between the two computers and the remote files remain unchanged.` / `Forget Connection` |  |
| Forget, still mounted | `Eject “<share>” first` / `“<share>” is still mounted. Eject it in Finder, then forget the connection. The pairing between the two computers and the remote files remain unchanged.` / `OK`, `Copy Report` | RFS-300 |
| Reset RotorFS | `Reset RotorFS on this Mac?` / `RotorFS will forget the folders this Mac shares, its saved connections, and the computers it is paired with. Your folders and their files aren’t changed. Before another Mac pairs with this one again, choose Unpair… for this Mac on that Mac.`, led for a configuration from a newer RotorFS by `The configuration on this Mac was saved by a newer version of RotorFS. To keep it, install the latest version instead.` / `Cancel`, `Reset RotorFS` (no default button) |  |
| A verb's failure, after its alert has closed | the failure's sentence as the title / its recovery as the message / `OK`, `Copy Report` | the failure's own |
| Window already asking | `Finish what the RotorFS window is asking first.` | RFS-131 |
| Pairing sheet open | `Finish or cancel the open pairing sheet first.` | RFS-132 |
| Confirmed verb running | `Wait for the change RotorFS is making to finish.` | RFS-133 |

### Popovers

| Where | Copy | Code |
| --- | --- | --- |
| Mac details button | `Details…` — tooltip `Show the pairing code, fingerprints and Unpair`, label `Details for <Mac>` |  |
| Mac details header | `Paired since Mar 2, 2026 · Thunderbolt`; for a Mac that is away `Paired since Mar 2, 2026 · Last seen 9:14 AM`, or `· Not connected` when no last-seen time is known |  |
| Mac details rows | `Pairing code` (with `Copy Pairing Code`), `Folders open` (`1 of 3`) |  |
| Mac details, fingerprints | a closed `Fingerprints` disclosure holding `<Mac>`, `This Mac` and `Copy Pairing ID` |  |
| Mac details, cable there and unused | `Thunderbolt is available. Click Use Faster Link on “<folder>”.`, or the plural form |  |
| Mac details, Ethernet there and unused | `Ethernet is available. Click Use Faster Link on “<folder>”.`, or the plural form |  |
| Mac details, more Thunderbolt links than a folder reads over | `More Thunderbolt links are available. Click Use Faster Link on “<folder>”.`, or the plural form; for a volume mounted to read over one link, `More Thunderbolt links are available. Eject “<folder>” in Finder, then connect it again to use them.`, or its plural |  |
| Mac details button | `Unpair…` (red) |  |
| Unpair… waiting, in its tooltip | `Available once RotorFS has read which computers this Mac is paired with.`, `Available once RotorFS finishes the change in progress.` |  |

### Monitoring

| Where | Copy | Code |
| --- | --- | --- |
| Card header | `Activity`, and the link's state line: `<Mac> · Thunderbolt`, `<n> computers · Thunderbolt + Network`, `<Mac> · Reconnecting…` or `<Mac> · Upgrading the connection…` while a folder's connection is resumed, `RotorFS · Not connected`, or the telemetry's own state |  |
| Gauges | `Read`, `Write` (live, three significant digits), and under each `of <rate> peak` — the most that direction reached in the range shown, e.g. `of 18.1 GB/s peak` — or `Nothing in this range` |  |
| History | `Time Range`, a toolbar menu: `1 minute`, `5 minutes`, `10 minutes`, `30 minutes`, `1 hour` — remembered |  |
| Value axis | `0`, then round rates without trailing zeros: `2.5 GB/s`, `500 MB/s` |  |
| Time axis | `60 s ago`, `45 s`, `30 s`, `15 s`, `now` for one minute; whole minutes for longer ranges, the oldest with `ago`: `60 min ago` … `10 min`, `now` |  |
| Pointer readout | `<n> s ago` or `<n> min ago` (or `now`), after a pin glyph while pinned; `Read <rate>`, `Write <rate>` |  |
| Under the chart | `1.02 TB read and 393 GB written in the last minute.` (`in the last <n> minutes.`, `in the last hour.`) |  |
| Notes, only where they apply | `Chart shows sampled peaks.` for ranges over a minute; `Gaps are times RotorFS has no history for, and the totals leave them out.` only while the chart has a gap |  |
| Live meaning | `Time Range` help, in the toolbar: `Choose the range for history, totals and peak; speeds stay live`; closing the By Mac card, under its rows, only while some traffic belongs to no one Mac: `Traffic that no single Mac owns counts only in the total above.` |  |
| Loading or failed refresh | `Loading history…` / `History unavailable. Waiting for RotorFS’s background service…` |  |
| Card headers | `By Mac`, `Used by two or more computers`, `Using folders on this Mac now` — drawn as written, in semibold |  |
| The row for a Mac | its route — `Thunderbolt`, `Ethernet`, `Wi-Fi`, `Network`, or `Not connected` where the Mac has a live counter and no current route — and `Read <bytes>` over `Written <bytes>`, one to a line, three significant digits |  |
| Shared row | the folders' names, and `Serving <n> computers` |  |
| Sessions column heads | `Folder`, `Mac`, `Access`, `Link` |  |
| Sessions cells | `Read only` / `Read & write`, and `Thunderbolt` / `Network`; the context menu's `Copy` |  |
| Sessions, every share current and none open | `No other Mac is using folders on this Mac.` |  |
| Sessions, session truth not current | the store's own sentence for the failure, else `Sessions unavailable.` | RFS-142 |
| Sessions, no share to serve one | `This Mac shares no folders yet.`, with `Loading…` and `Shared folders unavailable.` where that inventory is not the truth | RFS-141 |

### Menu bar

| Where | Copy | Code |
| --- | --- | --- |
| Card headers | `Folders on <Mac>`, `Shared from this Mac` |  |
| Menu bar item, for VoiceOver | `RotorFS, <status>`, `RotorFS, <status>, 1 Mac wants to pair with this Mac`, `RotorFS, <status>, <n> computers want to pair with this Mac` |  |
| A Mac asking to pair with this one, listed once | `<Mac>` / `Wants to pair with this Mac` / `Pairing code 7K2 · F9Q`, and `<Mac> wants to pair with this Mac, pairing code 7K2 · F9Q` as the row's label; `Pair…` |  |
| Mac line | `Thunderbolt · ↓ 5.63 GB/s · ↑ 118 MB/s`, `Not connected` |  |
| Discovered line | `On the cable`, `No longer on the cable · Not paired yet`; `Pair…` |  |
| Placeholders | `Loading…`, `Shared folders unavailable.`, `No folders shared yet.`, `Other computers unavailable.`, `No other Mac yet. Plug one in with Thunderbolt.`, `No folders known yet.`, `<Mac> shares no folders yet.` | RFS-141, RFS-103 |
| Placeholders, background sharing not allowed yet | `Turn on Background sharing to find other computers.`, `Turn on Background sharing to share folders.` |  |
| Notice, background sharing not allowed yet | `Turn on RotorFS under Background App Activity in System Settings to enable background sharing.` / `Open System Settings…` |  |
| Notice, Local Network permission not given | the Background sharing item's sentence / `Open System Settings…` |  |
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
| First Quit while a folder is shared or open | `Shared folders stay on after you quit RotorFS.` / `RotorFS’s background service keeps sharing the folders on this Mac and keeps folders from other computers open. To stop sharing a folder, turn off its switch. To close a folder from another Mac, eject it in Finder.` / `Quit`, `Cancel` — once, for RotorFS's own Quit only, never for a quit another process asks for |  |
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
| RotorFS restarted, the two computers unpaired | `RotorFS restarted and the volume is still mounted. Eject it in Finder; pairing with <Mac> again makes its folders available.` for one, `RotorFS restarted and the volumes are still mounted. Eject them in Finder.` for several | RFS-364, RFS-365 |
| Interruption, the two computers unpaired | `The volume is no longer mounted. Pairing with <Mac> again makes its folders available.` for a volume that is gone, and `The connection ended and the volume is still mounted. Eject it in Finder; pairing with <Mac> again makes its folders available.` for one that is still there, each led by `<Mac> ended the connection` where that Mac ended it | RFS-307, RFS-308, RFS-360, RFS-361 |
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
| | section `Thunderbolt ports RotorFS can use`, one switch a port named by its place, such as `Back, far left`, or `Port 3` (each on by default), `Cable connected` beside a port that has one / `A cable carries folders only if both computers have its port on. With a port off, RotorFS leaves its cable to other apps, and still finds and pairs with the Mac on its other end.` |  |
| Folder row, every cable to its Mac on a port that is off | `The cable is on a Thunderbolt port that is off for RotorFS in Settings.`, or, where each such port is on the other Mac, `The cable is on a Thunderbolt port that is off for RotorFS on the other Mac.` |  |
| Advanced | section `Read speed`: `Use extra processor cores for shared folders` (on by default) / `Other computers read folders from this Mac faster. Uses up to two more processor cores for each Thunderbolt link while they read.` |  |
| | `Use an extra processor core for small reads` (on by default) / `About 10% faster when an app reads a folder on another Mac in many small pieces. Uses one more processor core for each such folder.` |  |
| | `Read ahead in large files` (on by default) / `Faster memory-mapped reads over Thunderbolt RDMA. Uses processor time and asks once for Network Volumes. Starts on connect.` |  |
| | section `Folders and network`: `Recheck missing items from other computers` (on by default) / `Finds an item another Mac adds after an app has looked for it, within seconds, except at the top level of a shared folder. Takes a little extra work on both computers.`; below macOS 27.2 off and disabled, the detail starting `Requires macOS 27.2 or later.` |  |
| | `Watch for items removed on other computers` (on by default) / `Forgets an item another Mac deletes, moves or replaces within about 5 seconds, so its name can be used again. Checks every 5 seconds while a folder is connected.` |  |
| | `Look for paired computers on the network` (on by default) / `Looks on Ethernet or Wi-Fi once a minute, which may wake a sleeping Mac.` |  |
| Connect, links disagree about the folder or access | `The Thunderbolt links could not connect to the same folder with the same access.` / `Check the Thunderbolt links, or turn off “Use multiple Thunderbolt links” in Settings → Connections, then connect again.` | RFS-215 |
| Reconnect, links inconsistent | the Connect sentence / `Check the Thunderbolt links. To change the multi-link setting, eject the folder in Finder, change “Use multiple Thunderbolt links” in Settings → Connections, then connect again.` | RFS-215 |
| Reconnect, original mount policy unavailable | `The mounted folder's original multi-link settings are unavailable. Eject it in Finder, then Connect again.` | RFS-138 |
| Connect, multi-link pairing unavailable | `Pair with the other Mac before connecting through multiple Thunderbolt links.` / `Review the pairing on the card for that Mac, then connect again.` | RFS-139 |
| Settings Status pane | the checklist's own words — the headline, the three items, their details and their remedies, all under **This Mac** — then `Build` and `Copy Build Identifier` |  |

### Report codes

A code is never part of a sentence. Where a surface reports a problem — an
outage in a list's place, a failed setup item, an error under
a sheet — the code follows the sentence as a chip: a small grey capsule with
the code in it, which copies the report when clicked and says so in its
tooltip (`Copy report RFS-nnn`). A sentence that states a condition or the
reason a button is disabled carries no chip, though it may have a code: the
line under the name of a Mac, the reason under `Pair…`, a tooltip, a setup item
that is simply not done yet. A row's menu and an alert keep `Copy Report` as a
command, and a notification carries the sentence alone. The `rotorfs` command
writes a sentence on standard error with its code after it, in parentheses:
`rotorfs: <sentence> (RFS-nnn)`.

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
| RFS-101 | `macOS registered a different copy of RotorFS on this Mac. Remove the other copies — an old build, or one outside Applications — then retry.` | — |
| RFS-102 | `Share Folder needs the identity of this Mac first.` | — |
| RFS-103 | `Other computers unavailable.` | `Paired computers stay paired. This list returns when RotorFS can read it again.` |
| RFS-104 | `Plug the two computers together to finish pairing.` | — |
| RFS-105 | `Thunderbolt scan results are stale. Wait for RotorFS to scan again.` | — |
| RFS-106 | `RotorFS's background service is not available. Pairing needs it.` | — |
| RFS-107 | `RotorFS cannot read which computers this Mac is paired with right now. Wait for it to read them again.` | — |
| RFS-112 | `Disconnected unexpectedly. Reconnect to use it again.` | — |
| RFS-113 | `Disconnected unexpectedly. Eject it in Finder, then connect again.` | — |
| RFS-114 | `Disconnected unexpectedly. Connect to open it again.` | — |
| RFS-115 | `Disconnected unexpectedly. If it is still in Finder, eject it, then connect again.` | — |
| RFS-116 | `RotorFS started the reconnect but did not report the folder ready in time.` | `Review the folder's status before reconnecting. The volume stays in Finder.` |
| RFS-117 | `RotorFS saved the connection but did not report the folder ready in time.` | `Review the folder's status before connecting again.` |
| RFS-118 | `The connection stopped before the folder was ready.` | `Review the folder's status before connecting again.` |
| RFS-119 | `<Mac> isn’t reachable on the cable or the network.` | `Check that <Mac> is awake and on this network, or plug the two computers together, then connect again.` |
| RFS-120 | `No longer shared by <Mac>.` | — |
| RFS-121 | `<Mac> no longer shares this folder.` | `Ask <Mac> to share the folder again, or forget this saved connection.` |
| RFS-122 | `RotorFS Finder integration is not enabled.` | `Open System Settings, enable RotorFS in File System Extensions, then retry.` |
| RFS-123 | `RotorFS is still creating the identity of this Mac. The code appears as soon as it exists.` | — |
| RFS-124 | `The identity of this Mac is not in a form a pairing code can be derived from. Cancel and check Identity on This Mac.` | — |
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
| RFS-139 | `Pair with the other Mac before connecting through multiple Thunderbolt links.` | `Review the pairing on the card for that Mac, then connect again.` |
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
| RFS-300 | `“<Folder>” is still mounted. Eject it in Finder, then forget the connection. The pairing between the two computers and the remote files remain unchanged.` | — |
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
| RFS-312 | `The Thunderbolt check with the other Mac returned an unexpected result: <detail>` | `Try again. If it keeps failing, check the Thunderbolt cable between the two computers.` |
| RFS-313 | `RotorFS couldn’t start the Thunderbolt check: <detail>` | `Try again in a few minutes. If it still fails, turn RotorFS off and on in System Settings → General → Login Items & Extensions.` |
| RFS-314 | `The Thunderbolt check with the other Mac failed: <detail>` | `Try again. If it keeps failing, check the Thunderbolt cable between the two computers.` |
| RFS-315 | `The Thunderbolt check with the other Mac didn’t finish: <detail>` | `Try again. If it keeps failing, check the Thunderbolt cable between the two computers.` |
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
| RFS-331 | `The RotorFS identity of this Mac isn’t set up.` | `Wait for RotorFS to set up the identity of this Mac, then try again.` |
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
| RFS-372 | `RotorFS didn’t finish resetting in time.` | `Check the card for This Mac. If Reset RotorFS… is still offered, try again.` |
| RFS-373 | `RotorFS couldn’t reset on this Mac.` | `Try again. If it keeps failing, turn RotorFS off and on in System Settings → General → Login Items & Extensions.` |
| RFS-374 | `RotorFS can’t read the configuration of this Mac right now.` | `Wait a few seconds for RotorFS to update, then try again.` |
| RFS-375 | `RotorFS is finishing an update.` | `Eject RotorFS volumes in Finder. RotorFS finishes the update when they’re ejected.` |
| RFS-376 | `RotorFS was updated.` | `Quit RotorFS and open it again.` |
| RFS-377 | `The connection ended and the volume is still mounted. RotorFS keeps trying to reconnect it.` | — |
| RFS-378 | `<Mac> ended the connection and the volume is still mounted. RotorFS keeps trying to reconnect it.` | — |
| RFS-400 | `The Mac at this connection is no longer the one this code describes.` | `Click Try Again to see the new code, then compare it on both computers.` |
| RFS-401 | `The connection is saved, but the folder did not mount.` | `Connect again. RotorFS keeps the saved connection.` |
| RFS-402 | `These computers are no longer paired.` | `Open the details for that Mac from its card to review the pairing before reconnecting.` |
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
| RFS-434 | `Another app is using all the RDMA connections this Thunderbolt port allows, so RotorFS can’t use the faster link.` | `Quit the app that uses RDMA on this port, then click Use Faster Link to upgrade the connection, or keep using the slower connection.` |
| RFS-435 | `Reconciled peer trust <detail> is incomplete: <detail>; reconciliation will retry.` | — |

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
| `Click Try Again to see the new code, then compare it on both computers.` |
| `Try choosing the folder again.` |
| `Connect again. RotorFS keeps the saved connection.` |
| `Resolve the service issue, then connect again.` |
| `Open the details for that Mac from its card to review the pairing before reconnecting.` |
| `Review the folder's status before connecting again.` |
| `Confirm the Thunderbolt cable and the code on the other Mac, then try again.` |
| `Wait for RotorFS's background service, then answer the request again from the menu bar.` |
| `Resolve the issue and retry sharing the folder.` |
| `Click Cancel, then choose Change Access… on the folder under This Mac.` |
| `Try creating the identity again.` |
| `Wait for RotorFS to update its status, then confirm this share's current state before retrying.` |
| `Wait for that change to finish, then try again.` |
| `Open the details for that Mac from its card, then try unpairing again.` |
| `Connect this folder again. If a previous volume is still in Finder, eject it first.` |
| `Wait for RotorFS to update its status, then retry.` |
| `Check that the other Mac is awake and connected, then try again.` |
| `Update RotorFS on both computers and retry.` |
| `Another Mac is using a folder this Mac shares. RotorFS finishes the update when that Mac ejects it.` |
| `Quit the app that uses RDMA on this port, then connect again.` |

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
| RFS-328 | `Thunderbolt Bridge isn’t available on this Mac.` |
| RFS-329 | `RotorFS couldn’t look for other computers on the network.` |
| RFS-330 | `RotorFS couldn’t read the network settings of this Mac.` |
| RFS-332 | `The identity of the other Mac isn’t in a form RotorFS can read.` |
| RFS-333 | `The RotorFS identity of this Mac is of a kind RotorFS can’t use.` |
| RFS-334 | `The RotorFS identity of this Mac is damaged.` |
| RFS-335 | `This copy of RotorFS isn’t allowed to reach its identity in the Keychain.` |
| RFS-336 | `RotorFS can’t reach the identity of this Mac in the Keychain.` |
| RFS-338 | `RotorFS can’t use that folder.` |
| RFS-339 | `RotorFS was given a network address it can’t use.` |
| RFS-340 | `That name is already used by another shared folder or connection.` |
| RFS-341 | `RotorFS couldn’t give this folder a network port of its own.` |
| RFS-342 | `RotorFS no longer has a saved item with that name.` |
| RFS-343 | `RotorFS can’t read its saved settings.` |
| RFS-344 | `RotorFS couldn’t save the change.` |
| RFS-345 | `RotorFS can’t tell whether the change was saved.` |
| RFS-346 | `RotorFS couldn’t start listening for other computers.` |
| RFS-347 | `RotorFS couldn’t start listening for other computers on this Thunderbolt port.` |
| RFS-348 | `RotorFS turned away a connection from another Mac.` |
| RFS-349 | `RotorFS stopped listening for other computers.` |
| RFS-350 | `The connection to the other Mac failed.` |
| RFS-351 | `RotorFS couldn’t confirm the identity of the other Mac.` |
| RFS-408 | `This pairing can’t be cancelled any more.` |
| RFS-435 | `RotorFS hasn’t finished setting up the pairing with the other Mac. Try again in a moment.` |

## Accessibility identifiers

Every identifier the shipped UI sets, and nothing else.

| Identifier | Element |
| --- | --- |
| `page-switcher` | the `Connections` and `Monitoring` segmented control in the middle of the window's toolbar |
| `page-connections`, `page-monitoring` | its two segments |
| `share-folder-button` | Share Folder… at the trailing edge of the window's toolbar, in both views |
| `connections-window` | the Connections view |
| `ports-page` | the page of the Connections view: the stage and the sidebar floating over its trailing edge |
| `ports-stage` | the stage, the one container VoiceOver reads it as |
| `ports-mac-<id>` | the label of one Mac on the stage, the button that opens it; `<id>` is the card's, as in `mac-card-<id>`, and `this` for this Mac |
| `ports-mac-panel` | the panel docked for an open Mac |
| `ports-port-panel`, `ports-callout` | the panel docked for an open port, and what it holds |
| `ports-sidebar` | the sidebar |
| `this-mac-card` | the This Mac card, at the top of the sidebar |
| `this-mac-headline` | its status dot and headline |
| `this-mac-welcome` | `Welcome to RotorFS` and its sentence, over the checklist on a first run |
| `this-mac-sharing-continues` | `Your folders stay shared during setup.`, under the checklist on a Mac that shares folders |
| `setup-checklist` | the three setup items, on the card and again in Settings' Status pane |
| `setup-item-background-sharing`, `setup-item-finder-integration`, `setup-item-identity` | one item, in either place |

| `notifications-offer` | the card's offer to turn notifications on |
| `report-chip-<code>` | a report code's chip under a sentence, which copies the report; `<code>` is the code, as in `RFS-215` |
| `ports-list` | the sidebar's `Ports` |
| `ports-row-<id>` | one of the ports of this Mac in it; `<id>` is `this/` and the catalogue's id for the receptacle, or `this/receptacle-<n>` for a port the catalogue does not draw |
| `other-macs` | the sidebar's `Other computers` |
| `other-mac-row-<id>` | the row for one Mac in it; `<id>` is the card's |
| `mac-column-placeholder` | the dashed waiting card |
| `mac-column-scan-failure` | why the last Thunderbolt scan could not report |
| `mac-column-scan-remedy` | `Open System Settings…` under that line while the scan waits on Local Network permission |
| `mac-card-<id>` | what the panel for one Mac holds; `<id>` is the fingerprint, or `trust-<uuid>` |
| `pairing-code-<id>` | the panel's code: the line for a Mac waiting on a pairing, the plate for a Mac found on the cable |
| `connect-mac-<id>` | Pair… on the card of a Mac found on the cable, and on a card whose pairing can be resumed |
| `connect-disabled-reason-<id>` | why that Pair… is disabled, under the button |
| `trust-request-mac-<id>` | Pair… on the card of a Mac asking to pair with this one |
| `connect-all-<id>` | Connect All beside `Folders on <Mac>` |
| `mac-details-button-<id>` | `Details…` in the panel for a paired Mac |
| `folder-row-<trust>-<share>` | one folder on another Mac, both UUIDs lowercased, whatever verb it is offering, in the panel of the Connections view and in the menu bar panel |
| `folder-row-menu-<trust>-<share>` | that row's `…` menu button |
| `folder-row-remedy-<trust>-<share>` | `Open System Settings…` under a refused row's attention line |
| `folder-row-forget-<trust>-<share>` | `Forget Connection…` under a dropped row's sentence |
| `share-row-<id>` | one folder this Mac shares, the UUID lowercased, in the sidebar of the Connections view and in the menu bar panel |
| `share-row-menu-<id>` | that row's `…` menu button |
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
| `monitoring-shared-row` | the `Used by two or more computers` row |
| `sessions-table` | the `Using folders on this Mac now` table |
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
| `menu-notice-finder-integration`, `menu-notice-setup-remedy` | the panel's notice that Finder integration is not on, and the remedy button under it; the button under the notice that background sharing is not allowed yet, and the one under the Local Network notice, carry the same identifier |
| `menu-pending-trust-<id>` | one Mac asking to pair with this one, by its pairing's UUID, lowercased |
| `menu-trust-request-<id>` | Pair… on that line |
| `menu-mac-<id>` | the header or row for one Mac in the panel; `<id>` is the card's, as in `mac-card-<id>` |
| `menu-connect-mac-<id>` | Pair… on the row for a Mac in the panel |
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
three `setup-item-…` identifiers are drawn by the sidebar of the Connections view and
by Settings' Status pane; the `folder-row-…` and `share-row-…` identifiers are
drawn by the Connections view and by the menu bar panel; and `report-chip-<code>` is on
every chip that shows that code. A query for one of them has to name the
window it means; scoped to the application it matches whichever is open, or
each of them.

Rows and cards also carry a combined accessibility label that reads as a
sentence. A folder row is `<name>, from <Mac>, <status>[, mounted at <path>,
<route>][, last known][, eject statement][, available-again line][,
availability note][, faster-link line][, more-links line][, attention]`; the
path is the full one the drawn line abbreviates. A row this Mac shares is
`<name>, shared by this Mac, <state>, <access>[, <failure>][, <who is using
it>][, <error>]`. The This Mac card is `<Mac>, this Mac, <headline>[, <n> folders
shared]`, the count once the card lists folders instead of the checklist, and
a setup item is `<item>, <what it is for> <detail>` until it is done and
`<item>, <detail>` after. The card for another Mac is `<Mac>, <state>[, <n> folders][,
pairing code <code>]`: the state is `Paired` or `Not connected` on a paired
card, the pending line on a card waiting on a pairing, and `On the cable, not
paired yet` on a Mac just found; only a paired card counts its folders; and the
code, spelled out, ends the label of a found or pending card where the Mac has
one. A paired card draws no code and speaks none: the code is read where it is
drawn, in the details popover. A report chip is
`Copy report <code>`.

The label of a Mac on the stage and its `Other computers` row are
`<Mac>[, this Mac][, <line>][, reading <rate>, writing <rate>]`, the line's
middle dots spoken as commas (`Thunderbolt, 2 links, 1 folder open`) and the
rates only while the Mac moves bytes. A port's row in the sidebar is two
elements: its name and line, a button, and its switch,
`Use <port> for RotorFS`. A rate line drawn on its own is
`Reading <rate>, writing <rate>`.

In the menu bar panel the header for a paired Mac is `<Mac>, <route>[, reading
<rate>, writing <rate>]` while the Mac is online, the rates only while bytes
move, and `<Mac>, <state line>` while it is not. A Mac found on the cable, or
waiting on a pairing, reads as its card does, and a Mac asking to pair is
`<Mac> wants to pair with this Mac, pairing code <code>`.

A Monitoring `By Mac` row is `<Mac>, <route>, reading <rate>, writing <rate>,
read <bytes> and written <bytes> in the last minute` (`the last <n> minutes`,
`the last hour`, following the Time Range, as the sentence under the chart
does), where the route is `Not connected` while none reaches the Mac. It
carries the `Reading` and `Writing` prefixes a rate speaks wherever RotorFS
prints one, and the range the sparkline and the bytes column draw. While the selected
range's history loads, the bytes column shows `—` and the label ends at
`writing <rate>`. The shared row is `<folders>, serving <n> computers, reading
<rate>, writing <rate>`. A session row is a table row with no label of its
own: VoiceOver reads its four cells, Folder, Mac, Access and Link.

## Source map

| File | What it holds |
| --- | --- |
| `App/RotorFSApp.swift` | the scenes — menu bar extra, Settings, the RotorFS window with its default size and roles — the app delegate, the activation policy, the Quit notice it raises, a folder dropped on the Dock icon, the menus — About, File's `Share Folder…`, the Folder and Mac menus, View's views and time range, the Window menu's `RotorFS` item, the Help menu's two items and their addresses (`RotorFSHelpLink`), Cmd-Q — the install-location alert, and the menu bar label, which draws the item's glyph and holds the window a launch asked for |
| `App/RotorFSLaunchLifecycle.swift` | launch mode, the window request a manual launch, a Dock click and a pairing request all make, the Quit notice's rule and words (`RotorFSQuitNotice`), and `RotorFSAppPresence`, the pure rule the activation policy reads, under which Minimize and Hide keep the Dock icon |
| `App/UI/RotorFSWindowView.swift` | the shell: the two views (`RotorFSWindowPage`), the toolbar's switcher, the window title that follows it, the View menu's view, stage and time-range items and the focused value they set, the Folder and Mac menus' items (`RotorFSMapCommands`), the drop of a folder on the window, the performance observation held for the window's life, the Share Folder… toolbar item each view declares last in its own toolbar, every sheet and alert the window presents, the frame the window remembers, and the tag each scene's root view puts on its window, which tells RotorFS's windows from the menu bar's |
| `App/UI/RotorFSMonitoringView.swift` | the Monitoring view: the time range menu in its toolbar, the Activity card — its gauges and its chart with the value axis and the pointer readout — the `By Mac` card with the shared row in it, the sessions card with its table and its states, and `RotorFSRateSeries` and `RotorFSRatePair`, the arrow, color, word and spoken prefix a rate is printed with |
| `App/UI/RotorFSThisMacCard.swift` | the This Mac card, at the top of the sidebar in the Connections view, the welcome, the checklist with each item's purpose and the headline that sums it up — both shared with Settings' Status pane — its remedies, the remedy button shared with the folder row and the menu bar's notice, and the offer to turn notifications on |
| `App/UI/RotorFSMacCard.swift` | what the panel for another Mac holds — its folders, `Connect All`, the footer, the pairing code plate and `Pair…`, `Details…`, the ring after pairing — and the waiting card (`RotorFSOtherMacsPlaceholder`) |
| `App/UI/RotorFSRows.swift` | the palette — the accent and the Finder folder color; the surfaces are the system's — the card chrome with its hairline, the card caption, the selection's ground and traits, the arrival transition, the picture of a Mac and its symbol tile, the folder row with its checkmark after Connect, the share row with who is using it, the destructive-confirmation alert, and `RotorFSDateText`, the short date and last-seen wording the card and the popover share |
| `App/UI/RotorFSPairingSheet.swift` | the pairing sheet with its waiting phase, the decision sheet drawn from it, the two computers joined by the cable and its node (`RotorFSPairingLinkNode`), and the pairing code text |
| `App/UI/RotorFSShareFolderSheet.swift` | the Share a Folder sheet |
| `App/UI/RotorFSMacDetailsPopover.swift` | the Mac details popover, with its `Fingerprints` disclosure |
| `App/UI/RotorFSMenuBarView.swift` | the menu bar extra, the menu bar item's glyph and its badge, the pairing request line, the height measurement, the action rows and footer buttons that light under the pointer, and the headers and placeholders |
| `App/UI/RotorFSPerformanceView.swift` | the display state's dot and name, the Monitoring state line (`linkTitle(named:)`), the history geometry the Monitoring chart plots from, the link's colors (`RotorFSLinkColors`) and the environment value that hands them out, and the sparkline |
| `Shared/RotorFSPerformanceModel.swift` | the shared performance reducer and app-side presentation model, and the three-significant-digit number format (`threeDigits`); the Agent owns sampling, per-Mac attribution and retained history, while the app polls its projections |
| `App/UI/RotorFSAppSettingsView.swift` | Settings' General, Connections and Advanced panes, store-free, their switch details and Thunderbolt ports footer, and the menu bar's Settings item |
| `App/UI/RotorFSPortsView.swift` | the Connections view (`RotorFSPortsView`): its reading of the store — every Mac it lists with its cables, its line and its rates, the ports and switches of this Mac, setup and an unavailable service — the panel for the open Mac and the selection it sets, the refresh indicator, the stage value the View menu reads, and the sidebar (`RotorFSPortsSidebar`) with the This Mac card, `Ports` and `Other computers` |
| `App/Ports/PortsTopology.swift` | what the stage draws, from the registry's ports, the switches, the scan's links and what the Connections view says of each Mac (`PortsMacState`, the line under its name) |
| `App/Ports/PortsPageView.swift`, `PortsStageView.swift`, `PortsStageModel.swift` | the page of the Connections view — the stage under the floating sidebar, the port and `Other computers` rows — the stage's pointer and keys, its labels, the docked panels (`PortsPanel`, `PortsPortPanel`) and the port words (`PortsCopy`), the legend and the two buttons, and the description and the open Mac or port they all read |
| `App/Ports/PortsStageScene.swift`, `PortsStageSurface.swift` | the RealityKit scene of every Mac and its cables, the camera that glides to an open Mac and back, the lights, and the surface that renders only while the camera moves or the model changes |
| `App/Ports/Stage/`, `App/Ports/Catalogue/` | RDMALink's chassis builder, meshes, palette and receptacle catalogue, copied and trimmed |
| `Service/RotorFSThunderboltPorts.swift` | the Thunderbolt ports of this Mac from the registry, their places and names, the per-port preference, and the Agent's reading of it |
| `App/UI/RotorFSSettingsContent.swift` | the Settings window's four tabs, the Status pane, and the one place the store reaches Settings |
| `App/UI/RotorFSActionErrorView.swift` | one failed action as the sheets report it |
| `App/UI/RotorFSFingerprintText.swift` | the fingerprint grid and its row |
| `App/UI/RotorFSCopyableValue.swift` | the pasteboard, the copy button, a value that copies its canonical form, the report text with its chip (`RotorFSReportText`, `RotorFSReportChip`), `Copy Report` for menus and alerts, and the attention line |
| `App/UI/RotorFSUIModels.swift` | the whole presentation model, on Foundation and UniformTypeIdentifiers alone: the Mac family a model code names, cards, rows, the checklist and its items' purposes, the sheet states, the alert states, `RotorFSMacRoute` — the link a Mac is named under, the folders it carries and the lesser-link line — who is using a share, the shared-folder row, the sessions table, `RotorFSActivityTitle`, the rule Monitoring names its link by, and every sentence they carry |
| `App/UI/RotorFSUIStore.swift` | the `@MainActor @Observable` truth for inventory and actions: polling, the mount observer, the modal predicate, the selection and the Folder and Mac menus' commands (`RotorFSMapCommand`), the pending pairing requests and the badge they decide, the two answers to them, the window it asks the App to open when a request arrives with none, and every verb the surfaces call — Connect and Reconnect share one per-row task key, so a row can never have both in flight (`RotorFSPerformanceModel` is the second observable source, for the rates in the Connections view, the sparkline and Monitoring) |
| `Shared/RotorFSReportCode.swift` | the report codes as shown: a sentence's code, the authored sentence that stands in for a service's own, the interruption sentences, and the report line a chip copies |
| `Command/` | the `rotorfs` command, which the [command-line tool](COMMAND_LINE_TOOL.md) describes: its usage text and exit statuses (`RotorFSCommandArguments.swift`), its words, folder states and JSON documents (`RotorFSCommandRunner.swift`), and its eject messages (`RotorFSCommandEject.swift`); a sentence the Agent wrote goes through `RotorFSReportCode.display` with its code after it |
| `App/AppIcon.icon` | the app icon, built into both the app and the Agent |
| `App/Assets.xcassets` | the template menu bar glyph, in the app alone |
| `Agent/RotorFSTrustNotificationPublisher.swift` | the notification descriptors, the preference gate, the request the user's own press starts, the authorization macOS last reported — a request records the answer it was given before it completes, so the reply carries it — the record of the app's own polls that decides whether an arriving pairing request is announced by a banner, left to the app, or held until the app stops polling, and the removal that takes a banner back once its request has been answered or has gone, with the bounded record of endings that lets a publication still in flight take its own banner back |

## Verification

`script/test.sh` runs four suites over this design, and a fifth,
`Tests/RotorFSCommandTests.swift`, over the `rotorfs` command, as the
[command-line tool](COMMAND_LINE_TOOL.md#testing) describes.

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
line, the minute totals of a Mac, and the accessibility series, which break where
the chart breaks.

`Tests/RotorFSUIViewTests.swift` compiles every file in `App/UI` with the
Service layer and does four things:

1. **Store and model behavior.** The Connect gate, the pairing sheet's rules,
   pairing requests and the window they ask for, one modal flow at a time, the
   catalog refresh's throttle and fairness, the share retry, pairing authority,
   the Folder and Mac menus acting on the selection, `Pair…` among them, on a
   Mac found, asking, or resumable (`testMenusActOnTheSelection`), a dropped
   folder from Finder, setup holding the window — no welcome and no invitation
   to pair before the first answer, the checklist on a Mac that already shares
   folders, Connect unavailable with its reason, and sharing a folder refused
   by each way in (`testSetupHoldsSharingAndConnecting`) — the first five
   minutes — the welcome shown until this
   Mac has paired, each setup item's purpose and Connect All
   (`testFirstFiveMinutes`) — the stage's description of every Mac the
   Connections view lists, its cables, their styles and the line under each name
   (`testPortsTopology`, `testPortsEveryMac`), where each Mac stands, a dashed
   cable's dashes and a busy cable's steps, a cable's way round a Mac
   (`testPortsCableRoute`), which panel a Mac or a port opens
   (`testPortsFocus`), the gauges' peaks, asking macOS about
   notifications, the configuration reset, and the presentation of each
   inventory state.
2. **Off-screen renders.** A surface is hosted in an off-screen `NSHostingView`
   and captured, and the check is that it resolves to structured drawing rather
   than a blank or uniform bitmap. States nothing compares are laid out instead
   — every body evaluated at the width the surface takes — and captures taken
   only for design review are written under `ROTORFS_UI_CAPTURE_DIR` when that
   is set and otherwise only laid out.
   Captured and checked on every run with graphic access: the Connections view online
   and offline at 920 by 640, the card for the discovered Mac with its pairing code
   and without one, the window over the Connections view, the same view before the
   service has answered (`macs-launch-checking-…`, read back to hold
   `Checking…` and neither the welcome, the checklist, `Thunderbolt` nor
   `Pair another Mac`), and Monitoring on its own; each of
   these in both appearances. Captured once each: the menu bar extra's Finder
   integration notice (`menu-finder-integration-off`), the pairing sheet with
   one cable and with two, the decision sheet's refusal, Share a Folder's failure,
   the Mac details popover with and without its line about an unused cable or
   a wired link, the menu bar extra's request row under a long name, folder
   rows in their states, Settings' Notifications detail under each answer
   macOS can give, the Status pane over failed, waiting and still-being-read
   items, and Monitoring's sessions card while its session truth is stale.
   For review, in both appearances: the panel of a Mac online and of one away
   (`macs-panel-…`), the Connections view on a first run, its welcome, a Mac found on
   the cable, a paired Mac with Connect All,
   the pairing sheet waiting for the other Mac (`trust-waiting-…`), the
   decision sheet (`trust-request-…`), the menu bar extra with a paired Mac
   live and with a Mac asking to pair, the menu bar item's badge, Settings'
   General, Connections and Advanced panes, and the window over Monitoring.
   The checklist on a Mac that already shares folders
   (`macs-setup-with-shares`), a dropped folder's `Forget Connection…`
   (`macs-dropped-folder-forget`), the menu bar extra's other eight states, ten in all, and
   Monitoring's sessions table and no-share page are captured for
   review in one appearance.
   Some captures are measured rather than merely counted. The Connections view and
   Monitoring each paint their own ground at full alpha — that of the Connections view
   sampled at the sidebar's foot, the same with the Mac online and away — and a
   Monitoring card is sampled against its page in each appearance, which is
   how a card is proven to stand off its ground as a grouped form's section
   does: darker in light, lighter in dark. The dark ground is measured against
   the light one in the Connections view, on Monitoring and in the window, since every
   other measurement compares a capture with itself and would pass on two
   captures of the same appearance.
   Some layouts are measured too. The line for a paired Mac off the cable, with the
   time it left, fits its `Other computers` row, the sidebar less its sides, and its
   panel's card lays out no taller than the same card with no last-seen time.
   The widest pairing code fits the card at the pairing sheet's size, a Mac
   row's totals fit Monitoring's column, Settings' panes each fit a small
   screen without scrolling, and the window, hosted for real, stops at the
   page's 920 pt and holds no split view.
   A capture cannot show the scroll, since the bar's soft edge is the window's
   to draw and off screen a card cut by the bar looks the same as one spilling
   past it. Where a surface reports a problem, the surface must draw, and the
   catalog must give the sentence it shows the code its chip copies. The Trust
   sheet's failure lays out the chip as a line under a coded sentence, and a
   folder row lays out none, each measured against the same sentence with its
   full stop changed, which has no code. What Vision reads off the capture is
   printed as a note where it disagrees and fails nothing: one compile of the
   recognizer can misread a surface on every run.
   **The limits are real.** These are renders at the default text size. They do
   not cover large Dynamic Type or Increase Contrast, and no check reads the
   stage's own frame: the stage is proved by its description, its layout and
   its cables' routes. They do not compare against a reference image, so they catch a
   view that fails to draw, a layout that outgrows what it is measured
   against, and a surface that inverts against its ground — not a visual
   regression. Every render check skips when the session has no graphic
   access, which is every run over SSH, and the text readings skip on a
   virtual Mac, where Vision cannot read.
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
   nothing asks for notification authorization at launch, that the camera cuts
   instead of gliding under Reduce Motion, and that the stage draws nothing in
   a window nobody can see.
4. **Symbols.** Every SF Symbol the App names is resolved through
   `NSImage(systemSymbolName:)` and has to exist. The names come from both of
   the places the App writes them: the literals at its call sites, gathered by
   walking each call from its argument label to the parenthesis that closes it,
   so a name on the far arm of a ternary counts too; and the vocabularies the
   model chooses from, which never reach a call site — the network's symbol on
   the label of a Mac, a pairing state's shield, a setup row's mark, the hardware family of a Mac, and the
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
each state, not a record of real computers or a measurement. The Mac pictures are
stand-ins; the app draws the pictures macOS supplies.

`gen_screens.py` holds one palette in two columns, dark and light, and builds
every board from the same pieces — the toolbar with its switcher, a card, a
row — so every board draws them the same way. The two series are drawn in the
dark and light values of [the link colors](#link-colors); the boards draw no
Increase Contrast variant.

Besides the two boards in the table, `canvas.json` lists five boards of a
two-dimensional design of the Connections view: `Main`, `MapLight`, `MapThree`,
`NewMac` and `Paired`. They are not the shipped design, and are left out of the
table. No board shows the shipped Connections view: the view tests' captures show it
as it ships.

| Artboard | Screen | Source |
| --- | --- | --- |
| ![Monitoring](design/renders/Monitoring.png) | Monitoring: the two gauges, each against its own peak, beside the chart, the totals sentence, `By Mac`, and the sessions table under `Using folders on this Mac now` | `Monitoring.dc.html` |
| ![Icon](design/renders/Icon.png) | The app icon, drawn from `App/AppIcon.icon` itself: a glass porthole whose rim is the rotor, with the Thunderbolt bolt inside | `Icon.dc.html` |

A window artboard is 900 pt wide, a little under the window's 920 pt minimum,
and as tall as its board needs: 730 pt for Monitoring. The boards draw the
toolbar 52 pt tall with the switcher in its middle and `Share Folder…` at its
trailing edge, and Monitoring's time range before it, as the shipped toolbar
does; there is no drawn title. The window's other surfaces — the sheets, the
popover, the menu bar extra, Settings — have no board: the view tests'
off-screen captures show them as they ship (see [Verification](#verification)).

An artboard is held to the shipped app where it can be: its strings are the
app's, and no board prints a number the Agent cannot measure.
