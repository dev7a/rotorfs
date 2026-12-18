//! The physical peer proof: its configuration at its header offsets, its
//! records byte for byte, the frame checks one by one, and both roles
//! proving each other over a socketpair channel table and two made-up
//! devices joined as two Macs' ports, with frames tampered on the way, a
//! peer that presents another certificate, an identity copy that fails, an
//! exchange that fails at each of its steps, and a stop; and both roles run
//! whole, from the endpoint each opens to the receipt each writes. A thread
//! that runs a proof reads a clock that stands still (helper::tests), so no
//! deadline passes while it waits for the other party.
use super::*;
use crate::{
    endpoint::tests::{CREATION, REFUSED_QP},
    helper::tests::{
        EventFile, Mac, SOCKETS, Socket, freeze, linked, moves, pair, release, stderr_of,
    },
    ibv,
};
use errno::{Errno, set_errno};
use std::{
    io::{Read, Write},
    mem::offset_of,
    os::{fd::OwnedFd, unix::net::UnixStream},
    sync::{PoisonError, atomic::Ordering::SeqCst},
    thread,
};

const TRANSACTION: [u8; 16] = [
    0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x41, 0x11, 0x81, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11,
];
const TRUST: [u8; 16] = [
    0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x42, 0x22, 0x82, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22,
];
const CHALLENGE: [u8; 32] = {
    let mut challenge = [0; 32];
    let mut index = 0;
    while index < 32 {
        challenge[index] = index as u8;
        index += 1;
    }
    challenge
};
const CLIENT_FINGERPRINT: &[u8; 64] =
    b"c11e47c11e47c11e47c11e47c11e47c11e47c11e47c11e47c11e47c11e47c11e";
const SERVER_FINGERPRINT: &[u8; 64] =
    b"5e7e45e7e45e7e45e7e45e7e45e7e45e7e45e7e45e7e45e7e45e7e45e7e45e7e";
const CLIENT_CERTIFICATE: &[u8] = &[0x30, 0x02, 0x01, 0x01];
/// A certificate of the largest length a frame carries.
const SERVER_CERTIFICATE: &[u8] = &[0x5a; CERTIFICATE];
const CLIENT_GID: [u8; 16] = [0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2];
const SERVER_GID: [u8; 16] = [0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1];

/// The certificate a Mac presents over TLS, or why it cannot read it.
struct Local {
    certificate: &'static [u8],
    error: c_int,
    message: &'static str,
}
const PRESENTS_CLIENT: Local = Local {
    certificate: CLIENT_CERTIFICATE,
    error: 0,
    message: "",
};
const PRESENTS_SERVER: Local = Local {
    certificate: SERVER_CERTIFICATE,
    error: 0,
    message: "",
};
unsafe extern "C" fn local_certificate(
    context: *mut c_void,
    out: *mut u8,
    length: *mut usize,
    message: *mut c_char,
    message_bytes: usize,
) -> c_int {
    // SAFETY: the test's Local, and the run's outputs.
    unsafe {
        let local = &*context.cast::<Local>();
        let text = &local.message.as_bytes()[..local.message.len().min(message_bytes - 1)];
        ptr::copy_nonoverlapping(text.as_ptr(), message.cast(), text.len());
        *message.add(text.len()) = 0;
        if local.error != 0 {
            return local.error;
        }
        if *length < local.certificate.len() {
            return libc::EMSGSIZE;
        }
        ptr::copy_nonoverlapping(local.certificate.as_ptr(), out, local.certificate.len());
        *length = local.certificate.len();
    }
    0
}
fn config(
    server: bool,
    events: c_int,
    channel: *mut c_void,
    stop: &AtomicI32,
    local: &Local,
) -> Config {
    Config {
        device: c"made_up".as_ptr(),
        transaction: TRANSACTION,
        trust: TRUST,
        challenge: CHALLENGE,
        server,
        events,
        channel_io: &SOCKETS,
        channel,
        stop,
        context: ptr::from_ref(local).cast_mut().cast(),
        local_certificate: Some(local_certificate),
    }
}
/// A frame as `role` sends it, carrying CLIENT_CERTIFICATE.
fn wire(role: u32) -> [u8; WIRE] {
    let mut wire = [0; WIRE];
    put_u32(&mut wire, 0, protocol::TLPeerProofMagic as u32);
    put_u32(&mut wire, 4, protocol::TLPeerProofVersion as u32);
    put_u32(&mut wire, 8, role);
    wire[16..32].copy_from_slice(&TRANSACTION);
    wire[32..48].copy_from_slice(&TRUST);
    wire[48..80].copy_from_slice(&CHALLENGE);
    wire[80..82].copy_from_slice(&4u16.to_be_bytes());
    wire[CERTIFICATE_AT..CERTIFICATE_AT + 4].copy_from_slice(CLIENT_CERTIFICATE);
    wire
}

