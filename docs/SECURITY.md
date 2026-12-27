# RotorFS security model

## At a glance

- **Who RotorFS trusts.** RotorFS shares folders between Mac computers that a
  person pairs. Pairing needs a Thunderbolt cable between the two and a press
  of **Pair** on each Mac. After that, each Mac trusts the other: either can
  open the other's shares over the cable, Ethernet or Wi-Fi, until someone
  unpairs them.
- **Identity.** Each signed-in user has one P-256 identity in the data
  protection Keychain. Only the Agent, RotorFS's per-user background service,
  uses it. The app never holds key material.
- **What authenticates a Mac.** Its public key, pinned by its SHA-256 SPKI
  fingerprint and checked with mutual TLS 1.3. Pairing adds a proof over RDMA
  that the Mac at the other end of the cable holds the certificate it
  presented over TLS. A name, an address, a network interface or the
  six-character pairing code never grants access.
- **What TLS protects.** TLS 1.3 protects peer control, session setup,
  metadata operations, and file data over TCP.
- **What is not encrypted.** File data that moves over RDMA on the Thunderbolt
  cable is not encrypted. Neither are the read and write control frames that
  travel with it. RotorFS relies on the direct cable between the two computers
  to protect that traffic. The [data protection limits](#data-protection-limits)
  section below has the details.
- **Local network exposure.** Each Mac announces itself with DNS-SD on its
  Thunderbolt Bridge and its verified standalone Thunderbolt ports, and each
  announcement stays on its own link. For pairing, it carries the computer
  name of the Mac, its identity fingerprint, protocol version, model identifier
  and the link's hardware addresses, unencrypted. On Ethernet and Wi-Fi a Mac
  announces itself, and opens its peer-control port, only while it is paired
  with another Mac, or is finishing unpairing from one (at most 24 hours),
  and that announcement carries only the protocol version and a random tag
  that a paired Mac recognizes: no name, fingerprint, model or hardware
  address.
  Like every DNS-SD record, it points to the local hostname of the Mac. A
  running share listens on every interface and presents the certificate of the
  Mac to any device that connects.
  Off the cable, peer control accepts a connection only from a Mac this Mac
  has paired with, and serves it only what its trust state allows.
- **Confinement.** The app, the Agent and the FSKit extension run in the App
  Sandbox. The `rotorfs` command-line tool, which runs only when someone runs
  it, is the one part outside it ([Command-line tool](#command-line-tool)).
  RotorFS installs no root daemon and no privileged helper. It mounts a
  folder only when someone selects Connect or runs `rotorfs connect`. With
  **Reconnect folders automatically** and **Upgrade connections
  automatically**, both on by default, the Agent also starts a new session
  on a folder that is still mounted, with no press: it resumes one whose
  connection ended, and upgrades the connection of a running one to a faster
  link. Whatever those two
  switches say, it also resumes a multi-link folder once when one of its
  Thunderbolt links goes down while another stays up. Each of those sessions
  is a resume, under the same checks as a Reconnect
  ([Automatic reconnect](#automatic-reconnect),
  [Upgrading a connection](#upgrading-a-connection)). The Agent cannot
  unmount a volume, so a person disconnects one by ejecting it, in Finder or
  with `rotorfs eject`. A connected Mac reaches only what is inside the
  shared folder.
- **Reset.** **Reset RotorFS…** appears only when RotorFS can't read its
  configuration. It forgets the folders this Mac shares, its saved
  connections and the computers it is paired with. It keeps the folders and
  their files, the Keychain identity and RotorFS preferences.

RotorFS never treats a name, address, DNS-SD record, interface or cached
catalog as identity.

## Identity ownership

Each signed-in user has one RotorFS identity: a P-256 private key and a
self-signed certificate. Both are in the data protection Keychain, in the
RotorFS identity access group. They are not in the file-based login keychain,
so Keychain Access does not list them. The private key is usable after the
first unlock of the Mac and stays on this Mac. It does not sync through iCloud
Keychain, and backup or migration does not carry it to another Mac. A new Mac
therefore creates a new identity, and every peer must pair with it again. A
lowercase SHA-256 fingerprint of the public key (its SPKI) names the identity.

The per-user RotorFSAgent reads the Keychain identity and the schema-7
configuration. It hosts the share servers and connection sessions that
authenticate with that identity, and it handles the app's requests. Only the
Agent holds the identity access group; the app, the extension and the
`rotorfs` command have no Keychain access group. Of RotorFS's processes, only
the Agent may mount FSKit volumes, and only the sessions it hosts start a
mount. The Agent's first XPC listener admits only the app, and its second
only the `rotorfs` command, which reaches a narrower interface
([Command-line tool](#command-line-tool)). Both use XPC contracts that carry
no secrets, and neither receives private key material.

The Agent creates the identity when the app first runs and none exists. Its
self-signed certificate is valid for 10 years. The shipped app has no command
that renews or replaces the identity. A new key would have a new
fingerprint. No peer admits it under an old trust epoch, so the two computers
would have to pair again.

## First trust

In the app, first trust is called pairing. A person pairs two computers once,
and each Mac stores the result as a trust record for the other. This document
says pair for what a person does and sees in the app, and trust for that record
and what it authorizes.

A new peer can be discovered, and its bounded share catalog read, only
through the IPv4 Thunderbolt Bridge or a verified standalone Thunderbolt IPv6
interface. A standalone interface is verified when this Mac observes the
interface and its address itself, finds an active matching RDMA device, and
has complete evidence that the port is not a bridge member. An `en` name or
an advertised MAC address alone is not enough.

The physical path authorizes the trust transaction. A typed name or an IP
address never does. The path is not enough by itself: pairing is a
confirmation, and the person at the Mac that did not start it answers before
either side activates.

The transaction uses one transaction UUID and one distinct, shared trust
epoch UUID. It exchanges both Mac names and SPKI fingerprints and binds them
to:

- the accepted TLS session on the direct interface;
- the resolved endpoint, with IPv6 scope interpreted locally at each Mac;
- one physical port, which the transcript's `bridgeMember` field names, and
  its RDMA device;
- a random one-time challenge;
- the same certificate bytes, observed through the peer-specific RDMA path.

The RDMA proof has fixed, versioned fields for role, transaction ID, trust ID,
challenge and DER certificate. The client and the server reject a wrong role,
version, transaction, trust epoch, challenge or certificate.

Both sides persist preparation receipts before activation, and both persist
activation commitments. Only a trust record in the `active` state authorizes
the peer. A lost acknowledgment retries the same transaction. Prepared state
expires and grants no access.

The responder's prepare marks its epoch as awaiting the answer of the person
there. Its commit handler refuses while that mark stands. The refusal happens
inside the same lock as the write it refuses, before anything durable is
written. So no record ever carries an activation commitment for an unanswered
request, and the ordinary five-minute expiry sweeps it. The requester marks
its own epoch as waiting and polls the responder's status until the mark is
gone. `Pair` clears the mark, and the transaction then commits and resolves
normally. `Decline` aborts the prepared epoch and its transaction while it
still awaits the answer. Nothing was active, so there is no trust to revoke,
and nothing of the refused Mac stays behind. An epoch that `Pair` already
cleared is reported as a request that is gone. It is not aborted
under a Mac that may already hold its commit. The responder checks every five
seconds and withdraws a request that nobody has polled for fifteen seconds.
So a requester that canceled, quit or was unplugged leaves no question
standing.

Mutual trust is between the signed-in RotorFS users on the two computers. It
covers every current and future share, in both directions.

### Pairing code

Wherever the app shows a peer's fingerprint, it also shows a six-character
pairing code. Each Mac derives the code from the two SPKI fingerprints alone:
SHA-256 over the two canonical fingerprints, sorted and joined by a newline,
whose first 30 bits index an alphabet without 0, 1, I and O. The code is
fixed for an identity pair, and each Mac derives it without talking to the
other. A different code on the two screens proves that they do not hold
the same identity pair. The same code makes that very likely, but it is not a
proof. The code has 30 bits, and a party that generates its own identity can
search for one whose code collides with a known fingerprint. Trust rests
cryptographically on mTLS pinning and the RDMA proof, not on the code.

A person gates activation, and the code is what that person reads. The cable
authorizes the transaction, and the confirmation turns it into a trust. The
Mac that did not start it shows a decision sheet with the code, and nothing
is active on either Mac while that sheet is up. `Pair` lets the requester
commit. `Decline` aborts the prepared epoch on both computers. A mismatch is
therefore stopped, not remedied afterward. An unanswered request can be
answered for the transaction's five-minute lifetime.

The decision sheet appears whether or not the RotorFS window is open. A
request with no window asks for one, once per epoch per launch. A window
opened later offers every request still pending, except one the person put
off with `Later`. Once notifications are turned on, the Agent's
`<Mac> Wants to Pair with This Mac` notification carries the code as well. It is
the channel for a Mac whose RotorFS app is not running. The Agent holds the
banner for a request proved within fifteen seconds of a poll from a running
app, since the sheet already answers that case. It asks again when those
fifteen seconds end. An app that polled and
still runs has the request, and the banner stays off. An app that has quit,
including one that quit before the reply carrying the request reached it,
gets the banner after all. A request answered or withdrawn in the meantime
posts no banner. A posted banner leaves Notification Center as soon as its
request stops awaiting an answer, so a banner never outlives its question.

While a request is pending, the panel for that Mac in the Connections view
offers `Pair…`.
So does the menu bar item while **Show in menu bar** is on, which is the
default.
The menu bar item also shows a shield badge, unless it is showing a service
problem instead. Between them, the panel and the menu bar item carry a request
the window was closed on, or one that arrived while the app was quit, whether
or not notifications are on. So the decision does not expire with the banner.
`Unpair…`, in the details popover for the Mac and in the Mac menu, removes a
trust that is already active. Details… in the panel for the Mac in the
Connections view opens that popover.

In the panel for a discovered Mac and in the pairing sheet, the code covers the
fingerprint the other Mac advertised over DNS-SD, which is not pinned yet. The
decision sheet, the request notification and the details popover for a paired
Mac show the code for the pinned identity. The code is not a secret and not a
session value: anyone with both public fingerprints can compute it. It adds no
replay resistance and no authentication.

## Peer-control channel

The peer-control service uses mutual TLS 1.3 on fixed port `19819`. Its frame
is versioned, length-prefixed and bounded to 64 KiB. The service checks the
frame length and protocol version before it decodes the payload.

A peer that is not trusted yet may call only describe, catalog and the
operations of the trust transaction, and only through the bridge or a
positively verified standalone Thunderbolt interface. The trust operations
are prepare, then status, commit and resolve. Commit and resolve work only on
that peer's own epoch while it is prepared, awaiting confirmation or active.
Revoke and revoke acknowledgment need an existing exact pinned epoch, so a
peer with no trust record, or only a prepared one, cannot use them. The
standalone binding is rechecked during the transaction. Permission to accept
an untrusted TLS connection is not permission to activate trust.

Off the cable, a peer must present the exact pinned SPKI. Describe also needs
an active trust for that fingerprint. Every other operation needs an exact
trust epoch in a state that permits it. Catalog needs an active epoch. Status
and resolve also accept an epoch whose activation awaits confirmation. Revoke
accepts an active, revoking or revoked epoch, and revoke acknowledgment a
revoking or revoked one. Prepare and commit never work off the cable.

Before trust, a peer on the cable can read two things: the describe response
and the share catalog. The describe response carries only:

- the display name of the Mac, which is its computer name;
- its host name;
- its SPKI fingerprint, and the discovery ID derived from it;
- the control port, `19819`;
- the peer-control protocol version;
- its model identifier, when the Mac could read it.

The catalog carries a revision, a timestamp and at most 128 shares. Each share
row carries only:

- the stable share UUID;
- the share name;
- the data port;
- the share's one access mode;
- whether its owner has it running or stopped;
- whether it is available, and when it is not, one fixed sentence of reason.

Neither one ever returns local paths, secrets, mount paths, resume state or
file content.

After trust, the catalog a Mac serves to a peer that names its active trust
epoch also lists the Thunderbolt ports of that Mac, at most 16. Each port row
carries only:

- the receptacle's number;
- the side of the chassis the port is on and its place along it, when the Mac
  could read them;
- the port's hardware address, when the Mac could read it;
- whether the person turned the port off for RotorFS.

A port's pairing record already shows its address to a Mac on its cable. The
list shows a trusted peer the address of every Thunderbolt port, over
whichever link the peer asks on, including the ports it has no cable in. A
catalog asked for without a trust epoch carries no port list, on the cable or
off it, and no discovery record carries any of it. The peer keeps the list in
memory while the trust is active, and stores none of it.

A catalog request that names its active trust epoch carries the list the
asking Mac keeps, in the same form. The answering Mac takes it only under that epoch
and the fingerprint TLS authenticated, keeps it the same way, and ignores one
that breaks its bounds. A request with no trust epoch carries none, and one it
carries all the same is not read.

## Discovery on the local network

While the Agent runs, from login to logout, each Mac announces
`_rotorfs._tcp` with DNS-SD. On its Thunderbolt links it needs no trust to
do so, only the Local Network access that macOS asks the person for; on
Ethernet and Wi-Fi it announces only in the states the table below names.
Each announcement is confined to the interface whose address its listener
binds, so a record never appears on any other link of the Mac.

Before the first pairing and before a cable goes in, peer control neither
announces nor browses, so macOS would ask for that access only when the first cable
went in, in the middle of pairing. The Agent therefore browses for
`_rotorfs._tcp` once when it first starts peer control, for two seconds,
and macOS asks while the person sets RotorFS up. The browse sends DNS-SD
queries on every interface, keeps nothing it finds and announces nothing.

A listener whose record macOS has not registered, as while that access is
off, announces nothing, and macOS does not register the record when the
access is given later. While any listener is in that state the Agent browses
for `_rotorfs._tcp` on one such listener's interface alone, the first in name
order that answers, to learn whether macOS still refuses: every three
seconds, and every ten once the refusal has stood for a minute. A refused
browse sends nothing; the browse that is allowed lasts half a second and
keeps nothing it finds. The Agent then replaces each such listener, whose
record registers. If a record stays missing while macOS allows the access,
the Agent browses that way and replaces the listener once a minute.

| Where | When | Instance name | TXT keys |
| --- | --- | --- | --- |
| Thunderbolt Bridge | Always | `rfs-<discovery ID>-bridge0` | `v`, `id`, `name`, `fp`, `n`, `t`, and `ll` and `model` when known |
| Each verified standalone Thunderbolt port | Always | `rfs-<discovery ID>-<port>`, such as `rfs-<discovery ID>-en5` | The same |
| Each Ethernet and Wi-Fi interface that is up | Only while this Mac holds a trust that peer control may still need there | `rfs-<nonce>` | `v`, `n`, `t` |

### On the cable

A Mac always announces on its Thunderbolt Bridge and on each verified
standalone Thunderbolt port, because pairing happens there and needs them.
Those records carry what a Mac at the other end of the cable reads before it
pairs:

- `v`, the peer-control protocol version;
- `id`, the discovery ID, which is derived from the fingerprint and adds no
  separate identifier;
- `name`, the computer name of the Mac from System Settings, which can contain
  a person's name;
- `fp`, the full SPKI fingerprint;
- `ll`, the link's hardware addresses, when the Mac can read them: the
  bridge members' on the bridge, the port's own on a standalone port;
- `model`, the model identifier of the Mac, when the Mac knows it;
- `n` and `t`, the contact tag that every record carries, described below.

These values are public identity, not secrets. Any device on the same
Thunderbolt link can read them, and the fingerprint is the same on every
link.

The model is one line of at most 64 bytes: the `hw.model` identifier,
such as `Mac15,14`. It names one model, which every Mac of that model shares,
so it carries no serial number or per-device identifier, and it is never bound
into the trust transcript. It is more specific than the marketing name: two
models sold as Mac Studio (2025), `Mac15,14` and `Mac16,9`, differ by
their chip, M3 Ultra and M4 Max, so a peer on the cable learns the chip family
before pairing. The receiving Mac looks the identifier up only in the types its
own macOS declares, to draw the model's picture; an identifier it does not
declare as a Mac draws a generic Mac. The describe response gives the same
value to any peer that completes the mutual TLS handshake on the cable. Off
the cable, records never carry it, and only an active pinned peer gets a
describe response.

### On Ethernet and Wi-Fi

Peer control listens on an Ethernet or Wi-Fi interface, and announces there,
only while the Mac is paired with another Mac, or is finishing unpairing from
one (at most 24 hours): while it holds an active trust, one that waits for the
other Mac to confirm, or a removal whose notice the other Mac acknowledged
less than five minutes ago or has not acknowledged yet, for at most 24 hours
after this Mac revoked it. The acknowledgment is recorded on this Mac before
its reply reaches the other Mac, which retries every thirty seconds until one
does, so those five minutes let a reply lost on its way back be tried again. A
Mac that was reset or erased, or no longer runs RotorFS, never acknowledges,
and the 24 hours keep its removal from holding those listeners open for good.
The removal notice, which the Agent sends every thirty seconds until the other
Mac acknowledges it, keeps to the same 24 hours off the cable. During them the
Agent looks for that Mac on every interface and dials the addresses it saved
for it. After them it looks only on the cable: it browses the Thunderbolt
Bridge and each verified standalone Thunderbolt port, where this Mac announces
itself whatever it trusts, and requires every connection it opens to leave by
one of those interfaces: the one a record was found on, the port a saved
link-local route names, or the bridge for a saved IPv4 route. So no attempt
goes out over Ethernet or Wi-Fi, however the routing table would send its
address, and it dials no host name. A Mac that never comes back then costs
this Mac nothing on those networks. One that does learns of the removal the
next time a cable joins it to this Mac, or when someone chooses **Unpair…** for
this Mac there. Until then it keeps a trust that this Mac refuses. The removal
of a Mac that this Mac pairs with again stops counting: the Agent stops
asking that Mac about it, and the new trust is what keeps the listeners open.
A Mac that is paired with no other Mac and is finishing no removal leaves port
`19819` closed on those networks and announces nothing there. The Agent reads
its trust records again whenever it reads its interfaces, at least every ten
seconds, so the first pairing opens those listeners within about ten seconds,
and they close within about ten seconds of the moment no trust record needs
them. A read of the trust records that fails keeps the previous answer.

A running share listens on its own port on every interface, whether or not
the Mac is paired with another Mac, and admits only a paired Mac. It
announces nothing.

Such a record names no identity. It carries three keys:

- `v`, the peer-control protocol version;
- `n`, a random 128-bit nonce, in hexadecimal;
- `t`, the contact tag: the HMAC-SHA256 of the nonce's bytes, keyed by the
  32 bytes of the SPKI fingerprint of this Mac and cut to its first 128 bits,
  in hexadecimal.

Its instance name is `rfs-` and the nonce. Each listener draws its own
nonce when it starts: at login, when its interface or the interface's
address changes, when macOS reports a change to the interface's link or
addresses, such as on joining another network that hands out the same
address, when a trust opens the listener again, and when a failed listener
is started again. So the records a Mac publishes on
Ethernet and Wi-Fi never share a nonce, and a listener that starts
again on the same network announces a new one.

A paired Mac holds the fingerprint of this Mac, so it computes the tag from the
nonce, recognizes the record, and finds this Mac on that network. A device
that only reads the record learns that a Mac there runs RotorFS, and with
which protocol version. It can't tell from the record which Mac that is, and
it can't match it to a record of the same Mac on another network or after the
next login. Like every DNS-SD service, the record also points to the local
hostname of the Mac, such as `Example-Mac.local`, which macOS itself announces
on every network the Mac joins.

The tag does not hide the Mac from a device that already knows its
fingerprint. That includes a Mac that has been on a Thunderbolt link with
it, and any device that opens a TLS connection to port `19819` while it is
open, or to the port of a running share: each presents the certificate of the
Mac during the handshake, as every TLS server does, before it
refuses a Mac it is not paired with. The tag is a lookup key, never
authority. The pinned TLS handshake decides who answered.

### Trusted peers

The trusted-peer rows inside prepare and resolve responses carry neither the
model nor a catalog, and the codec refuses a catalog on that row. A trusted
peer's hardware model and last catalog are saved on its trust record after
every authenticated fetch. The catalog is removed when the epoch starts
revoking. The model stays, as the label of the revoked record.

## Share authorization

Every data session carries a trust epoch UUID and a peer certificate. A share
admits only an exact active (trust epoch UUID, SPKI fingerprint) pair.

Each share has one Read Only or Read & Write mode, which applies to every
peer. There is no per-peer grant. A read-only share rejects every mutation
from every peer. Changing access restarts only that share and disconnects its
sessions.

New shares receive all active peers through runtime reconciliation. Removing
a share, creating a saved connection or forgetting one does not change trust.

The setup and data protocol, the access query, the resume request, the
runtime event, the broker credential and the local runtime-control message
all bind the trust epoch. A stale, wrong, revoked or replaced epoch is
rejected.

## Trusted route selection

After trust is active, DNS-SD may find the peer through Wi-Fi or another
ordinary interface, by the contact tag in its record. RotorFS uses such a
route only after it validates the exact SPKI and trust epoch.

Each explicit Connect orders authenticated routes by the link this Mac
reaches them over: the cable, then wired Ethernet, then Wi-Fi, then a route
whose link has no name. Within a link, it orders them by authentication time
and then by a stable endpoint key. It probes the direct routes one at a time,
then races the authenticated TLS/TCP routes. Validation is the same on every
route.

A pinned TLS route to a scoped link-local address must use the interface that
address names. That is routing, not authority: the pinned SPKI fingerprint and
the RDMA proof remain what authorize a peer. The same holds for the server's route
list. It offers a route probe only the GID of its port on the cable the
probe's query arrived over. Over a bridge it offers every active port's GID,
and it offers none where it cannot name the interface. The proof still binds
the pinned TLS peer, the nonce, both GIDs and the device. While the Agent has
a link up to that peer on that device, a route probe runs no proof of its
own, which would take another of the port's queue pairs. It keeps its access
query over pinned TLS and takes the link's two GIDs, which the link's own
proof bound to a peer with the same pinned certificate.

Connect skips a saved route, instead of trying it, when the route's own RDMA
device names the port its address is scoped to and that port is not up and
running with its RDMA device. This narrows what Connect dials after a cable
moves, and it widens nothing that is authorized. The check is weaker than the
one that decides whether a port may be announced on, so nothing that bars a
port from discovery costs it a saved route. The rule skips no route whose
scope its own RDMA device does not name, such as a bridge or Wi-Fi link-local
address, since that scope belongs to no cable. It skips no route at all when
the ports could not be read.

Connect also skips a saved cable route when the same port has since proved a
cable route to another trusted Mac and the browse Connect has just run on that
port did not find the route's Mac there. A port holds one cable to one Mac, so
such a route is from before the cable was moved. This too narrows what Connect
dials and widens nothing that is authorized. It applies only to a port that
browse looked at without failing: where the ports could not be read, where a
port is barred from discovery and where its browse failed, it skips no route.

A Connect saves the direct routes it proved only while the trust still holds
them as its snapshot did. It compares them by binding: host, control port,
direct address and RDMA device. When an overlapping Connect proves the same
route, it only re-stamps the route's authentication time, so the commit
accepts it and keeps the later time. A route whose binding changed or that was
removed, a catalog contact that appeared or went, or a trust that was revoked
or replaced refuses the commit. The credential broker applies the same rule to
each credential it serves. The selected route must still be in the active
trust, with the same address and device, or for an authenticated TCP route
the same host, at a time no earlier than the selection's. A catalog contact
never re-times a direct route the trust holds, and no write puts an older time
over a later one for the same binding. So a route's time only moves forward.
Neither check widens what is authorized: the RDMA proof, the pinned SPKI
fingerprint and the trust epoch decide that, and a re-stamp changes none of
them.

RotorFS fixes the selected transport before the mount starts. The transport
stays fixed for the life of a session. It does not change under a live
session, and there is no failover. After transport loss only a resume begins
a new session on the volume: one a person presses for, one the Agent starts
under [Automatic reconnect](#automatic-reconnect), or the one it starts when
one of a multi-link session's Thunderbolt links goes down while another stays
up. Without transport loss, only
[upgrading a connection](#upgrading-a-connection) ends a live session and
begins a new one, through the same resume.

The control walk that reaches a paired Mac, for a catalog, a trust verb or a
revocation, races its own candidates in the same order and validates each one
the same way. A candidate that the race cancels has at most completed a
pinned TLS handshake. The walk writes the request only over the route it
took, so a losing route carries no operation and authorizes nothing.

Connect is offered whether or not the peer is on the cable. That widens the
reach of the press, not its authority. The route walk is the same, in the
same order, and every route it may end on is one it authenticated: the pinned
SPKI, the exact active epoch and, on a direct route, the RDMA proof. A Mac
that a cable scan cannot see is reached only by a route that passed all of
that, or not at all.

### Reconnect

A Reconnect begins a new session on the same volume. It, and the connection
upgrade built on it, are the only things that can change the transport under
a mount. A person starts one by pressing Reconnect or Reconnect Now, or by
running `rotorfs connect` on an interrupted folder whose volume is still
mounted; the Agent starts the same one on its own under
[Automatic reconnect](#automatic-reconnect), after every
[faster-link handover](#upgrading-a-connection), and when one of a multi-link
session's Thunderbolt links goes down while another stays up.

The credential broker that a connection keeps across an interruption starts
unarmed and rejects every credential request. `rearmForResume()`, called by
the resuming session under the connection runtime lease, arms it for exactly
one credential, and that credential spends the arm. The arm is taken only
from the unarmed state, so no caller can arm a broker a second time once it
is serving a credential or has served one. A later press adopts the directory
into a new unarmed broker of its own. A resume therefore takes one arm, and
one arm buys one session: a press arms it, an automatic attempt does, or the
resume that follows a faster-link handover does.

The kept session directory is verified again before it is reused: a broker's
own name shape, this user's ownership and mode 0700. So reusing a path cannot
become a way to reach one. The directory is removed when the connection stops
for good. An Agent that is killed removes nothing, so the next Agent start
sweeps the broker root of every session directory that no mounted volume
names. The sweep applies the same verification, and it takes a directory only
after the socket in it proves dead. It also sweeps a directory with a name no
broker uses, but only if it is this user's own directory, not a link standing
where one was, and holds nothing beyond a broker's socket, telemetry page and
record of region names.
Anything else in it was written by something other than a broker, and it
stays. A live broker can be between binding its socket and publishing its
mount, so the sweep connects to each candidate socket first. A listener there is a live
broker whose module holds that exact path, and the directory stays. Only a
refused connect, an absent socket, or a path no socket could be is swept.
The sweep also unlinks the shared memory names that a session directory
with no live listener still records, in a directory it removes and in one a
mounted volume keeps ([App Sandbox](#app-sandbox)).

A rebind is authenticated on both sides again. The resuming session performs
the same pinned handshake and authenticated share resolution as a Connect,
on the route it selects now. It passes the mount's original read-write intent.
So a share downgraded to read-only refuses with `EROFS`, instead of serving a
writable mount read-only. The module checks the credential's share name,
share UUID and trust ID against its own and refuses a mismatch with `EPERM`.
Either refusal goes back to the broker as the resume's outcome. The resuming
session reports the folder as back only on that outcome. So a refused rebind
fails the reconnect, instead of clearing the interruption under a volume that
still fails every read. The broker accepts that report once, only while the
resume handoff it answers waits for one, and on the same socket under the
same checks as every other message.

The broker socket also enforces `LOCAL_PEERPID`. The process ID in the
module's mount URL is that of the Agent that made the mount. So no later Agent
can hand that volume a credential, and a mount left behind by an Agent that
restarted or shut down cannot be rebound at all. A revoked or revoking epoch
fails the broker's active-trust check. Every one of those refusals leaves the
volume mounted and failing, which is the state the eject answers.

### Automatic reconnect

**Reconnect folders automatically** in **Settings → Connections**, on by
default, lets the Agent arm the broker without a press. It changes who asks
for a resume, not what a resume is allowed to do. An automatic attempt starts
only where a press would be accepted. The volume must be one a person mounted
with Connect or `rotorfs connect`, still mounted and proved RotorFS's own, in
the Agent that
mounted it and kept its broker directory. The trust epoch must be active, the
connection not paused, and the module must not have refused this
interruption's resume for good. The attempt then runs the same pinned
handshake, the same authenticated share resolution with the mount's original
read-write intent, the same route walk and the same single arm as a press, and
the module checks the credential exactly as it checks one a press bought. An
automatic attempt never mounts a volume, so a folder still opens only when
someone selects Connect or runs `rotorfs connect`.

What the switch adds is armed windows a person did not ask for. Each attempt
arms the broker once and holds it for at most the two bounded waits of a
resume. The broker socket is in the App Group container, and the module's
`LOCAL_PEERPID` check and the credential's identity checks apply in every one
of those windows. Attempts are bounded in time: a ladder of waits from 2
seconds to 5 minutes for an hour, then only on an interface change. Between
computers a person paired, that is a trade the switch lets them make.
**Upgrade connections automatically** arms the broker without a press too,
whatever **Reconnect folders automatically** says, as the section below on
[upgrading a connection](#upgrading-a-connection) describes. So does the first
resume after one of a multi-link session's Thunderbolt links goes down while
another stays up, whatever either switch says. With both switches off, that
resume is the only one that gets a credential without a press.

### Upgrading a connection

**Use Faster Link** upgrades the connection of a running folder to a faster
route without an eject, and **Upgrade connections automatically** in
**Settings → Connections**, on by default, lets the Agent do the same on its
own. A connection upgrade is a handover followed by a resume. It changes when
a resume starts, not what the resume is allowed to do, and it never mounts a
volume.

A handover starts only where it can end in a resume: an active trust epoch; a
mounted, running and unpaused connection with no interruption and no resume
under way; and the broker directory and sharding policy the mount was made
with, still kept. The Agent checks the same conditions for a press and for a
handover it starts on its own.

The mounted volume keeps a standing handover-notice request open on its
broker socket. That request passes the same checks as every other broker
message: the module resolves the socket path and checks `LOCAL_PEERPID`
against the Agent that made the mount, and the broker checks that the caller
is this user and checks the protocol version and the connection ID. The
broker writes only the notice on it. On the notice, the volume holds every
new operation at admission, finishes the ones it already admitted, sends its
buffered writes on the old session, lets that session go and answers
`Drained`. It answers `Refused` and keeps its session while it is stopping,
while a hold is already running, once its session has failed, while a file
open on this Mac could not be opened again on the next session, such as one
deleted while open, or when the drain takes longer than 10 seconds or the
Agent stops waiting, which it does after 15 seconds. A refused handover leaves
the folder on its route.

After `Drained`, the Agent starts the same single-arm resume as a Reconnect:
the same kept-directory checks, pinned handshake, route walk and
authenticated share resolution with the mount's original read-write intent.
The module checks the credential as it checks any other. The volume holds
operations for at most 15 seconds after it let the old session go; they then
run on the new session, or meet the failed one as at any interruption. That
first resume runs whatever **Reconnect folders automatically** says; later
attempts, if it fails, follow that switch.

The Agent looks for a faster route 5, 15 and 45 seconds after a network
interface changes. Each look runs one Thunderbolt scan and, for a folder on
Wi-Fi whose Mac the scan did not find on the cable, a browse of that paired
Mac: the same pinned control walk as a catalog request. The Agent upgrades a
folder's connection on its own at most once for each interface change.

### Multiple links

Multi-link mode (**Use multiple Thunderbolt links** in **Settings →
Connections**, on by default) applies only to trusts that are already active.
It adds no way to establish trust: pairing runs only over the Thunderbolt
Bridge or a verified standalone Thunderbolt port, as the section on
[first trust](#first-trust) describes. A mount takes the share's grant on one
lane, on several, or on the ordinary route a connection takes when no lane
proves. It writes across lanes only where that grant allows writing. Every
lane must match the primary session's access flags, and auxiliary writes also
need a writable primary handle.

Each lane repeats pinned TLS to the same trust and share, and runs on a link
of its own route, with distinct local devices and both GIDs. A nonce-bound
RDMA endpoint proof made each link, to a peer with the same pinned
certificate. Auxiliary
sessions bind the primary session's random identifier and secret on their
pinned control channel. The secret alone is not authority. The same registry
generation and active-trust checks gate lane admission and the duplication of
open descriptors. No auxiliary path reopens a user-supplied filename. When one
lane ends, the group ends, and every lane is joined before the parent
generation can retire. A writable session's write lanes are held to the
same checks, with one difference: a write lane runs on the link of one of
the session's read lanes, and the server admits it only with that lane's
two GIDs and link ID, so it adds no route and no endpoint proof of its own.
A write lane accepts writes only. When a link goes down while another of the
session's links stays up, the folder then resumes on the links still up, as
the section on [automatic reconnect](#automatic-reconnect) describes.

These checks contain file sessions. They do not prevent an Ethernet loop in
the macOS network stack. The guide to
[Thunderbolt connections with IPv6](THUNDERBOLT_IPV6.md) explains how to take
each port out of every bridge on each Mac before adding a parallel cable, and
how to keep one cable attached while restoring a bridge.

### No fallback authority

RotorFS has no CA trust fallback, PSK, TOFU, bearer token, hostname authority
or unpinned compatibility path. Every TCP connection runs inside mutual TLS
1.3, and none falls back to plaintext. Only the pre-trust operations on the
cable accept a peer whose certificate is not pinned yet. File data and the
per-transaction control frames on RDMA are not encrypted; see [Data
protection limits](#data-protection-limits).

Saved connections do not mount on their own after login or restart. Each
mount performs a fresh pinned handshake and an authenticated resolution of
the stable remote share UUID.

## Disconnect and revocation

The app and the Agent run in the App Sandbox, which grants them no authority
to unmount a volume. So a person disconnects a mounted connection by ejecting
it, in Finder or with `rotorfs eject`, which runs outside the sandbox
([Command-line tool](#command-line-tool)). The app offers no Stop or
Disconnect. It sends the Agent's Stop only to dismiss an idle failure and as
the first step of **Forget Connection…**. Stop refuses a mounted connection
and names the eject, instead of attempting an unmount it cannot complete. It
still ends a session that has no volume on disk. Either eject is the system's
own: Disk Arbitration applies the system's busy and authorization rules, and
RotorFS holds no privilege of its own for it. Ejecting keeps the pairing and
saved connections.

After a transport loss, a session that ended, or an Agent restart, RotorFS
attempts no cleanup of its own. It reads the mount table and reports where the
volume stands. In each of those cases it reports Needs attention and never
claims that the folder was unmounted. RotorFS then watches for the person's
eject and settles the connection once the exact mount is proved absent. An
inspection it could not perform never counts as an absence, so the reconnect
fence fails closed.

Revoking a trust epoch ends every session with that peer. The session severs its credential relay
explicitly before it reports the stop. That is what contains the peer. The
relay does not end on its own, because both of its pumps hold it alive while
blocked on a read. Once the relay is severed, the volume is unreachable:
reads and writes fail at once instead of hanging. So the volume left in the
mount table cannot carry data to a peer that was just cut off.

That volume stays until the person ejects it, and the operation says so
instead of reporting failure. Containment does not wait for the eject.
Holding a revocation open until Finder is tidied would leave the epoch
unrevoked, and the remote peer unnotified, for as long as nobody ejected the
volume.

**Unpair…** first marks the exact epoch `revoking` and blocks new local
catalog, data and resume operations. RotorFS then ends inbound and outbound
sessions, removes the peer from each running share, saves a `revoked` record,
and sends an authenticated, idempotent revoke notice.

It then forgets that epoch's saved connections. It keeps only those that a
live session or an unproved volume still fences, and forgets each of them on
the maintenance pass that first proves its volume gone. Forgetting removes
records, never authority. It runs after the `revoked` record is saved, and a
refusal leaves a disabled record behind instead of failing a revocation that
is already complete. A revocation that arrives from the peer forgets the
records for that Mac the same way.

A revoked certificate may perform only revoke and revoke acknowledgment for
the same epoch. If the remote Mac is offline, RotorFS keeps a pending
acknowledgment and retries. A delayed revoke for an old epoch cannot affect a
later epoch.

If runtime removal is uncertain, RotorFS stops the affected share. It does
not report a successful revocation while an unmanaged process could admit the
peer.

## Local process authentication

The app reaches the per-user Agent through XPC constrained by code signing,
and the `rotorfs` command reaches it the same way, through a second listener
of its own ([Command-line tool](#command-line-tool)). The Agent hosts share
servers, connection sessions, the route probe and the trust proof on its own
threads. The FSKit broker uses a protected Unix socket in the App Group
container and a versioned credential contract. The extension accepts only a
private socket of this user, in a private session directory under the
container's broker root. It checks the socket's peer against the Agent process
ID that the mount resource names.

The Agent and the extension share one more thing for each RDMA data lane of
a mounted folder: a region of POSIX shared memory. The Agent owns the queue
pair, and the extension hands it read and write requests, and takes file
data, through the region. The Agent creates the region under a random name
in the shared-memory App Group ([App Sandbox](#app-sandbox)) and names it in
the lane's credential, with its length and the ID of the Agent's link. The
name is unlinked once the lane is attached, so nothing can open the region
afterwards. The extension maps the whole region writable, so the Agent
treats every byte of it as untrusted input that may change at any time. It
copies each request out before it checks it, takes a slot's address only
from an index it checked, and detaches that folder alone when a check
fails.

The file data of a read is not in the region. It stays in the slab of the
Agent's link, in the cells where the RDMA device wrote it, and the region
names each cell's place. That slab is shared memory too, with no name: the
Agent passes the extension a read-only descriptor of it over the lane's
relay, and the kernel refuses a writable mapping of that descriptor. So an
extension can read every cell that crosses its link, another folder's among
them, and can write none. The extensions are this product's and run as the
user who mounted the folders. With the slab's descriptor the Agent passes
one end of a pipe, which the extension holds for as long as it maps the
slab: the Agent gives the slots a folder held to another only once its own
end reads the end of the stream, so not on anything the extension says. A
region is bound to one channel of the link. The Agent takes that channel's
number from the config the server sends in answer to the extension's hello,
as the config passes through the Agent's relay, and never from the
extension, so an extension cannot name another folder's channel. The server
still applies every per-request check to that channel's session.

The relay also hands the extension one end of a pair of datagram sockets,
the lane's bell, with the first byte of the server's Accepted. The
extension sends a one-byte datagram on it when it hands the Agent a request
while the Agent's link thread naps or sleeps, which ends that wait. The
Agent takes nothing from a datagram but that it came, and reads a few at
most each time. A datagram can also pass descriptors, which macOS installs
in the process that reads it whatever that read asks for, so each read has
room for as many as one datagram can pass and closes them all. The
datagrams of an extension that sends more, with descriptors or without,
only keep the link's thread from waiting.

One link carries every folder this Mac mounts from a peer over a cable, so
what one folder's extension can do to the link is bounded too. Each of the
extension's connections to the peer runs through a relay in the Agent and
presents the Agent's certificate, and the first bytes it sends are a hello
the peer's server acts on. The relay vets that hello before the server has
it whole:

- No relay passes a hello that makes a link. Only the Agent sends one, on a
  connection of its own. From an extension it would make the peer retire
  every link it has to this Mac over the route.
- The relay of an RDMA data lane passes one hello only: the attaching hello
  of its own lane, which names the link the Agent attached the lane to and
  that link's route. A hello that names another link or another route
  would be answered as a link the peer has lost, and the Agent would retire
  the link under every folder on it. A relay of any other connection
  passes no attaching hello at all.

A hello a relay refuses ends that relay with nothing the server could act
on passed to it, and the lane it belonged to fails as one whose connection
ended. The relay writes one line to the log that names the rule that refused
the hello, one word of a fixed list, and nothing of the hello: no name, path,
GID or ID. So the hello a folder's extension sends can end that folder's own
lane and no other: it cannot make the peer retire the link, and it cannot
make the Agent retire it.

Since the first listener admits only the app, the Agent takes each poll that
arrives through it as the app's. The Agent uses such a poll only to decide
whether the app is running to announce an arriving pairing request itself,
never to decide what a client may do. A status request that arrives through
the second listener, from the `rotorfs` command, is never recorded as a poll.

The Agent owns process lifecycle. It performs every one of the app's
configuration, identity, discovery, trust and revocation operations itself,
over authenticated XPC. This separation keeps the app from becoming a Keychain
or configuration authority. The app, the extension and the `rotorfs` command
spawn no process, and the Agent spawns no helper process of RotorFS's own. The
physical proof of a trust transaction and the authenticated RDMA route probe
run in the Rust core on Agent threads, hosted by the Agent's Swift helper
host, and the Agent lists the RDMA devices in-process through librdma. The
only processes the Agent launches are two read-only macOS tools at fixed
paths, which read the state of the bridge interfaces on this Mac:

- `/sbin/ifconfig bridge0` reads whether the Thunderbolt Bridge has an active
  link, and which member port each hardware address in its address cache was
  seen on. The Agent runs it to discover peers, and to bind a trust request
  to the port it arrived on.
- `/sbin/ifconfig` with the name of each bridge interface on this Mac, such as
  `bridge0`, reads that bridge's member ports. The Agent runs it to tell a
  standalone Thunderbolt port from a bridge member, and to find the
  Thunderbolt Bridge members whose hardware addresses it advertises to peers.
- `/usr/sbin/ipconfig getifaddr bridge0` reads the IPv4 address of this Mac on
  the Thunderbolt Bridge. The Agent runs it for its readiness check, which
  reports that address and whether peer discovery can run.

Each runs under a time limit and inherits the Agent's sandbox. A reading
longer than 1 MiB is discarded.

RotorFS starts other software only through macOS. launchd starts the Agent
that the app registers, and macOS opens the app at login when the person turns
on Open at login. FSKit starts the file system extension when the Agent mounts
a connection. The Agent asks Launch Services to open the installed app, at
its place in Applications, when the person clicks one of its notifications. The app opens System Settings at a pane the
person asks for, and asks Finder to show a share's folder or a connected
volume. Nothing in RotorFS starts the `rotorfs` command: a person runs it, and
it asks the Agent to connect a folder and Disk Arbitration to unmount a
volume.

### App Sandbox

The app, the Agent and the FSKit extension each run in the App Sandbox; the
`rotorfs` command does not, as the next section explains. Each sandboxed
process may use the RotorFS App Group container. The Agent and the extension
also hold a second App Group, `<team>.rotorfs`, which the app does not. The
sandbox lets a process create or open POSIX shared memory only under a name
that starts with one of its groups, and this group is short enough to leave
room for a name. The Agent creates one such object for each RDMA data lane of
a mounted folder, and the lane's extension maps it ([Local process
authentication](#local-process-authentication)). The Agent records each name
in the broker's session directory before it creates the object, so that a name
an Agent left behind can be unlinked. Beyond that:

- The app may read and write a folder the person chooses.
- The Agent may make and accept network connections, read and write a folder
  the person chooses, keep app-scoped bookmarks, use the RotorFS identity
  Keychain group, mount FSKit volumes, open the RDMA device's user client,
  `IORDMAFamilyUC`, and read any path under `/Volumes/` through a read-only
  temporary sandbox exception
  (`com.apple.security.temporary-exception.files.absolute-path.read-only` for
  `"/Volumes/"`). At the sandbox layer that exception covers every volume under
  `/Volumes/`, not only RotorFS mounts: secondary internal volumes are not
  TCC-gated, and once the person allows the macOS Network Volumes prompt
  (`NSNetworkVolumesUsageDescription`), the TCC grant is recorded under
  `RotorFS` (`com.dev7a.RotorFS`, covering the app and its embedded
  `RotorFSAgent`) and covers all network volumes. Only the Agent's own checks
  in `CoreRust/src/kernel_advice.rs` confine its strictly read-only opens to
  its own `rotorfs` mounts (Read Only or Read & Write): before opening any
  path, the worker checks `statfs`, opens the mount root strictly read-only,
  verifies via `fstatfs` that the descriptor is a `rotorfs` mount matching its
  own broker source and mount point, and opens child files strictly with
  `O_RDONLY | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH`, re-verified by `fstatfs`,
  device, inode and length. The read-ahead worker holds no open descriptor
  while idle and never writes under `/Volumes/`. Separately, the FSKit
  extension (`CoreRust/src/volume_reads.rs`) publishes read-ahead hints only
  for files that this Mac does not have open for writing (tracked across
  reconnects and handovers via a persistent per-file `write_open` flag,
  including a `.readWriteWithCache` write-cache grant on a writable mount
  without opening a writable server handle) and that have no buffered or
  unsynchronized writes; `CoreRust/src/volume_backend.rs`,
  `CoreRust/src/volume.rs`, `CoreRust/src/volume_names.rs`,
  `CoreRust/src/reader.rs`, and `CoreRust/src/region.rs` withdraw any active
  hint immediately on a local write-open, write, truncation, rename, removal,
  revocation, unsolicited disconnect, or resume. macOS asks once for Network
  Volumes access the first time a folder uses Thunderbolt RDMA (on connect,
  reconnect or a faster-link upgrade; never over TCP) while **Read ahead in
  large files** is on in **Settings → Advanced**; turning that switch off
  pauses read-ahead on connected folders within about a second and skips the
  worker and prompt on new RDMA sessions, and declining the prompt falls back
  cleanly to ordinary reads.
- The extension is the FSKit module. It may make network connections. It
  holds no IOKit user-client exception and opens no RDMA device: the Agent
  owns the queue pair of every RDMA lane, and the extension reaches it only
  through the region the two share. The extension's process runs the link
  watcher too, which takes an IOKit notification for the RDMA peer
  interfaces that end and reads their properties from the I/O Registry. It
  opens no user client and registers no queue pair: it only notes which
  device lost its peer, and when. The extension also writes its own log lines
  to the unified log, the watcher's among them, under the rules in the
  [logs](#logs) section below.

### Command-line tool

`RotorFS.app/Contents/Helpers/rotorfs` is a command-line tool that connects a
folder and ejects its volume, for a Mac that a person reaches over SSH. A
person runs it; nothing in RotorFS starts it, and it starts no process.

**Its listener.** The Agent listens on a second Mach service,
`<team>.com.dev7a.RotorFS.ipc.command`, named below the same App Group as the
app's `<team>.com.dev7a.RotorFS.ipc.agent`, because the sandboxed Agent may
check in only to a name that begins with one of its groups. The listener's
code requirement admits the tool alone: an Apple-issued certificate chain
(`anchor apple generic`), the team as the leaf certificate's organizational
unit, and the tool's own signing identifier, `com.dev7a.RotorFS.command`. The
app does not pass it, and the tool does not pass the app's listener. As on the
first listener, the Agent then refuses a client whose effective user is not
its own, and every request before the client's handshake has negotiated the
service protocol version. The tool in turn requires the Agent's code
signature and refuses an Agent whose build identifier differs from its own, so
it works only with the Agent of the app it came in.

**Its requests.** The second listener exports a separate interface of six
requests: the handshake, the status, starting a saved connection, reconnecting
an interrupted connection through the interruption it names, connecting a
folder that a paired Mac shares, and refreshing the folder list of a paired
Mac. Each runs the same code as the app's request of the same name, under the
same checks, so the tool can do nothing that Connect, Reconnect and a catalog
refresh in the app cannot. The interface has no request that pairs, answers a
pairing request, unpairs, shares a folder or changes its access, opens the
folder chooser, asks for notification permission, upgrades a connection or
changes a setting, so a process that passes the requirement still cannot reach
any of those. The Agent cancels a request whose client goes away, as it does
for the app. A status the tool reads is never recorded as one of the app's
polls ([Local process authentication](#local-process-authentication)), so a
tool that polls in a loop does not hold back the banner of an arriving pairing
request.

**Why it is not sandboxed.** The Agent cannot unmount a volume, and macOS
lets only an unsandboxed process unmount a volume that another process
mounted. So the tool runs outside the App Sandbox, signed with Developer ID
and the hardened runtime, and claims no entitlements: no App Group, no
Keychain group and no FSKit capability. It holds no RotorFS identity, reads no
configuration and mounts nothing itself, and it reaches only the Agent of the
user who runs it, through the second listener.

**What it ejects.** The kernel's mount table lists the mounts of every user,
so the tool first keeps only the records with the file system type `rotorfs`
whose source names, as its broker socket, an absolute path in this user's
broker root, `~/Library/Group Containers/<team>.com.dev7a.RotorFS.ipc/b/`; a
record that names no socket counts as another user's. The Agent mounts each
of this user's volumes through a socket there, and the extension refuses a
socket outside its own user's broker root
([Local process authentication](#local-process-authentication)), so another
user's volume never matches. Of those records, the tool ejects only the one
whose source names the identifier of one of this user's saved connections,
and it takes the mount point from that record, never from its command line.
Disk Arbitration's description of the disk must name the same type and mount
point. Before it unmounts, the tool lists the processes this user can see
that have files open on the volume, itself included. It stops if there are
any, if it cannot read the list, or if the list takes longer than the eject's
time limit, unless the person adds `--force`: an unmount that fails on a busy
volume can leave its connection unable to read until the volume is ejected.
It unmounts through Disk Arbitration in its own process, under the
authorization rules of macOS, which refuse a standard account over SSH
because that session cannot show the administrator prompt.

### Updates

A person updates RotorFS by dragging the new RotorFS onto Applications. The
running Agent keeps its old image, and the new app cannot use it. That Agent
retires itself only when two checks pass. The Agent bundle at the place it
started from must validate against the team and Agent signing identifier it
was started with, with its nested code and every architecture. The app around
it must validate against the same team and the app's signing identifier. A
bundle anyone else signed, or a partial copy, leaves it running. A build with
no team never retires.

A replaced Agent then waits until nothing is in use: no RotorFS volume of this
user on this Mac, and no session from another Mac on a folder this Mac
shares. Anything else in flight holds it for at most six minutes. It then runs
its orderly stop, and launchd starts the installed Agent.

While it waits, it keeps a marker of mode 0600 at the top of the App Group
container. The marker holds the Agent's process ID, the boot it runs in, and
counts of what it waits for. A starting Agent removes any marker it finds, and
an Agent removes its own when it exits. The app reads the marker only after
its XPC client, which checks the Agent's code signature, could not reach the
Agent or found another build. It believes the marker only while the marker is
from this boot and the process it names is alive. It reads it without
following links, and only while it is a small regular file. The marker only
chooses the words the app shows, that RotorFS is finishing an update. It
grants nothing and starts nothing.

### Removing the app

Removing RotorFS must end what it shares. A person removes it by dragging it
to the Trash, whether or not they empty the Trash, or by deleting it. The
running Agent keeps its old image, so it would go on serving the folders this
Mac shares to paired computers until logout, and at the next login macOS may
start it again from the copy in the Trash. An Agent whose app is not installed
stops instead. Installed means the app it started from is the one at
`/Applications/RotorFS.app`, the only place RotorFS runs from, compared by
device and inode: an app in the Trash is not installed, whether or not the
Trash is emptied, and neither is a copy anywhere else. Once its app has not
been installed for ten seconds, the Agent stops sharing whatever is in use:
it closes its listeners, ends the sessions other computers hold and stops peer
control, then exits. An Agent that starts from an app that is not installed
never starts sharing. An update leaves the installed place empty for
milliseconds, and whatever stands there within the ten seconds is checked as
an update is. The Agent cannot unregister its own login item, so RotorFS can
stay listed under Login Items & Extensions until the person removes it
there. A build with no team does not stop this way, as it never retires.

An Agent that launchd started from a copy that is not installed leaves a
note of mode 0600 at the top of the App Group container, holding its process
ID and boot. launchd's job goes on naming that copy, so the app, running as
the installed copy, registers the Agent again when it finds a note from this
boot: the one time it unregisters an enabled Agent. Unlike the update
marker, this note makes the app act, so it is read the same careful way and
removed as it is read. Only a process in the App Group, which only code
signed by the RotorFS team may join, can write it, and the most a forged
note can do is make the app register the Agent again once, which restarts
it.

## Filesystem confinement

The server pins one root directory and uses descriptor-relative, no-follow
filesystem operations. It validates names and request sizes before it touches
the file system. Server-issued handles keep open-unlink lifetime without
accepting client paths outside the share root.

The Agent holds the access grant for every share. Except for the Agent's
read-only `/Volumes/` exception above (used only to issue kernel read-ahead on
its own mounts), a sandboxed process can read only what it was granted itself,
so the Agent mints its own app-scoped bookmark for each shared folder. The
folder comes from one of two places:

- The person chooses it in the Agent's own open panel.
- The person selects it in Finder and chooses the **Share with RotorFS…**
  service. The app then receives temporary access to that one folder from
  Finder. It checks that the folder is a plain directory, not a file, package,
  alias or symbolic link. It passes the access to the Agent as a transient
  bookmark that is never saved, and releases its own access once the Agent
  has replied.

Either way, the Agent mints its bookmark while the temporary grant is held.
It returns the bookmark to the app as an opaque value and takes it back with
the share, resolving it again before it saves. The app keeps no lasting access
to the folder. At every hosted launch, the Agent resolves the bookmark without
mounting volumes or showing dialogs, starts security-scoped access before it
opens the root, and releases that access only after the server exits. The
bookmark leaves the configuration only as that opaque value, on the
authenticated XPC channel to the app.

## Data protection limits

TLS 1.3 protects peer control, session setup, metadata operations, and file
data over TCP. An authenticated TCP session keeps all of its control and data
on TLS, on any link.

File data that moves over RDMA on the Thunderbolt cable is not encrypted. The
RDMA certificate proof authenticates the physical peer, but it does not
encrypt later RDMA traffic.

On an RDMA session, each lane's per-transaction read and write control travels
as fixed-size RDMA SEND frames on the queue pair of the link the lane runs
on, next to the file data. Two computers keep one such queue pair over a route,
in their Agents. It carries every folder they share over that route, in both
directions. These are the read requests and acknowledgments, the write requests, the
write window acknowledgments and the final write result. Like the data, these
frames rely on the physical cable and the connection's nonce-bound RDMA proof,
not on cryptography. Each frame carries a CRC32, a magic and version, and names
its lane's channel and its request. Every frame also carries a sequence
number of its link. The receiver requires that number to advance by one, and
the server requires each new request identifier of a lane to increase. A
server-to-client frame must name the write the client is waiting
on. These checks detect corruption, loss and replay within a connection, but
they are not keyed. They would not stop a party able to inject frames into the
queue pair, and RotorFS does not rely on the RDMA provider to check a frame's
sender.

Such a party could do more than alter data in flight. A forged frame could
start a read of a file that a session on that link has open, or a write to a
file it has open for writing, on the serving Mac. The server applies every check it applies to
the same request over TLS: registry generation and trust admission, the
handle's membership in this session's table, a writable handle for writes,
refusal of mutations on a read-only share, and file bounds. A frame that fails
validation ends its lane, or the link with every lane on it. Anyone who can observe the cable can read the
handles, offsets and lengths in these frames, as they can read the file
payloads. They can also read the attributes that a final write result
carries: the item type, size and allocated size, the file's item ID (its
inode number), mode, owner and group IDs, link count and modification time,
and the number of bytes written.

Session setup, metadata operations and session errors stay on pinned TLS. So
do the proof's challenge, confirmation and acceptance. The proof's client and
server frames are the two RDMA SENDs that cross the cable, and they carry the
nonce and both GIDs. The TLS channel remains each session's liveness anchor.

RotorFS is built for Mac computers whose users pair and trust each other,
joined by a Thunderbolt cable they control. Someone who can observe that cable
can read RDMA file data and the RDMA control frames. Someone who can inject
frames into a link's queue pair can alter data in flight and, within the checks
above, start reads and writes on files that the sessions on that link have
open. No setting turns
RDMA off: Connect tries the cable first whenever it is there. Over TCP, peer
control and file data run inside mutual, pinned TLS 1.3. Someone else on the
network cannot read or alter them, or pose as a paired Mac. Addresses, ports,
timing, transfer sizes and the DNS-SD announcement stay visible.

## Logs

RotorFS writes diagnostics only to the macOS unified log, under the subsystem
`com.dev7a.RotorFS`. It writes no log files and sends no logs or telemetry off
the Mac. The macOS frameworks log under their own subsystems, by their own
rules.

A line names its event in fixed words and shows only these values in readable
form:

- the random UUIDs RotorFS gives shares, connections, events and RDMA device
  enumerations
- states, reasons, stages, signal names and transport names from fixed lists
- counts, sizes, durations, timestamps, performance counters, and generation,
  request, lane and interface-index numbers
- errno values, error domains and codes, process and user IDs, and exit
  statuses
- numeric file identifiers and I/O Registry IDs
- the names of local network interfaces and RDMA devices

Everything else is private: file and folder names, paths and mount points,
share names, Mac and peer names, addresses, identity fingerprints, trust and
notification identifiers, code-signing team identifiers, and the text of
errors. macOS shows a private value as `<private>` unless a configuration
profile installed on that Mac enables private data. As a backstop, the test
suite checks the Swift log lines by the names of their values alone: it
refuses a line that makes public a value whose name marks it as a path, a
mount point, a name, a host, a URL or endpoint, an address, a fingerprint, a
trust or team identifier, a secret, a message, or an error, its description or
its user info. The log lines of the share server, the link watcher, the links, the Agent's
relay and the kernel read-ahead worker come from the Rust core and carry only
fixed stages and words, errnos, counters, and RDMA device names and numbers;
code review checks them, and the core's own tests check that a relay's line
names one rule and nothing of the hello. A link writes its counts at info under
the category `link`, at most once a second while it is busy: `link_profile`,
with the name of its RDMA device, the counts and times of its turns, naps,
sleeps and wakes, and the counts of what held it polling, and
`link_client_profile`, with how long the requests of the folders this Mac
mounts waited for the Agent and for the serving Mac, in counts and nanoseconds.
The kernel read-ahead worker logs lifecycle and counter lines under the same
`link` category (`kernel_advice ready`, `kernel_advice scans=... calls=...
last_calls=...`, and `kernel_advice disabled errno=...`), and the Agent logs
`kernel_advice_start` and `kernel_advice_skip` with fixed access and reason
words under `connection-health`, all with no file names, paths or mount
points.

## Privacy

RotorFS sends nothing to its developer or to any server. It connects only to
other Mac computers. It announces itself on the local network, as the section on
[discovery](#discovery-on-the-local-network) describes, and it sends file
data, file attributes and the size and free space of a shared folder's volume
only to a Mac this Mac is paired with. It has no analytics, no crash reporting
and no tracking.

The app, the Agent and the FSKit extension each carry a privacy manifest,
`Contents/Resources/PrivacyInfo.xcprivacy`. Each one declares no tracking and
no collected data. Each one also lists the categories of Apple
required-reason APIs that its executable uses, with the reason Apple approves
for each. The Rust core is a static library linked into the Agent and the
extension, so their manifests cover its calls. The extension links the Rust
share server too, but only the Agent runs it: the extension reads no disk
space and no attributes of shared files itself, and shows what the serving
Mac reports.

| Bundle | Category | Reason | What RotorFS uses it for |
| --- | --- | --- | --- |
| App | User defaults | `CA92.1` | The app's own settings, such as **Show in menu bar** and the view the window was left on. |
| App | User defaults | `1C8F.1` | The settings that the app, the Agent and the extension share in the RotorFS App Group, such as **Use multiple Thunderbolt links** and notifications. |
| App | File timestamps | `C617.1` | Files in the RotorFS App Group container, such as the note the Agent leaves after an update. |
| App | System boot time | `35F9.1` | Elapsed time, such as the wait before it registers the Agent again. |
| Agent | User defaults | `CA92.1` | The folder that the person last chose to share. |
| Agent | User defaults | `1C8F.1` | The settings in the RotorFS App Group. |
| Agent | File timestamps | `C617.1` | The configuration, the broker's sockets and the update notes in RotorFS's containers. |
| Agent | File timestamps | `3B52.1` | The items in a folder that the person chose to share. The share server reports their attributes, modification times included, to the paired Mac that opens the share. |
| Agent | Disk space | `85F4.1` | The size and free space of a shared folder's volume. The Agent reads them only to answer the statfs request of the paired Mac that opened the share, and sends them only in that reply, over the cable or the local network, so Finder on that Mac can show them for the mounted volume. |
| Agent | System boot time | `35F9.1` | The grace periods the Agent counts after its app is replaced or removed. |
| Extension | User defaults | `1C8F.1` | **Use an extra processor core for small reads**, **Recheck missing items from other computers** and **Watch for items removed on other computers**, from the RotorFS App Group. |
| Extension | File timestamps | `C617.1` | The broker's socket and its folders in the RotorFS App Group container. |

Four reads fall outside these reasons, and none of the values leaves the Mac.
The app reads the system's folder color, `AppleIconAppearanceTintColor`, so
that its folder tiles match Finder folders. The Agent compares the device
and inode of the installed `RotorFS.app`, of its own executable and of its own
`Info.plist` with those it started from, to notice a replacement. When the
Agent opens a session on a shared folder, it reads the type of the folder's
volume with `fstatfs`, the call that also reports disk space, to check which
file system it serves. And when the Agent drives kernel read-ahead on its own
mounted volume under `/Volumes/`, it calls `statfs`, `fstatfs` and `fstat` to
verify the mount type, source, mount point, device, inode and file length
before advising.

## Configuration and reset

Schema 7 is the first released configuration schema. A change to the
configuration format ships a migration from the last released schema. The
test suite loads a frozen schema-7 configuration and checks that it reads
back unchanged, so a format change cannot land without its migration.

RotorFS reads its configuration only from a private directory (mode 0700) and
a private regular file (mode 0600). A configuration RotorFS cannot read is
refused and left untouched, and nothing rewrites it on a read path. That
covers a damaged configuration, one with the wrong mode, and one that a newer
RotorFS saved. RotorFS then offers **Reset RotorFS…** in the sidebar of the
Connections view, in the menu bar item and in **Settings → Status**, and only
in that state.

The reset asks for confirmation first. It refuses while a shared folder or a
connection is running, and while a RotorFS volume of this user is mounted. It
reads the mount table before it changes anything, and again just before it
erases. When the only problem is the mode of RotorFS's own directory or file,
the reset restores the private mode and keeps the configuration. In every
other case it erases the configuration. A directory or file that another user
could write to counts as such a case, because nobody can vouch for what it
holds, and the reset makes it private first. The erase forgets the folders
this Mac shares, its saved connections and the computers it is paired with. The
reset then sweeps the broker root under the same proofs as an Agent start. It
keeps the folders and their files, the identity of this Mac in the Keychain, and
RotorFS preferences. A Mac that was paired with this one keeps its trust
record until someone chooses **Unpair…** for this Mac there.

## Protocol versions

- Configuration schema 7
- Service XPC 32
- Share setup/data 34
- FSKit broker 17
- Local share control 2
- Peer control 4

Unknown or malformed versions fail closed at every boundary.
