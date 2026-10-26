//! Server ownership is local to the transport process. Swift remains the durable
//! trust authority and supplies authorization updates through existing messages.
mod changes;
mod connection;
mod host;
mod owner;
mod platform;
pub(crate) use changes::{Poll, payload as changes_payload};
pub(crate) use host::uuid;
pub(crate) use owner::{Role, Server};
use std::ffi::c_int;

header_constants! {
    TLControlPhaseTimeoutSeconds: c_int = 10;
    TLShareMaximumAuthorizedPeers: c_int = 128;
    // The levels of the host's log callback.
    RotorFSServerLogInfo: c_int = 0;
    RotorFSServerLogError: c_int = 1;
}
// The server's own bounds: how long it keeps a resumable session whose
// connection dropped, its sessions, the admissions in flight in all and for
// one fingerprint, how long a control request may take to read, and how long
// termination waits.
#[allow(non_upper_case_globals)]
pub(crate) const TLShareResumeGraceSeconds: c_int = 30;
#[allow(non_upper_case_globals)]
pub(crate) const TLShareServerMaximumSessions: c_int = 256;
#[allow(non_upper_case_globals)]
pub(crate) const TLShareServerMaximumAdmissions: c_int = 16;
#[allow(non_upper_case_globals)]
pub(crate) const TLShareServerMaximumAdmissionsPerFingerprint: c_int = 4;
#[allow(non_upper_case_globals)]
pub(crate) const TLShareServerControlTimeoutSeconds: c_int = 5;
#[allow(non_upper_case_globals)]
pub(crate) const TLShareServerTerminationTimeoutSeconds: c_int = 1;

core_layout! {
    RotorFSServerPeer(host::Peer): size 144, align 1 {
        trust: 0,
        fingerprint: 16,
        device: 80,
    }
    RotorFSServerFaults(host::Faults): size 8, align 8 {
        injectedStatus = injected_status: 0,
    }
    RotorFSServerHostConfig(host::HostConfig): size 128, align 8 {
        root: 0,
        share: 4,
        name: 24,
        readOnly = read_only: 32,
        address: 40,
        port: 48,
        peers: 56,
        peerCount = peer_count: 64,
        telemetry: 72,
        events: 80,
        control: 84,
        channel: 88,
        context: 96,
        log: 104,
        fastReads = fast_reads: 112,
        faults: 120,
    }
    RotorFSServerChange(host::Change): size 16, align 8 {
        path: 0,
        flags: 8,
    }
}
