//! What a connection builds for its RDMA lane without its server: a
//! session's staging, the read context its reads take on a link of a
//! made-up queue pair (ibv::fake), and the record that answers an
//! attaching hello. The wire model (cell_wire_tests.rs) runs sessions on
//! their links, and link_wire_tests.rs the connections that share one.
use super::*;
use crate::ibv::fake::{self, Wire};
use std::{slice, sync::atomic::AtomicI32, time::Duration};

const SLOT: usize = protocol::TLShareCellSlotBytes as usize;
const RECEIVES: usize = protocol::TLShareCellReceiveDepth as usize;
const SLOTS: usize = links::SLOTS;
const STAGING: usize = protocol::TLShareDepth as usize * protocol::TLSharePayloadBytes as usize;
const KEY: u32 = 0x00c0_ffee;
/// A link that sleeps as soon as nothing happens, and that silence never
/// retires.
const QUIET: links::Timing = links::Timing {
    warm: 0.,
    slice: Duration::from_millis(1),
    stall: 1e9,
    clock: crate::queue::monotonic,
};

/// A session's staging holds one read group's parts, starts on a page
/// boundary and is zero.
#[test]
fn a_sessions_staging_is_a_zeroed_group_on_a_page_boundary() {
    let staging = Staging::new().unwrap();
    assert_eq!(Staging::LAYOUT.size(), STAGING);
    assert_eq!(STAGING, 3 << 20);
    // SAFETY: a query with no input.
    let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) } as usize;
    assert_eq!(staging.0.as_ptr() as usize % page, 0);
    // SAFETY: the staging's own bytes, which nothing writes.
    let bytes = unsafe { slice::from_raw_parts(staging.0.as_ptr(), STAGING) };
    assert!(bytes.iter().all(|&b| b == 0));
}

/// A lane's read context takes the slab its link's pool cuts, the session's
/// own staging, which lies outside the slab, and the lane's stripe, and it
/// stops with the projection's stop flag. The read engines take it as it
/// is.
#[test]
fn a_lanes_reads_take_their_links_slab_and_their_own_staging() {
    let (wire, [mut device, _peer]) = Wire::pair(KEY, RECEIVES + 8);
    let registry: &'static links::Registry = Box::leak(Box::new(links::Registry::new(QUIET)));
    let key = links::Key {
        fingerprint: [b'a'; 64],
        local: [1; 16],
        remote: [2; 16],
    };
    let setup = endpoint::Setup {
        created: device.created(SLOTS * SLOT),
        ..endpoint::Setup::default()
    };
    let slab = setup.created.view.slab.cast::<u8>();
    let link = registry
        .answered(key, [7; 16], setup, Arc::new(Fence::new()), None)
        .unwrap();
    let staging = Staging::new().unwrap();
    let stop = AtomicI32::new(0);
    let transport = Transport {
        native: ptr::null_mut(),
        stop: &stop,
        operations: ptr::null(),
    };
    let context = read_context(&link, &staging, &transport, 4, 2);
    // The slab, with the room behind it for the extents of the folders
    // mounted through the link.
    assert_eq!(
        (context.slab, context.slab_bytes),
        (slab, link.pool().reserve())
    );
    assert!(context.slab_bytes >= SLOTS * SLOT);
    assert_eq!(
        (context.staging, context.staging_bytes),
        (staging.0.as_ptr(), STAGING)
    );
    assert_eq!((context.lanes, context.lane), (4, 2));
    // SAFETY: the live slab and staging above.
    assert!(unsafe { read::staged(&context) }.is_ok());
    assert!(!context.stop.requested());
    stop.store(1, std::sync::atomic::Ordering::SeqCst);
    assert!(context.stop.requested());
    // A place on the link is its first channel, and its drop detaches it:
    // the link's last, so the link retires and its queue pair goes.
    let place = Place::open(Arc::clone(&link)).unwrap();
    assert_eq!(place.number, links::first_channel(&key.local, &key.remote));
    assert_eq!(place.number, 1);
    assert_eq!(link.retired(), None);
    drop(place);
    assert_eq!(link.retired(), Some(libc::ENOTCONN));
    assert!(registry.find(&key, &[7; 16]).is_none());
    link.join();
    assert_eq!(
        device.destroyed(),
        fake::QUEUE_PAIR | fake::SEND_QUEUE | fake::RECEIVE_QUEUE
    );
    assert_eq!(wire.posted(0), (0, 0));
}

/// The record that answers an attaching hello carries the hello's two GIDs
/// and no nonce: no queue pair was proved, and no proof's check takes the
/// record for one.
#[test]
fn an_attached_channels_answer_carries_no_nonce() {
    let mut hello = Hello([0; size_of::<protocol::TLShareHelloWire>()]);
    hello.0[96..112].fill(5);
    hello.0[112..128].fill(6);
    let mut proof = [0xff; 80];
    attached(&hello, &mut proof);
    put_u32(&mut proof, 8, protocol::TLShareRDMAProofAccepted as u32);
    let word = |at: usize| u32::from_be_bytes(proof[at..at + 4].try_into().unwrap()) as u64;
    assert_eq!(word(0), protocol::TLShareRDMAProofMagic as u64);
    assert_eq!(word(4), protocol::TLShareRDMAProofVersion as u64);
    assert_eq!((word(8), word(12)), (4, 0));
    assert_eq!(proof[16..48], [0; 32]);
    assert_eq!(
        (&proof[48..64], &proof[64..80]),
        (&[5; 16][..], &[6; 16][..])
    );
    let accepted = protocol::TLShareRDMAProofAccepted as u32;
    assert!(!protocol::rdma_proof(
        &proof, accepted, None, &[5; 16], &[6; 16]
    ));
}
