# Thunderbolt connections with IPv6

RotorFS discovers, pairs and connects over a standalone Thunderbolt port that
has an IPv6 link-local address. It also works over the IPv4 Thunderbolt Bridge
that macOS sets up by default. Once two computers have paired over a cable,
they can also connect over Ethernet or Wi-Fi. The app has no IPv6 setting:
RotorFS discovers the network configuration, whether you set it up with
RDMALink or by hand.

File data that moves over RDMA on the Thunderbolt cable is not encrypted. TLS
1.3 protects peer control, session setup and file data over TCP. The
[security model](SECURITY.md) describes both in full.

When two or more standalone ports join the same two computers, RotorFS reads
and writes a folder over every Thunderbolt link whose RDMA route it has proved,
up to four. One such link is enough to open the folder. This multi-link mode is
on by default. To turn it off, switch off **Use multiple Thunderbolt links**
in **Settings → Connections**. A change applies after you eject the folder in
Finder and connect again. Set up every port you will use on each Mac before
you add a second cable.

## Why configure a standalone port?

macOS normally groups Thunderbolt network ports in a bridge. Removing a port
from that bridge gives it its own IP interface and a scoped IPv6 address, such
as `fe80::1234%en6`. macOS assigns the address, so you do not need to reserve
an IPv4 subnet. The `%en6` suffix names the interface on the Mac that makes the
connection. The other Mac may use a different interface name.

