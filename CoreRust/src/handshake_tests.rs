//! The lane admission decision over every way a lane credential can differ
//! from its primary or collide with a sibling, the metadata relay's alias
//! check over real paths and symlinks, and what an attaching lane takes for
//! its Accepted, its config's place and its region.
use super::*;
use crate::reader::Share;
use std::{
    ffi::{CString, OsStr},
    fs,
    os::unix::{ffi::OsStrExt, fs::symlink},
    path::PathBuf,
};

const TRUST: [u8; 16] = *b"trust-identifier";
const SHARE: [u8; 16] = *b"share-identifier";

fn credential(lane: u8) -> Box<Credential> {
    // SAFETY: a plain record of integers and byte arrays, valid when zeroed.
    let mut value: Box<Credential> = Box::new(unsafe { std::mem::zeroed() });
    value.name[..4].copy_from_slice(b"Test");
    value.name_length = 4;
    value.trust = TRUST;
    value.share = SHARE;
    value.client = [0x30 + lane; 16];
    value.server = [0x40 + lane; 16];
    let device = format!("rdma_lane{lane}");
    value.device[..device.len()].copy_from_slice(device.as_bytes());
    value.device_length = device.len() as u16;
    value
}
fn primary() -> Route {
    let mut root = credential(0);
    let device = b"rdma_root";
    root.device = [0; 64];
    root.device[..device.len()].copy_from_slice(device);
    root.device_length = device.len() as u16;
    root.client = [0x11; 16];
    root.server = [0x22; 16];
    Route::of(&root)
}