#[test]
fn configuration_keeps_its_header_offsets() {
    for (field, offset) in [
        (offset_of!(Config, device), 0),
        (offset_of!(Config, transaction), 8),
        (offset_of!(Config, trust), 24),
        (offset_of!(Config, challenge), 40),
        (offset_of!(Config, server), 72),
        (offset_of!(Config, events), 76),
        (offset_of!(Config, channel_io), 80),
        (offset_of!(Config, channel), 88),
        (offset_of!(Config, stop), 96),
        (offset_of!(Config, context), 104),
        (offset_of!(Config, local_certificate), 112),
        (
            CERTIFICATE_AT,
            offset_of!(protocol::TLPeerProofWire, certificate),
        ),
    ] {
        assert_eq!(field, offset);
    }
}

/// The server's readiness and the receipt, byte for byte, the challenge in
/// lowercase hexadecimal; the receipt ID is a version 4 UUID that is neither
/// identifier.
#[test]
fn records_are_byte_for_byte() {
    let stop = AtomicI32::new(0);
    let events = EventFile::new();
    let ready_config = config(true, events.fd(), ptr::null_mut(), &stop, &PRESENTS_SERVER);
    let ready = "{\"event\":\"peer_proof_ready\",\"port\":49152,\
                 \"transactionID\":\"11111111-1111-4111-8111-111111111111\",\
                 \"trustID\":\"22222222-2222-4222-8222-222222222222\",\
                 \"challenge\":\"000102030405060708090a0b0c0d0e0f\
                 101112131415161718191a1b1c1d1e1f\"}\n";
    assert_eq!(ready_line(&ready_config, 49152), ready);
    // SAFETY: a complete configuration; the export writes the same line.
    unsafe {
        assert_eq!(RotorFSPeerProofReady(&ready_config, 49152), 0);
        assert_eq!(RotorFSPeerProofReady(&ready_config, 0), libc::EINVAL);
        assert_eq!(RotorFSPeerProofReady(ptr::null(), 49152), libc::EINVAL);
        let mut zero = config(true, events.fd(), ptr::null_mut(), &stop, &PRESENTS_SERVER);
        zero.transaction = [0; 16];
        assert_eq!(RotorFSPeerProofReady(&zero, 49152), libc::EINVAL);
    }
    assert_eq!(events.text(), ready);
    let closed = config(true, 999_999, ptr::null_mut(), &stop, &PRESENTS_SERVER);
    // SAFETY: as above; the descriptor is not open.
    assert_eq!(unsafe { RotorFSPeerProofReady(&closed, 1) }, libc::EBADF);
    let receipt = [
        0x33, 0x33, 0x33, 0x33, 0x33, 0x33, 0x43, 0x33, 0x83, 0x33, 0x33, 0x33, 0x33, 0x33, 0x33,
        0x33,
    ];
    assert_eq!(
        receipt_line(&ready_config, SERVER_FINGERPRINT, &receipt),
        format!(
            "{{\"peerFingerprint\":\"{}\",\
             \"transactionID\":\"11111111-1111-4111-8111-111111111111\",\
             \"trustID\":\"22222222-2222-4222-8222-222222222222\",\
             \"challenge\":\"000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f\",\
             \"receiptID\":\"33333333-3333-4333-8333-333333333333\"}}\n",
            std::str::from_utf8(SERVER_FINGERPRINT).unwrap()
        )
    );
    let mut seen = std::collections::HashSet::new();
    for _ in 0..1000 {
        let id = receipt_id(&ready_config);
        assert_eq!((id[6] >> 4, id[8] >> 6), (4, 2));
        assert!(id != TRANSACTION && id != TRUST && id != [0; 16]);
        assert!(seen.insert(id));
    }
}