One cable works over the bridge. Two or more cables between the same two
computers need standalone ports, because parallel cables between bridges can
create an Ethernet forwarding loop. This risk comes from the network topology,
not from RotorFS. IPv6, stopping RotorFS or selecting one data path does not
stop the bridge from forwarding frames. The Apple technote
[TN3205: Low-latency communication with RDMA over Thunderbolt](https://developer.apple.com/documentation/technotes/tn3205-low-latency-communication-with-rdma-over-thunderbolt)
explains how IP networking, RDMA and bridge loops relate.

A standalone port must be absent from every bridge on **both computers**,
including an inactive bridge, so the separation holds if a bridge is enabled
later. Keep only one Thunderbolt networking cable attached while you configure
or restore either Mac.

## Configure each Mac

If the ports are already set up, start at
[Verify and pair](#verify-and-pair).

Use [RDMALink](https://github.com/dev7a/rdmalink) on each Mac. It shows every
Thunderbolt port where it physically is. It takes the port you pick out of
every bridge it is in, and gives the port a network service of its own with
IPv4 off and IPv6 set to **Link-local only**. It keeps an undo note for each
port it changes, so it can put the port back the way it found it. It sets up
only Mac computers with Thunderbolt 5, which RDMA over Thunderbolt needs
anyway. RotorFS never invokes it.

You need macOS 27, RDMA over Thunderbolt switched on (see
[Install](../README.md#install)) and administrator access. Eject any
RotorFS volumes before you change the network configuration. The two computers
do not need to be paired first.

1. Connect one Thunderbolt networking cable.
2. On each Mac, open RDMALink and set up the port the cable is in. To use more
   than one link, select every other port you will use in the same pass.
   RDMALink sets up several ports at once, and it sets up a port with nothing
   plugged in. Do not assume that the port numbers match between the two
   computers.
3. Wait for macOS to publish the IPv6 link-local address of the port with the
   cable.
4. Pair over this one cable, as described in
   [Verify and pair](#verify-and-pair) below. Then connect each additional
   cable, only between ports you set up in step 2 on both computers. Those ports
   are out of every bridge, so the cables cannot form a loop.

To configure a port by hand instead, open System Settings → Network → Action
menu → Manage Virtual Interfaces. Edit Thunderbolt Bridge and remove the port
from its members, but keep the bridge and its other settings. See the Apple
[bridge configuration guide](https://support.apple.com/guide/mac-help/mh43557/mac).
Then add a network service for the port with IPv4 off and IPv6 set to
**Link-local only**. Repeat this for every port you will use.

## Verify and pair

Open RotorFS on both computers. Each Mac appears in the other's window before
any folder is mounted. Select **Pair…** in the panel for the other Mac to open
the pairing sheet. Compare its pairing code with the one on the other Mac, and
select **Pair** on each Mac. RotorFS verifies the TLS identity and completes
its one-time RDMA proof before the two computers are paired. Open a shared
folder and confirm that the app reports Thunderbolt. Use the volume in Finder
or any other app. The share's Read Only or Read & Write setting still applies.

On each standalone port, RotorFS announces the Mac on that port alone, so a
Mac with two standalone ports publishes one Bonjour record per cable.

You can leave both cables attached while you pair. Two cables between the same
two computers are two links to one Mac, so each Mac shows the other only once
and pairs over the link on its port that comes first by interface name, such as
`en5` before `en7`. With more than one link, the pairing sheet names that
port, for example `Pairing over Thunderbolt 4.` The name is the one macOS gives
the port's network interface, as the Thunderbolt Bridge member list in Manage
Virtual Interfaces shows it. It is not the name of the network service
RDMALink creates for the port. The number is the port's number on this Mac,
not a Thunderbolt version. Where macOS gives the port no name, the sheet shows
its interface name, such as `en5`. The pairing runs over the port the sheet
names. If that port's cable is removed, or a second cable appears while the
sheet is open, the request is refused. Select **Try Again**, and the sheet
names the port the next attempt runs over. Pairing over one port does not
limit the others: once the two computers are paired, a folder can use every
link, as described for multi-link mode at the top of this page.

If you move a cable to another port that is set up on both computers and click
**Connect**, RotorFS uses the port the cable is in now. Nothing needs
restarting. Give RotorFS a moment to find the new port first. When you connect,
it does not try a saved route on a port that is down, so it does not wait on
the port the cable left. If the port now holds a cable to another paired Mac,
it does not try the route saved for the first Mac there either, once this Mac
has paired with that other Mac, or connected one of its folders, over the port.

Computers that are already paired do not need to pair again. When RotorFS
connects or reconnects a folder, it looks for fresh standalone routes, even
when the other Mac still answers over Ethernet. It saves a new standalone route
only after it proves the RDMA route. If discovery fails on one port, RotorFS
keeps the routes it found on the other ports. Canceling, or a denied Local
Network permission, ends the attempt. The full route rules are in the security
model, under [Trusted route selection](SECURITY.md#trusted-route-selection).

## Troubleshooting

- **No IPv6 address:** check that the port's service is enabled, IPv6 is
  Link-local only, and the cable is active. An address that macOS marks
  tentative, duplicated or detached is not ready.
- **Mac is missing or Pair… is unavailable:** on both computers, check which
  bridge, if any, the port is in, whether RDMA over Thunderbolt is available,
  and whether RotorFS has Local Network permission. RotorFS pairs only over a
  port it can prove is standalone, or over the Thunderbolt Bridge. An
  arbitrary Ethernet interface cannot be used for the first pairing.
- **Ethernet is selected:** IP reachability alone does not prove RDMA. Check
  the port in RDMALink on both computers, and confirm that both run the same
  build. If both ports are set up and RotorFS still connects over Ethernet,
  open an [issue on GitHub](https://github.com/dev7a/rotorfs/issues) with the
  build identifier from **Settings → Status**. The app has no log control; the
  background service's logs are for developers, as described below.
- **Port changed:** give RotorFS a moment to find the new port before you try
  again. A stored `%en6` scope cannot be applied to another local port or
  copied from the other Mac.

For developer diagnostics, the background service, `RotorFSAgent`, logs
`direct_discovery_failed` in the `com.dev7a.RotorFS` subsystem's `connection`
category when a port's browse fails. The log shows the local interface name
and the DNS-SD error code, and keeps the free-form error detail private. An
empty browse that succeeds is not a failed browse, and it does not prove that
a physical link is absent.

## Restore the original setup

Keep only one Thunderbolt cable attached. On each Mac, use RDMALink to put the
port back. It restores the port the way it found it, from the undo note it
kept. If you configured a port by hand, restore it by hand: remove its network
service, then add the port back to Thunderbolt Bridge in Manage Virtual
Interfaces.

## Validate a build on two Mac computers

Automated tests and a successful build do not exercise IPv6 RDMA, pairing
between signed apps or Finder I/O. To check them, use two Mac computers and a
test folder for the share, because step 3 changes and removes files. Install
the same build on both and note its build identifier from **Settings →
Status**. Start with one cable. A second cable is needed only for multi-link
reads and writes.

1. Start with two computers that are not paired. If they are, choose
   **Unpair…** first. Check that each Mac discovers the other over standalone
   IPv6. Compare the pairing code and select **Pair** on both computers.
2. Browse the folders the other Mac shares and connect one. Read a file and
   compare its hash with the original.
3. On a Read & Write share, create, overwrite, rename and remove files. On a
   Read Only share, check that each of these changes is refused.
4. Eject the volume in Finder and connect again.
5. Remove the cable while a volume is mounted, then select **Reconnect** on
   the interrupted volume.
6. Move the cable to another configured port and connect again.
7. Cancel a pairing on one Mac. Then start another and answer it with
   **Decline** on the other Mac.
8. Choose **Unpair…** while a folder from the other Mac is open.
9. With the cable out, check that Connect falls back to the network.
10. Check that a Mac with no volume mounted stays visible while the direct
    link is up.
11. Put both computers back in their IPv4 Thunderbolt Bridge configuration, as
    described in [Restore the original setup](#restore-the-original-setup)
    above, and repeat pairing and mounting over it.
