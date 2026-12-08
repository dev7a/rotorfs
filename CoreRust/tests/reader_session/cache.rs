//! The RDMA read cache, over lanes whose links' made-up server fills each
//! cell from the file's pattern: a damaged cell retried within its read,
//! cached ranges served again with no request, files kept apart in tagged
//! banks, striped lanes assembled in file order, and read-ahead that only a
//! dense forward run earns, across two passes of a file larger than the
//! cache.
use crate::{
    core::{Options, Reader},
    lifetime::Family,
    peer::{File, Session, rdma_session, read_pattern as read},
};
use rotorfs_core::protocol;

const MIB: u64 = 1 << 20;
const STRIPE: u64 = protocol::TLShareReadStripeBytes as u64;
/// Two files of `size` bytes, behind handles 123 and 456.
fn files(size: u64) -> Vec<File> {
    vec![
        File {
            path: b"/a",
            handle: 123,
            size,
        },
        File {
            path: b"/b",
            handle: 456,
            size,
        },
    ]
}
/// Opens both files on `reader`.
fn open(reader: &Reader) {
    assert_eq!(reader.open(b"/a", false).handle, 123);
    assert_eq!(reader.open(b"/b", false).handle, 456);
}
/// An RDMA session over a server that fills cells from the pattern, with
/// both files of `size` bytes open.
fn single(size: u64) -> Session {
    let session = rdma_session(Options::rdma(false), files(size));
    session.endpoint.serve_pattern(1, 0);
    open(&session.reader);
    session
}
/// A family of `count` lanes over servers that fill each lane's cells from
/// its stripes of the pattern, with both files of `size` bytes open.
fn striped(count: u8, size: u64) -> Family {
    let family = Family::new(Options::rdma(false), count, files(size));
    for (lane, endpoint) in family.endpoints().into_iter().enumerate() {
        endpoint.serve_pattern(count.into(), lane as u32);
    }
    open(&family.primary);
    family
}
/// Waits until the session's stream has settled, and checks the session.
fn settle(session: &Session) {
    crate::peer::settle(&[&session.reader], &[session.endpoint]);
    assert!(!session.reader.failed());
}
/// Waits until the family's streams have settled, and checks its sessions.
fn settle_family(family: &Family) {
    family.settle();
    assert!(family.members().iter().all(|member| !member.failed()));
}

/// A cell damaged after its checksum is retried within its read, once per
/// damaged delivery, from the first cell of the bank it belongs to, 48
/// cells: the Agent, which checks the cells, asks for the pass again, and
/// the reader sees one request whose bytes are all right. Reading inside it
/// again asks for nothing. The
/// cells are a bank's first, one inside a bank, the last of a window of 192,
/// the first of the next, a read's last short cell, and none.
pub(crate) fn damaged_cells_retry_within_the_read() {
    for (offset, length, sequence, failures) in [
        (0, 24 * MIB, 0, 1),
        (0, 24 * MIB, 48, 1),
        (0, 24 * MIB, 69, 1),
        (0, 24 * MIB, 96, 1),
        (0, 24 * MIB, 159, 1),
        (0, 24 * MIB, 191, 1),
        (0, 24 * MIB, 192, 1),
        (0, 24 * MIB, 255, 1),
        (0, 24 * MIB, 383, 1),
        (0, 24 * MIB, 96, 2),
        (0, 24 * MIB, 113, 2),
        (37, 20 * MIB + 17, 100, 1),
        (19, 22 * MIB + 19, 336, 1),
        (19, 22 * MIB + 19, 352, 1),
        (53, 3 * MIB + 41, u64::MAX, 0),
    ] {
        let session = single(offset + length);
        let (reader, endpoint) = (&session.reader, session.endpoint);
        endpoint.corrupt(1, sequence, failures);
        read(reader, 123, offset, length);
        settle(&session);
        assert_eq!(endpoint.reads(), (1, failures), "cell {sequence}");
        read(reader, 123, offset + 7, (length - 7).min(3 * MIB + 41));
        settle(&session);
        assert_eq!(endpoint.reads().0, 1, "the cache served the read again");
        session.finish();
    }
}