/// A frame this build does not speak is a protocol error: another magic or
/// version, a reserved word set, no certificate, a certificate longer than
/// the field, or bytes after it.
#[test]
fn malformed_and_other_version_frames_are_protocol_errors() {
    let stop = AtomicI32::new(0);
    let config = config(false, 0, ptr::null_mut(), &stop, &PRESENTS_CLIENT);
    let server = SERVER;
    assert_eq!(validate_wire(&config, &wire(server), server), Ok(()));
    let malformed: [fn(&mut [u8; WIRE]); 8] = [
        |w| w[3] ^= 1,
        |w| put_u32(w, 4, protocol::TLPeerProofVersion as u32 + 1),
        |w| w[15] = 1,
        |w| w[83] = 1,
        |w| w[80..82].fill(0),
        |w| w[80..82].copy_from_slice(&(CERTIFICATE as u16 + 1).to_be_bytes()),
        |w| w[CERTIFICATE_AT + 4] = 1,
        |w| w[WIRE - 1] = 1,
    ];
    for change in malformed {
        let mut frame = wire(server);
        change(&mut frame);
        assert_eq!(validate_wire(&config, &frame, server), Err(libc::EPROTO));
    }
    let mut longest = wire(server);
    longest[80..82].copy_from_slice(&(CERTIFICATE as u16).to_be_bytes());
    longest[CERTIFICATE_AT..].fill(0x5a);
    assert_eq!(validate_wire(&config, &longest, server), Ok(()));
}

/// A frame from another proof (another challenge, transaction or trust), or
/// in this Mac's own role, is refused as a mismatch; a frame carries exactly
/// one certificate.
#[test]
fn replayed_transcript_and_role_mismatches_are_refused() {
    let stop = AtomicI32::new(0);
    let fresh = config(false, 0, ptr::null_mut(), &stop, &PRESENTS_CLIENT);
    let mismatched: [fn(&mut [u8; WIRE]); 4] = [
        |w| w[48] ^= 0x80,
        |w| w[79] ^= 1,
        |w| w[16] ^= 1,
        |w| w[47] ^= 1,
    ];
    for change in mismatched {
        let mut frame = wire(SERVER);
        change(&mut frame);
        assert_eq!(validate_wire(&fresh, &frame, SERVER), Err(libc::EACCES));
    }
    assert_eq!(
        validate_wire(&fresh, &wire(SERVER), CLIENT),
        Err(libc::EACCES)
    );
    assert_eq!(
        validate_wire(&fresh, &wire(CLIENT), SERVER),
        Err(libc::EACCES)
    );
    let frame = wire(SERVER);
    assert!(certificate_matches(&frame, CLIENT_CERTIFICATE));
    assert!(!certificate_matches(&frame, &[0x30, 0x02, 0x01, 0x02]));
    assert!(!certificate_matches(&frame, &CLIENT_CERTIFICATE[..3]));
    assert!(!certificate_matches(
        &frame,
        &[0x30, 0x02, 0x01, 0x01, 0x00]
    ));
    let mut empty = frame;
    empty[80..82].fill(0);
    assert!(!certificate_matches(&empty, &[]));
    // The largest certificate is compared whole: one that differs in its
    // first, a middle or its last byte is another certificate.
    let mut longest = frame;
    longest[80..82].copy_from_slice(&(CERTIFICATE as u16).to_be_bytes());
    longest[CERTIFICATE_AT..].copy_from_slice(SERVER_CERTIFICATE);
    assert!(certificate_matches(&longest, SERVER_CERTIFICATE));
    for at in [0, CERTIFICATE / 2, CERTIFICATE - 1] {
        let mut other = SERVER_CERTIFICATE.to_vec();
        other[at] ^= 1;
        assert!(!certificate_matches(&longest, &other));
    }
    assert!(fingerprint_valid(CLIENT_FINGERPRINT) && fingerprint_valid(&[b'F'; 64]));
    assert!(!fingerprint_valid(&[b'g'; 64]) && !fingerprint_valid(&[b'a'; 63]));
}