#[test]
fn a_lane_must_name_the_share_with_the_primary_s_access_and_a_route_of_its_own() {
    let share = Share {
        name: b"Test",
        trust: Some(TRUST),
        share: Some(SHARE),
    };
    let route = primary();
    let first = credential(1);
    let admitted = [first.clone_box()];
    assert!(lane_admissible(&share, &route, false, &[], &first));
    assert!(lane_admissible(
        &share,
        &route,
        false,
        &admitted,
        &credential(2)
    ));
    type Fault = (&'static str, fn(&mut Credential));
    let faults: [Fault; 12] = [
        ("the primary's client GID", |c| c.client = [0x11; 16]),
        ("the primary's server GID", |c| c.server = [0x22; 16]),
        ("the primary's device", |c| {
            c.device = [0; 64];
            c.device[..9].copy_from_slice(b"rdma_root");
            c.device_length = 9;
        }),
        ("the first lane's client GID", |c| c.client = [0x31; 16]),
        ("the first lane's server GID", |c| c.server = [0x41; 16]),
        ("the first lane's device", |c| {
            c.device = [0; 64];
            c.device[..10].copy_from_slice(b"rdma_lane1");
            c.device_length = 10;
        }),
        ("another share", |c| c.share = *b"another-share-id"),
        ("another trust", |c| c.trust = *b"another-trust-id"),
        ("another name", |c| c.name[0] = b'B'),
        ("write access", |c| c.writable = true),
        ("authenticated TCP", |c| c.tcp = true),
        ("lanes of its own", |c| c.lane_count = 1),
    ];
    for (fault, apply) in faults {
        let mut second = credential(2);
        apply(&mut second);
        assert!(
            !lane_admissible(&share, &route, false, &admitted, &second),
            "a lane with {fault} is refused"
        );
    }
    // A primary that asked for no route shares none with any lane.
    let tcp = Route::of(&{
        let mut value = credential(0);
        value.tcp = true;
        value.device_length = 0;
        *value
    });
    assert!(lane_admissible(&share, &tcp, false, &[], &first));
}

impl Credential {
    fn clone_box(&self) -> Box<Credential> {
        // SAFETY: a plain record; a bitwise copy is a valid value.
        Box::new(unsafe { std::ptr::read(self) })
    }
}

/// A directory mkdtemp made under /private/tmp, removed with its contents.
struct Temporary(PathBuf);
impl Temporary {
    fn new() -> Self {
        let mut template = b"/private/tmp/rotorfs-alias.XXXXXX\0".to_vec();
        // SAFETY: a writable terminated template.
        assert!(!unsafe { libc::mkdtemp(template.as_mut_ptr().cast()) }.is_null());
        template.pop();
        Self(PathBuf::from(OsStr::from_bytes(&template)))
    }
    fn path(&self, relative: &str) -> Vec<u8> {
        self.0.join(relative).as_os_str().as_bytes().to_vec()
    }
}
impl Drop for Temporary {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[test]
fn a_metadata_relay_aliasing_a_data_relay_is_the_same_socket() {
    let directory = Temporary::new();
    fs::create_dir_all(directory.0.join("b/ABC123")).unwrap();
    fs::write(directory.0.join("b/ABC123/s"), []).unwrap();
    symlink(directory.0.join("b"), directory.0.join("alias")).unwrap();
    let relay = directory.path("b/ABC123/s");
    for alias in ["b/./ABC123/s", "alias/ABC123/s", "b/ABC123/../ABC123/s"] {
        assert!(
            broker::same_socket(&directory.path(alias), &relay),
            "{alias} names the relay"
        );
    }
    // Foundation's standardized spelling drops /private.
    assert!(broker::same_socket(&relay["/private".len()..], &relay));
    assert!(!broker::same_socket(&directory.path("b/ABC123/t"), &relay));
    assert!(!broker::same_socket(
        b"/private/tmp/rotorfs-missing/s",
        &relay
    ));
    // Paths that resolve nowhere compare as given.
    assert!(broker::same_socket(
        b"/private/tmp/rotorfs-missing/s",
        b"/private/tmp/rotorfs-missing/s"
    ));
}

/// The record a server answers an attaching hello with: a proof's Accepted
/// for the hello's two GIDs, with no nonce.
fn accepted(client: [u8; 16], server: [u8; 16]) -> [u8; 80] {
    let mut record = [0; 80];
    put_u32(&mut record, 0, protocol::TLShareRDMAProofMagic as u32);
    put_u32(&mut record, 4, protocol::TLShareRDMAProofVersion as u32);
    put_u32(&mut record, 8, protocol::TLShareRDMAProofAccepted as u32);
    record[48..64].copy_from_slice(&client);
    record[64..80].copy_from_slice(&server);
    record
}

#[test]
fn an_attach_is_accepted_by_a_proof_record_with_no_nonce() {
    let (client, server) = ([0x11; 16], [0x22; 16]);
    let record = accepted(client, server);
    assert!(attach_accepted(&record, &client, &server));
    // A proved queue pair's Accepted carries its nonce, and its rule takes
    // no record without one: each rule refuses the other's record.
    assert!(!protocol::rdma_proof(
        &record,
        protocol::TLShareRDMAProofAccepted as u32,
        None,
        &client,
        &server
    ));
    let mut proved = record;
    proved[16..48].fill(0x63);
    assert!(protocol::rdma_proof(
        &proved,
        protocol::TLShareRDMAProofAccepted as u32,
        None,
        &client,
        &server
    ));
    assert!(!attach_accepted(&proved, &client, &server));
    type Change = (&'static str, fn(&mut [u8; 80]));
    let changes: [Change; 9] = [
        ("another magic", |r| r[3] ^= 1),
        ("another version", |r| r[7] ^= 1),
        ("the challenge's role", |r| {
            put_u32(r, 8, protocol::TLShareRDMAProofChallenge as u32)
        }),
        ("the confirmation's role", |r| {
            put_u32(r, 8, protocol::TLShareRDMAProofConfirm as u32)
        }),
        ("a reserved word", |r| r[15] = 1),
        ("one byte of a nonce", |r| r[47] = 1),
        ("another client GID", |r| r[48] ^= 1),
        ("another server GID", |r| r[79] ^= 1),
        ("the GIDs the other way round", |r| {
            let (client, server) = r[48..].split_at_mut(16);
            client.swap_with_slice(server);
        }),
    ];
    for (change, apply) in changes {
        let mut record = accepted(client, server);
        apply(&mut record);
        assert!(
            !attach_accepted(&record, &client, &server),
            "a record with {change} is refused"
        );
    }
    // A GID that is none proves no route, whatever the record says.
    assert!(!attach_accepted(
        &accepted([0; 16], server),
        &[0; 16],
        &server
    ));
    assert!(!attach_accepted(
        &accepted(client, [0xff; 16]),
        &client,
        &[0xff; 16]
    ));
    assert!(!attach_accepted(&record, &client[..15], &server));
}

#[test]
fn a_config_places_an_rdma_lane_on_a_channel_of_a_link() {
    let (link, other) = ([0x4c; 16], [0x4d; 16]);
    // An RDMA lane is on the link its credential named, on any channel but
    // none.
    for channel in [1, 2, 3, 0x1717, u32::MAX] {
        assert!(placed(channel, &link, Some(&link)));
        assert!(!placed(channel, &other, Some(&link)));
        assert!(!placed(channel, &[0; 16], Some(&link)));
    }
    assert!(!placed(0, &link, Some(&link)));
    // A link with no ID is none, whatever the config repeats.
    assert!(!placed(1, &[0; 16], Some(&[0; 16])));
    // A TCP session has neither a channel nor a link.
    assert!(placed(0, &[0; 16], None));
    assert!(!placed(1, &[0; 16], None));
    assert!(!placed(0, &link, None));
    assert!(!placed(1, &link, None));
}

#[test]
fn a_route_carries_its_credential_s_region() {
    let mut value = credential(1);
    assert_eq!(Route::of(&value).region, Shared::NONE);
    assert!(!Route::of(&value).region.present());
    value.region_name[..7].copy_from_slice(b"rfs.one");
    value.region_bytes = 4096;
    value.link = [0x4c; 16];
    let region = Route::of(&value).region;
    assert!(region.present());
    assert_eq!((region.bytes, region.link), (4096, [0x4c; 16]));
    assert_eq!(region.name, value.region_name);
    // A lane's region changes nothing of what a primary admits beside it.
    let share = Share {
        name: b"Test",
        trust: Some(TRUST),
        share: Some(SHARE),
    };
    assert!(lane_admissible(&share, &primary(), false, &[], &value));
}

#[test]
fn a_region_that_cannot_be_mapped_fails_the_handshake_with_its_errno() {
    let unavailable = c"shared lane region is unavailable";
    let named = |name: &[u8], bytes: u64| {
        let mut region = Shared {
            bytes,
            ..Shared::NONE
        };
        region.name[..name.len()].copy_from_slice(name);
        map(&region).map(drop)
    };
    // No shared memory object has the name.
    let missing = format!("rfs.none.{}", std::process::id());
    assert_eq!(
        named(missing.as_bytes(), 1 << 20),
        Err(Failure::new(unavailable, libc::ENOENT))
    );
    // A name with no terminator in its field is no name.
    assert_eq!(
        named(&[b'r'; 32], 1 << 20),
        Err(Failure::new(unavailable, libc::EINVAL))
    );
    // An object that is no region of that length is refused by the port.
    let name = CString::new(format!("rfs.map.{}", std::process::id())).unwrap();
    // A run that was killed leaves its name, and a later process may have
    // its ID: such a name goes before the region is made.
    let _ = crate::region::unlink(&name);
    let region = crate::region::Region::create(&name, 4, 69_632).unwrap();
    let bytes = region.bytes() as u64;
    assert!(named(name.as_bytes(), bytes).is_ok());
    assert!(named(name.as_bytes(), bytes + 16_384).is_err());
    crate::region::unlink(&name).unwrap();
    assert_eq!(
        named(name.as_bytes(), bytes),
        Err(Failure::new(unavailable, libc::ENOENT))
    );
}

/// What a lane's handshake reads its Accepted with (`Control::receive_rights`):
/// the bytes, and the first three descriptors that came with them, which it
/// keeps in their order: the slab of the lane's link, the end of the pipe
/// the lane keeps while it maps that slab, then the bell. Here Accepted
/// comes in two messages, the first with those three and one more
/// descriptor, the second with a fifth: the read keeps the three and closes
/// the others, whose pairs then read the end of their streams. The config's
/// bytes ahead of them are read plain, to their end, and carry none. A
/// later read with no descriptor keeps none.
#[test]
fn a_descriptor_passed_with_bytes_is_kept_and_extras_closed() {
    use rustix::net::{SendAncillaryBuffer, SendAncillaryMessage, SendFlags};
    use std::{
        io::{IoSlice, Read},
        mem::MaybeUninit,
        os::{
            fd::{AsFd, BorrowedFd, IntoRawFd},
            unix::net::{UnixDatagram, UnixStream},
        },
    };
    let (mine, server) = UnixStream::pair().unwrap();
    let control = crate::control::create(mine.into_raw_fd()).unwrap();
    let send = |bytes: &[u8], passed: &[BorrowedFd<'_>]| {
        let mut space = [MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(4))];
        let mut ancillary = SendAncillaryBuffer::new(&mut space);
        assert!(passed.is_empty() || ancillary.push(SendAncillaryMessage::ScmRights(passed)));
        let sent = rustix::net::sendmsg(
            &server,
            &[IoSlice::new(bytes)],
            &mut ancillary,
            SendFlags::empty(),
        );
        assert_eq!(sent, Ok(bytes.len()));
    };
    let (slab, slab_watch) = UnixDatagram::pair().unwrap();
    let (held, held_watch) = UnixDatagram::pair().unwrap();
    let (bell, ring) = UnixDatagram::pair().unwrap();
    // Each extra is one end of a pair whose other end reads the end of its
    // stream once every copy of it is closed.
    let (extra, extra_watch) = UnixStream::pair().unwrap();
    let (late, late_watch) = UnixStream::pair().unwrap();
    send(&[1; 10], &[]);
    send(
        &[2; 40],
        &[slab.as_fd(), held.as_fd(), bell.as_fd(), extra.as_fd()],
    );
    send(&[3; 40], &[late.as_fd()]);
    send(&[4; 5], &[]);
    // The sender's copies.
    drop((slab, held, bell, extra, late));
    let mut config = [0; 10];
    // SAFETY: a local record, exclusively borrowed for the read.
    let code = unsafe { control.transfer(config.as_mut_ptr(), config.len(), false, None) };
    assert_eq!((code, config), (0, [1; 10]));
    let mut accepted = [0; 80];
    let (code, kept) = control.receive_rights(&mut accepted, None);
    assert_eq!(code, 0);
    assert!(accepted[..40] == [2; 40] && accepted[40..] == [3; 40]);
    let kept = <[_; 3]>::try_from(kept).expect("the slab, the pipe's end and the bell");
    let mut byte = [0];
    for (kept, (watch, mark)) in
        kept.into_iter()
            .zip([(&slab_watch, 5), (&held_watch, 6), (&ring, 7)])
    {
        UnixDatagram::from(kept).send(&[mark]).unwrap();
        assert_eq!((watch.recv(&mut byte).unwrap(), byte), (1, [mark]));
    }
    // The read closed them before it returned, and nothing else closes them
    // before the next read: each stream reads its end, after a wait only
    // while a child that is mid-spawn holds a copy.
    for mut watch in [extra_watch, late_watch] {
        crate::child_process::await_end(&watch, "an extra's stream");
        watch.set_nonblocking(true).unwrap();
        assert_eq!(watch.read(&mut byte).unwrap(), 0);
    }
    let mut more = [0; 5];
    let (code, none) = control.receive_rights(&mut more, None);
    assert_eq!((code, more), (0, [4; 5]));
    assert!(none.is_empty());
}
