# RotorFS app design

This document defines the visual and interaction design of the RotorFS macOS
app as it ships. It covers the window and its three views — Map, Network and
Monitoring — their cards, rows, sheets, alerts and popovers, the menu bar
extra, the app shell, notifications, and Settings. Every string, size and
identifier below is taken from the source files named under
[Source map](#source-map).

The app targets macOS 27 and uses SwiftUI throughout. Custom drawing is limited
to the Map's cards, the link between them, the sparkline, and the Monitoring
dials and chart. Network and Monitoring are drawn from those same parts rather than from
copies of them, so a tint, a symbol or a spoken prefix has one home and the
three views cannot drift apart.

## Overview

RotorFS has one main window beside the Settings window (⌘,) and the menu bar
extra. A 200 pt sidebar selects one of its three views. The Map is the
window's home: this Mac is the left column, every other Mac is a card in the
right column, and the Thunderbolt link runs between them. A Mac's folders are
its rows, so there is no separate page for connections and no separate page
for trust. Network is the same trusted Macs as a list, grouped by the link
this Mac reaches them over. Monitoring is the link's activity: the aggregate,
the split per Mac, and the sessions. The sidebar and the View menu (⌘1, ⌘2,
⌘3) reach every view, so no toolbar item opens one. The toolbar carries
`Share Folder…` on every page, and on Monitoring the time range before it.

The menu bar extra is the same inventory in a 340 pt column, grouped per Mac.
It is the app's resident surface: the window can be closed and sharing
continues.

Nothing about the app is arranged by category. The sidebar chooses between
three views of one inventory, not between a Connections page and a Trust page:
all three draw the same Macs and the same folders, and none of them holds a
fact the others do not. There is no wizard and no first-run flow of its own: a
Mac that has just been installed opens on the Map, with the setup checklist on
This Mac's card and a dashed invitation where the other Mac will be.

## Design principles

1. **One Mac, one card.** A card is keyed by the Mac's identity fingerprint,
   so the same Mac keeps the same card whether it is reached through a trust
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
   where the volume is on this Mac; one quiet note in secondary text (an
   availability, recovery, faster-link or more-links statement, never a
   fault); and the sentence behind an orange warning glyph when the row needs
   the user. After a read & write session was interrupted,
   `Some in-progress changes might not have been saved.` follows as an orange
   line of its own, under the attention sentence or under the available-again
   note. Where the refusal has a one-press recovery, that button sits under
   them. Everything else is in the context menu.
4. **Controls express state where a control exists.** A shared folder that is
   running is an on switch, not a pill beside a button.
5. **The app does not explain itself inline.** One footer sentence per surface,
   and only where the behavior is not otherwise visible. Longer explanations
   are `.help()` tooltips or are removed.
6. **Destructive and trust-changing actions are confirmed in a system alert**
   with the standard button layout, and the window presents one flow at a time.
   The [decision sheet](#request) is the one exception, and carries its own
   reason: it is already showing the code and saying what a mismatch means, so
   the alert its `Don’t Trust` would raise would only ask what the sheet asks.
7. **Accessibility labels and identifiers are part of the design.** Every card,
   row, sheet and popover carries a stable identifier. Cards, rows and the Mac
   details popover carry a combined label that reads as a sentence; a sheet and
   Monitoring's Activity card label their parts instead (the code line, the
   Folder row, each dial and the chart), so their controls stay separately
   reachable.
8. **What is copied is the canonical value, not the displayed one.** A path
   shows abbreviated and copies absolute; a fingerprint shows grouped and
   copies unspaced; a pairing code shows `7K2 · F9Q` and copies `7K2F9Q`; an
   error copies its report line: the RFS code, the sentence and its recovery,
   then the build, the Mac, the route and the time.

System containers are used where the platform supplies one: alerts,
sheets, popovers, context menus, the window's toolbar, the bar along a page's
bottom edge, Settings' tabs, and grouped `Form`s — Network's list, the Share a
Folder sheet and Settings' panes. The Map's two columns, its cards and its link
are custom drawing, defined here.

## The window

`RotorFSWindowView` is the shell: a `NavigationSplitView` whose sidebar selects
one of three views and whose detail column is the view selected. The scene
keeps `RotorFS` as its own name — that is what the Window menu lists and what
`openWindow(id:)` targets — while the title bar names the selected view.

The window presents every sheet and alert the app raises, whichever view is
selected. The Trust sheet, the decision sheet, Share a Folder and the five
confirmations belong to the shell and not to the Map, so a trust request that
arrives while the reader is on Network is asked there, and Remove Trust… from
a Network row's details popover has somewhere to appear. One flow at a time,
in [One window, one flow](#one-window-one-flow).

**The toolbar** carries `Share Folder…` on every page, at its trailing edge:
`RotorFSShareFolderToolbarItem`, a `.primaryAction` item running the command
⌘N runs. Its title shows beside the `plus` glyph (`.labelStyle(.titleAndIcon)`),
because a plus alone says add, not what. The toolbar's glass fits an item
closely, so the button's label takes 4 pt a side, as Monitoring's range menu
does. The button is live once the service is
reachable and this Mac's identity exists and the window is not already asking
something else; disabled, it carries the reason as its tooltip, except while
the service itself is away, which This Mac's Background sharing item already
says. Each page declares it last in its own `.toolbar`, so a control that
belongs to the page alone sits before it; declared once on the shell, SwiftUI
would put it first. The one such control is Monitoring's `Time Range`, kept in
that page's toolbar as Activity Monitor and Console keep theirs. No toolbar
item opens a view: the sidebar and the View menu do that, and a button that
opened another view would repeat the sidebar one view at a time. Neither item
does: Share Folder… is a command, and the time range is a control for one
page.

The performance model is observed for the window's life rather than the Map's.
The one-second poll therefore runs while Network's rates and Monitoring's history
are on screen, and the minute is one continuous run across a switch between the
three rather than a run that splits wherever the reader changed view.

### The sidebar

- A 200 pt source list, `.listStyle(.sidebar)`, pinned by
  `.navigationSplitViewColumnWidth(200)` rather than given a min/ideal/max
  triple: 200 pt beside the 920 pt the Map takes is the window's
  1120, and a width the reader could drag would move a number the Map's
  layout rests on.
- Three rows, each a `Label` whose own text is what VoiceOver reads: **Map**
  (`point.3.connected.trianglepath.dotted`), **Network** (`network`) and
  **Monitoring** (`chart.xyaxis.line`).
- The View menu lists the three views first, in the sidebar's order, with
  ⌘1, ⌘2 and ⌘3 and a checkmark on the one in front, then `Show Sidebar`
  (`SidebarCommands`). The items read and set the key window's own
  selection through a focused scene value, so the menu and the list never
  disagree, and with the sidebar hidden every view is still one shortcut
  away. With no RotorFS window key the three items are disabled.
- The selected row names the window, as Screen Sharing's sidebar does, which
  leaves the app's own name to the menu bar and the Window menu.
- No header and no footer. The `+ −` a connection list carries is not ours: a
  Mac is trusted from the Map and nowhere else, so a second place to add one
  would be a second way to say it.
- The collapse toggle sits at the sidebar's trailing edge, where macOS puts
  it.
- The window reopens on the page it was left on, as Settings reopens on its
  pane: the page is saved as `RotorFSWindowPage` whenever it changes, and a
  first launch opens on Map. `.restorationBehavior(.disabled)` stays, so the
  window's frame is not restored with it.

### Map

- Scene `Window("RotorFS", id: RotorFSSceneID.management)`, default 1120 by
  692 points (640 pt of page under the 52 pt toolbar), minimum 920 by 652
  (600 pt of page) with `.windowResizability(.contentMinSize)`. The split view
  carries the floor, `minWidth: 920, minHeight: 600`, and not the pages, so it
  does not move with the selection. The height is there because a split view
  adds the toolbar to a detail's own minimum height twice, which would make
  the floor 652 pt of page. The detail claims no least width of its own
  (`.frame(minWidth: 0, maxWidth: .infinity)`), so the sidebar does not add
  to the floor.
- The sidebar fits the window's width. A window narrower than 1120 pt, the
  sidebar's 200 beside the page's 920, hides the sidebar, and widening it
  past 1120 shows the sidebar again, so a page is never drawn narrower than
  920 pt. A sidebar the reader hid — View › Hide Sidebar or the sidebar's own
  toggle — stays hidden at any width. One the reader shows in a narrower
  window grows the window by 200 pt toward its leading edge, so the page
  keeps its width and place, and where the screen has no room for that it
  hides again. `RotorFSWindowView` binds the split view's column visibility
  and reads its width with `onGeometryChange`; AppKit's own collapse on a
  window resize never runs, because AppKit does not know the page's least
  width. A narrow window is the Map without its sidebar, not a Map that
  stacks its columns: the two columns and the link between them are one
  layout at every width. `testSidebarFitsTheWindowWidth` covers the width
  rule and the floor in a transparent window on screen; hiding and showing
  the sidebar by hand reach the rule only in an active app, so those were
  checked in an installed build.
- The window goes full screen and into a full-screen tile: its green button
  is full screen, and Window › Full Screen Tile is on. SwiftUI sets a
  window's full-screen behavior each time it updates the window, from the
  scene and the activation policy. Without a role it makes a window the menu
  bar label opens, as a launch and a Dock click open this one, a full-screen
  auxiliary with a Zoom button, so the scene is
  `.windowManagerRole(.principal)`. In an accessory app it gives the window
  none at all, and keeps that until its next update: a window opened from
  the menu bar, back from Hide or back from the Dock. So every presence pass
  of a regular app calls `RotorFSAppWindows.allowFullScreen()`, which gives
  the RotorFS window the behavior SwiftUI's own update gives it then.
  Settings keeps what SwiftUI gives it. In a tile narrower than 1120 pt the
  sidebar rule holds: showing the sidebar grows the tile by 200 pt, moving
  the divider, and the other tile gives up the room, as a plain AppKit split
  view's tile does. `testWindowTags` and a source guard check the wiring; the
  launch, reopen, Hide, Dock and tile paths were checked in an installed
  build.
- The window does not restore at launch and does not open on a login-item
  launch.
- Layout: `RotorFSThisMacColumn` (300 pt), `RotorFSLinkView` (220 pt),
  `RotorFSMacColumn` (300 pt), top-aligned, 26 pt above and 40 pt either side.
  With more than one Mac card the last two become `RotorFSMapLinkColumn`, one
  520 pt scroller holding a segment and its card per row — the same 520 pt, so
  every x position is where it was.
- Both columns are the same 300 pt vertical scroller (`rotorFSMapColumn()`);
  the segment column is that scroller at 520 pt, since a segment aligned to a
  card has to move with it. Whatever either Mac shares, the footer stays at the
  bottom of the window and every row stays reachable at the 600 pt minimum
  height. Neither column scrolls the other, and the window itself never
  scrolls.
- One toolbar item, the window's [`Share Folder…`](#the-window). There is no
  Monitoring or Activity button: the link's activity is
  [Monitoring](#monitoring), which the sidebar and ⌘3 reach, and a button that
  opened another view would repeat the sidebar one view at a time.
- Footer, one `.subheadline` sentence in secondary color. With no Mac card at
  all it says what the window is for:
  `RotorFS runs in the menu bar. Close this window and it keeps working.`
  Once a Mac has a card it says where the next one comes from:
  `Plug a Mac in with Thunderbolt and it appears here.` A refresh in flight
  adds a mini progress indicator labeled `Refreshing`.
- The footer is a bar over the columns' bottom edge,
  `.safeAreaBar(edge: .bottom)`, and the columns scroll under it. With
  `.scrollEdgeEffectStyle(.soft, for: .bottom)` a card the bar cuts fades
  under the sentence instead of stopping short above it, so a cut card reads
  as one that goes on. macOS draws a hairline along the bar's top edge.
- The window draws no notice of its own. What the service says about itself
  belongs to This Mac's card, in the checklist and its banner; a second notice
  row over the columns would say it twice.

## Cards

A card is 300 pt wide, 20 pt corners (`RotorFSCardChrome.cornerRadius`), 18 pt
of padding at the sides. It is told from the page by its fill alone, as a
grouped form's section is, and draws no edge. Only a dashed card draws one: a
Mac that is not trusted yet, whose dash is what says so, and
[the waiting card](#the-waiting-card), whose dash makes it recede. For a Mac that is
pending or off the cable its picture is faded to 0.7 opacity and its name is
secondary, while its words and fill keep their full strength (see
[Color](#color)). The card is also the container shape of what it holds, so a
surface inside it, such as the [approval banner](#this-mac), draws its corners
concentric with the card's.

Both Map cards share one header: the Mac's picture, then a text column whose
first line carries the Mac's name with the card's trailing controls at its
edge, and whose second line is the subtitle, spanning the column. The name may
wrap to a second line, so it is the line that can afford to share the row; the
subtitle, whose time must not be truncated, gets the column's full 208 pt.

**A Mac's picture.** The window draws each Mac as Finder pictures its model:
the icon macOS declares for the model code the Mac advertises (`hw.model`,
such as `Mac15,14`), sized to where it stands. It is 44 pt on a card and in
the details popover, 64 pt on the Trust and Request sheets, and 32 pt in the
Network and Monitoring rows. macOS draws these icons ahead at fixed sizes,
among them 32 pt and 128 pt, so on a Retina screen a 32 pt row and a 64 pt
sheet each take a drawing pixel for pixel; a 34 pt row would take the
128 pt drawing at about half size and look softer. A code this Mac's macOS
does not declare as a Mac, such as a newer model or a model name sent in place
of a code, draws macOS's picture of a Mac of no particular model. For a Mac
that is away or pending the picture is drawn in grey and faded, so a
full-color model never reads as a Mac on the link. The menu bar extra's
rows use the family's SF Symbol on a tile: `macstudio`, `macmini`, `macbook`
or `macpro.gen3`, else `desktopcomputer`. The extra is a menu, and the
system's own menus draw devices as symbols.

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
| Checklist | No share yet, setup incomplete | `SETUP` | `One step left` with one item left, else `Setup`; `Updating` while RotorFS finishes an update and no item waits on the user | The three checklist items |
| Sharing | A share exists, setup incomplete | `SHARING` | `Ready`, `Needs attention` while the orange banner is up, or `Updating` while RotorFS finishes an update and no item waits on the user | The banner, then the SHARING list |
| Ready | Setup complete | `SHARING` | `Ready` | The SHARING list |

The status dot is orange while an item waits on the user — in checklist mode
and while the orange banner is up — gray beside `Updating`, and green
otherwise: a green `Ready` never sits above an orange banner, and an update
RotorFS finishes on its own is not setup left to do. An item that needs
approval or failed outranks the update in the headline, the dot and the
banner alike.

After an update the app often cannot tell whether any folder is shared: the
background service from before cannot answer it, so the shares it last knew
are gone with the process that knew them. The card then falls back to
checklist mode, under its `SETUP` caption, which names the list beneath it,
and an `Updating` headline with a gray dot, which says what is going on.

The three items are **Background sharing**, **Finder integration** and
**Identity**. Each is done (green check), pending (gray clock), updating
(gray arrows), needing approval or failed (orange triangle), with its own
detail line and, where one
applies, a remedy button inline: `Open System Settings…` or `Try Again`. The
Finder integration item's button is not only the checklist's: a folder row
whose Connect was refused for that approval draws the same button under its
attention line, so the refusal is answered where it was raised.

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
the item says RFS-376, `RotorFS was updated. Quit RotorFS and open it again.`,
in orange and with no remedy, since Try Again and Login Items would only meet
the new service again.

One inventory failure is not answered by `Try Again`: a configuration — the
shares, saved connections and trusts — that RotorFS cannot read at all,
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
connections and the Macs it trusts. It keeps the shared folders and their
files, this Mac's identity in the Keychain, and RotorFS's preferences.

**The notifications offer.** While macOS has never been asked about RotorFS
notifications, a row closes the card, under its body in every mode: an accent
circle with a bell, `Turn on notifications`, the
sentence `RotorFS notifies you when another Mac asks to trust this one or a
connection is interrupted.`, and a `Turn On…` button that turns RotorFS's own
`Show notifications` switch on and raises the system's authorization alert. The button
means notifications on, and the alert is only half of it — the Agent reads the
switch before it publishes anything — so a press over a switch somebody had
turned off in Settings turns that switch back on, or `Allow` would be answered
by silence. It is not a fourth setup item. The three items are what `Ready`
means, so an offer nobody has to accept neither holds the headline back nor
raises the approval banner, and it is drawn under the SHARING list too — a Mac
with folders and connections is the one an interruption banner is for. The
offer withdraws itself the moment macOS has an answer, whichever answer it is,
and never appears while the Agent has not said what the answer is.

The approval banner is an orange block above the SHARING list. It names the
first item that is waiting on the user, not merely the first unfinished one: an
item RotorFS is still checking or creating has nothing to press, so a card
whose only unfinished item is pending carries no banner. Its title is
`<Item> needs your approval` or `<Item> needs attention`; its message is a
failed item's own detail, otherwise what the approval unlocks. An update
RotorFS is finishing takes the same place in blue, with an `info.circle.fill`
rather than a triangle and `Background sharing is updating` as its title,
unless an item waits on the user, which takes the place: the SHARING list
below it would otherwise sit under `Ready` while the app cannot reach its
service.

The banner's corners are concentric with the card's:
`ConcentricRectangle(corners: .concentric(minimum: .fixed(10)), isUniform: true)`.
At the card's 18 pt inset the concentric radius alone would be 2 pt, so the
banner draws at its 10 pt minimum. Its edge is a `stroke` on the outline rather
than a stroke inside it, since a concentric shape cannot be inset.

**The shares-empty rule.** A list with no rows draws a line instead of them,
and only an inventory that is current and holds nothing is empty. One the Agent
has not described yet is `Loading…`; one it could not describe is
`Shared folders unavailable.` A list confirmed empty says, on this card,
`Folders you share appear here.` The accessibility summary follows the same
rule, so it never counts `0 folders shared` through an outage.

`Share Folder…` is not on the card. It is the window's
[toolbar item](#the-window), on every page, as ⌘N is: a command the whole window
offers has one place, and a button on the card would be out of reach from
Network and Monitoring.

### A trusted Mac

Header: the Mac's picture, its name, its subtitle, a green or gray
`checkmark.shield.fill`, and the ⓘ button (`info.circle`, tooltip
`Show details`) that opens the Mac details popover.
The shield and the button sit on the name's line, so the subtitle has the
card's own column — 208 pt of the 264 pt of content, the picture and the gap
after it taken off — and `Not connected · Last seen 9:14 AM`, which measures
185 pt, is one line where the 130 pt beside the shield and the button made it
two. It is still allowed two: `yesterday at 9:14 AM` and the full date are past
208 pt whatever the header does, and they wrap rather than lose the date to a
truncation.

The subtitle is the day trust began — `Trusted since Mar 2` — while the Mac is
online. Off the cable it is the state line with when the Mac was last seen:
`Not connected · Last seen 9:14 AM` for a Mac seen today, where the time alone
already says today, then `yesterday at 9:14 AM`, then the full date. The route
that reaches the Mac is the link's to name and the details popover's to spell
out; the card keeps to the day.

Off the cable is a fact about the scan, not a verdict on the folders. The card
stays faded, the shield stays gray, the subtitle keeps saying `Not connected`,
its segment stays dashed — nothing claims a route that has not been proved —
and its rows keep their verbs all the same, because the press is what proves
one: RotorFS opens a folder over the cable, over Ethernet, over Wi-Fi, or over
a network whose link has no name, and which of them is available is the Agent's
answer a moment later rather than the card's to guess. A card whose trust is
still being prepared or has been revoked offers nothing.

Body: the caption `SHARED FOLDERS` — the folders the Mac the card names shares;
"this Mac" is the one the app runs on, and a caption beside `This Mac` must not
use it for the other one — then the folder rows, then one footer sentence, then
the pairing code line. The Mac's name on either card may take two lines rather
than truncate: a Mac's default name ends in its model, which is what tells two
of one person's Macs apart.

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

The pairing code line reads `Pairing code 7K2 · F9Q`. Both Macs derive the same
code for the pair from the two fingerprints alone, so it is on the card before
anyone opens a sheet. A trusted card and a pending one keep it to this line. A
Mac not trusted yet is the one whose code is about to be compared, and its card
draws the code large instead.

### A trust in progress

A pending card is faded and carries an orange mark. Its one state line and the
mark beside it are both what the trust record says:

| Record state | Glyph | Line |
| --- | --- | --- |
| `prepared`, the other Mac is asking | `shield.lefthalf.filled` | `Wants to trust this Mac` |
| `prepared`, this Mac is waiting for the answer | `shield.lefthalf.filled` | `Waiting for <Mac>` |
| `prepared`, nobody is waiting | `shield.lefthalf.filled` | `Trust incomplete` |
| `activePendingConfirmation` | `clock.badge.exclamationmark` | `Confirming trust…` |
| `revoking` | `xmark.shield` | `Removing trust…` |
| `revoked` | `xmark.shield.fill` | `Trust removed` |
| unavailable, or a saved connection whose record status does not list | `shield.slash` | `Trust status unavailable` |

The mark is orange in every one of these states. A state the app cannot read
wears the slashed shield rather than the half-filled one, which is `prepared`'s
and stands in the same place on the same kind of card; the obvious name for an
unknown trust, `questionmark.shield`, is not one SF Symbols holds, and a name
the system does not know draws nothing at all — no warning, no placeholder,
just a gap where the shield belonged. The pending row and the pending card both
take the glyph from the state itself, and a record the app has no status for is
the unavailable state to the glyph exactly as it is to the line, so a missing
status and an unreadable one draw one thing.

One `prepared` epoch reads three ways, and the mark status carries on it says
which: the question this Mac owes an answer to, the answer this Mac is waiting
for, and a transaction nobody is waiting on. Each gets the verb it has.
Confirming and Removing are the Agent's own work and offer nothing, and neither
does a Mac waiting for the other person's answer — the code stands on its own
there, since the other Mac shows the same one. A Mac asking to trust this one
puts a prominent `Trust…` on its last line beside the pairing code, which opens
the [decision sheet](#request) and is disabled only by a window busy with
something else. A transaction nobody is waiting on is the one pending state the
user can finish — it is the durable first step of a transaction the Agent
resumes — so that card puts `Connect…` there instead. With the Mac away that
button is disabled and says
`Plug the Macs together to finish setting up trust.`

A pending card still draws its folder rows when it has any.

### A Mac found on the cable

A discovered card is dashed. Under the header it says what the verb does, in
one sentence: `Connecting sets up trust with <Mac>.` What the trust then lets the two
Macs do is the Trust sheet's own consequence, one click away, and saying it
twice cost the card the height the code needs: with one sentence a trusted
Mac's card and a discovered one stand whole in the column at the window's
600 pt minimum. Then the code, centered under the caption `PAIRING CODE`, at the
size the Trust sheet draws it: the loudest thing on the card. Both Macs derive
it from the two fingerprints alone, so it is on both cards the moment the cable
is in — before either person opens a sheet, and whichever of them opens one —
and the two people can read it to each other from where they already are.
`Connect…` sits centered under the code and opens the Trust sheet.

The card takes the sheet's own 34 pt unscaled: the widest code the alphabet can
spell measures 239 pt of the card's 264 pt of content. One view draws the code
in both places, so the code compared on the card is the code the sheet then
shows, at one size. A Mac whose own identity has no fingerprint derives no
code, and the card then draws neither the caption nor the code rather than a
dash it has no room to explain.

Its state line is `Found on Thunderbolt · Not trusted yet`, or
`No longer on the cable · Not trusted yet` for a row retained after the Mac
left. They measure 205 and 208 pt, so both fit the column the header gives
them — the second only just.

`Connect…` is disabled with a reason whenever the Mac cannot be trusted from
here: the service is away, this Mac cannot read its own trust records, the
Thunderbolt scan has gone stale, the Mac has left the cable
(`Plug the Macs together again to set up trust.`, since the state line
already says it left), or the Mac's own
mapping refuses. None names a command RotorFS does not have: it scans again on
its own. The window
being busy is also a reason, and says so. The reason is written under the
button as well as into its tooltip: a dimmed button whose explanation is a
hover away leaves the reader with nothing to read. The menu bar's row writes
it under its own `Connect…` for the same reason, and has no tooltip a reader
would go looking for. There the caption is trailing-aligned and held to
150 pt, so a long reason wraps rather than running wide, and the name column
gives up the width the caption takes. The open Trust sheet's reason wraps to
two lines about 140 pt wide: the row is 18 pt taller, its name column about
22 pt narrower for a short name such as `MacBook` and about 60 pt narrower
for a long one, and a name too long for what is left truncates in the
middle, as every name in this menu does.

Two Thunderbolt cables to the same Mac are still one Mac and one card. The
card is that Mac's usable contact on this Mac's lowest-numbered port — `en5`
before `en7` before `en10` — and the pairing runs over that port, which the
Trust sheet names.

### One Mac, one card

The Mac column is every non-revoked trust, then every Mac on the cable that no
trust record claims, then every saved connection whose trust record is revoked
or missing from status — in that order, each Mac once. The card's id is the
Mac's fingerprint wherever one is known; `trust-<id>` only for a saved
connection whose trust record does not list at all, which is the one case with
no fingerprint to key on.

A revoked epoch still names its Mac's fingerprint, so its saved connections
appear on that Mac's card, after the card's own rows, grayed and with Forget as
their only verb. The card is the one place those connections can be forgotten.
Several revoked epochs of one Mac share the one card. Removing trust forgets
that epoch's saved connections, so a revoked epoch normally attaches nothing:
what reaches the card this way is a connection RotorFS could not forget — one
whose volume was still in Finder when trust went away, until the user ejects
it, or one whose mounts it could not read.

### The waiting card

With no Mac card at all the column draws a dashed placeholder: a
`cable.connector` tile, the title `Connect another Mac`, and
`Join two Macs with a Thunderbolt cable and run RotorFS on both. The other Mac
appears here on its own.` While the service is up and the last scan reported,
it adds a spinner and `Looking on Thunderbolt…`; a scan that failed adds its
reason instead, in primary text behind an orange warning glyph.

When the trust inventory itself could not be read, the placeholder has no
ground to say no other Mac is known: the title becomes
`Other Macs unavailable.` and the sentence becomes
`Any Mac you trust is still trusted. This list returns when RotorFS can read it
again.`

## Rows

Both row kinds are shared by the Map's cards and the menu bar extra. They
differ only in vertical padding — 9 pt on a card, 6 pt in the menu — and in
which verbs need the window opened first.

### A folder from another Mac

```text
[externaldrive.fill]  Projects                     […] [Show in Finder]
                      Read & write
                      /Volumes/Projects

[externaldrive.fill]  Reports                            […] [Reconnect]
                      Read & write
                      /Volumes/Reports
                      Disconnected unexpectedly. Reconnect to use it again.

[externaldrive.fill]  Renders                             […] [Connect]
                      Read only
                      Disconnected unexpectedly. Connect to open it again.

[externaldrive.fill]  Archive                  […] [Forget Connection…]
                      Read only
                      No longer shared by mac-laptop.
```

The title and the status line sit beside the row's `…` and its control, which
are level with them. The longer lines — the location, a quiet note, the
attention sentences — run under all of it, inset to start under the words, with
the card's width: beside the control a 300 pt card would leave the words about
120 pt, which breaks a path mid-name, wraps an offer onto four lines and leaves
the control halfway down the row. A one-press remedy sits under those lines the
same way.

A row's identity is the trust and the remote share together, so a Mac trusted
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
| Mounted and connected | `<access>` alone, the access the volume actually carries; the location line and `Show in Finder` say that it is in Finder |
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
folder this Mac has no saved connection to can also wait behind the Trust
sheet's transaction, which shares the Agent's trust-verb queue with it. Two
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

The location line is where the volume is on this Mac, drawn only while one is
mounted or may still be. A path under the home directory is abbreviated to `~`;
a volume under `/Volumes` is shown in full. The line itself is hidden from
accessibility. While a volume is mounted the row's combined label speaks that
path already; where one may still be in Finder and RotorFS could not prove it,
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
its button, and the Network row and Mac details leave that folder out of their
sentence: a button that stood for those seconds would only offer the press the
Agent is about to make. Where its looks end without an upgrade — its own
evidence did not find the link the App's did — the line and the button come
back. A card whose trust is not active offers no press, and neither sentence is
said over a volume waiting on its eject.
The Mac details popover and the Network row say the same offer under the Mac,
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
and the row offers no press. The Network row and the Mac details popover say
the card's version as quietly — a note, as the faster-link sentences are
there — naming the button where every such folder can use it, and the eject
otherwise.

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
line rests on the trust's route hints — the newest of them, which is written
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
catalog, or one reached through a trust that has been removed, with no volume
Finder can be pointed at, shows `Forget Connection…`, which opens
the same confirmation `Forget Connection…` does: its verbs went with the trust,
and the one thing left to do with it is on the trailing edge rather than only
in the hover menu. Otherwise, whenever the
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
some of them. A catalog-only folder's `Connect`, the Trust sheet's transaction
and `Remove Trust` reach the Agent's one serial queue for trust verbs, and that
queue's deadline starts when a request is enqueued rather than when it is
attempted, so the second of two presses made together would spend its deadline
waiting its turn and fail without ever reaching the other Mac. The second press
therefore waits here — a row pending, a sheet trusting, an alert's verb still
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
divider; `Copy Path`, `Copy Connection ID`, `Copy Trust ID`,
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
protocol; the Monitoring page's Transport column is where the protocol is
named. The menu's Mac header reads its rates as `reading <rate>, writing
<rate>` rather than its arrows.

It is reachable two ways with the same items: the row's context menu, and a
visible `…` button at the trailing edge, before the row's own control. The
button is `ellipsis.circle`, the system's "more actions" glyph, borderless and
one step smaller than the card's ⓘ, with the tooltip `More actions`. It shows
while the pointer is over the row or keyboard focus is on it — Full Keyboard
Access reaches it without a pointer — the way System Settings reveals a row's
`…` or ⓘ, in a slot the row always reserves so nothing shifts as it comes and
goes; it stays in the accessibility tree at every opacity, and the context menu
is the same menu. A context menu alone is invisible, and these
are the only routes to Copy Path, the dismissals and `Forget Connection…`.
The reserved slot costs the row about 28 pt, which is why a mounted row's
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
became of the connection. The multi-sentence interruption warning stays as help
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
offering, so the mount outcomes read differently:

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
a trust that is gone keeps the trust's sentence, which names the way back. The
write warning follows both lines on a read-write volume.

RotorFS never unmounts. The Agent reads the mount table once, when the restart
adopts the volume or when a session ends without saying where its volume
stands, and the user's eject in Finder is the only way a volume leaves. A
session that found the connection held by another has mounted nothing, so its
end is answered with a wait (RFS-423) rather than a read.

**When the trust is gone.** Every verb one of these rows could offer needs an
active trust: a revoked epoch's card offers none, and the Agent refuses the
presses, the resume among them — so the readiness answer the row reads is false
there, and the `Reconnect` sentence cannot stand beside a trust that is gone.
While the row's trust is revoked or being revoked, no sentence names a press on
the row at all. The volume is still the reader's to eject, and what follows the
eject is the trust, named with the Mac, because the press that restores it is on
that Mac's card:

| What RotorFS proved of the volume | Attention line while the trust is gone |
| --- | --- |
| The exact mount is still there | `Disconnected unexpectedly. Eject it in Finder; trusting <Mac> again makes its folders available.` |
| RotorFS could not tell | `Disconnected unexpectedly. If it is still in Finder, eject it; trusting <Mac> again makes its folders available.` |
| The volume is gone | `Disconnected unexpectedly. Trusting <Mac> again makes its folders available.` |

Each long form ends the same way in place of its own last sentence, and so does
the Agent, for a `Reconnect` that raced the revocation:
`Trust with <Mac> has been removed, so RotorFS cannot reconnect “<name>”. Eject
it in Finder; trusting <Mac> again makes its folders available.` The banner an
interruption posted is not rewritten there: it went out when the connection was
interrupted, and it says what the trust was then — a banner for an interruption
the revocation itself caused names the trust in the same words. A trust status
RotorFS could not read is not a trust that was removed, and keeps the sentences
every other row has.

**A refusal whose recovery is one press carries that press.** Some refusals ask
for something the reader cannot do from the Map — reach the other Mac, ask its
owner to share the folder again. One does not: a Connect refused because Finder
integration is not enabled asks for a pane RotorFS already opens, from This
Mac's checklist in the other column. That row draws `Open System Settings…`
under its attention line — the same button, the same call, so the two columns do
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

**The menu**: `Show in Finder`; `Change Access…`; `Dismiss Error` while one
is held; a divider; `Copy Path`, `Copy Share ID`, `Copy Report`; a
divider; `Remove Share…`. Change Access… and Remove Share… ask in the
window's alerts, so from the menu bar both open the window first. As on the folder row,
the same items are on the row's context menu and on a visible `…` button, here
before the switch.

The switch stops sharing; `Remove Share…` removes the saved share, and the
alert it opens says so.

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

The 220 pt column between the two card columns: a 2 pt cable with a node in the
middle — the bolt, or the glyph of whichever link the label names — dashed until
trust exists and solid after, with the state under it. With no Mac card, or one,
that is the whole link and the table below is it. With more than one it becomes
one segment per card, drawn by the same view over one card's state — the second
table.

| State | Cable | Label | Second line |
| --- | --- | --- | --- |
| No Mac on the cable, nothing live, no Mac ever trusted | dashed, gray | `Thunderbolt` | `No Mac on the cable yet` |
| No Mac on the cable, nothing live, a Mac trusted before | dashed, gray | `Thunderbolt` | `No Mac on the cable` |
| A Mac on the cable, none trusted yet | dashed, the accent at 0.55 | `Thunderbolt` | `Cable connected` |
| A trusted Mac online | solid, the accent | the card's own route: `Thunderbolt`, `Ethernet`, `Wi-Fi`, or `Network` where the link has no name | `No folders open`, `1 folder open`, `<n> folders open`; with none open and a volume still in Finder waiting for its eject, `1 folder to eject` or `<n> folders to eject` |
| A folder connected on either Mac (a mounted connection running over a route nothing current denies, or a current session, bytes or not; `snapshot.hasLiveConnection`) | solid, the accent, the node's ring breathing while bytes move | the card's own route, and the transport the samples name where those samples carry more than one | the two rates (zero while idle), the sparkline, `Last 60 seconds` |

**How many folders are open.** The count under a trusted label is the route's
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
[Remove Trust alert](#alerts)'s sentence about a folder still in Finder, which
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

The trusted state reads the card's route as the live one does, and for the same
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
trusted yet or a trust is still being prepared or confirmed, so a pending Mac
keeps the link at `Cable connected` rather than dropping it to
`No Mac on the cable`.

`yet` is a promise about a Mac that has not arrived, so the empty cable keeps it
only until this Mac has recorded a trust, including one since removed: the Agent
keeps a removed trust's record, so the word goes with the first Mac and does not
come back while RotorFS holds that record — an outage keeps what it last read,
and only a Map that has never reached the trust records is waiting for a first
Mac again. A card the Map still draws counts too — a trusted or pending card, or
a card that still carries a saved connection's rows. After that there is nothing
left to wait for and the line states the fact.

No speed is claimed for a cable that has carried nothing: discovery reports no
link rate, and the live state's numbers are measured.

The live state draws `↓ <rate>` in blue and `↑ <rate>` in purple in tabular
digits, then the last minute in a band 180 by 32. A hairline across the foot of
the band is zero — the separator the card's rows are divided by — and it is
drawn whether or not a sample stands on it, so the minute has a floor. Each
series is a 1.5 pt line with round ends over its own tint, the color at 0.28
at the height that run reached and gone by that baseline, and it ends in a
filled dot on the newest sample, so a line stops at now rather than somewhere
in the middle. The peak sample sits 4 pt below the top edge and the samples
are held 3 pt in from either side, which keeps that dot whole. The runs are
the Monitoring chart's own — split at a gap or an epoch boundary — and an
isolated sample inside the window is a dot on its own.

**The node.** The filled circle in the middle of the cable, 30 pt across, with a
soft ring of the same color at 0.18 around it, 42 pt across in all; the node is
laid out at that resting width in every state, so nothing on the cable moves
when the ring does. While the Mac under the cable is moving bytes the ring
breathes: it eases out to 48 pt at 0.34 and back to where it was, over and over,
one breath every two seconds. The glyph does not move, and neither does the disc
it sits on — the ring is the whole of the animation, and it is the only one
RotorFS runs. When the bytes stop the ring is back at rest with nothing to
finish, and no state but a live cable breathes at all: a dashed cable, a Mac
that is not connected and a trusted Mac with nothing running are all still.

**Which Mac is moving bytes.** The performance model already answers it — a
sample that moved bytes is `.active` and one that did not is `.idle` — and a
segment asks it of its own Mac: the rate under its own cable, `ratesByTrust`,
the same number printed beneath it. So a Mac sitting idle beside a busy one is
still, where reading the link's own state would have had both of them breathing
for one Mac's transfer. The single link has no Mac to attribute anything to and
takes the model's own state, which is the aggregate it already draws.

**Reduce Motion.** A user who has asked for less motion is not asked to give up
the state with it: the ring is drawn at the breath's wide end — 48 pt at 0.34 —
and held there, still, for as long as the bytes move. It is the same drawing the
breath reaches, so the cable says the same thing standing still that it says
moving, and nothing flashes when the transfer ends.

**The glyph.** The picture in the node is the link the word under it names, so
the two cannot disagree: the bolt for `Thunderbolt`, the cable connector for
`Ethernet`, the waves for `Wi-Fi`, and the bolt again for `Network` and for
every state that is about the cable itself, which is labeled `Thunderbolt`
whatever is on it. A label that names more than one link — the samples' own
`Thunderbolt + Network` under the single link — keeps the bolt too, since no one
picture is true of it. The Ethernet name is asked of the symbol set this Mac
holds rather than assumed, because a name it does not hold draws nothing at all:
`cable.connector.horizontal`, then `cable.connector`, then `network`.

### A segment, once the column holds more than one card

Two Macs on two Thunderbolt ports share nothing but this Mac. One cable cannot
say which of them dropped, or whose bytes are moving, so the link becomes one
segment per card: each aligned to the top of the card it belongs to, with its
own node, its own cable, its own second line and its own numbers.

| That card's Mac | Cable | Label | Second line |
| --- | --- | --- | --- |
| On the cable, not trusted yet | dashed, the accent at 0.55 | `Thunderbolt` | `Cable connected` |
| Trusted and online, nothing of its open | solid, the accent | that card's own route: `Thunderbolt`, `Ethernet`, `Wi-Fi`, or `Network` where the link has no name | `No folders open`, `1 folder open`, `<n> folders open`, or `<n> folder(s) to eject` |
| A folder connected with that Mac while that Mac is online (`snapshot.hasLiveConnection(with:)`) | solid, the accent, the ring breathing while that Mac's own rate moves | its own route | its two rates (zero while idle), its own sparkline, `Last 60 seconds` |
| Not on the cable and nothing live | dashed, gray | `Thunderbolt` | `Not connected` |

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

Every number under a segment is its own Mac's: the rate from `ratesByTrust`, the
minute from `history(for:)`, and the scale from that Mac's own peak, so a busy
Mac beside a quiet one does not flatten the quiet one's line. A live segment is
labeled with the card's own route rather than with the transport the samples
name, which can read `Thunderbolt + Network` — true of the link, and a lie under
one Mac's cable. A segment carrying no route falls back to `Thunderbolt` and
never to that aggregate, so the words under a segment speak for one Mac in every
state. A trusted segment reads the same route, since an idle folder open over
the network is no more on a cable than a busy one. The states about the cable
itself — no Mac on it, one found on it, one that has left it — are labeled
`Thunderbolt`, as the single link's are.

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
Thunderbolt links. How many of them a folder reads over is the folder row's to
say, as its [more-links](#a-folder-from-another-mac) note, when it is fewer than it could
be.

Traffic no single Mac owns lights no segment at all and stays in the aggregate:
a connection whose trust no live record claims, and a folder with more than one
session open on it. A share's bytes are attributed to the one Mac reading it
and to no Mac otherwise, so a folder two Macs are reading has no rate for
either of them; lighting both their segments would draw two solid cables at
zero under two blank minutes, which says less than the trusted state it would
replace. Monitoring keeps that aggregate whatever the link draws. What the
aggregate does not keep is traffic the scan denies: a connection the aggregate
counts and whose trust a live record claims makes that card online by the same
rule, so nothing counted here sits beside a card reading `Not connected`.

The further Macs hang off the first cable, as the MultiMac artboards draw it: a
drop leaves it 24 pt from This Mac, runs down through the 16 pt row gap, and
turns into each further segment with a 12 pt elbow. A further segment's own
cable begins at that elbow, so no cable starts in the background, and the drop
is gray in every state — it is structure, not a cable that carries anything. The
cable is hidden up to the elbow rather than laid out short, so every node sits
on the same vertical line down the column and in the middle of its own label.
Since a segment is aligned to its card, the segments and the cards are one
scroller: the whole right side moves together, and the column is the same
520 pt the 220 pt link and the 300 pt Mac column take apart.

A segment counts its folders the way the single link does, from its own card's
route, so the number under a segment and the number on the Network row for the
same Mac are one value read twice.

One Mac card keeps the single link and the aggregate under it.

## Network

The trusted Macs as a list, grouped by the link this Mac reaches them over.
`RotorFSNetworkView` is a `Form` with `.formStyle(.grouped)`, one `Section` per
group, the way System Settings draws a list. The form centers its sections at
the system's width and scrolls when the groups outgrow the window. Its boxes
are the surface a Map card is, so the list and the cards read as one surface
(see [Color](#color)). Nothing here connects or disconnects anything.

**Grouping.** `RotorFSUISnapshot.networkGroups(cards:)` is a pure function of
the cards the Map already draws, so the store's pending set and its errors are
not projected a second time. Only a trusted card is listed: a Mac still being
trusted and a Mac merely found on the cable belong to the Map, where they can
be acted on. A Mac's group is its route — `RotorFSMacRoute.link`, the link
this Mac reaches it over, including the accepted local link of an inbound
session when no folder is open the other way: its current sessions and open
folders are ranked together, RDMA first, the same value its card and segment
already name — and the groups are ordered by `RotorFSLinkClass.rank`,
the cable before Ethernet before Wi-Fi before a link with no name. A link with
no Mac gets no group. Inside a group the Macs keep the Mac column's own order.
A group's title is its section's header, outside the box: the route's own
title as the link writes it — `Thunderbolt`, `Ethernet`, `Wi-Fi`, `Network` —
and the Macs nothing reaches come last, under `Not connected`, which is the
sentence their own cards use and the one string both surfaces read. The header
is the form's own and not the Map's small-caps card caption, because a grouped
list on macOS titles its sections that way.

A route is chosen when a folder opens and stays until RotorFS upgrades the
folder's connection to a faster link, so a Mac with the cable in can sit under
`Ethernet`.
That is the claim [the link](#the-link) already makes: the label names the route
the folders travel, not the fastest one that exists. A session counts as the
Mac's route the way it counts for its segment, so a Mac reading a folder here
over the cable while its own folder is open over Ethernet sits under
`Thunderbolt` and its row reads `1 folder open · 1 over Ethernet`, with the
faster-link line under it: the folder is the one thing not traveling the route
the Mac is reached over.

**A row** carries the Mac's picture, its name, one status line, its two
live rates and an info button, in that order. `RotorFSNetworkRow` pads itself
3 pt above and below, since the form adds its own row insets around it. Its
separators span the row: macOS's grouped form ignores a separator inset.

- Online, the status line is `<folders open>`, then the folders on a lesser
  link where there are any, then `Trusted since <date>`:
  `1 folder open · Trusted since Mar 2`, or
  `2 folders open · 1 over Wi-Fi · Trusted since Mar 6`. Both numbers come
  from `RotorFSMacRoute.folderLinks`, one entry per open folder, so a row can
  never say two numbers out of two populations.
- Off the cable, it is `Last seen <time> · Trusted since <date>`. It does not
  lead with `Not connected` the way the Mac's card does: the section's header
  above it has said that already, and saying it twice under `Not connected`
  would read as two facts.
- The rates are `RotorFSRatePair`, the pair the link draws under its own
  cable, gated by `snapshot.hasLiveConnection(with:)` so an idle Mac beside a
  busy one shows nothing rather than two zeros. They are that Mac's whole rate
  from `ratesByTrust` and are not split by link, because the model counts a
  Mac and not a route.
- One quiet note under the status line while a link faster than the one that
  Mac's folders are running over reaches it. It is the sentence
  [a folder row](#a-folder-from-another-mac) carries, said of the Mac: with
  one such folder it names the folder and its button,
  `Thunderbolt is available. Click Use Faster Link on “<folder>”.`
  (Ethernet likewise), because `it` under a Mac's route would name the link;
  with two or more, `it` would name neither folder, so the sentence says each
  folder, `Thunderbolt is available. Click Use Faster Link on each folder.`
  The cable's line wins where both are true. One property writes all four
  forms, `RotorFSMacCardPresentation.fasterLinkLine`, so the Mac details
  popover gets the plural with nothing added to it. It is a statement and
  never a verb: nothing in this view acts on it, and the press is the
  folder's own, on the Map and in the menu bar.

**The info button** is `info.circle`, borderless, and opens the
[Mac details popover](#mac-details) — the same popover a card's ⓘ opens, with
the same glyph and the tooltip `Show details`,
under the card's own label `Details for <Mac>` and the card's own identifier,
since only one view is on screen at a time.

**The footer** is the Mac card's own sentence,
`Eject a folder in Finder to disconnect it.` It says where a connection is
ended because this view does not end one: there is no Connect here, no switch,
and the only press that changes anything is inside the details popover. It is
drawn only over a list of Macs, not under the line that says there is none. It
sits in a bar along the page's bottom edge, as the Map's footer does, and the
form scrolls under it with the same soft edge.

**With no row to draw** the form holds one section of one line rather than the
Map's dashed invitation — a list lists, it does not invite — and the line is
chosen by the same rule the Map's placeholder reads. With the trust records read and holding
no Mac it is the sentence the menu bar draws over the same Macs, written once
as `RotorFSUISnapshot.noOtherMacLine`:
`No other Mac yet. Plug one in with Thunderbolt.` While every Mac RotorFS
knows is still to be trusted — one on the cable, on the Map and in the menu —
it is `A Mac appears here once it’s trusted. Set up trust on the Map.`, since
the list is of trusted Macs and saying there is none would contradict the Map.
With those records still loading or unreadable it is `Loading…` or `Other Macs
unavailable.`, because a list that could not be read has no ground to say no Mac
is known.

## Color

A folder tile — a share's row, the Share a Folder sheet — wears Finder's folder
color: Appearance › Folder color is the global preference
`AppleIconAppearanceTintColor`, which any app may read, and
`RotorFSPalette.folderColor(named:)` maps each name the picker offers to its
system color. Automatic leaves the preference unset, and then, as in Finder, the
folder wears the accent. The store re-reads the preference on every refresh, so a
change in Appearance reaches the Map within one poll. The drive tiles, the cable
and its node take the accent — the user's theme color and nothing else, since
Finder colors folders, not volumes. RotorFS declares no accent of its own — no
`NSAccentColorName` in `App/Info.plist`, no AccentColor asset — so under
Multicolor those wear the system blue and under Graphite the same gray. Each
tile's glyph already tells a folder this Mac shares from a folder on another, so
a fixed hue there would say nothing a reader needs and leave RotorFS saturated
beside a Finder gone gray. `RotorFSPalette.accent` is the one name for the accent, so a
theme change reaches all of them at once.

`↓` read stays blue and `↑` write stays purple, on the link and in the Monitoring
dials and chart alike. They name data rather than the app, as Activity
Monitor's graphs do, and a theme color that moved them would leave the two
series with nothing to tell them apart. Green, orange and the menu notice's
blue circle are states — ready, attention, information — and stay as they are.

The surfaces are the system's, in both appearances: a page paints the window's
own `.background`, and a card fills the level above it,
`.background.secondary`. That is the pair a grouped `Form` draws its sections
on, so Network's list and the Map's cards are one surface, and no gray of
RotorFS's own sets the Map apart from the list beside it. In light the page is
white, `#FFFFFF`, and a card about `#F9F9F9`, a step darker; in dark the page is
about `#282828` and a card about `#303030`, a step lighter, as an off-screen
capture measures them. The view tests measure a card against the page beside it
in each appearance — darker in light, lighter in dark — and the two pages
against each other, which is what proves a capture took the appearance it asked
for.

A Mac that is away or pending fades its picture and never its words, because
secondary text at 70 percent falls under the contrast minimum. Its card, its
Network row and its menu bar row draw the picture or tile at 0.7 opacity, the
picture in grey, and the card's and the menu bar row's name in secondary. The
card's fill keeps its full strength: a card faded into its page reads as a
disabled card rather than a Mac that is away. The first-run
waiting card draws no picture and is dashed, which is what makes it recede; its
words keep their contrast.

With Increase Contrast on, the pictures and tiles of a Mac that is away or
pending draw at full strength too; the picture stays grey. The words say the
state either way: the card's subtitle or state line, and the Network row's
`Not connected` section. The render checks do not cover this setting (see
[Verification](#verification)).

## Sheets

### Trust

560 pt wide, at least 430 pt tall and never taller than 560. The two Macs'
pictures either side of a solid cable, the six-character pairing code at 34 pt,
the instruction, what trusting does, and the fingerprints one click away behind
`Fingerprints`.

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
Trust — large on both, which is where the two people read it to each other.
Different codes on the two screens prove the Macs do not hold the same
identity pair. The same code makes that very likely and is not a proof: 30 bits
can be searched by a party that generates its own identity. The code is not a
secret and adds no replay resistance: the cable path is what authorizes the
transaction cryptographically. What the code gates is the confirmation. Nothing
is trusted until the person at each Mac has compared it and pressed Trust, so a
mismatch stops the trust instead of being undone afterwards, and the sheet's
copy says what to do with it: `<Mac> shows the same code while this sheet is
open. Trust it only if the codes match.` See [Security model](SECURITY.md).

**Which cable it pairs over.** A Mac on two of this Mac's Thunderbolt ports
has one card, on the lowest-numbered of them, so the sheet is that port's too
and one secondary line under the code says which: `Pairing over
Thunderbolt 4.` — the name System Settings gives the port, or the interface
where macOS gives it none. The line is there while the pairing is live, in
the ready, trusting and waiting phases, and nowhere else: a sheet whose Mac
has gone, or whose trust failed, has its own message to give instead. With
one cable there is nothing to choose between, so the sheet says nothing.

The line is not a report on the last scan: it is the port the trust is proved
over, and the request carries exactly what the sheet says. Where there is a
line, Trust sends that port with the discovery ID, and the Agent's own scan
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
sheet made, such as trust-and-connect, expects no link and takes the card the
scan presents, on the lowest-numbered port.
While the sheet is ready it follows its Mac's card, so a second cable plugged
in under an open sheet, or a Mac that moves to another port, moves the line
before anyone presses Trust; from the press onwards nothing moves it, because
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
creation has finished, it has no code and no Trust, and says why:
`RotorFS is still creating this Mac's identity. The code appears as soon as it
exists.` The store hands it the fingerprint as soon as readiness, status, or
the creation reports one, and the code and Trust appear without a Cancel and
reopen. An identity the service calls ready but whose fingerprint no code can
be derived from says so instead.

**The other Mac answers.** Trust does not finish the pairing by itself. The
Agent's call runs on past the proof and waits for the person at the other Mac,
and the sheet says so where the instruction was: a spinner and
`Waiting for <Mac> to confirm. Compare the codes.` The code stays on screen
under it, because the other Mac is showing the same one on its own sheet, and
that comparison is what both people are in the middle of. Trust stays on the
sheet, disabled — the press has been made — and Cancel stays live for the whole
wait. `Don’t Trust` there ends this sheet in its failure phase with
`<Mac> did not trust this Mac.` and `Ask the person at <Mac> and try again.`;
a request nobody answers ends it with `<Mac> did not confirm in time.` and the
same recovery when the transaction's five minutes run out. Both offer `Try Again`,
and neither leaves anything behind on either Mac.

**Cancel cancels a running Trust.** While Trust is running, Cancel does not
simply close the sheet: it cancels the Agent's call, which invalidates the
connection, so a peer that stopped answering ends the request in flight rather
than holding the sheet for the long request timeout. The Agent stops at its
next checkpoint — every turn of the wait above is one — and stops waiting,
keeping the transaction it had prepared: the card goes back to
`Trust incomplete` with `Connect…`, and Trust from there picks the same request
up rather than starting a second one the other Mac would have to choose
between. It stops asking the other Mac too, and a request nobody has asked
after for fifteen seconds is withdrawn there, so the sheet on that Mac comes
down by itself rather than waiting out the five minutes; a Trust after that
asks it again from the beginning. A stop once the epoch is active leaves the
trust active on both Macs and the next refresh shows the card.

**Retry.** A failed Trust shows the failure in place — message, then recovery —
and replaces Trust with `Try Again`, which returns the sheet to ready with the code
still shown. Retry re-checks the Mac first: a scan gone stale or a service gone
away turns the sheet into its failure again rather than offering a Trust the
card would refuse.

**A failure takes the explanation off the sheet.** What trusting lets the two
Macs do is a standing sentence, and under a failure and its recovery it reads
as the rest of that message rather than as the sheet's own explanation: two
unrelated paragraphs in one block. It is withheld for as long as the failure
stands and is on the sheet again as soon as the failure clears, whether that is
`Try Again` or the reason going away. Nothing else takes it off: every other phase
says it, whether or not `Trust` can be pressed there.

**A volume from the previous trust.** Trust is refused before it starts when a
folder from this Mac's removed trust is still mounted. The sheet shows the
refusal where it shows any other — message, then recovery — and the message
names the volume, so the sentence says what is in the way rather than what a
helper reported. It is refused up front rather than allowed to fail partway
because the failure it would otherwise reach is the RDMA proof's, whose
sentence names no volume and leaves an incomplete trust on the card. That is
also the limit of the refusal: it belongs to the proof, and only a new epoch
runs one, so a Mac this Mac already trusts is trusted again without it, however
many folders from a removed trust are still mounted. Retry works as soon as the
volume is ejected in Finder; nothing else has to happen first.

**A Mac that leaves the cable** replaces the instruction with
`<Mac> is no longer on the cable.` and leaves one button, `Close`, since there
is nothing left to cancel.

**Status closes it.** A failure asks status before it is shown: the Agent may
have committed the trust before the call failed, and status is the authority on
trust, so a trust status already lists as active closes the sheet as a success
rather than showing a failure over a trusted Mac. Only `active` counts —
`prepared` and a trust awaiting the other Mac's confirmation leave the sheet
open so Retry can finish the work.

### Request

The same sheet on the other Mac, asking the same question. 560 pt wide and
capped where the Trust sheet is capped: the two Macs' pictures either side of the
cable, the code at 34 pt, what to do with it, what the trust lets both Macs do,
and the two fingerprints behind `Fingerprints`.

**Why there is a sheet at all.** Trust is a confirmation, and this is where the
second half of it is given. The Mac that pressed Trust is holding its own sheet
open on the same code and waiting; nothing is trusted on either Mac until this
one answers. Both Macs derive the code from the two fingerprints alone, so the
two people are reading one value off two screens, and either of them can refuse
it. See [Security model](SECURITY.md).

**It is the gate.** The epoch behind it is prepared and uncommitted: the
responder's Agent refuses the other Mac's commit while the question stands, so
`Don’t Trust` leaves nothing to undo. The title asks it outright —
`Trust <Mac>?` — and the sentence under the code says what a match and a
mismatch mean: `<Mac> shows the same code. Trust it only if the codes match.`
The consequence under that is the Trust sheet's own sentence, which is one
trust and one description of it.

**A volume from the previous trust withholds `Trust`.** Remove Trust keeps a
revoked epoch's saved connection while its volume is still in Finder, and that
leftover endpoint is what makes the new epoch's RDMA proof fail. The Mac that
presses Trust is refused up front, and so is the answer given here: the Agent
refuses `Trust` for a Mac whose revoked epoch still holds a volume on this Mac,
in the same words the Trust sheet shows — `“<Folder>” is still mounted from the
previous trust.` / `Eject it in Finder, then trust again.` The sheet states it
under the consequence and above the fingerprints, and withholds `Trust` rather
than offering a press that cannot succeed, with the refusal as that button's
tooltip; it is read from status, so the eject gives the press back on the next
one. A press that beat the status to it is refused by the Agent, and the
window's alert carries that refusal's own pair — the eject, not a recovery
about the service. `Don’t Trust` is never withheld — refusing removes the
prepared epoch and asks nothing of the mount table. The refusal leaves the
question standing: the request goes on waiting under its own withdrawal and
expiry, the badge goes on counting it, and the other Mac waits as it waits for
any unanswered request.

**Don’t Trust, Not Now and Trust.** Nothing is the default. The sheet can come
up while the reader is typing in another app — a request that arrives with no
window asks for one and activates RotorFS — and a Return meant for that app
must not trust a Mac whose code nobody has read, so `Trust` is a click, made
after the comparison, and is drawn without the prominent style that would say
Return presses it. `Not Now` is the sheet's cancel button, and Escape presses
it. `Don’t Trust` sits alone at the leading edge, away from `Trust`. It is
destructive and aborts the prepared epoch on both Macs; no alert asks again,
because the sheet already showed the code and said what a mismatch means. It
draws in red — `ButtonRole.destructive` colors a menu item and an alert's
button and nothing else on macOS, and this is the app's one destructive verb
that runs on the first click. Either press closes the sheet at once rather than
at the reply: the question has been answered, and an answer the Agent could not
carry out belongs in the window's alert rather than back on a sheet the reader
has finished with. Such a failure leaves the request pending and the badge
counting it, which is the honest report.

**Not Now answers nothing.** It closes the sheet, and so does Escape, and the
request stays exactly as it was: still pending, still counted by the badge,
still on the card's `Trust…` and the menu bar's [request line](#menu-bar). The
window does not raise it again by itself — not on the next status, not when it
next opens — because the reader has seen the question and put it off, and a
sheet that came straight back would hold the window until they answered.
Either `Trust…` raises it again. A sheet the window takes down without the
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
cannot be made — only while the trust inventory is current, since a status the
Agent could not answer vouches for nothing and takes an open sheet down — and
never for the request that mirrors a Trust this App's own Trust sheet pressed.
That one is approved without being asked again: the person here has already
compared that code and pressed Trust, and two Macs each holding the other's
sheet behind their own would otherwise wait for each other until both requests
expired. The press answers it once. An approve the Agent could not carry out
leaves that request standing for the person to answer on its own sheet, still
counted by the badge, and raises no alert: no alert appears over the Trust
sheet it was answered beneath, and one raised behind it would hold the window
with nothing on screen to read or dismiss. A request that lands while the
window is asking something else — the Trust sheet, the Share a Folder sheet,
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
`<Mac> Wants to Trust This Mac` banner for a Mac whose RotorFS is running,
since this sheet is that Mac's channel. What is spent once per epoch is the
sheet going up, not the window opening: a Map closed over that sheet without
answering is not opened again for that request, whether the request opened it
or the reader did, and the badge still carries it. The window going away takes
the sheet with it and answers nothing, so the next window is offered the same
question.

**Nothing is remembered.** There is no record of what has been answered,
because the request itself is the record: it exists on both Macs while it is
unanswered and is gone as soon as it is not. A Mac trusted weeks ago has no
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

The Trust sheet and the decision sheet keep their own layout. They lead with
the two Macs' pictures and need 560 pt for the fingerprints side by side, and
the decision sheet must have [no default button](#request), which a
confirmation action would be.

**There is no name field.** The folder dialog is the Agent's own window, so the
grant belongs to the Agent, and the Agent names the share after the folder
under the configuration lock, adding ` 2`, ` 3`, … when that name is taken. The
sheet opens with the dialog already coming up; `Choose…` reopens it, and while
it is up the Folder row reads `Choosing…`.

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
case — with a footnote that states what the choice means for trusted Macs and nothing else.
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
trust, a share or a connection, and Cancel is Escape through its role, as the
guidelines ask of an alert people should read before they answer. Change
Access loses nothing and was chosen from a menu, so its verb is the default.
An alert that only states something has `OK` as its default, and adds
`Copy Report` when its message carries a report code.

| Alert | Title | Message | Buttons |
| --- | --- | --- | --- |
| Remove Trust | `Remove Trust for “<Mac>”?` | `Every folder open between the Macs closes, and neither Mac can open the other’s folders until they trust each other again.` | Cancel, Remove Trust (destructive) |
| Remove Trust, a saved connection to that Mac | `Remove Trust for “<Mac>”?` | the same sentence, then `RotorFS also forgets the saved connections to this Mac’s folders.` | Cancel, Remove Trust (destructive) |
| Remove Trust, a volume from that Mac mounted | `Remove Trust for “<Mac>”?` | the same two sentences, then `A folder still in Finder stays, with its saved connection, until you eject it.` | Cancel, Remove Trust (destructive) |
| Change Access | `Change “<share>” to Read only?` or `Change “<share>” to Read & write?` | `The new access applies to every trusted Mac. RotorFS will briefly stop only “<share>” and disconnect every Mac using it. Other shared folders stay connected.` | Cancel, `Change to Read Only` or `Change to Read & Write` (default) |
| Remove Share | `Remove Share?` | `RotorFS will stop sharing “<share>” and remove only this saved share. The folder, its files, and the trust between the Macs remain unchanged.` | Cancel, Remove Share (destructive) |
| Forget Connection | `Forget Connection?` | `RotorFS will remove only this saved connection. The trust between the Macs and the remote files remain unchanged.` | Cancel, Forget Connection (destructive) |
| Forget, volume still mounted | `Eject “<share>” First` | `“<share>” is still mounted. Eject it in Finder, then forget the connection. The trust between the Macs and the remote files remain unchanged.`, then the report code, RFS-300 | OK (default, and Escape), `Copy Report` |
| Reset RotorFS | `Reset RotorFS on This Mac?` | `RotorFS will forget the folders this Mac shares, its saved connections, and the Macs it trusts. Your folders and their files aren’t changed. Before another Mac trusts this one again, choose Remove Trust… for this Mac on that Mac.` | Cancel, Reset RotorFS (destructive) |
| Reset RotorFS, a configuration from a newer RotorFS | `Reset RotorFS on This Mac?` | `The configuration on this Mac was saved by a newer version of RotorFS. To keep it, install the latest version instead.`, then the same message | Cancel, Reset RotorFS (destructive) |
| Any of their failures | the error's message, without its code | the error's recovery, then the report code | OK (default, and Escape), `Copy Report` |

Remove Trust ends the sessions between the Macs; it does not eject a volume
that is already mounted from that Mac. Such a volume stays in Finder, the
folder's row keeps its eject statement (`Eject in Finder to disconnect`), and
the Agent treats the surviving volume as a fence against reconnecting until the
user ejects it. The alert's first sentence describes the sessions; where the
Mac's card shows a mounted folder, the message adds the last sentence, so the
alert is not contradicted by the Finder window still on screen afterwards. The
count comes from the card as the alert opens.

Remove Trust also forgets that trust's saved connections, which is what the
`RotorFS also forgets…` sentence promises. Nothing can be opened through a
revoked epoch, so a record kept behind would only come back as a dead second row
beside the live one once the two Macs trust each other again. The Agent forgets
every connection of the epoch that holds no session and no mounted volume, on
the Mac that pressed Remove Trust and on the Mac that receives the revocation
alike. A connection whose volume is still in Finder is kept, with its eject
fence and its Forget verb, and goes on its own once the Agent sees the volume
gone — within a revocation maintenance pass of the eject, not at the instant of
it. That kept record is why the mounted sentence names the saved connection as
well as the volume: the row the user is left looking at would otherwise
contradict the sentence before it. While it is kept, trusting the same Mac
again is refused with the volume's name, so the eject the row asks for is also
what a new trust waits on. The refusal belongs to the epoch, not to the press,
so it is the same in both directions: `Trust` on this Mac is refused before it
reaches the other one, and `Trust` on the [decision sheet](#request) is refused
when the other Mac asks first. Either refusal leaves the trust where it was and
names the one volume in the way. The saved-connection count comes from the
card as the alert opens too, but counts only the rows of the card's own trust,
since those are the connections this Remove Trust forgets: a Mac trusted but
never connected to is never told about connections it does not have, and an
older revoked epoch's row on the same card is not counted as one this removal
will take.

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
covers the Trust sheet, the decision sheet, the Share a Folder sheet, the
Agent's folder dialog in front of it, all five alerts above, the failure alert
any of them leaves behind, and a verb confirmed in one of those alerts that is
still running.

Every flow that would present a second one waits, and says which case it is in:

- `Finish or cancel the open Trust sheet first.` — Connect… while the Trust
  sheet is open.
- `Finish what the RotorFS window is asking first.` — anything else the window
  is presenting.
- `Wait for the change RotorFS is making to finish.` — a confirmed verb is
  still running, so nothing is on screen to finish.

The [decision sheet](#request) is the one thing the window presents without a
press, so the predicate is read a second way for it: every dismissal that gives
the window back asks a deferred request again, and its sheet goes up then
rather than at the next status. The decision sheet's own exits are the
exception — `Not Now`, and the window taking the sheet down — since the request
it would ask about is the one just closed; any other waiting request goes up at
the next status.

This is not only the window's own rule. The menu bar extra stays clickable
while the window is modal, and Cmd-N reaches Share Folder… from anywhere, so
Connect…, Trust…, Share Folder…, Change Access…, Remove Trust…, Remove Share…,
Forget Connection…, Reset RotorFS… and a folder row's `Connect` all read the
same predicate and all disable by it — on the card, on the row, in the
toolbar, in the menu, and in the main menu — and each verb refuses by it again.

## Popovers

### Mac details

360 pt wide, anchored to a trusted card's ⓘ button: what the card has no room
for.

- Header: the Mac's picture, its name, and
  `Trusted since Mar 2, 2026 · Thunderbolt` — the day with its year, then the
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
- `Pairing code`, with a copy button that puts the canonical form on the
  clipboard.
- `Folders open`, as `1 of 2`.
- Both identity fingerprints, on the fixed grid: the Mac's, then `This Mac`.
  Four characters a group, four groups a line, so two fingerprints line up
  column for column. Nothing truncates them — a fingerprint that is silently
  cut cannot be compared. Copy Fingerprint puts the unspaced hex on the
  clipboard.
- Footer: `Copy Trust ID` and `Remove Trust…`, which closes the popover as it
  asks in the window's alert.

The popover never disconnects anything. There is no Disconnect All: a
peer-level stop would leave mounted volumes dead until they were ejected, which
is exactly what "a connection has no Stop" rules out.

### Link telemetry

The link's activity has one surface, [Monitoring](#monitoring). There is no
Activity toolbar item and no popover: the Map's cables already carry each
Mac's rates and minute, and a button that opened a copy of Monitoring over the
Map would repeat the sidebar one view at a time.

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
performance counters carry a trust ID, so a rate is attributed to one Mac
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
per-Mac line shows the route alone rather than `↓ 0 B/s`. Four surfaces name a
Mac: the menu bar header and a Network row, in words; a Map segment, by the
card it is aligned to; and a [Monitoring](#monitoring) `BY MAC` row. All four
read `ratesByTrust`. A Map segment reads `history(for:)` for its minute;
Monitoring reads the Agent's selected-range per-Mac projection for both its
history and its totals, before display reduction. What no Mac owns appears in
the aggregate alone — here and in the first Monitoring card: a share with two
or more sessions, and the bytes every recorded checkpoint closes.

The presentation model is owned by the app, not by a view. It fetches at one second while a
surface is observing it, and at five seconds otherwise; an unobserved model
that is disconnected stops fetching altogether and resumes on the next
observer. The window and the menu bar each begin and end observing as they
appear and disappear; the window observes for its own life and not one view's,
so changing pages does not interrupt presentation. Collection belongs to the
Agent and continues every second even when the app is closed.

## Monitoring

The link's activity. `RotorFSMonitoringView` draws three cards in a scroller on
the Map's own margins — Activity, By Mac and Sessions, in that order. Its
toolbar carries the `Time Range` menu, the one control that is this page's
alone, before the window's [`Share Folder…`](#the-window); the sidebar and ⌘3
reach the page itself.

The `Time Range` menu is a native `Menu` holding an inline picker, so it has
standard focus, activation and arrow-key navigation in its menu, which checks
the selected range. VoiceOver reads it as Time Range with the selected range as
its value. Its help explains what changes and
what stays live. The chart announces the selected duration. The range footer
and per-Mac rows expose totals as text, so color and chart geometry are not
required to read the data. The page uses system typography and control
styling in both appearances, with no custom selector chrome or decorative
glass. It is laid out for the 920 pt minimum detail width and for wider
windows, and the card content scrolls.

The sidebar's visible name, window title, and selection case are Monitoring.
The selection is the shell's `@State`, saved under `RotorFSWindowView.pageKey`
(`RotorFSWindowPage`) as the case's raw value, `monitoring`, so the window
reopens on Monitoring when it was left there, as [the sidebar](#the-sidebar)
says. Page and sidebar accessibility identifiers use `monitoring-` and
`sidebar-monitoring`.

**The first card** is the link aggregate: the header, the dials, the chart and
the range's totals. The split it aggregates is the card under it, which says
what of the whole no row claims, so the two read as one claim and its split.

- Header: `Activity` with the link's state line under it — a state dot and
  `<title> · <link>`, from
  `RotorFSPerformanceModel.linkTitle(named:resuming:)`: the transport while
  the link's state is known, `Not connected` once it is known to be down, and
  the telemetry's own state while it is loading, unavailable or stale — so the
  chart needs no caption row. The range it draws is chosen in the toolbar. A
  reconnect, a lost Thunderbolt link's downgrade and an upgrade to a faster
  link all end the session before the next one is up, so while nothing is
  connected and a trusted Mac's folder is resuming, the line says what that
  folder's row says, `Reconnecting…` or `Upgrading the connection…`
  (`RotorFSActivityTitle.resumeTitle(cards:)`), rather than `Not connected`.
  The title is `RotorFSActivityTitle.of(cards:)`: the name of the one trusted
  Mac that is online or has a folder resuming, where there is exactly one,
  `RotorFS` while none is, else `<n> Macs` (for example `2 Macs`). A Mac
  reconnecting over the network after its last cable went out is offline by
  the cable scan until the new session is up, and keeps its name meanwhile.
- Two dials, `Read` and `Write`, in a 192 pt column beside the chart, wide
  enough for a title and its line swatch on one line, to which the titles are
  held: three
  quarters of a ring filled to the live rate on the chart's own scale, the rate
  inside in `rate`'s two decimals with its unit under it, and the direction
  and `of <scale>` beside it. The dials and the chart read one `sharedScale`,
  so a dial and the newest sample of its line are one reading.
- The chart, 212 pt with its time labels, taking the rest of the card's width.
  The scale is written on the trailing axis at round ticks — quarters of a 1
  or a 2 and fifths of a 5, as `0`, `2.5 GB/s`, `5 GB/s` — and the time ticks
  step in round units, at most six to a window: 15 s for one minute, 10 min for
  sixty. The oldest label starts at the plot's leading edge and `now` ends at
  its trailing one. Each line has a wash under it. With the pointer over the
  plot a rule marks the nearest drawn sample and a readout gives its age and
  both rates, on the side of the rule with more room. A click pins the readout
  to that sample: it stays when the pointer leaves, rides its sample as the
  chart scrolls, and wears a small pin beside the age. Another click or Escape
  lets it go, and so does its sample leaving the range. There is no pause:
  the dials, totals and sessions stay live, and a paused chart beside them
  would be a second clock on one page. The chart takes keyboard focus too:
  Left and Right move the readout from sample to sample, starting at the
  newest (a pinned readout moves and stays pinned), Space or Return pins the
  sample they chose or lets a pin go, and Escape clears it, so neither the
  readout nor the pin needs a pointer. VoiceOver hears the shown sample at the
  head of the chart's value — `Showing 12 s ago, read …, write …` or `Pinned …`
  — and a pin or release from the keyboard is announced. The
  dials' titles and the readout's rows carry a short line swatch, solid for
  read and dashed for write, as the key to which line is which without the
  color; the sparklines draw write dashed as well. VoiceOver's chart
  descriptor has a summary — the chart's type, its range and its scale — and
  reads each sample's age as the readout writes it. The chart takes the
  height, and the cards under it run past the window's edge; the page scrolls
  to them.
- The `Time Range` menu is in the page's toolbar before `Share Folder…`. Its
  label is the `clock` glyph and the selected range, as Share Folder… is its
  `plus` and its title, since a range alone in the toolbar does not say what
  it is the range of. Options are `1 minute` (default), `5 minutes`,
  `10 minutes`, `30 minutes`, and `1 hour`. The selection is scene state,
  saved as `monitoring-range-seconds`. Choosing a range refreshes the Agent projection;
  while it arrives the page says `Loading history…`, without old-range totals.
- The chart, time axis, byte totals, peak, and each Mac's history and byte totals
  all use the selected rolling range. Dials, per-Mac speeds, the shared row,
  and sessions remain live. The Map keeps one minute.
- `Read <bytes> · Written <bytes> in the last minute` (`the last <n> minutes`,
  `the last hour`) and `Peak <rate>`.
  Peak is the highest measured one-second read or write rate in the range.
  Long charts show maxima in time bins, at most 241 points per series; the
  footer explains sampled peaks. Reduction never changes totals or the peak.
- Totals include only complete measured intervals whose start is at or after
  the range boundary. No partial interval is prorated. Missing history remains
  empty, including the period before the Agent started; there is no disk log.
  Epochs and telemetry gaps break the line even after display reduction.

**The second card** is `BY MAC`, the parts: a row per Mac, the folders no one
Mac owns, and the sentence that ties them to the total above,
`Traffic that no single Mac owns counts only in the total above.`, which closes
the card under the rows it explains.

- `BY MAC`, then one row per Mac the model attributes bytes to: the Mac's
  picture and name, its route — or `Not connected`, where the model still holds a
  counter for a Mac no current route reaches — its selected range against its
  own peak, its two current rates, and what it moved in the window as
  `Read <bytes>` over `Written <bytes>`, one total to a line so two large
  totals never cut each other short, summed over that Mac's own points by
  the Agent projection before display reduction. The
  rows print the compact rate the link and the menu bar print and the dials
  above them print `rate`'s two decimals; both are
  `RotorFSPerformanceUnits`, and each form belongs to the surface it is drawn
  from. Each row passes its own sparkline identifier, since two elements cannot
  answer to one.
- `SHARED BY TWO OR MORE MACS`, and one row, drawn only while a share is
  serving two or more Macs: the folder tile, the folders' names, and
  `Serving <n> Macs`, with the one current rate the model keeps for everything
  no Mac owns. No sparkline and no byte totals, because `unattributedRate` is
  a current rate and the model keeps no minute for the remainder; one row for
  all of them and not a row each, because the model keeps one such rate and
  not one per share, so a row per folder would have to invent a split.

**The page promises no sum.** The aggregate is the link's and the rows are what
each Mac owns; what no Mac owns is in the aggregate alone — a folder of this
Mac's that two or more Macs have open at once, and the bytes every recorded
checkpoint closes, which stay in the selected range after the share that moved them is
down to one Mac. The attribution rule is [Link telemetry](#link-telemetry)'s own and is
stated there rather than restated here. The shared row draws the current part
of that remainder, and the rest of it has already aged out of a rate, which is
why the selected-range totals above the rows can exceed them.

**The third card** is `SESSIONS`: what this Mac's folders are serving right
now, in four columns — `Folder`, `Mac`, `Access`, `Transport` — and nothing
else, because that is everything a session carries. There is no start time and
no per-session byte count. It is a system `Table`: rows select, every column
sorts and resizes, and Command-C or the context menu's `Copy` copies the
selected rows, each as its four cells separated by tabs. It opens sorted by
folder, and it is as tall as its rows, so the page's own scroll is the only
vertical one; a column widened past the card scrolls the table sideways. A
session whose Mac no live trust record claims is dropped rather than named from
a guess.

`RotorFSSessionsTable` chooses between the rows and three state lines, in this
order:

- No share is listed at all: `This Mac shares no folders yet.` where the
  records have been read and hold none, and `Loading…` or
  `Shared folders unavailable.` where that inventory is loading or unreadable
  — the rule the card and the menu already read, so an inventory that could
  not be described is never called "no sessions".
- Session truth itself is not current: the store's own sentence for the failure
  where it has one, and `Sessions unavailable.` where a share is merely stale
  with nothing to say. The test is
  `RotorFSSharePresentation.hasCurrentRuntimeSessionTruth` and not
  `reportsCurrentSessions`: a stopped share serves nothing and so has no
  sessions to describe, which is not an outage and must not turn the table
  into one. The `SHARED BY TWO OR MORE MACS` row reads
  `reportsCurrentSessions` share by share, so a share carried forward through
  a failed refresh contributes no row and no count — but a share that is
  current and serving two Macs still draws that row while another share's
  failure holds the table on its state line.
- Every share's sessions are current and none is open:
  `Nothing is being read right now.`

Footer: `The Macs using this Mac’s shared folders right now.`, under the table
only: over the line that stands in for it, it would describe rows that are not
there.

The three cards want more than the window's 640 pt of content, so the page
scrolls: the chart takes the height, and the cards under it are what the reader
scrolls to.

## Menu bar

`MenuBarExtra` in `.window` style, 340 pt wide, height bounded by the visible
screen. The inventory scrolls once it outgrows what is left after the actions
and the footer, which are measured rather than assumed. Nothing here is capped
or summarized: every Mac and every folder the Map shows is in the menu too.

Order:

1. **A notice, only when the service is not ready.** One line with an orange
   triangle, or a blue circle while RotorFS is still checking or finishing an
   update: `Checking the RotorFS service.`, the update's RFS-375 sentence, or
   what the service reports of itself. A
   folder or share that failed badges the menu bar glyph but raises no notice:
   its row says it, once, in RotorFS's words rather than the Agent's. Saved
   data RotorFS cannot read puts `Reset RotorFS…` under the notice, the
   button its sentence names; it opens the window, where the reset asks.
2. **A Mac asking to trust this one**, leading the inventory: the badge's own
   shield on a tile the size a Mac's glyph wears, then three lines — the Mac's
   name, `Wants to trust this Mac`, and `Pairing code 7K2 · F9Q` — and
   `Trust…`. The Mac it names keeps its own block below, in the order status
   lists the Macs. The name leads the row as every Mac's name in this menu
   does, and truncates in the middle as they do, where a name's own ends are
   what tell two Macs apart; what is being asked keeps a line of its own, in
   the words that Mac's own card carries, so a name that does not fit cannot
   take the width from them. Said as one sentence beside the button, neither
   would fit in full, and the state is what would be cut. The whole
   sentence is still what a reader who hears the row is given, as the row's own
   label. The decision sheet is the window's, so the button opens the window
   first and then asks the store for the sheet, and it is disabled by the
   window's own modal reason as `Connect…` is — except over its own sheet,
   where the press only brings the Map forward onto the question it is already
   asking. The line stays until the request is answered or expires — see
   [Request](#request) — and it is what carries one the sheet did not put in
   front of anybody: a request the window was closed on, one that arrived while
   the App was quit, and one whose Map macOS did not bring to the front.
3. **One block per Mac.** A trusted Mac leads with its glyph, name, and one
   line: the route while it is online, with the live rate appended when there
   is one — `Thunderbolt · ↓ 5.63 GB/s · ↑ 118 MB/s` — and what the card says
   of an offline Mac otherwise. Then the caption `Folders from <Mac>` and that
   Mac's folder rows. A Mac with no folders draws
   `<Mac> shares no folders yet.` or `No folders known yet.`, by the same rule
   the card uses. A row whose Connect was refused for a setup reason carries the
   same `Open System Settings…` the card's row does, and from here it opens the
   window first. The remedy opens the File System Extensions pane directly. If
   macOS declines, it opens Login Items instead and writes the rest of the
   instruction onto This Mac's checklist item, which the menu does not draw
   and the window does.
4. **A Mac found on the cable** is one row: glyph, name,
   `Found on Thunderbolt`, and `Connect…`. The Trust sheet is the window's, so
   the button opens the window first and then begins pairing. A trust in
   progress is one faded row with its state line, ending in the mark its
   record state wears — the table under **A trust in progress** — while the
   Agent confirms or removes it; a `prepared` row this Mac started and nobody
   is waiting on ends in the same `Connect…` the card puts on its last line,
   disabled off the cable with the card's reason, while the two halves of a
   confirmation end in the shield: the question this Mac owes leads the menu on
   its own line above, and the Mac waiting for the other person's answer has no
   verb of its own. Either can still carry folder rows, since a revoked trust's
   saved connections attach to the card that names the same Mac.
5. **With no Mac at all**, one line:
   `No other Mac yet. Plug one in with Thunderbolt.`, or the trust inventory's
   own placeholder when it could not be read.
6. **`Sharing from this Mac`** and this Mac's share rows, or the placeholder
   line: `Loading…`, `Shared folders unavailable.`, or `No folders shared yet.`
7. **`Share Folder…`** and **`Open RotorFS…`**, each a full-width row. Share
   Folder… opens the window before it asks, because the Agent's folder dialog
   takes activation and activating afterwards would cancel the yield.
8. **Footer**: `Settings…` at the left (Cmd-,) and `Quit RotorFS` (Cmd-Q) at the right,
   whose tooltip is `Background sharing stays on`. `Settings…` asks for the
   Settings scene and then activates RotorFS — the order `Open RotorFS…` uses —
   rather than being a `SettingsLink`: that link opens nothing from a menu bar
   extra while the app is not active, and a menu bar extra with the Map closed
   — after a login launch, never — is exactly that. The panel closes because
   the app comes to the foreground, which is how `Open RotorFS…` and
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
| `shield.lefthalf.filled` | a Mac is asking to trust this one |

In that order. The canvas holds one badge, and the service comes first: a Mac
whose RotorFS needs attention cannot act on a trust either. A ready service
with nothing waiting carries no badge, and neither does Checking or an update
RotorFS is finishing. The badge
sits on a punched-out disc, so a ring of bare canvas separates it from the
glyph both tint the same color. The shield is the half-filled one, this app's
own mark for a prepared epoch: nothing is trusted yet, and a checkmark would
say it was. A request's badge is spent by `Trust` or `Don’t Trust`, and by the
request expiring or being withdrawn — the Map opening onto the decision sheet
does not spend it, since nobody has compared a code yet. The item's
accessibility label is `RotorFS, <health>`, with
`, 1 Mac wants to trust this Mac` — or `, <n> Macs want to trust this Mac` —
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
  the app is regular — Dock icon and main menu — exactly while one of its own
  windows is on screen, and returns to the menu bar alone when the last one
  closes, minimizes, or is hidden. Hide (Cmd-H) takes the
  Dock icon with the windows; unhiding brings both back. Only the RotorFS
  window and Settings count; the menu bar's own panels do not.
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
- **Cmd-N** is `Share Folder…`, added after New in the main menu. It opens the
  window first, for the same reason the menu bar's copy does, and is disabled
  by the same predicate.
- **Cmd-Q** is `Quit RotorFS`, replacing the standard termination item, and the
  menu bar's `Quit RotorFS` carries the same shortcut.
- **The Help menu has no RotorFS Help item.** There is no help book, and the
  default item would only say help is unavailable.
- **There is no Refresh command.** The store calls the Agent's `reload()`
  every five seconds, which reconciles the inventory before answering, and a
  Finder eject or mount makes it read `status()` within one round trip through
  an `NSWorkspace` observer, coalesced to 300 ms; the two are distinct XPC
  operations.
- A copy of RotorFS opened from anywhere but `/Applications` refuses to start,
  with a modal alert: `RotorFS Isn’t in Applications`.

## Notifications

Notifications are the Agent's: it posts them, and reads the shared
`notificationsEnabled` preference first. A notification withheld by that
preference completes as a success that posts nothing. Each kind has its own
category, so a banner shown with previews hidden says what it is — `Trust
request` or `Connection interrupted` — rather than `Notification`.

Nothing asks macOS for authorization at launch. The user consents first —
pressing `Turn On…` on This Mac's card or under the `Show notifications`
switch in Settings, or turning that switch on — and that press asks the Agent to request
it, and only while the authorization is still `notDetermined`. Until someone
opts in, no banner is posted; every event still reaches the row that owns it,
This Mac's card and the menu bar badge, which is where an interruption or an
arriving trust request is said whether or not a notification was delivered.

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

There is one trust banner, and it announces a question rather than a fact: a
Mac is asking to trust this one. Nothing is announced when an epoch becomes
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
that stops awaiting the answer here — trusted, refused, withdrawn from under
the reader, or swept by the expiry — takes its banner out of Notification
Center with it, delivered and pending alike, rather than leaving a Mac asking
for trust that nothing is asking for any more. The responder reports each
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
| A Mac asks to trust this one | `<Mac> Wants to Trust This Mac` | `Pairing code 7K2 · F9Q`, absent when this Mac's fingerprint is unavailable | `Open RotorFS to compare the code and decide.` |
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
| One, its trust gone | `RotorFS restarted and the volume is still mounted. Eject it in Finder; trusting <Mac> again makes its folders available.` |
| Several | `RotorFS restarted and the volumes are still mounted. Eject them in Finder, then connect again.` |
| Several, a trust among them gone | `RotorFS restarted and the volumes are still mounted. Eject them in Finder.` |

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

A banner is written where the event lands and never rewritten, so a trust
removed a minute later leaves the sentence that was true when it was posted.
The other order is a banner's to say: a revocation that ended the session it
interrupted leaves an epoch the Agent refuses every press on, Connect and
Reconnect alike, so the banner names none of them. The volume is still the
reader's to eject, and what follows the eject is the trust, named with the Mac
whose card carries the press that restores it — the same sentence the row
reads:

| What RotorFS proved of the volume | Body while the trust is gone |
| --- | --- |
| The volume is gone | `The volume is no longer mounted. Trusting <Mac> again makes its folders available.` |
| The volume is still mounted | `The connection ended and the volume is still mounted. Eject it in Finder; trusting <Mac> again makes its folders available.` |

A volume the Agent could still resume takes that sentence too: the readiness a
banner carries is the durable half of the answer alone — whether a session
directory was kept — and it cannot see a revocation. The one outcome that names
no press keeps its body in either trust: a cleanup RotorFS could not prove sends
the reader to the row, which carries the whole answer. A trust status RotorFS
could not read is not a trust that was removed.

None of them says RotorFS unmounted anything: the body reports only what
RotorFS proved of the volume. The event carries only identifiers, so the Agent
reads the folder and Mac names off the saved connection where the event lands,
and every interruption banner's subtitle shows them as `“<folder>” from <Mac>`.
The one exception is the restart banner for several volumes, whose subtitle
counts them (`<n> folders`). The body names the Mac only where the other Mac
ended the session, or where the trust is the way back and its card is where
the reader has to go. The row carries the whole answer, and keeps its warning
whether or not a notification was delivered.

The Settings toggle controls all of them — trust banners and interruption
banners alike.

macOS is the other gate, and the Agent is the bundle it authorizes — which is
why the request goes through the Agent rather than the app. The Agent asks the
notification center before every publication and reports that answer in the
service status, so Settings can say when the system, and not the toggle, is
what stops the banners, and This Mac's card can tell an unasked system from an
answered one. A request records the fresh answer before it replies, so the
reply the app applies already carries it.

## Settings

Settings is a `TabView` of two panes — **General**, the switches, and
**Status**, this Mac's setup — each a grouped `Form` 480 pt wide with no inner
page title. In a `Settings` scene that `TabView` resolves to the preference
toolbar macOS gives its own settings windows: the two panes are toolbar items,
labeled and drawn with `gearshape` and `checklist`, and the window is titled
after the pane in front — `General`, then `Status` — rather than after the app.
Settings reopens on the pane it was last left on, saved as
`RotorFSSettingsPane`.

### General

The view is store-free and renders on its own; it takes one fact it cannot
know, what macOS has answered about notifications, and the view that joins the
two panes reads that from the store's snapshot.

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
  label stays alive while it is out, so the window a launch or a trust request
  asks for still opens.
- **Show notifications**, footer
  `When another Mac asks to trust this one or a connection is interrupted.` The switch is
  the preference the Agent reads, and it is on until somebody turns it off — so
  on a fresh install turning it on is not a press anyone makes, and a switch
  that only asked when it was turned on would never reach macOS at all.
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
- **Reconnect folders automatically**, on by default, footer
  `When a connection ends and the folder is still in Finder, RotorFS tries to reconnect it: within seconds, then less often for an hour, and again whenever a cable or network comes back. With this off, folders wait for you to click Reconnect. Changes apply from the next attempt.`
  The switch is the preference the Agent reads at every attempt, described in
  [Automatic reconnect](SECURITY.md#automatic-reconnect). It sits
  outside Advanced because it decides how an interruption reads, not how fast
  a folder is. Its footer says when RotorFS tries and what turning it off
  leaves, which is the press.
- **Upgrade connections automatically**, on by default, footer
  `When a faster way to reach a Mac comes up, such as a Thunderbolt cable, a second cable or Ethernet instead of Wi-Fi, RotorFS upgrades the connection to each folder from that Mac. Apps using a folder pause for a few seconds while RotorFS upgrades its connection. With this off, click Use Faster Link on the folder instead.`
  The switch is the preference the Agent reads before every look and again
  before it upgrades a folder's connection. It is a switch of its own, not part
  of the reconnect one, because it has a cost of its own: apps using a folder
  wait while RotorFS upgrades its connection, which nothing has asked for. Its
  footer names the links, that cost, and the press it leaves.
- While macOS has denied RotorFS notifications, the footer is replaced instead
  by `Notifications are turned off for RotorFS in System Settings.` and an
  `Open System Settings…` button that opens the Notifications pane. The
  switch itself does not move: it is the user's own preference, and it
  applies again the moment the denial is lifted. The Agent posts the
  notifications, so the system authorizes its bundle and not the app's;
  the app learns the denial from `notificationAuthorization` in the
  service status and knows nothing about it until a reply carries one.
- Below them, the **Advanced** section holds five switches, each on by
  default: `Use multiple Thunderbolt links`, in
  [Multiple Thunderbolt links](#multiple-thunderbolt-links);
  `Use extra processor cores for shared folders`, in
  [Extra processor cores for shared folders](#extra-processor-cores-for-shared-folders);
  `Use an extra processor core for small reads`, in
  [Extra processor core for small reads](#extra-processor-core-for-small-reads);
  `Recheck missing items from other Macs`, in
  [New items from other Macs](#new-items-from-other-macs);
  and `Watch for items other Macs remove`, in
  [Items other Macs remove](#items-other-macs-remove).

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
`Show notifications` switch — `Turn On…`, the same store call — one tab away
in the same window.

Settings is one of the app's own windows, so opening it brings the Dock icon
with it, wherever it was opened from: the menu bar's `Settings…` asks for the
scene and then activates RotorFS. That the window is one of the app's own is
read from the tag the scene's root view puts on it, since its title is the
name of the pane in front and no API documents the identifier SwiftUI gives
it.

## Copy table

Every user-facing sentence cited above, quoted from the source.

### The sidebar

| Where | Copy |
| --- | --- |
| Rows | `Map`, `Network`, `Monitoring` |
| Window title | the selected row's own word: `Map`, `Network`, `Monitoring` |
| Scene name, in the Window menu | `RotorFS` |

### Map

| Where | Copy | Code |
| --- | --- | --- |
| Footer, first run | `RotorFS runs in the menu bar. Close this window and it keeps working.` |  |
| Footer, once a Mac has a card | `Plug a Mac in with Thunderbolt and it appears here.` |  |
| Toolbar, on every page | `Share Folder…` |  |
| Toolbar, disabled without an identity | `Share Folder needs this Mac's identity first.` | RFS-102 |

### This Mac

| Where | Copy | Code |
| --- | --- | --- |
| Subtitle, and the fallback name | `This Mac` |  |
| Headline | `Ready`, `One step left`, `Setup`, `Updating`, `Needs attention` | RFS-145 |
| Caption | `SETUP`, `SHARING` |  |
| Items | `Background sharing`, `Finder integration`, `Identity` |  |
| Background sharing details | `Allowed in Login Items`, `Not allowed yet`, `Checking…` | RFS-147 |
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
| Banner, identity | `Other Macs can trust this Mac once its identity exists.` |  |
| SHARING list, confirmed empty | `Folders you share appear here.` |  |
| Notifications offer | `Turn on notifications` / `RotorFS notifies you when another Mac asks to trust this one or a connection is interrupted.` / `Turn On…` |  |

### The Mac column

| Where | Copy | Code |
| --- | --- | --- |
| Placeholder title | `Connect another Mac` |  |
| Placeholder body | `Join two Macs with a Thunderbolt cable and run RotorFS on both. The other Mac appears here on its own.` |  |
| Placeholder, still scanning | `Looking on Thunderbolt…` |  |
| Placeholder, scan refused Local Network access, whether macOS is still asking or the person declined | `RotorFS is waiting for Local Network permission.` |  |
| Placeholder title, inventory unreadable | `Other Macs unavailable.` | RFS-103 |
| Placeholder body, inventory unreadable | `Any Mac you trust is still trusted. This list returns when RotorFS can read it again.` |  |
| Card caption | `SHARED FOLDERS` |  |
| Trusted, online | `Trusted since Mar 2` |  |
| Trusted, off the cable | `Not connected`, `Last seen 9:14 AM`, `Last seen yesterday at 9:14 AM` |  |
| Pending | `Wants to trust this Mac`, `Waiting for <Mac>`, `Trust incomplete`, `Confirming trust…`, `Removing trust…`, `Trust removed`, `Trust status unavailable` | RFS-146, RFS-143 |
| Discovered | `Found on Thunderbolt · Not trusted yet`, `No longer on the cable · Not trusted yet` |  |
| Discovered body | `Connecting sets up trust with <Mac>.` |  |
| Discovered, code caption | `PAIRING CODE` |  |
| Discovered, code | `7K2 · F9Q` |  |
| Buttons | `Connect…`, and `Trust…` on the card of a Mac asking to trust this one |  |
| Pairing code line, trusted and pending | `Pairing code 7K2 · F9Q` |  |
| Footer, off the cable with folders | `Connect tries the cable first, then the network.` |  |
| Footer, folders listed | `Eject a folder in Finder to disconnect it.` |  |
| Footer, catalog read, none served | `<Mac> shares no folders yet.` |  |
| Footer, catalog never read | `No folders known yet.` |  |
| Connect… refused, Mac away | `Plug the Macs together to finish setting up trust.` | RFS-104 |
| Connect… refused, stale scan | `Thunderbolt scan results are stale. Wait for RotorFS to scan again.` | RFS-105 |
| Connect… refused, service away | `RotorFS's background service is not available. Trust needs it.` | RFS-106 |
| Connect… refused, trust records unreadable | `RotorFS cannot read this Mac's trusted Macs right now. Wait for it to read them again.` | RFS-107 |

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
| Status words | drawn without a report code: codes belong to the sentences that report a problem, where Copy Report is |  |
| Folder row buttons | `Connect`, `Reconnect`, `Use Faster Link`, `Show in Finder`, `Forget Connection…` |  |
| Reconnect accessibility | label `Reconnect <name>`, hint `Opens the folder in Finder again.`, and `Reconnecting <name>` on the spinner |  |
| Use Faster Link accessibility | label `Use a faster link for <name>`, hint `Upgrades the connection to the faster link without ejecting the folder.`, and `Upgrading the connection to <name>` on the spinner |  |
| Eject statements | `Eject in Finder to disconnect`, `If the volume is still in Finder, eject it` |  |
| Cable there, folder on the network | `Thunderbolt is available.`, beside `Use Faster Link` — an offer, a quiet note with no code |  |
| Ethernet answered last and recently, folder over Wi-Fi | `Ethernet is available.`, beside `Use Faster Link` — the cable's sentence wins where both are true |  |
| The same, said of a Mac with two or more such folders | `Thunderbolt is available. Click Use Faster Link on each folder.`, `Ethernet is available. Click Use Faster Link on each folder.` — one `it` would name neither folder |  |
| The same, said of a Mac with one such folder (Network row, Mac details) | `Thunderbolt is available. Click Use Faster Link on “<folder>”.`, and the Ethernet form — on a surface about the Mac, `it` would name the link, so the folder is named |  |
| More standalone Thunderbolt links reach the Mac than the folder reads over | `More Thunderbolt links are available.`, beside `Use Faster Link`; of a Mac with one such folder `More Thunderbolt links are available. Click Use Faster Link on “<folder>”.`; with two or more `More Thunderbolt links are available. Click Use Faster Link on each folder.` — the faster link's shape, a quiet note, no code |  |
| The same, the volume mounted to read over one link | `More Thunderbolt links are available. Eject it in Finder, then connect again to use them.`, with no button; of a Mac `More Thunderbolt links are available. Eject “<folder>” in Finder, then connect it again to use them.` and `More Thunderbolt links are available. Eject each folder in Finder, then connect it again to use them.` |  |
| Use Faster Link refused | the Agent's own sentence on the connected row, kept while the offer stands — the volume kept its session, the connection is not running, already being upgraded or paused, a volume the Agent could not resume, a trust that is not active, a session that ended before it handed the volume over | RFS-427, RFS-428, RFS-429, RFS-430, RFS-431, RFS-432, RFS-433 |
| Interrupted, the exact volume still there and resumable | `Disconnected unexpectedly. Reconnect to use it again.` | RFS-112 |
| The same, while RotorFS is trying to reconnect it on its own — the switch on and its attempts within their hour | `Disconnected unexpectedly. RotorFS keeps trying to reconnect it.`, under `Reconnecting…` and the spinner; `Reconnect Now` in the row's menu tries now | RFS-166 |
| Interrupted, the exact volume still there and no Agent can resume it | `Disconnected unexpectedly. Eject it in Finder, then connect again.` | RFS-113 |
| Interrupted, the volume gone | `Disconnected unexpectedly. Connect to open it again.` | RFS-114 |
| Interrupted, the volume unproved | `Disconnected unexpectedly. If it is still in Finder, eject it, then connect again.` | RFS-115 |
| RotorFS restarted, the exact volume still there | `RotorFS restarted. Eject it in Finder, then connect again.` | RFS-162 |
| RotorFS restarted, the volume gone after the eject | `RotorFS restarted while this folder was open.` | RFS-163 |
| Interrupted, the trust removed | `Disconnected unexpectedly. Eject it in Finder; trusting <Mac> again makes its folders available.`, with `If it is still in Finder, eject it;` in place of the eject for an unproved volume, and the trust clause alone for a volume that is gone | RFS-148 |
| Interruption warning, the exact volume still there and resumable | `RotorFS Connection Needs Attention. The connection ended and “<name>” is still mounted. Reconnect to use it again: the volume stays in Finder, and ejecting it there is still how you disconnect.` | RFS-301 |
| The same, while RotorFS is trying to reconnect it on its own | `RotorFS Connection Was Interrupted. The connection ended and “<name>” is still mounted. RotorFS keeps trying to reconnect it: the volume stays in Finder, and ejecting it there is still how you disconnect.` | RFS-167 |
| Interruption warning, the exact volume still there and unresumable | `RotorFS Connection Needs Attention. The connection ended and “<name>” is still mounted. Eject it in Finder, then connect again.` | RFS-302 |
| Restart warning, the exact volume still there | `RotorFS Connection Needs Attention. RotorFS restarted and “<name>” is still mounted. Eject it in Finder, then connect again.` | RFS-164 |
| Restart warning, the volume gone after the eject | `RotorFS Connection Was Interrupted. RotorFS restarted while “<name>” was open. Connect will choose its route again.` | RFS-165 |
| Reconnect refused | the Agent's own sentence — trust removed, the volume ejected meanwhile, a press answering a stale interruption, a previous session still ending; a volume no Agent can resume is withheld from the row rather than refused at the press | RFS-402, RFS-410, RFS-416, RFS-423 |
| Reconnect that failed while resuming | the session's own sentence — the exact mount gone, the mounted folder never asking — with `Review the folder's status, then reconnect.` | RFS-417, RFS-418, RFS-419, RFS-420 |
| Reconnect still starting after the observation window | `Reconnecting…` continues until the Agent reports its result; no timeout alarm |  |
| Reconnect with no ready or starting status at the observation limit | `RotorFS started the reconnect but did not report the folder ready in time.` / `Review the folder's status before reconnecting. The volume stays in Finder.` | RFS-116 |
| Connect with no ready or starting status at the observation limit | `RotorFS saved the connection but did not report the folder ready in time.` / `Review the folder's status before connecting again.` | RFS-117 |
| Connect or Reconnect stopped before ready | the Agent's detail, or `The connection stopped before the folder was ready.` / `Review the folder's status before connecting again.` | RFS-118 |
| Connect or Reconnect whose session found the connection held — a previous session still ending | `The previous session for “<name>” is still ending. Wait a moment, then reconnect.` — the Agent's answer; the session mounted nothing, so nothing new is recorded, published or fenced, and a Reconnect keeps its interruption | RFS-423 |
| Connect, the Mac unreachable | `<Mac> isn’t reachable on the cable or the network.` / `Check that <Mac> is awake and on this network, or plug the Macs together, then connect again.` — no button | RFS-119 |
| Folder row menu | `Show in Finder`, `Reconnect Now`, `Dismiss Interruption Warning`, `Dismiss Failure Warning`, `Dismiss Error`, `Copy Path`, `Copy Connection ID`, `Copy Trust ID`, `Copy Report <RFS code>`, `Forget Connection…` |  |
| Row menu button label | `Actions for <name>` |  |
| Dropped from the catalog | `No longer shared by <Mac>.` | RFS-120 |
| Connect refused, the Mac stopped sharing it | `<Mac> no longer shares this folder.` / `Ask <Mac> to share the folder again, or forget this saved connection.` | RFS-121 |
| Connect refused, the catalog lists the folder as not served | the reason the other Mac's catalog gives, word for word, as the attention line and not again as the note: `The other Mac isn't sharing it.` for a folder it turned off, otherwise one of the reasons under `Unavailable` above. A saved connection's failed session says the same sentence. It lasts until the next press, its dismissal, or a newer catalog that no longer gives that reason |  |
| The same folder, listed as shared again | `The folder is available again. Connect to use it.` — a quiet note in the refusal's place, with `Connect`, until the next press or the refusal's dismissal (`Dismiss Error`, or `Dismiss Failure Warning` for a saved connection), and only while the catalog serves the folder |  |
| Interrupted and resumable, the catalog lists it as available again | `The folder is available again. Reconnect to use it.` — a quiet note, with `Reconnect`; an earlier refusal reads `Last reconnect attempt: <sentence>`; while RotorFS is still reconnecting it on its own, the row reads `Reconnecting…` instead |  |
| Connect without Finder integration | `RotorFS Finder integration is not enabled.` / `Open System Settings, enable RotorFS in File System Extensions, then retry.` / button `Open System Settings…` | RFS-122 |
| Share row menu | `Show in Finder`, `Change Access…`, `Dismiss Error`, `Copy Path`, `Copy Share ID`, `Copy Report`, `Remove Share…` |  |
| Switch help | `Share <name>`, `Stop sharing <name>`; while the service is away, `Sharing is unavailable until RotorFS’s background service is ready.` A modal reason from the window (the sheet or alert it is presenting) is shown instead of any of these while it applies |  |

### The link

| Where | Copy |
| --- | --- |
| Label | `Thunderbolt`, `Ethernet`, `Wi-Fi`, or `Network` — the card's own route wherever a trusted Mac is named, live or idle, and on a live segment; `Network` only where nothing named the link, including a Mac online only by reading a folder this Mac shares when its accepted connection names no link; the samples' transport while the single link carries more than one, or while it carries samples and the card names no route; `Thunderbolt` for the states about the cable itself; `Thunderbolt · <n> links` where that label names the cable and the scan has the Mac on `<n>` links now |
| Nothing on the cable, nothing ever trusted | `No Mac on the cable yet` |
| Nothing on the cable, a Mac trusted before | `No Mac on the cable` |
| A segment whose Mac is not on the cable | `Not connected` |
| A Mac on the cable, untrusted | `Cable connected` |
| Trusted | `No folders open`, `1 folder open`, `<n> folders open`, `1 folder to eject`, `<n> folders to eject` |
| Live | `Last 60 seconds` |

### Network

| Where | Copy | Code |
| --- | --- | --- |
| Section headers | `Thunderbolt`, `Ethernet`, `Wi-Fi`, `Network`, `Not connected` |  |
| Row, online | `1 folder open · Trusted since Mar 2`, `2 folders open · 1 over Wi-Fi · Trusted since Mar 6` |  |
| Folders open | `No folders open`, `1 folder open`, `<n> folders open`, `1 folder to eject`, `<n> folders to eject` — the link's own forms, from the route |  |
| Folders on a lesser link | `1 over Wi-Fi`, `1 over Ethernet · 1 over Wi-Fi` |  |
| Row, off the cable | `Last seen yesterday at 6:12 PM · Trusted since Feb 24` |  |
| Faster link available | the sentences listed under Rows above, singular for one such folder and plural for two or more |  |
| Info button | label `Details for <Mac>` |  |
| Footer | `Eject a folder in Finder to disconnect it.` |  |
| No trusted Mac, the trust records read | `No other Mac yet. Plug one in with Thunderbolt.` |  |
| No trusted Mac, those records loading or unreadable | `Loading…`, `Other Macs unavailable.` | RFS-103 |

### Sheets

| Where | Copy | Code |
| --- | --- | --- |
| Trust title | `Trust <Mac>?` |  |
| Trust message | `<This Mac> and <Mac> will trust each other.` |  |
| Code instruction | `<Mac> shows the same code while this sheet is open. Trust it only if the codes match.` |  |
| Consequence | `Both Macs can open each other’s shared folders, now and later. Each folder keeps its own Read only or Read & write setting.` — withheld while the sheet presents a failure, back as soon as it clears |  |
| No identity yet | `RotorFS is still creating this Mac's identity. The code appears as soon as it exists.` | RFS-123 |
| Identity a code cannot use | `This Mac's identity is not in a form a pairing code can be derived from. Cancel and check Identity on This Mac.` | RFS-124 |
| Mac gone | `<Mac> is no longer on the cable.` | RFS-125 |
| Trust refused, a volume from the previous trust | `“<Folder>” is still mounted from the previous trust.` / `Eject it in Finder, then trust again.` | RFS-126 |
| Trust failed, the Thunderbolt check failed | the check's own sentence / `Try again. If it keeps failing, check the Thunderbolt cable between the two Macs.` | RFS-312, RFS-314, RFS-315 |
| Trust failed, the Thunderbolt check could not run | the check's own sentence / `Try again in a few minutes. If it still fails, turn RotorFS off and on in System Settings → General → Login Items & Extensions.` | RFS-311, RFS-313 |
| Trust sheet, more than one link | `Pairing over Thunderbolt 4.` |  |
| Trust refused, the link the sheet named has gone | `The link this sheet named is no longer one this Mac can pair over.` / `Try again. The next attempt pairs over the link this Mac has to that Mac now.` | RFS-127 |
| Trust refused, a second link appeared under a sheet with no line | `A second link to this Mac appeared while the sheet was open.` / `Try again. The sheet then says which link the pairing runs over.` | RFS-128 |
| Waiting for the other Mac | `Waiting for <Mac> to confirm. Compare the codes.` |  |
| The other Mac refused | `<Mac> did not trust this Mac.` / `Ask the person at <Mac> and try again.` | RFS-129 |
| Nobody answered in time | `<Mac> did not confirm in time.` / `Ask the person at <Mac> and try again.` | RFS-130 |
| Trust buttons and states | `Fingerprints`, `Trusting…`, `Cancel`, `Trust`, `Try Again` |  |
| Request title | `Trust <Mac>?` |  |
| Request instruction | `<Mac> shows the same code. Trust it only if the codes match.` |  |
| Request consequence | the Trust sheet's, unchanged — the one string is written for both; a refusal under it withholds `Trust`, not the sentence |  |
| Request refused, a volume from the previous trust | the Trust sheet's pair, unchanged: `“<Folder>” is still mounted from the previous trust.` / `Eject it in Finder, then trust again.`, with `Trust` withheld until a status shows the volume gone | RFS-126 |
| Request buttons | `Fingerprints`, `Don’t Trust` (red), `Not Now`, `Trust` |  |
| Fingerprint column titles | `<Mac>`, `This Mac` |  |
| Fingerprint copy command | `Copy Fingerprint` alone, `Copy <column> Fingerprint` where two columns sit together |  |
| Share sheet title | `Share a Folder` |  |
| Share sheet rows | `Folder`, `Access`, `Choose…`, `Choosing…`, `Preparing…`, `No folder chosen` |  |
| Access segments | `Read Only`, `Read & Write` — control labels, in title style |  |
| Read only footnote | `Trusted Macs can open files in this folder but can’t change them.` |  |
| Read & write footnote | `Trusted Macs can change and delete files in this folder. You can switch to Read only at any time.` |  |
| Share sheet buttons | `Cancel`, `Share`, `Try Again` |  |
| Share sheet, creating the share | `Sharing…` |  |

### Alerts

| Where | Copy | Code |
| --- | --- | --- |
| Remove Trust | `Remove Trust for “<Mac>”?` / `Every folder open between the Macs closes, and neither Mac can open the other’s folders until they trust each other again.` / `Remove Trust` |  |
| Remove Trust, a saved connection to that Mac | the same message, then `RotorFS also forgets the saved connections to this Mac’s folders.` |  |
| Remove Trust, a volume mounted | the same two sentences, then `A folder still in Finder stays, with its saved connection, until you eject it.` |  |
| Change Access | `Change “<share>” to Read only?` or `Change “<share>” to Read & write?` / `The new access applies to every trusted Mac. RotorFS will briefly stop only “<share>” and disconnect every Mac using it. Other shared folders stay connected.` / `Change to Read Only` or `Change to Read & Write` |  |
| Remove Share | `Remove Share?` / `RotorFS will stop sharing “<share>” and remove only this saved share. The folder, its files, and the trust between the Macs remain unchanged.` / `Remove Share` |  |
| Forget Connection | `Forget Connection?` / `RotorFS will remove only this saved connection. The trust between the Macs and the remote files remain unchanged.` / `Forget Connection` |  |
| Forget, still mounted | `Eject “<share>” First` / `“<share>” is still mounted. Eject it in Finder, then forget the connection. The trust between the Macs and the remote files remain unchanged.` / `OK`, `Copy Report` | RFS-300 |
| Window already asking | `Finish what the RotorFS window is asking first.` | RFS-131 |
| Trust sheet open | `Finish or cancel the open Trust sheet first.` | RFS-132 |
| Confirmed verb running | `Wait for the change RotorFS is making to finish.` | RFS-133 |

### Popovers

| Where | Copy | Code |
| --- | --- | --- |
| Mac details rows | `Pairing code`, `Folders open`, `This Mac` |  |
| Mac details, cable there and unused | `Thunderbolt is available. Click Use Faster Link on “<folder>”.`, or the plural form |  |
| Mac details, Ethernet there and unused | `Ethernet is available. Click Use Faster Link on “<folder>”.`, or the plural form |  |
| Mac details, more Thunderbolt links than a folder reads over | `More Thunderbolt links are available. Click Use Faster Link on “<folder>”.`, or the plural form; for a volume mounted to read over one link, `More Thunderbolt links are available. Eject “<folder>” in Finder, then connect it again to use them.`, or its plural |  |
| Mac details header, a Mac that is away | `Trusted since Mar 2, 2026 · Last seen 9:14 AM`, or `· Not connected` when no last-seen time is known |  |
| Mac details buttons | `Copy Pairing Code`, `Copy Trust ID`, `Remove Trust…` |  |
| View menu | `Map` ⌘1, `Network` ⌘2, `Monitoring` ⌘3, then `Show Sidebar` |  |

### Monitoring

| Where | Copy | Code |
| --- | --- | --- |
| Card header | `Activity`, and the link's state line: `<Mac> · Thunderbolt`, `<n> Macs · Thunderbolt + Network`, `<Mac> · Reconnecting…` or `<Mac> · Upgrading the connection…` while a folder's connection is resumed, `RotorFS · Not connected`, or the telemetry's own state |  |
| Dials | `Read`, `Write` (live), `of <scale>` |  |
| History | `Time Range`: `1 minute`, `5 minutes`, `10 minutes`, `30 minutes`, `1 hour` |  |
| Value axis | `0`, then round rates without trailing zeros: `2.5 GB/s`, `500 MB/s` |  |
| Time axis | `60 s ago`, `45 s`, `30 s`, `15 s`, `now` for one minute; whole minutes for longer ranges, the oldest with `ago`: `60 min ago` … `10 min`, `now` |  |
| Pointer readout | `<n> s ago` or `<n> min ago` (or `now`), after a pin glyph while pinned; `Read <rate>`, `Write <rate>` |  |
| Range summary | `Read <bytes> · Written <bytes> in the last minute` (`the last <n> minutes`, `the last hour`), `Peak <rate>` |  |
| Coverage | under the summary: `Totals count complete intervals. Gaps mean missing history.`; longer ranges add `Chart shows sampled peaks.` |  |
| Live meaning | `Time Range` help, in the toolbar: `Choose the range for history, totals and peak; speeds stay live`; closing the By Mac card, under its rows: `Traffic that no single Mac owns counts only in the total above.` |  |
| Loading or failed refresh | `Loading history…` / `History unavailable. Waiting for RotorFS’s background service…` |  |
| Captions | `By Mac`, `Shared by two or more Macs`, `Sessions`, drawn in capitals (every card caption is written in sentence case and drawn with `.textCase(.uppercase)`, so VoiceOver reads words rather than letters) |  |
| A Mac's row | its route — `Thunderbolt`, `Ethernet`, `Wi-Fi`, `Network`, or `Not connected` where the Mac has a live counter and no current route — and `Read <bytes>` over `Written <bytes>`, one to a line |  |
| Shared row | the folders' names, and `Serving <n> Macs` |  |
| Sessions column heads | `Folder`, `Mac`, `Access`, `Transport` |  |
| Sessions cells | `Read only` / `Read & write`, and `Thunderbolt RDMA` / `Authenticated TCP` |  |
| Sessions, every share current and none open | `Nothing is being read right now.` |  |
| Sessions, session truth not current | the store's own sentence for the failure, else `Sessions unavailable.` | RFS-142 |
| Sessions, no share to serve one | `This Mac shares no folders yet.`, with `Loading…` and `Shared folders unavailable.` where that inventory is not the truth | RFS-141 |
| Footer | `The Macs using this Mac’s shared folders right now.` |  |

### Menu bar

| Where | Copy | Code |
| --- | --- | --- |
| Captions | `Folders from <Mac>`, `Sharing from this Mac` |  |
| A Mac asking to trust this one | `<Mac>` / `Wants to trust this Mac` / `Pairing code 7K2 · F9Q`, and `<Mac> wants to trust this Mac, pairing code 7K2 · F9Q` as the row's label |  |
| Mac line | `Thunderbolt · ↓ 5.63 GB/s · ↑ 118 MB/s`, `Not connected` |  |
| Discovered line | `Found on Thunderbolt`, `No longer on the cable` |  |
| Placeholders | `Loading…`, `Shared folders unavailable.`, `No folders shared yet.`, `Other Macs unavailable.`, `No other Mac yet. Plug one in with Thunderbolt.`, `No folders known yet.`, `<Mac> shares no folders yet.` | RFS-141, RFS-103 |
| Notice while checking | `Checking the RotorFS service.` |  |
| Notice while RotorFS finishes an update | the Background sharing item's sentence | RFS-375 |
| Notice, a copy of the app an update replaced | the Background sharing item's sentence | RFS-376 |
| Notice, a configuration RotorFS can’t read | the Background sharing item's sentence, and `Reset RotorFS…` under it | RFS-367, RFS-368 |
| Actions | `Connect…`, `Trust…`, `Share Folder…`, `Open RotorFS…`, `Settings…`, `Quit RotorFS` |  |
| Quit help | `Background sharing stays on` |  |

### App shell, notifications, Settings

| Where | Copy | Code |
| --- | --- | --- |
| Wrong install location | `RotorFS Isn’t in Applications` / `Quit RotorFS, move it to <installed path>, eject the disk image, and open the installed copy.` from a disk image, `Quit RotorFS, move it to <installed path>, and open the installed copy.` (RFS-355) from anywhere else, where the path is `/Applications/RotorFS.app` in the shipping build | RFS-309 |
| Trust request notification | `<Mac> Wants to Trust This Mac` / `Pairing code 7K2 · F9Q` / `Open RotorFS to compare the code and decide.` |  |
| Interruption, unmounted | `Connection Interrupted` / `The volume is no longer mounted. Open RotorFS to connect again.` | RFS-304 |
| Interruption, still mounted | `Connection Needs Attention` / `The connection ended and the volume is still mounted. Open RotorFS to reconnect it.` | RFS-303 |
| Interruption, still mounted, RotorFS trying to reconnect it on its own | `Connection Interrupted` / `The connection ended and the volume is still mounted. RotorFS keeps trying to reconnect it.` — posted only once the first automatic attempt has failed or a minute has passed, and at once for a volume that drops again within ten minutes of coming back | RFS-377 |
| Interruption, still mounted, nothing kept to resume it | `Connection Needs Attention` / `The connection ended and the volume is still mounted. Eject it in Finder, then connect again.` | RFS-305 |
| Interruption, unproved | `Connection Needs Attention` / `The connection ended and RotorFS could not tell whether the volume is still mounted. Open RotorFS for details.` | RFS-306 |
| RotorFS restarted, one volume still mounted | `Connection Needs Attention` / `RotorFS restarted and the volume is still mounted. Eject it in Finder, then connect again.` | RFS-362 |
| RotorFS restarted, several volumes still mounted | `Connection Needs Attention` / `RotorFS restarted and the volumes are still mounted. Eject them in Finder, then connect again.` | RFS-363 |
| RotorFS restarted, the trust gone | `RotorFS restarted and the volume is still mounted. Eject it in Finder; trusting <Mac> again makes its folders available.` for one, `RotorFS restarted and the volumes are still mounted. Eject them in Finder.` for several | RFS-364, RFS-365 |
| Interruption, the trust removed | `The volume is no longer mounted. Trusting <Mac> again makes its folders available.` for a volume that is gone, and `The connection ended and the volume is still mounted. Eject it in Finder; trusting <Mac> again makes its folders available.` for one that is still there | RFS-307, RFS-308 |
| Read & write suffix | ` Some in-progress changes might not have been saved.` |  |
| Standalone Thunderbolt discovery, more than one Mac | `More than one Mac was found on this Thunderbolt port.` | RFS-134 |
| Standalone Thunderbolt discovery, inconsistent records | `The connection information for this Mac is inconsistent.` | RFS-135 |
| Standalone Thunderbolt discovery, incompatible build | `This Mac needs a compatible version of RotorFS.` | RFS-136 |
| Thunderbolt IPv6 pairing unavailable on the bridge | `This Thunderbolt connection is not ready for pairing.` | RFS-137 |
| Where those four reasons are said | under `Connect…` on the card and on the menu bar's row, not only in the button's tooltip |  |
| Settings toggles | `Open at login` / `Shared folders and connections keep running even when RotorFS isn't open.` |  |
| | `Show in menu bar` / `With it off, RotorFS stays in the Dock.` |  |
| | `Show notifications` / `When another Mac asks to trust this one or a connection is interrupted.` |  |
| | `Reconnect folders automatically` (on by default) / `When a connection ends and the folder is still in Finder, RotorFS tries to reconnect it: within seconds, then less often for an hour, and again whenever a cable or network comes back. With this off, folders wait for you to click Reconnect. Changes apply from the next attempt.` |  |
| | `Upgrade connections automatically` (on by default) / `When a faster way to reach a Mac comes up, such as a Thunderbolt cable, a second cable or Ethernet instead of Wi-Fi, RotorFS upgrades the connection to each folder from that Mac. Apps using a folder pause for a few seconds while RotorFS upgrades its connection. With this off, click Use Faster Link on the folder instead.` |  |
| Settings, macOS never asked | `macOS has not been asked to allow RotorFS notifications yet.` / `Turn On…` |  |
| Settings, General's Advanced section | `Advanced` / `Use multiple Thunderbolt links` (on by default) / `When a Mac is connected by more than one Thunderbolt cable, folders from it read and write over up to four of them at once. Changes apply after you eject and connect again.` |  |
| | `Use extra processor cores for shared folders` (on by default) / `When another Mac reads a folder this Mac shares, RotorFS prepares the data on up to two more processor cores for each Thunderbolt link. Reads are faster; this Mac uses more CPU. Changes apply right away.` |  |
| | `Use an extra processor core for small reads` (on by default) / `While an app reads many small pieces of a folder on another Mac, RotorFS keeps a processor core ready for that folder's next read. Those reads are about 10% faster; this Mac uses one more core for each folder an app reads this way. Changes apply right away.` |  |
| | `Recheck missing items from other Macs` (on by default) / `When an app looks for an item before another Mac adds it, RotorFS finds the item within seconds, except at the top level of a shared folder. With this off, it can stay missing until you eject and connect again. Rechecking takes a little extra work on both Macs, and the first look into a refreshed folder takes a little longer. Changes apply right away.`; below macOS 27.2 off and disabled, the footer starting `Requires macOS 27.2 or later.` |  |
| | `Watch for items other Macs remove` (on by default) / `When another Mac deletes, moves or replaces an item, RotorFS has this Mac forget it within about 5 seconds, so you can make a new item with that name, unless an app on this Mac still has the old one open. With this off, making a new folder with that name can fail until this Mac notices the old item is gone. While a folder from another Mac is connected, this Mac checks it every 5 seconds, which takes a little work on both Macs. Changes apply right away.` |  |
| Connect, links disagree about the folder or access | `The Thunderbolt links could not connect to the same folder with the same access.` / the same link-check and named-switch recovery | RFS-215 |
| Reconnect, links inconsistent | the Connect sentence / `Check the Thunderbolt links. To change the multi-link setting, eject the folder in Finder, change “Use multiple Thunderbolt links” in Settings → General, then connect again.` | RFS-215 |
| Reconnect, original mount policy unavailable | `The mounted folder's original multi-link settings are unavailable. Eject it in Finder, then Connect again.` | RFS-138 |
| Connect, multi-link trust unavailable | `Trust the other Mac before connecting through multiple Thunderbolt links.` / `Review trust from the Mac's card, then connect again.` | RFS-139 |
| Settings, notifications denied by macOS | `Notifications are turned off for RotorFS in System Settings.` / `Open System Settings…` | RFS-140 |
| Settings approval, under Open at login | `macOS has not approved RotorFS to show its menu bar app at login. Background sharing continues even when the menu bar app is closed.` / `Open Login Items Settings…` | RFS-156 |
| Settings, login item change failed | `RotorFS couldn’t change its login item. Try again, or allow it in Login Items Settings.` / `Open Login Items Settings…` |  |
| Settings tabs | `General`, `Status` |  |
| Settings Status pane | the checklist's own words — the headline, the three items, their details and their remedies, all under **This Mac** — then `Build` and `Copy Build Identifier` |  |


### Report codes

Where a coded sentence is drawn on its own — a placeholder, a disabled reason,
a banner — `Copy Report` follows it as a link in the accent color, since a
borderless title in the sentence's gray would read as more of the sentence.
Codes are permanent and are never reassigned: a code leaves the table with its
sentence, and its number joins [Reserved report codes](#reserved-report-codes).
The table lists the codes in numeric order. It is the source of the generated
catalog. Display keeps
the existing sentence; reports use the authored template for private substitutions
(such as `<Folder>`). Reports contain only code, message/recovery, build, Mac,
route and time. Raw Agent diagnostics never enter a report.

| Code | Message | Recovery |
| --- | --- | --- |
| RFS-101 | `macOS registered a different copy of RotorFS on this Mac. Remove the other copies — an old build, or one on a mounted disk image — then retry.` | — |
| RFS-102 | `Share Folder needs this Mac's identity first.` | — |
| RFS-103 | `Other Macs unavailable.` | `Any Mac you trust is still trusted. This list returns when RotorFS can read it again.` |
| RFS-104 | `Plug the Macs together to finish setting up trust.` | — |
| RFS-105 | `Thunderbolt scan results are stale. Wait for RotorFS to scan again.` | — |
| RFS-106 | `RotorFS's background service is not available. Trust needs it.` | — |
| RFS-107 | `RotorFS cannot read this Mac's trusted Macs right now. Wait for it to read them again.` | — |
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
| RFS-126 | `“<Folder>” is still mounted from the previous trust.` | `Eject it in Finder, then trust again.` |
| RFS-127 | `The link this sheet named is no longer one this Mac can pair over.` | `Try again. The next attempt pairs over the link this Mac has to that Mac now.` |
| RFS-128 | `A second link to this Mac appeared while the sheet was open.` | `Try again. The sheet then says which link the pairing runs over.` |
| RFS-129 | `<Mac> did not trust this Mac.` | `Ask the person at <Mac> and try again.` |
| RFS-130 | `<Mac> did not confirm in time.` | `Ask the person at <Mac> and try again.` |
| RFS-131 | `Finish what the RotorFS window is asking first.` | — |
| RFS-132 | `Finish or cancel the open Trust sheet first.` | — |
| RFS-133 | `Wait for the change RotorFS is making to finish.` | — |
| RFS-134 | `More than one Mac was found on this Thunderbolt port.` | — |
| RFS-135 | `The connection information for this Mac is inconsistent.` | — |
| RFS-136 | `This Mac needs a compatible version of RotorFS.` | — |
| RFS-137 | `This Thunderbolt connection is not ready for pairing.` | — |
| RFS-138 | `The mounted folder's original multi-link settings are unavailable. Eject it in Finder, then Connect again.` | — |
| RFS-139 | `Trust the other Mac before connecting through multiple Thunderbolt links.` | `Review trust from the Mac's card, then connect again.` |
| RFS-140 | `Notifications are turned off for RotorFS in System Settings.` | `Open System Settings…` |
| RFS-141 | `Shared folders unavailable.` | — |
| RFS-142 | `Sessions unavailable.` | — |
| RFS-143 | `Trust status unavailable` | — |
| RFS-144 | `Unavailable` | — |
| RFS-145 | `Needs attention` | — |
| RFS-146 | `Trust incomplete` | — |
| RFS-147 | `Not allowed yet` | — |
| RFS-148 | `Disconnected unexpectedly. Eject it in Finder; trusting <Mac> again makes its folders available.` | — |
| RFS-149 | `Disconnected unexpectedly. If it is still in Finder, eject it; trusting <Mac> again makes its folders available.` | — |
| RFS-150 | `Disconnected unexpectedly. Trusting <Mac> again makes its folders available.` | — |
| RFS-151 | `Not available` | — |
| RFS-152 | `Session status unavailable` | — |
| RFS-153 | `Identity status unavailable` | — |
| RFS-154 | `The connection could not be resumed.` | `Review the folder's status, then reconnect.` |
| RFS-155 | `The saved connection could not mount.` | `Confirm Finder integration, then connect again.` |
| RFS-156 | `macOS has not approved RotorFS to show its menu bar app at login. Background sharing continues even when the menu bar app is closed.` | `Open Login Items Settings…` |
| RFS-157 | `RotorFS Connection Needs Attention. The connection ended and RotorFS could not tell whether “<name>” is still mounted. If it is still in Finder, eject it, then connect again.` | — |
| RFS-158 | `RotorFS Connection Was Interrupted. “<name>” is no longer mounted. Connect will choose its route again.` | — |
| RFS-159 | `RotorFS Connection Needs Attention. The connection ended and “<name>” is still mounted. Eject it in Finder; trusting <Mac> again makes its folders available.` | — |
| RFS-160 | `RotorFS Connection Needs Attention. The connection ended and RotorFS could not tell whether “<name>” is still mounted. If it is still in Finder, eject it; trusting <Mac> again makes its folders available.` | — |
| RFS-161 | `RotorFS Connection Was Interrupted. “<name>” is no longer mounted. Trusting <Mac> again makes its folders available.` | — |
| RFS-162 | `RotorFS restarted. Eject it in Finder, then connect again.` | — |
| RFS-163 | `RotorFS restarted while this folder was open.` | — |
| RFS-164 | `RotorFS Connection Needs Attention. RotorFS restarted and “<name>” is still mounted. Eject it in Finder, then connect again.` | — |
| RFS-165 | `RotorFS Connection Was Interrupted. RotorFS restarted while “<name>” was open. Connect will choose its route again.` | — |
| RFS-166 | `Disconnected unexpectedly. RotorFS keeps trying to reconnect it.` | — |
| RFS-167 | `RotorFS Connection Was Interrupted. The connection ended and “<name>” is still mounted. RotorFS keeps trying to reconnect it: the volume stays in Finder, and ejecting it there is still how you disconnect.` | — |
| RFS-215 | `The Thunderbolt links could not connect to the same folder with the same access.` | `Check the Thunderbolt links, or turn off “Use multiple Thunderbolt links” in Settings → General, then connect again.` |
| RFS-300 | `“<Folder>” is still mounted. Eject it in Finder, then forget the connection. The trust between the Macs and the remote files remain unchanged.` | — |
| RFS-301 | `RotorFS Connection Needs Attention. The connection ended and “<name>” is still mounted. Reconnect to use it again: the volume stays in Finder, and ejecting it there is still how you disconnect.` | — |
| RFS-302 | `RotorFS Connection Needs Attention. The connection ended and “<name>” is still mounted. Eject it in Finder, then connect again.` | — |
| RFS-303 | `The connection ended and the volume is still mounted. Open RotorFS to reconnect it.` | — |
| RFS-304 | `The volume is no longer mounted. Open RotorFS to connect again.` | — |
| RFS-305 | `The connection ended and the volume is still mounted. Eject it in Finder, then connect again.` | — |
| RFS-306 | `The connection ended and RotorFS could not tell whether the volume is still mounted. Open RotorFS for details.` | — |
| RFS-307 | `The volume is no longer mounted. Trusting <Mac> again makes its folders available.` | — |
| RFS-308 | `The connection ended and the volume is still mounted. Eject it in Finder; trusting <Mac> again makes its folders available.` | — |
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
| RFS-360 | `<Mac> ended the connection. The volume is no longer mounted. Trusting <Mac> again makes its folders available.` | — |
| RFS-361 | `<Mac> ended the connection and the volume is still mounted. Eject it in Finder; trusting <Mac> again makes its folders available.` | — |
| RFS-362 | `RotorFS restarted and the volume is still mounted. Eject it in Finder, then connect again.` | — |
| RFS-363 | `RotorFS restarted and the volumes are still mounted. Eject them in Finder, then connect again.` | — |
| RFS-364 | `RotorFS restarted and the volume is still mounted. Eject it in Finder; trusting <Mac> again makes its folders available.` | — |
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
| RFS-402 | `These Macs no longer trust each other.` | `Open the Mac’s details from its card to review trust before reconnecting.` |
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
| RFS-432 | `Trust with <Mac> is not active, so RotorFS cannot upgrade the connection to “<name>”.` | — |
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
| `Check the Thunderbolt links. To change the multi-link setting, eject the folder in Finder, change “Use multiple Thunderbolt links” in Settings → General, then connect again.` |
| `Review the folder's status, then reconnect.` |
| `Review the folder's status, then connect again.` |
| `Resolve the Finder integration issue, then connect again.` |
| `Open System Settings, enable RotorFS in File System Extensions, then retry.` |
| `Click Try Again to see the new code, then compare it on both Macs.` |
| `Try choosing the folder again.` |
| `Connect again. RotorFS keeps the saved connection.` |
| `Resolve the service issue, then connect again.` |
| `Open the Mac’s details from its card to review trust before reconnecting.` |
| `Review the folder's status before connecting again.` |
| `Confirm the Thunderbolt cable and the code on the other Mac, then try again.` |
| `Wait for RotorFS's background service, then answer the request again from the menu bar.` |
| `Resolve the issue and retry sharing the folder.` |
| `Click Cancel, then choose Change Access… on the folder under This Mac.` |
| `Try creating the identity again.` |
| `Wait for RotorFS to update its status, then confirm this share's current state before retrying.` |
| `Wait for that change to finish, then try again.` |
| `Open the Mac’s details from its card to review trust, then retry removing it.` |
| `Connect this folder again. If a previous volume is still in Finder, eject it first.` |
| `Wait for RotorFS to update its status, then retry.` |
| `Check that the other Mac is awake and connected, then try again.` |
| `Update RotorFS on both Macs and retry.` |
| `Another Mac is using a folder this Mac shares. RotorFS finishes the update when that Mac ejects it.` |


## Accessibility identifiers

Every identifier the shipped UI sets, and nothing else.

| Identifier | Element |
| --- | --- |
| `sidebar` | the window's source list |
| `sidebar-map`, `sidebar-network`, `sidebar-monitoring` | its three rows |
| `share-folder-button` | Share Folder… in the window's toolbar, on every page |
| `map-window` | the Map |
| `this-mac-column` | the left column's scroller |
| `this-mac-card` | This Mac's card |
| `this-mac-headline` | its status dot and headline |
| `setup-checklist` | the three setup items, on the card and again in Settings' Status pane |
| `setup-item-background-sharing`, `setup-item-finder-integration`, `setup-item-identity` | one item, in either place |
| `setup-banner` | the approval banner |
| `notifications-offer` | the card's offer to turn notifications on |
| `mac-column` | the right column's scroller; once it holds more than one card that scroller carries the segments too |
| `mac-column-placeholder` | the dashed waiting card |
| `mac-column-scan-failure` | why the last Thunderbolt scan could not report |
| `mac-card-<id>` | one Mac's card; `<id>` is the fingerprint, or `trust-<uuid>` |
| `pairing-code-<id>` | the card's code: the line on a trusted or pending card, the large code on a discovered one |
| `connect-mac-<id>` | Connect… on the card |
| `connect-disabled-reason-<id>` | why that Connect… is disabled, under the button |
| `trust-request-mac-<id>` | Trust… on the card of a Mac asking to trust this one |
| `mac-details-button-<id>` | the card's ⓘ button, and the info button on that Mac's Network row — one identifier, since only one view is on screen at a time |
| `folder-row-<trust>-<share>` | one folder from another Mac, both UUIDs lowercased, whatever verb it is offering |
| `folder-row-menu-<trust>-<share>` | that row's `…` menu button |
| `folder-row-remedy-<trust>-<share>` | `Open System Settings…` under a refused row's attention line |
| `share-row-<id>` | one folder this Mac shares |
| `share-row-menu-<id>` | that row's `…` menu button |
| `link-view` | the single cable between the columns |
| `link-rates` | its two live rates |
| `link-segment-<id>` | one card's own segment, once the column holds more than one card; `<id>` is the card's, as in `mac-card-<id>` |
| `link-rates-<id>` | that segment's two live rates |
| `performance-sparkline` | the link's 60-second lines |
| `performance-sparkline-<id>` | one segment's own 60 seconds |
| `network-page` | the Network view |
| `network-row-<trustID>` | one Mac's row on Network, the uuid lowercased |
| `network-empty` | the line Network draws in place of rows with no Mac to list |
| `monitoring-time-range` | Time Range menu and selected value, in Monitoring's toolbar |
| `monitoring-range-summary` | selected-range totals, peak, and measurement explanation |
| `monitoring-page` | the Monitoring view |
| `monitoring-link` | the Activity card's state line |
| `monitoring-row-<trustID>` | one `BY MAC` row |
| `monitoring-sparkline-<trustID>` | that row's selected range |
| `monitoring-shared-row` | the `SHARED BY TWO OR MORE MACS` row |
| `sessions-table` | the sessions table |
| `session-row-<shareID>-<trustID>` | one session's Folder cell, both uuids lowercased |
| `sessions-state` | the line the table draws instead of rows |
| `mac-details-popover`, `mac-details-folders-open`, `mac-details-remove-trust` | the Mac details popover |
| `pairing-sheet` | the Trust sheet |
| `pairing-code`, `pairing-code-notice` | the code, and why there is none |
| `pairing-link-line` | which of two or more links the pairing runs over |
| `pairing-progress`, `pairing-waiting`, `pairing-peer-disappeared`, `pairing-error` | its phases |
| `pairing-fingerprints-toggle`, `pairing-fingerprints` | the fingerprints behind their button |
| `pairing-trust`, `pairing-retry` | its affirmative buttons |
| `trust-request-sheet` | the decision sheet |
| `trust-request-message` | what to do with the code |
| `trust-request-refusal` | the volume from the previous trust that withholds `Trust` |
| `trust-request-fingerprints-toggle`, `trust-request-fingerprints` | its fingerprints behind their button |
| `trust-request-decline`, `trust-request-not-now`, `trust-request-approve` | its three buttons |
| `share-folder-sheet` | the Share a Folder sheet |
| `share-folder-choose`, `share-folder-access`, `share-folder-footnote` | its rows, and the footnote in the section's footer |
| `share-folder-share`, `share-folder-retry`, `share-folder-error` | its buttons and failure |
| `menu-bar-extra` | the menu bar extra |
| `menu-mac-<id>` | one Mac's header or row in the menu |
| `menu-connect-mac-<id>` | Connect… in the menu |
| `menu-connect-disabled-reason-<id>` | why that Connect… is disabled, under the button |
| `menu-pending-trust-<id>` | one Mac asking to trust this one, by its epoch |
| `menu-trust-request-<id>` | Trust… on that line |
| `menu-action-share-folder`, `menu-action-open-window` | its two actions |
| `menu-settings`, `menu-quit` | its footer |
| `settings-status` | Settings' Status pane |
| `settings-status-headline` | its status dot and headline |

`Reconnect` adds no identifier of its own. It sits where `Connect` sits, on the
row that already has one, and it is found by its label — as `Connect` and
`Show in Finder` are.

`setup-checklist` and the three `setup-item-…` identifiers are the one set two
windows can carry at once, since the Map's card and Settings' Status pane draw
the same rows. A query for them has to name the window it means; scoped to the
application it matches whichever of the two is open, or both.

Rows and cards also carry a combined accessibility label that reads as a
sentence: a folder row is `<name>, from <Mac>, <status>[, mounted at <path>,
<route>][, last known][, eject statement][, available-again line][,
availability note][, faster-link line][, more-links line][, attention]`; a
card is `<Mac>, <state>[, pairing code <code>][,
<n> folders]`; a link segment is `<Mac>, <label>, <second line or its two
rates>`, since a segment names its Mac by the card it is drawn beside and
nothing in the label would say so aloud. The single link keeps the label
without a Mac in front of it.

The other two views label their rows the same way. A Network row is `<Mac>,
<link>[, <folders open>[, <lesser link line>]][, Last seen <time>][, Trusted
since <date>][, reading <rate>, writing <rate>][, <faster-link line>][,
<more-links line>]`, where the link is the route's title or `Not connected`.
Folders open and the lesser-link line are spoken while a route reaches the
Mac, and Last seen, when known, only while none does. The rates are spoken
exactly while they are drawn, and the two lines are the quiet notes the Mac's
card carries, in the card's form, which names the folder or says each folder.
Its info button is an element of its own beside that sentence and keeps the
card's own `Details for <Mac>`. A Monitoring `BY MAC`
row is `<Mac>, <route>, reading <rate>, writing <rate>, read <bytes> and
written <bytes> in the last minute` (`the last <n> minutes`, `the last hour`,
following the Time Range, as the range summary does). It carries up the
`Reading` and `Writing` prefixes the rate pair already speaks under the link,
and the range the sparkline and the bytes column draw. While the selected
range's history loads, the bytes column shows `—` and the label ends at
`writing <rate>`. The shared row is `<folders>, serving <n>
Macs, reading <rate>, writing <rate>`, and a session row is `<folder>, <Mac>,
<access>, <transport>`. A sidebar row needs no label of its own: the `Label`'s
own text is what VoiceOver reads.

## Source map

| File | What it holds |
| --- | --- |
| `App/RotorFSApp.swift` | the scenes — menu bar extra, Settings, the RotorFS window — the app delegate, the activation policy, Cmd-N and Cmd-Q, the View menu's pages and sidebar command, and the menu bar label, which draws the item's glyph and holds the window a launch asked for |
| `App/RotorFSLaunchLifecycle.swift` | launch mode, the window request a manual launch, a Dock click and a trust request all make, and the pure `resolve` rule the policy reads |
| `App/UI/RotorFSWindowView.swift` | the shell: the sidebar and its three rows, the page the selection names, the window title that follows it, the View menu's page items and the focused value they set, the performance observation held for the window's life, the Share Folder… toolbar item each page declares last in its own toolbar, every sheet and alert the window presents, and the tag each scene's root view puts on its window, which tells RotorFS's windows from the menu bar's |
| `App/UI/RotorFSMapView.swift` | the Map: the three columns — or two, once the link joins the cards' scroller — and the footer's bar |
| `App/UI/RotorFSNetworkView.swift` | the Network view: its grouped form with a section per group, its rows, the info button that opens Mac details, its footer's bar, and the one line it draws with no Mac to list |
| `App/UI/RotorFSMonitoringView.swift` | the Monitoring view: the Time Range menu in its toolbar, the Activity card — its dials and its chart with the value axis and the pointer readout — the `BY MAC` card with the shared row in it, and the `SESSIONS` card with its table and its states |
| `App/UI/RotorFSThisMacCard.swift` | This Mac's column and card, the checklist and the headline that sums it up — both shared with Settings' Status pane — its remedies, the remedy button shared with the folder row, the approval banner, and the offer to turn notifications on |
| `App/UI/RotorFSMacCard.swift` | one Mac's card, the Mac column, and the waiting placeholder |
| `App/UI/RotorFSRows.swift` | the palette — the accent and Finder's folder color; the surfaces are the system's — the card chrome, the column scroller, a Mac's picture and its symbol tile, the folder row, the share row, the destructive-confirmation alert, and `RotorFSDateText`, the short date and last-seen wording three surfaces share |
| `App/UI/RotorFSLinkView.swift` | the link's state, the cable, the node with its glyph and its breath, `RotorFSRatePair` — the live pair Network and Monitoring draw too — and the segment-per-card column with its drop and elbows |
| `App/UI/RotorFSPairingSheet.swift` | the Trust sheet with its waiting phase, the decision sheet drawn from it, the two Macs' pictures, and the pairing code text |
| `App/UI/RotorFSShareFolderSheet.swift` | the Share a Folder sheet |
| `App/UI/RotorFSMacDetailsPopover.swift` | the Mac details popover |
| `App/UI/RotorFSMenuBarView.swift` | the menu bar extra, the menu bar item's glyph and its badge, the trust request line, the height measurement, and the captions and placeholders |
| `App/UI/RotorFSPerformanceView.swift` | the display state's dot and name, the Monitoring state line (`linkTitle(named:)`), the history geometry the Monitoring chart plots from, and the sparkline |
| `Shared/RotorFSPerformanceModel.swift` | the shared performance reducer and app-side presentation model; the Agent owns sampling, per-Mac attribution and retained history, while the app polls its projections |
| `App/UI/RotorFSAppSettingsView.swift` | Settings' General pane, store-free, and the menu bar's Settings item |
| `App/UI/RotorFSSettingsContent.swift` | the Settings window's two tabs, the Status pane, and the one place the store reaches Settings |
| `App/UI/RotorFSActionErrorView.swift` | one failed action as the sheets report it |
| `App/UI/RotorFSFingerprintText.swift` | the fingerprint grid and its row |
| `App/UI/RotorFSCopyableValue.swift` | the pasteboard, the copy button, and a value that copies its canonical form |
| `App/UI/RotorFSUIModels.swift` | the whole presentation model, on Foundation and UniformTypeIdentifiers alone: the Mac family a model code names, cards, rows, the checklist, the sheet states, the alert states, `RotorFSMacRoute` — the link a Mac is named under and the folders it carries — the Network groups, the shared-folder row, the sessions table, `RotorFSActivityTitle`, the rule Monitoring names its link by, and every sentence they carry |
| `App/UI/RotorFSUIStore.swift` | the `@MainActor @Observable` truth for inventory and actions: polling, the mount observer, the modal predicate, the pending trust requests and the badge they decide, the two answers to them, the Map it asks the App for when a request arrives with no window, and every verb the surfaces call — Connect and Reconnect share one per-row task key, so a row can never have both in flight (`RotorFSPerformanceModel` is the second observable source, for the link, the sparklines and Monitoring) |
| `App/AppIcon.icon` | the app icon, built into both the app and the Agent |
| `App/Assets.xcassets` | the template menu bar glyph, in the app alone |
| `Agent/RotorFSTrustNotificationPublisher.swift` | the notification descriptors, the preference gate, the request the user's own press starts, the authorization macOS last reported — a request records the answer it was given before it completes, so the reply carries it — the record of the app's own polls that decides whether an arriving trust request is announced by a banner, left to the app, or held until the app stops polling, and the removal that takes a banner back once its request has been answered or has gone, with the bounded record of endings that lets a publication still in flight take its own banner back |

## Verification

`script/test.sh` runs four suites over this design.

`Tests/RotorFSUITests.swift` compiles `App/UI/RotorFSUIModels.swift` with four
Shared files (the app's and peer control's wire contracts, the report code and its
generated catalog) and nothing else — the presentation model needs only
Foundation and UniformTypeIdentifiers, so it builds without AppKit, SwiftUI or
the store — and checks the model's rules and vocabulary directly. The Mac
families resolve through the types the host's macOS declares for each model
code.

`Tests/RotorFSAppLifecycleTests.swift` compiles `App/RotorFSLaunchLifecycle.swift`
and the Settings view over the Service layer. It checks launch mode; the window
request that a manual launch, a reopen, and a trust request arriving with no
window open each make; the activation policy's `resolve`, under which a visible
window makes RotorFS regular and hiding takes the Dock icon with the windows;
the Notifications preference; and that Settings' General pane builds and resolves
with no store in the binary, which is what it being store-free is worth. Its
drawing is proved by the off-screen captures in the view suite, since
`ImageRenderer` reports an image for a grouped `Form` whether or not it drew.

`Tests/RotorFSPerformanceViewTests.swift` covers the history geometry the
Monitoring chart and the sparklines share, and the Monitoring state line.

`Tests/RotorFSUIViewTests.swift` does four things:

1. **Store and model behavior.** The Connect gate, the pairing sheet's rules,
   one modal flow at a time, the catalog refresh's throttle and fairness, the
   share retry, trust authority, and the presentation of each inventory state.
2. **Off-screen renders.** Each surface is hosted in an off-screen
   `NSHostingView` and captured, and the check is that it resolves to
   structured drawing rather than a blank or uniform bitmap: the Map on first
   run — where the notifications offer is on the card — online, offline and with
   fourteen shares at the 600 pt minimum, the Map with two Macs and with three,
   where the link is a segment per card, the
   three sheets in each of their phases, a discovered Mac's card with its code
   and without one, the Mac details popover, the menu bar extra, Settings'
   General pane in each of the answers macOS can have given about
   notifications — none yet, authorized, never asked, denied — the Status pane
   over a Mac that is set up and over one whose items are failed, waiting on
   approval and still being read, and the tabbed shell the two sit in, which
   draws the pane in front and no other. Six surfaces are
   captured twice, light and dark: the Map online, offline and with fourteen
   shares; the decision sheet, which is the one sheet a person meets without
   asking for it; the Trust sheet waiting for the other Mac's person, which is
   the half of a pairing a person spends the longest looking at; the discovered
   card, whose code is what two people compare; the menu bar extra in two of
   its ten states — trusted and live, and a Mac asking to trust this one — and
   the menu bar item's own badge. The rest take the session's appearance.
   The window itself is captured whole on each of its three pages in both
   appearances — six captures at 1120 by 640 — and Network and Monitoring
   again on their own at 920 by 640: Network over the four-Mac fixture, over
   trust records it could not read, and with no trusted Mac at all; Monitoring
   with its sessions and its shared folder, with session truth stale, and with
   no share to serve one. Network and Monitoring are each probed the way the
   Map is — its own ground at full alpha, a card measured standing off it (on
   Network, the first section's box), and the dark ground measured against the
   light — and the shell capture is sampled inside the leading 200 pt and
   inside the pane, which is how the sidebar is proven to take the darker gray
   in the light appearance and the lighter in dark rather than to vanish into
   the page beside it.
   Some captures are measured rather than merely counted: This Mac's card is
   sampled against the Map beside it in each appearance, which is how a card
   is proven to stand off its ground as a grouped form's section does — darker
   in light, lighter in dark — and an offline card proven to keep its fill.
   Some layouts are measured too. The crowded Map, and the Map with three Mac
   cards, keep a minimum height of 600 pt at 920 pt wide, which is how the
   column scroller and the segments that scroll with their cards are proven to
   keep every row reachable: a column that did not scroll would raise the
   minimum to its card's height. The segment column itself is measured at the
   520 pt the link and the Mac column take apart. A capture cannot show the
   scroll, since the bar's soft edge is the window's to draw and off screen a
   card cut by the bar looks the same as one spilling past it. A trusted Mac's
   card off the cable lays out no taller than the same card whose subtitle is
   the state word alone, which is how its state line and the time on it are
   proven to be one line, and the line itself is measured against the column
   the header gives it. The dark ground is measured against the light one as
   well, since every other measurement compares a capture with itself and would
   pass on two captures of the same appearance.
   **The limits are real.** These are renders at the default text size. They do
   not cover Increase Contrast or large Dynamic Type, and they do not compare
   against a reference image, so they catch a view that fails to draw, a layout
   that outgrows what it is measured against, and a surface that inverts
   against its ground — not a visual regression. Every render check skips when the session
   has no graphic access, which is every run over SSH.
3. **Source contracts.** Literal pins over the App/UI sources for the facts two
   files must agree on and a compiler cannot check: that Settings and the
   RotorFS window tag their windows, the shape of a Map column, which
   view hosts which sheet, the strings the menu and the card must share, that
   nothing in the app asks for notification authorization at launch while the
   store's one rule and both surfaces that press it are where they are said to
   be. A renamed or deleted pinned file fails the
   suite in the same commit as the rename.
4. **Symbols.** Every SF Symbol the App names is resolved through
   `NSImage(systemSymbolName:)` and has to exist. The names come from both of
   the places the App writes them: the literals at its call sites, gathered by
   walking each call from its argument label to the parenthesis that closes it,
   so a name on the far arm of a ternary counts too; and the vocabularies the
   model chooses from, which never reach a call site — a trust state's shield,
   a setup row's mark, a Mac's hardware family, and the menu bar's badge. A
   name the system does not know draws nothing and says nothing about it:
   `questionmark.shield`, the obvious name for an unknown trust, would stand in
   the App as a blank where a shield is meant to be. This check needs no
   graphic access and runs on every run.

## Design canvas

The artboards are PNG renders in `docs/design/renders/`, one per screen. Each
render comes from an HTML source in `docs/design/`, one `.dc.html` per screen,
laid out by `canvas.json`. `gen_screens.py` writes the sources, and
`render.sh` renders every artboard `canvas.json` lists through WebKit. Run
both after any change, so the sources and the renders stay in step.

Everything the artboards show about a Mac is illustrative: the names, folders,
dates, pairing codes, fingerprints, rates and byte counts are made-up fixtures
chosen to show each state, not a record of real Macs or a measurement.

`dc_kit.py` holds one palette: the same color roles in a dark column and a
light one, read by every helper as it draws rather than baked in when it is
defined. So one drawing renders in either appearance — `Main` and `MainLight`
are the same call under the two palettes — and the dark column holds the
literals the dark artboards are drawn with, character for character.

| Artboard | Screen | Source |
| --- | --- | --- |
| ![Main](design/renders/Main.png) | The Map with a trusted Mac online: SHARING on the left, its folders on the right, the live link between | `Main.dc.html` |
| ![MainLight](design/renders/MainLight.png) | The same Map in the light appearance: `#F9F9F9` cards on the white page, tiles and cable on the accent | `MainLight.dc.html` |
| ![FirstRun](design/renders/FirstRun.png) | First run: the SETUP checklist, the offer to turn notifications on, and the dashed waiting card | `FirstRun.dc.html` |
| ![Discovered](design/renders/Discovered.png) | A Mac found on the cable: the dashed card, its code large, and Connect… | `Discovered.dc.html` |
| ![Pairing](design/renders/Pairing.png) | The Trust sheet over the Map | `Pairing.dc.html` |
| ![PairingWaiting](design/renders/PairingWaiting.png) | The same sheet waiting for the person at the other Mac: the waiting line under the code, Trust disabled, Cancel live | `PairingWaiting.dc.html` |
| ![TrustRequest](design/renders/TrustRequest.png) | The decision sheet over the Map, on the Mac being asked, its card pending behind it | `TrustRequest.dc.html` |
| ![ShareFolder](design/renders/ShareFolder.png) | The Share a Folder sheet at the form size: Folder and Access in one grouped box, the footnote under it, and Cancel and Share in the bar along its bottom edge | `ShareFolder.dc.html` |
| ![MacDetails](design/renders/MacDetails.png) | The Mac details popover: code, folders open, both fingerprints | `MacDetails.dc.html` |
| ![States](design/renders/States.png) | Three card states: a Mac off the cable whose rows keep their `Connect` under the footer that says what the press will do, two folders needing attention — one interrupted with its volume still in Finder, offering `Reconnect`, one refused for Finder integration with `Open System Settings…` under its line — and This Mac with an approval pending | `States.dc.html` |
| ![Popover](design/renders/Popover.png) | The menu bar extra, per Mac | `Popover.dc.html` |
| ![Settings](design/renders/Settings.png) | The Settings window's General pane: `Open at login`, `Show in menu bar`, `Show notifications`, `Reconnect folders automatically` and `Upgrade connections automatically`, without the Advanced section | `Settings.dc.html` |
| ![Icon](design/renders/Icon.png) | The app icon: a glass porthole whose rim is the rotor, with the Thunderbolt bolt inside | `Icon.dc.html` |
| ![MultiMac](design/renders/MultiMac.png) | Two Mac cards, a link segment each — solid at a rate to the trusted Mac, dashed to the one found on the cable, with the drop and the elbow that join them | `MultiMac.dc.html` |
| ![MultiMacLive](design/renders/MultiMacLive.png) | Both Macs trusted and moving bytes, each segment with its own rates and its own sparkline, the segments scrolling with the cards they belong to | `MultiMacLive.dc.html` |
| ![Sidebar](design/renders/Sidebar.png) | The Map with the 200 pt sidebar beside it and Map selected: the shipped window's own content, drawn by the same call, in the 920 pt pane | `Sidebar.dc.html` |
| ![Network](design/renders/Network.png) | The trusted Macs as a grouped form, a section per link this Mac reaches them over, each row with its folders open, its rates and the button that opens Mac details | `Network.dc.html` |
| ![Monitoring](design/renders/Monitoring.png) | The link's activity: two dials beside the chart in the Activity card, the selected range split per Mac in the By Mac card under it, and the sessions this Mac's folders are serving | `Monitoring.dc.html` |
| ![Monitoring light](design/renders/MonitoringLight.png) | The default minute in light appearance | `MonitoringLight.dc.html` |
| ![Monitoring hour](design/renders/MonitoringHour.png) | The long-range picker, axis, aggregate and per-Mac totals; a synthetic full-hour fixture | `MonitoringHour.dc.html` |
| ![Monitoring hover](design/renders/MonitoringHover.png) | The rule on the nearest sample and the readout of its age and both rates | `MonitoringHover.dc.html` |
| ![SidebarLight](design/renders/SidebarLight.png) | The same window in the light appearance, where the sidebar is the darker gray and the content the lighter | `SidebarLight.dc.html` |

A map artboard is 920 by 692: the 640 pt of content the Map's pane holds, under
the 52 pt title bar the canvas draws above it. `.defaultSize` sizes a scene's
content, so an artboard 640 pt tall in total would hand every layout 52 pt less
room than the shipped window has, and show columns clipping that do not clip.
Main holds a trusted Mac and one found on the cable, and both cards stand whole
in that height with room left, as they do in the app.

The seven sidebar artboards are 1120 by 692: the same title bar over 200 pt of
sidebar and the 920 pt the Map keeps beside it, which is the shipped
`.defaultSize(1120, 640)` drawn. Sidebar calls `map_content()` for the two-Mac
fixture, so its pane is the Map and not a second drawing of it, and collapsing
the sidebar leaves the 920 pt window MultiMacLive already draws. Network and
Monitoring carry a larger fixture than the Map board's two Macs, because a list
has to show at once the range a Map card shows one at a time: four trusted Macs
over three links. The Map drawn from that fixture would carry a card for each,
the one nothing reaches faded. Every board draws the sparkline in the shape
[The link](#the-link) measures, in its band 32 pt tall.

Every window artboard's title bar carries the `Share Folder…` button at its
trailing edge, and the Monitoring artboards the time range menu before it, as
the shipped toolbar does. Their cards have 20 pt corners and no rim; only the
dashed card keeps its dashed one. This Mac's card has no `Share Folder…`
button, the Map's footer sits in its bar under a hairline, and the light
artboards draw a white page under `#F9F9F9` cards. Network is drawn as a
grouped form, and Monitoring's By Mac is a card of its own under Activity.

An artboard is held to the shipped app: the details popover's footer is
`Copy Trust ID` and `Remove Trust…` (there is no Disconnect All), and the
discovered link reads `Cable connected` with no speed the app has not measured.
MultiMac and MultiMacLive draw the shipped segment-per-card link; their rows,
controls and copy are the shipped app's. One number in them is the mock's own:
a segment's node row is 30 pt there against the app's 42, so the artboards' drop
leaves the cable and the elbows land on it at 37 pt from the top of a row where
the app's do at 43. The 24 pt drop and the 12 pt elbow are the same in both.
No board prints a number the Agent cannot measure.

MainLight runs the page's white behind the title bar. The Map's page is the
window's own background, the white the shipped light window paints there too.

### Standalone Thunderbolt discovery

An eligible standalone IPv6 port offers the Connect… and Trust flow above.
The initial Mac card's Connect… opens the Trust sheet; Trust confirms the code
on both Macs. A port's DNS-SD record is announced on that port alone, so a Mac
with two standalone ports never puts both of them on one cable, and a person
with two cables between the same two Macs sees one card per Mac rather than a
card that cannot say which Mac it is. Unknown or conflicting physical
information withholds pairing and uses the discovery sentences in the copy
inventory above. The app does not show network reconfiguration instructions in
that flow or add an IPv6 setting. Setup, with RDMALink or by hand, and the
bridge-loop explanation remain in
[Thunderbolt connections with IPv6](THUNDERBOLT_IPV6.md).

### Multiple Thunderbolt links

Under `Open at login`, `Show in menu bar`, `Show notifications`,
`Reconnect folders automatically` and
`Upgrade connections automatically`, General has an Advanced section whose
first switch, `Use multiple Thunderbolt links`, is on by default: one decision
for reads and writes, since a person choosing it wants the cables used, not a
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

Advanced's second switch, `Use extra processor cores for shared folders`, on by default, acts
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
second or so later, with no eject or new Connect, which is what the footer's
`Changes apply right away` promises; a read in progress, and the reads queued
behind it on the same link, keep the setting it started with. The service
tests check that the lanes' read, through CFPreferences, sees what the App
writes through UserDefaults.

### Extra processor core for small reads

Advanced's third switch, `Use an extra processor core for small reads`, on by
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
or so later, with no eject or new Connect, which is what the footer's
`Changes apply right away` promises. The service tests check that the
extension's read, through CFPreferences, sees what the App writes through
UserDefaults, and the volume tests check that the volume reads it.

### New items from other Macs

Advanced's fourth switch, `Recheck missing items from other Macs`, on by default
from macOS 27.2 (off and disabled below it, where macOS keeps the missed name
through the clear), acts on this Mac as the one that connects to another
Mac's folders. macOS keeps a lookup that missed and does not ask RotorFS about
that name again (FB24419825), so a file or folder another Mac adds under a name an app
here already looked for stays missing by name. With the switch on, a lookup
that misses in a folder below the top level has the volume check the serving
Mac's change journal, and clear that folder's cached names once a name may
have appeared there. At the top level of the shared folder macOS refuses the
clear (FB25077250), so there the remedy stays an eject and a new Connect, which the footer
says.

The footer says what the switch fixes, where it cannot, and what it costs, in
words rather than numbers: this Mac's checks for ten minutes after a lookup
that missed; the serving Mac's watch of the shared folder, which runs until ten
minutes after the last check from any Mac, so turning the switch off does not
end it at once; a little work on both Macs; and a slower first look into a
refreshed folder, one whose cached names were cleared. Both costs are small:
a cleared folder costs a little time once for each of its names that is looked
up again, and while a Mac checks, the serving Mac's Agent spends processor time
in proportion to the files created in the shared folder.
Off, a lookup that misses arms nothing, and the volume drops what it had armed
without clearing it and stops checking; the serving Mac's folder watch stops
ten minutes after the last check from any Mac.

The App writes the switch to the App Group suite under `folderUpdates`, which
`Core/RotorFSCore.h` names as `RotorFSVolumeFolderUpdatesKey`, and each
mounted volume reads it there at most once a second, at a lookup that missed
and at each check. A change therefore applies with no eject or new Connect,
which is what `Changes apply right away` promises: turned off, at the volume's
next check; turned on, at its next lookup that misses. The service tests check
that the key the App writes through UserDefaults is the one the extension
reads through CFPreferences, and the volume tests turn the switch off under
the extension's own reader.

### Items other Macs remove

Advanced's fifth switch, `Watch for items other Macs remove`, on by default,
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

The footer says what the switch fixes, what happens without it, and what it
costs: a check every 5 seconds while a folder from another Mac is
connected, and the serving Mac's watch of the shared folder, which runs for
as long as a Mac checks; a little work on both Macs. It is a separate switch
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
eject or new Connect, which is what `Changes apply right away` promises:
turned off, at the volume's next check; turned on, at its next operation.
The service tests check that the key the App writes through UserDefaults is
the one the extension reads through CFPreferences, and the volume tests turn
the switch off and on again under the extension's own reader.