/// One side of a proof: the Mac, the certificate it presents, what its
/// channel's TLS peer presents and the errnos its copies of that return, the
/// challenge it holds, and its stop.
struct Party<'a> {
    mac: &'a mut Mac,
    server: bool,
    presents: &'a Local,
    sees: (&'a [u8; 64], &'a [u8]),
    copy_errors: (c_int, c_int),
    challenge: [u8; 32],
    stop: &'a AtomicI32,
}
impl Party<'_> {
    /// The party's channel over `end`, and its configuration over that
    /// channel writing to `events`.
    fn configure(&self, end: OwnedFd, events: c_int) -> (*mut c_void, Config) {
        let mut socket = Socket::new(end, self.sees.0, self.sees.1);
        socket.copy_errors = self.copy_errors;
        let channel = socket.into_channel();
        let mut config = config(self.server, events, channel, self.stop, self.presents);
        config.challenge = self.challenge;
        (channel, config)
    }
}
/// Proves `party`'s peer over its end of the channel. A party that fails
/// stops the other, as the other Mac's coordinator ends a proof whose peer
/// gave up.
fn run(party: Party, end: OwnedFd, other: &AtomicI32) -> Proved {
    let (channel, config) = party.configure(end, 2);
    // SAFETY: a complete configuration with a static device name.
    let proof = unsafe { Proof::new(&config) }.unwrap();
    let result = proof.prove(party.mac.endpoint());
    if result.is_err() {
        other.store(1, SeqCst);
    }
    // SAFETY: the run's channel, which nothing uses any more.
    unsafe { release(channel) };
    result
}
/// Proves `party`'s peer as run() does, but a failure stops no one: for a
/// party that fails after its peer's last step, which the peer finishes on
/// its own.
fn run_alone(party: Party, end: OwnedFd, _: &AtomicI32) -> Proved {
    run(party, end, &AtomicI32::new(0))
}
/// What a party learned: the peer's fingerprint, or why it failed.
type Proved = Result<[u8; 64], Failed>;
/// Both roles over one wire, each run by `side` on a thread of its own
/// whose clock stands still: (client, server) results, and the Macs.
fn both<T: Send>(
    change: impl FnOnce(&mut Party, &mut Party),
    wire: impl FnOnce(&crate::helper::tests::Wire),
    side: impl Fn(Party, OwnedFd, &AtomicI32) -> T + Sync,
) -> (T, T, [Mac; 2]) {
    let (link, [mut client_mac, mut server_mac]) = linked(FRAME, [CLIENT_GID, SERVER_GID]);
    wire(&link);
    let stops = [AtomicI32::new(0), AtomicI32::new(0)];
    let mut client = Party {
        mac: &mut client_mac,
        server: false,
        presents: &PRESENTS_CLIENT,
        sees: (SERVER_FINGERPRINT, SERVER_CERTIFICATE),
        copy_errors: (0, 0),
        challenge: CHALLENGE,
        stop: &stops[0],
    };
    let mut server = Party {
        mac: &mut server_mac,
        server: true,
        presents: &PRESENTS_SERVER,
        sees: (CLIENT_FINGERPRINT, CLIENT_CERTIFICATE),
        copy_errors: (0, 0),
        challenge: CHALLENGE,
        stop: &stops[1],
    };
    change(&mut client, &mut server);
    let (client_end, server_end) = pair();
    let (client, server) = thread::scope(|scope| {
        let server = scope.spawn(|| {
            let _clock = freeze();
            side(server, server_end, &stops[0])
        });
        let client = scope.spawn(|| {
            let _clock = freeze();
            side(client, client_end, &stops[1])
        });
        (client.join().unwrap(), server.join().unwrap())
    });
    (client, server, [client_mac, server_mac])
}
/// Both roles proving each other over one wire.
fn prove_both(
    change: impl FnOnce(&mut Party, &mut Party),
    wire: impl FnOnce(&crate::helper::tests::Wire),
) -> (Proved, Proved, [Mac; 2]) {
    both(change, wire, run)
}
fn stopped() -> Proved {
    Err(Failed::new(libc::EINTR, "the peer proof was stopped"))
}

/// Each role proves the other: the endpoints cross over the channel, each
/// queue pair moves to RTR toward the other's and then to RTS, the frames
/// cross over RDMA, and each learns the fingerprint of the certificate its
/// peer presented over TLS, the largest a frame carries included. Every slab
/// is zero afterwards.
#[test]
fn both_roles_prove_each_other() {
    let (client, server, macs) = prove_both(|_, _| {}, |_| {});
    assert_eq!(client, Ok(*SERVER_FINGERPRINT));
    assert_eq!(server, Ok(*CLIENT_FINGERPRINT));
    assert_eq!(
        moves(macs[0].qp()),
        [(ibv::IBV_QPS_RTR, macs[1].qp()), (ibv::IBV_QPS_RTS, 0)]
    );
    assert_eq!(
        moves(macs[1].qp()),
        [(ibv::IBV_QPS_RTR, macs[0].qp()), (ibv::IBV_QPS_RTS, 0)]
    );
    assert!(macs.iter().all(|mac| mac.slab.iter().all(|&b| b == 0)));
}