/// Cached ranges are read again without a request, from inside the first
/// read and across its cells. Another file's read is a request of its own,
/// and the first file's banks keep their bytes through it.
pub(crate) fn cache_keeps_files_apart() {
    let session = single(200 * MIB);
    let (reader, endpoint) = (&session.reader, session.endpoint);
    read(reader, 123, 0, 24 * MIB + 37);
    settle(&session);
    let before = endpoint.reads().0;
    read(reader, 123, 3 * MIB - 17, 3 * MIB + 53);
    read(reader, 123, 12 * MIB - 19, 4099);
    read(reader, 123, 24 * MIB - 17, 54);
    settle(&session);
    assert_eq!(endpoint.reads().0, before);
    read(reader, 456, 3 * MIB - 17, 3 * MIB + 53);
    settle(&session);
    assert_eq!(endpoint.reads().0, before + 1);
    // Switching back reuses the first file's tagged banks.
    read(reader, 123, 3 * MIB - 17, 3 * MIB + 53);
    settle(&session);
    assert_eq!(endpoint.reads().0, before + 1);
    session.finish();
}

/// A read across 2 or 4 lanes assembles each lane's stripes in file order,
/// crossing stripe and bank boundaries, and retries a damaged cell on its
/// lane; its cached bytes are read again, to the file's last byte.
pub(crate) fn striped_cache_assembly() {
    for count in [2u8, 4] {
        let size = u64::from(count) * 72 * MIB + 37;
        let family = striped(count, size);
        for (lane, endpoint) in family.endpoints().into_iter().enumerate() {
            // The first cell of each lane's second or third bank.
            endpoint.corrupt(1, (lane as u64 % 2 + 1) * 48, 1);
        }
        let reader = &family.primary;
        read(reader, 123, 12 * MIB - 19, u64::from(count) * 24 * MIB + 53);
        settle_family(&family);
        read(reader, 123, 12 * MIB + 43, 12 * MIB + 71);
        read(reader, 123, size - 53, 53);
        settle_family(&family);
        let retries: u32 = family
            .endpoints()
            .iter()
            .map(|endpoint| endpoint.reads().1)
            .sum();
        assert_eq!(retries, u32::from(count), "{count} lanes");
        reader.quiesce();
        family.assert_released();
    }
}

/// Short forward runs stay demand-sized, a read the cache already holds
/// asks nothing, and scattered misses fetch what they demand and no more.
pub(crate) fn read_ahead_transitions() {
    let session = single(256 * MIB);
    let (reader, endpoint) = (&session.reader, session.endpoint);
    read(reader, 123, 0, 65536);
    read(reader, 123, 65536, 65536);
    settle(&session);
    let requests = endpoint.reads().0;
    read(reader, 123, 0, 32768);
    settle(&session);
    assert_eq!(endpoint.reads().0, requests);
    let bytes = endpoint.traffic().1;
    read(reader, 123, 100 * MIB, 65536);
    settle(&session);
    read(reader, 123, 200 * MIB, 65536);
    settle(&session);
    assert_eq!(endpoint.reads().0, requests + 2);
    assert_eq!(endpoint.traffic().1, bytes + 131_072);
    session.finish();
}

/// Two whole passes, by MiB, through a file larger than each lane's cache,
/// as a reader that wraps at the end of the file: the second pass earns its
/// read-ahead again rather than inheriting the first's, and after the
/// second pass a scattered read is demand-sized, the primary's next stripe
/// included.
pub(crate) fn striped_end_of_file_wrap() {
    let count = 2u8;
    let size = u64::from(count)
        * (rotorfs_core::TLRemoteReaderCacheBankCount as u64
            + rotorfs_core::TLRemoteReaderRangeBankCount as u64)
        * protocol::TLRangeDepth as u64
        * MIB;
    let family = striped(count, size);
    let reader = &family.primary;
    let endpoint = family.endpoints()[0];
    for offset in (0..size).step_by(MIB as usize) {
        read(reader, 123, offset, MIB);
    }
    settle_family(&family);
    let requests = endpoint.reads().0;
    let prefix = endpoint.traffic().1;
    read(reader, 123, 0, MIB);
    read(reader, 123, MIB, MIB);
    settle_family(&family);
    // Two adjacent reads stay demand-sized while the new run earns its
    // read-ahead.
    assert_eq!(endpoint.reads().0, requests + 2);
    assert_eq!(endpoint.traffic().1, prefix + 2 * MIB);
    for offset in (2 * MIB..size).step_by(MIB as usize) {
        read(reader, 123, offset, MIB);
    }
    settle_family(&family);
    let requests = endpoint.reads().0;
    let bytes = endpoint.traffic().1;
    read(reader, 123, 0, 65536);
    settle_family(&family);
    // The primary's next stripe.
    read(reader, 123, 2 * STRIPE, 65536);
    settle_family(&family);
    assert_eq!(endpoint.reads().0, requests + 2);
    assert_eq!(endpoint.traffic().1, bytes + 131_072);
    reader.quiesce();
    family.assert_released();
}
