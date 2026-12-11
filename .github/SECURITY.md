# Security policy

## Report a vulnerability

Please report security problems privately, through GitHub's
[private vulnerability reporting](https://github.com/dev7a/rotorfs/security/advisories/new),
not in a public issue. Only you, the developer and anyone the developer
invites to help fix it can see the report.

Include what you can of:

- the RotorFS build, from **Settings → Status**, and the macOS version on
  each Mac involved;
- what an attacker needs: a Mac on the same network, a Mac on the cable, a
  trusted Mac, or a local account;
- the steps to reproduce the problem, and what it lets an attacker read,
  change or stop.

You'll get an answer in the report. Fixes ship in a new release, and the
advisory is published once the release is out.

## Supported versions

Security fixes go into the latest release only.

## How RotorFS is meant to be secure

The [security model](../docs/SECURITY.md) describes pairing, identities,
encryption and confinement, including what RotorFS deliberately doesn't
protect: file data that moves over RDMA on the Thunderbolt cable isn't
encrypted.