/// The server refuses a client whose frame does not check out, as the proof
/// coordinator reads it, and the client stops with it; a client refuses a
/// server's frame the same way after the server is done.
#[test]
fn a_frame_that_does_not_check_out_ends_the_proof() {
    let invalid = || Failed::new(libc::EACCES, "rotorfs_peer_proof_error=invalid_proof");
    let identity = || {
        Failed::new(
            libc::EACCES,
            "rotorfs_peer_proof_error=peer_identity_mismatch",
        )
    };
    // A frame replayed from another proof: another challenge.
    let (client, server, _) = prove_both(|client, _| client.challenge[0] ^= 0x80, |_| {});
    assert_eq!((client, server), (stopped(), Err(invalid())));
    // The other role, and another version, on the wire.
    let (client, server, _) =
        prove_both(|_, _| {}, |wire| wire.tamper(0, |f| f[11] = SERVER as u8));
    assert_eq!((client, server), (stopped(), Err(invalid())));
    let (client, server, _) = prove_both(|_, _| {}, |wire| wire.tamper(0, |f| f[7] ^= 2));
    assert_eq!(
        (client, server),
        (
            stopped(),
            Err(Failed::new(
                libc::EPROTO,
                "rotorfs_peer_proof_error=invalid_proof"
            ))
        )
    );
    // Padding after the frame's record.
    let (client, server, _) = prove_both(|_, _| {}, |wire| wire.tamper(0, |f| f[FRAME - 1] = 1));
    assert_eq!(
        (client, server),
        (
            stopped(),
            Err(Failed::new(
                libc::EPROTO,
                "the physical proof exchange failed"
            ))
        )
    );
    // A certificate in the frame that is not the one TLS saw, and a TLS peer
    // that presented another certificate than the frame carries.
    let (client, server, _) = prove_both(
        |_, _| {},
        |wire| wire.tamper(0, |f| f[CERTIFICATE_AT + 3] ^= 1),
    );
    assert_eq!((client, server), (stopped(), Err(identity())));
    let (client, server, _) =
        prove_both(|_, server| server.sees.1 = &SERVER_CERTIFICATE[..4], |_| {});
    assert_eq!((client, server), (stopped(), Err(identity())));
    let (client, server, _) = prove_both(|_, server| server.sees.0 = &[b'z'; 64], |_| {});
    assert_eq!((client, server), (stopped(), Err(identity())));
    // A TLS peer whose certificate or fingerprint copy fails, though it
    // wrote what the peer presented.
    let (client, server, _) = prove_both(|_, server| server.copy_errors.1 = libc::EIO, |_| {});
    assert_eq!((client, server), (stopped(), Err(identity())));
    let (client, server, _) = prove_both(|_, server| server.copy_errors.0 = libc::EIO, |_| {});
    assert_eq!((client, server), (stopped(), Err(identity())));
    // The server's frame, checked by the client once the server is done: a
    // field, and the last byte of the largest certificate a frame carries.
    // The server's SEND completes once it lands in the client's receive, so
    // the server finishes on its own, and the client's failure stops no
    // one: a stop could reach the server before it sees that completion.
    let (client, server, macs) = both(|_, _| {}, |wire| wire.tamper(1, |f| f[20] ^= 1), run_alone);
    assert_eq!((client, server), (Err(invalid()), Ok(*CLIENT_FINGERPRINT)));
    assert!(macs.iter().all(|mac| mac.slab.iter().all(|&b| b == 0)));
    let (client, server, _) = both(
        |_, _| {},
        |wire| wire.tamper(1, |f| f[CERTIFICATE_AT + CERTIFICATE - 1] ^= 1),
        run_alone,
    );
    assert_eq!((client, server), (Err(identity()), Ok(*CLIENT_FINGERPRINT)));
}

/// What a run asked to open: (device, GID, message bytes, depth).
type Opened = (String, Option<[u8; 16]>, u32, u32);
/// Runs `party` whole, opening its endpoint on its Mac and writing to an
/// event file of its own: the result, what it asked to open, and the records
/// it wrote. A party that fails stops the other, as in run().
fn run_whole(
    party: Party,
    end: OwnedFd,
    other: &AtomicI32,
) -> (Result<(), Failed>, Vec<Opened>, String) {
    let events = EventFile::new();
    let (channel, config) = party.configure(end, events.fd());
    // SAFETY: a complete configuration with a static device name.
    let proof = unsafe { Proof::new(&config) }.unwrap();
    let mut opened = Vec::new();
    let result = proof.run(|device, gid, message, depth| {
        opened.push((
            device.to_str().unwrap().to_owned(),
            gid.copied(),
            message,
            depth,
        ));
        Ok(party.mac.endpoint())
    });
    if result.is_err() {
        other.store(1, SeqCst);
    }
    // SAFETY: the run's channel, which nothing uses any more.
    unsafe { release(channel) };
    (result, opened, events.text())
}

/// A run opens one 4096-byte frame on the device it is named, on whatever
/// route the device carries, proves the peer, and writes one receipt: the
/// peer's fingerprint, the proof's identifiers and a version 4 receipt ID
/// of its own. A run whose proof fails writes nothing.
#[test]
fn both_roles_run_whole_and_write_their_receipts() {
    let (client, server, macs) = both(|_, _| {}, |_| {}, run_whole);
    let stop = AtomicI32::new(0);
    for ((result, opened, records), fingerprint) in
        [(client, SERVER_FINGERPRINT), (server, CLIENT_FINGERPRINT)]
    {
        assert_eq!(result, Ok(()));
        assert_eq!(opened, [("made_up".to_owned(), None, 4096, 1)]);
        let expected = receipt_line(
            &config(false, 0, ptr::null_mut(), &stop, &PRESENTS_CLIENT),
            fingerprint,
            &[0; 16],
        );
        // The receipt ID's 36 characters end the record, before `"}` and
        // the newline.
        let id = records.len().saturating_sub(39);
        assert_eq!(records.len(), expected.len());
        assert_eq!(
            (&records[..id], &records[id + 36..]),
            (&expected[..id], "\"}\n")
        );
        let id = &records[id..id + 36];
        assert!(id != "00000000-0000-0000-0000-000000000000");
        assert_eq!((&id[14..15], &id[8..9]), ("4", "-"));
    }
    assert!(macs.iter().all(|mac| mac.slab.iter().all(|&b| b == 0)));
    let (client, server, _) = both(|client, _| client.challenge[0] ^= 0x80, |_| {}, run_whole);
    assert_eq!(
        (client.0, server.0),
        (
            stopped().map(drop),
            Err(Failed::new(
                libc::EACCES,
                "rotorfs_peer_proof_error=invalid_proof"
            ))
        )
    );
    assert_eq!((client.2.as_str(), server.2.as_str()), ("", ""));
}

/// A Mac that cannot read its own certificate names why on standard error
/// and fails the exchange with the copy's errno.
#[test]
fn a_local_certificate_that_cannot_be_read_fails_the_exchange() {
    const MISSING: Local = Local {
        certificate: &[],
        error: libc::EACCES,
        message: "the identity is not in the keychain",
    };
    let mut results = None;
    let written =
        stderr_of(|| results = Some(prove_both(|client, _| client.presents = &MISSING, |_| {})));
    let (client, server, _) = results.unwrap();
    assert!(written.contains("the identity is not in the keychain\n"));
    assert_eq!(
        client,
        Err(Failed::new(
            libc::EACCES,
            "the physical proof exchange failed"
        ))
    );
    assert_eq!(server, stopped());
}

/// A scripted peer on the other end of the channel: it reads this Mac's
/// endpoint, then answers with `answer`, or closes for none. The proof runs
/// on this thread, whose clock stands still while it waits for the peer.
fn exchange_with(
    mac: &mut Mac,
    server: bool,
    stop: &AtomicI32,
    answer: Option<[u8; PEER_BYTES]>,
) -> (Proved, [u8; PEER_BYTES]) {
    let _clock = freeze();
    let (ours, theirs) = pair();
    let mut theirs = UnixStream::from(theirs);
    let peer = thread::spawn(move || {
        let mut sent = [0; PEER_BYTES];
        theirs.read_exact(&mut sent).unwrap();
        // A stopped proof may have closed before the answer arrives. The
        // channel stays open until the proof gives up.
        if let Some(answer) = answer
            && theirs.write_all(&answer).is_ok()
        {
            let _ = theirs.read(&mut [0; 1]);
        }
        sent
    });
    let channel = Socket::new(ours, SERVER_FINGERPRINT, SERVER_CERTIFICATE).into_channel();
    let config = config(server, 2, channel, stop, &PRESENTS_CLIENT);
    // SAFETY: a complete configuration with a static device name.
    let result = unsafe { Proof::new(&config) }
        .unwrap()
        .prove(mac.endpoint());
    // SAFETY: the run's channel; releasing it ends the peer's last read.
    unsafe { release(channel) };
    (result, peer.join().unwrap())
}

/// The endpoint exchange fails one step at a time and says which, with its
/// errno: a peer that closed, a record this build does not speak, a queue
/// pair the device will not connect, and a stop.
#[test]
fn the_endpoint_exchange_names_the_step_that_failed() {
    let (_, [mut mac, other]) = linked(FRAME, [CLIENT_GID, SERVER_GID]);
    let (result, sent) = exchange_with(&mut mac, false, &AtomicI32::new(0), None);
    assert_eq!(
        result,
        Err(Failed::new(
            libc::ECONNRESET,
            format!(
                "the peer endpoint was not received: {}",
                helper::strerror(libc::ECONNRESET)
            )
        ))
    );
    // The record sent is the local one, as a share peer.
    let mut expected = mac.peer;
    put_u32(&mut expected, 0, protocol::TLSharePeerMagic as u32);
    put_u32(&mut expected, 4, protocol::TLShareProtocolVersion as u32);
    assert_eq!(sent, expected);
    let mut range = other.peer;
    let (result, _) = exchange_with(&mut mac, false, &AtomicI32::new(0), Some(range));
    assert_eq!(
        result,
        Err(Failed::new(
            libc::EPROTO,
            format!(
                "the peer endpoint was not a peer wire this build speaks: {}",
                helper::strerror(libc::EPROTO)
            )
        ))
    );
    put_u32(&mut range, 0, protocol::TLSharePeerMagic as u32);
    put_u32(&mut range, 4, protocol::TLShareProtocolVersion as u32);
    mac.device.qp.qp_num = REFUSED_QP;
    let mut outcome = None;
    let written = stderr_of(|| {
        outcome = Some(exchange_with(
            &mut mac,
            true,
            &AtomicI32::new(0),
            Some(range),
        ))
    });
    assert!(written.contains("QP transition to RTR failed\n"));
    assert_eq!(
        outcome.unwrap().0,
        Err(Failed::new(
            libc::EBUSY,
            format!(
                "the queue pair could not connect to the peer endpoint: {}",
                helper::strerror(libc::EBUSY)
            )
        ))
    );
    let (result, _) = exchange_with(&mut mac, false, &AtomicI32::new(1), Some(range));
    assert_eq!(result, stopped());
}

/// A server whose receive the device refuses fails before the exchange.
#[test]
fn a_refused_receive_fails_the_server_before_the_exchange() {
    unsafe extern "C" fn refuse(
        _: *mut ibv::ibv_qp,
        _: *mut ibv::ibv_recv_wr,
        _: *mut *mut ibv::ibv_recv_wr,
    ) -> c_int {
        set_errno(Errno(libc::ENOMEM));
        libc::ENOMEM
    }
    unsafe extern "C" fn unused_send(
        _: *mut ibv::ibv_qp,
        _: *mut ibv::ibv_send_wr,
        _: *mut *mut ibv::ibv_send_wr,
    ) -> c_int {
        panic!("nothing is sent")
    }
    unsafe extern "C" fn empty(_: *mut ibv::ibv_cq, _: c_int, _: *mut ibv::ibv_wc) -> c_int {
        0
    }
    let mut device = ibv::fake::Device::new(unused_send, refuse, empty, 1);
    let mut slab = vec![0u8; FRAME];
    let endpoint = Endpoint {
        owner: ptr::null_mut(),
        view: device.view(slab.as_mut_ptr(), FRAME, FRAME),
        peer: [0; PEER_BYTES],
        fence: std::sync::Arc::new(crate::fence::Fence::new()),
        _link: None,
    };
    let stop = AtomicI32::new(0);
    let config = config(true, 2, ptr::dangling_mut(), &stop, &PRESENTS_SERVER);
    // SAFETY: a complete configuration with a static device name.
    let proof = unsafe { Proof::new(&config) }.unwrap();
    let mut result = None;
    let written = stderr_of(|| result = Some(proof.prove(endpoint)));
    assert!(written.contains("ibv_post_recv failed\n"));
    assert_eq!(
        result.unwrap(),
        Err(Failed::new(
            libc::ENOMEM,
            "the peer proof receive could not be posted"
        ))
    );
}

/// A proof's endpoint is watched on its device: once IOKit reports the
/// device's peer interface ended, the link watcher fences the endpoint, and
/// the proof is refused at its first post, which the device never sees. The
/// watch ends with the endpoint.
#[test]
fn a_proof_whose_device_lost_its_peer_posts_nothing() {
    unsafe extern "C" fn unused_receive(
        _: *mut ibv::ibv_qp,
        _: *mut ibv::ibv_recv_wr,
        _: *mut *mut ibv::ibv_recv_wr,
    ) -> c_int {
        panic!("nothing is received")
    }
    unsafe extern "C" fn unused_send(
        _: *mut ibv::ibv_qp,
        _: *mut ibv::ibv_send_wr,
        _: *mut *mut ibv::ibv_send_wr,
    ) -> c_int {
        panic!("nothing is sent")
    }
    unsafe extern "C" fn empty(_: *mut ibv::ibv_cq, _: c_int, _: *mut ibv::ibv_wc) -> c_int {
        0
    }
    crate::iokit_hooks::interface(b"rdma_test61", 361);
    let mut device = ibv::fake::Device::new(unused_send, unused_receive, empty, 1);
    let mut slab = vec![0u8; FRAME];
    let endpoint = Endpoint::watched(
        c"rdma_test61",
        ptr::null_mut(),
        device.view(slab.as_mut_ptr(), FRAME, FRAME),
        [0; PEER_BYTES],
    );
    assert_eq!(crate::iokit_hooks::end(Some(361)), 0);
    assert!(endpoint.fence.is_set() && endpoint.fence.lost());
    let stop = AtomicI32::new(0);
    let config = config(true, 2, ptr::dangling_mut(), &stop, &PRESENTS_SERVER);
    // SAFETY: a complete configuration with a static device name.
    let proof = unsafe { Proof::new(&config) }.unwrap();
    let mut result = None;
    let written = stderr_of(|| result = Some(proof.prove(endpoint)));
    assert!(written.contains("ibv_post_recv refused: the RDMA lane is fenced\n"));
    assert_eq!(
        result.unwrap(),
        Err(Failed::new(
            libc::ENOTCONN,
            "the peer proof receive could not be posted"
        ))
    );
    assert_eq!(
        crate::link_watch::lost(b"rdma_test61"),
        0,
        "the watch ended"
    );
}

/// The export refuses an incomplete configuration and a missing channel,
/// and fails when the device cannot be opened, naming why on standard
/// error. Its failure text is cut to the buffer.
#[test]
fn the_export_refuses_what_it_cannot_run() {
    let stop = AtomicI32::new(0);
    let run = |config: Option<&Config>, bytes: usize| {
        let mut failure = [0x55 as c_char; 64];
        // SAFETY: the configuration or null, and a writable buffer.
        let error = unsafe {
            RotorFSPeerProofRun(
                config.map_or(ptr::null(), ptr::from_ref),
                failure.as_mut_ptr(),
                bytes,
            )
        };
        // SAFETY: the export terminated what it wrote.
        let text = unsafe { CStr::from_ptr(failure.as_ptr()) };
        (error, text.to_str().unwrap().to_owned())
    };
    let invalid = (libc::EINVAL, "invalid peer proof configuration".to_owned());
    assert_eq!(run(None, 64), invalid);
    let changes: [fn(&mut Config); 7] = [
        |c| c.device = ptr::null(),
        |c| c.events = -1,
        |c| c.transaction = [0; 16],
        |c| c.trust = [0; 16],
        |c| c.trust = c.transaction,
        |c| c.channel_io = ptr::null(),
        |c| c.local_certificate = None,
    ];
    for change in changes {
        let mut changed = config(false, 2, ptr::dangling_mut(), &stop, &PRESENTS_CLIENT);
        change(&mut changed);
        assert_eq!(run(Some(&changed), 64), invalid);
    }
    let unconnected = config(false, 2, ptr::null_mut(), &stop, &PRESENTS_CLIENT);
    assert_eq!(
        run(Some(&unconnected), 64),
        (
            libc::EACCES,
            "the peer proof has no authenticated channel".to_owned()
        )
    );
    assert_eq!(
        run(Some(&unconnected), 9),
        (libc::EACCES, "the peer".to_owned())
    );
    // No made-up devices are installed on this thread, so the device list
    // cannot be read.
    let _creation = CREATION.lock().unwrap_or_else(PoisonError::into_inner);
    let connected = config(false, 2, ptr::dangling_mut(), &stop, &PRESENTS_CLIENT);
    let mut result = None;
    let written = stderr_of(|| result = Some(run(Some(&connected), 64)));
    assert!(written.contains("ibv_get_device_list failed\n"));
    assert_eq!(
        result.unwrap(),
        (
            libc::ENODEV,
            "the local RDMA device could not be opened".to_owned()
        )
    );
}
