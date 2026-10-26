//! The RDMA read cache over made-up verbs whose server fills each frame from
//! the file's pattern: a damaged frame retried within its read, cached
//! ranges served again with no request, files kept apart in tagged banks,
//! striped lanes assembled in file order, and read-ahead that only a dense
//! forward run earns, across two passes of a file larger than the cache.
use crate::{
    core::{Options, Reader},
    lifetime::Family,
    peer::{Control, File, rdma_session},
    tcp::pattern,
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
/// An RDMA reader over a server that fills frames from the pattern, with
/// both files of `size` bytes open.
fn single(size: u64) -> (Reader, Control) {
    let (reader, control) = rdma_session(Options::rdma(false), files(size));
    reader.endpoint().serve_pattern(1, 0);
    open(&reader);
    (reader, control)
}
/// A family of `count` lanes over servers that fill each lane's frames from
/// its stripes of the pattern, with both files of `size` bytes open.
fn striped(count: u8, size: u64) -> Family {
    let family = Family::new(Options::rdma(false), count, files(size));
    for (lane, endpoint) in family.endpoints().into_iter().enumerate() {
        endpoint.serve_pattern(count.into(), lane as u32);
    }
    open(&family.primary);
    family
}
/// Reads `length` bytes of `handle` at `offset` into a buffer guarded on
/// both sides, and checks them against the file's pattern.
fn read(reader: &Reader, handle: u64, offset: u64, length: u64) {
    let length = length as usize;
    let mut storage = vec![0xa5u8; length + 32];
    reader
        .read_into(handle, offset, &mut storage[16..16 + length])
        .expect("a read of the pattern");
    let mut expected = vec![0u8; length];
    pattern(handle, offset, &mut expected);
    if storage[16..16 + length] != expected[..] {
        let at = (0..length)
            .find(|&index| storage[16 + index] != expected[index])
            .unwrap();
        panic!("handle {handle} at {offset} for {length} differs at {at}");
    }
    assert!(storage[..16].iter().all(|byte| *byte == 0xa5));
    assert!(storage[16 + length..].iter().all(|byte| *byte == 0xa5));
}
/// Waits until the reader's streams have settled, and checks the session.
fn settle(members: &[&Reader]) {
    Family::settle(members);
    assert!(members.iter().all(|member| !member.failed()));
}
/// Ends a single reader's session.
fn finish(reader: Reader, control: Control) {
    settle(&[&reader]);
    reader.quiesce();
    control.assert_closed();
}

/// A frame damaged after its checksum is retried within its read, once per
/// damaged delivery, from the first message of the group it arrived in,
/// which the client checks as a whole: the read is one request whose bytes
/// are all right, and reading inside it again asks for nothing.
pub(crate) fn damaged_frames_retry_within_the_read() {
    for (offset, length, sequence, failures) in [
        (0, 24 * MIB, 3, 1),
        (0, 24 * MIB, 4, 1),
        (0, 24 * MIB, 6, 1),
        (0, 24 * MIB, 9, 1),
        (0, 24 * MIB, 14, 1),
        (0, 24 * MIB, 15, 1),
        (0, 24 * MIB, 6, 2),
        (0, 24 * MIB, 7, 2),
        (37, 20 * MIB + 17, 6, 1),
        (19, 22 * MIB + 19, 21, 1),
        (53, 3 * MIB + 41, u64::MAX, 0),
    ] {
        let (reader, control) = single(offset + length);
        let endpoint = reader.endpoint();
        endpoint.corrupt(1, sequence, failures);
        read(&reader, 123, offset, length);
        settle(&[&reader]);
        assert_eq!(endpoint.reads(), (1, failures), "message {sequence}");
        read(&reader, 123, offset + 7, (length - 7).min(3 * MIB + 41));
        settle(&[&reader]);
        assert_eq!(endpoint.reads().0, 1, "the cache served the read again");
        finish(reader, control);
    }
}

/// Cached ranges are read again without a request, from inside the first
/// read and across its frames. Another file's read is a request of its own,
/// and the first file's banks keep their bytes through it.
pub(crate) fn cache_keeps_files_apart() {
    let (reader, control) = single(200 * MIB);
    let endpoint = reader.endpoint();
    read(&reader, 123, 0, 24 * MIB + 37);
    settle(&[&reader]);
    let before = endpoint.reads().0;
    read(&reader, 123, 3 * MIB - 17, 3 * MIB + 53);
    read(&reader, 123, 12 * MIB - 19, 4099);
    read(&reader, 123, 24 * MIB - 17, 54);
    settle(&[&reader]);
    assert_eq!(endpoint.reads().0, before);
    read(&reader, 456, 3 * MIB - 17, 3 * MIB + 53);
    settle(&[&reader]);
    assert_eq!(endpoint.reads().0, before + 1);
    // Switching back reuses the first file's tagged banks.
    read(&reader, 123, 3 * MIB - 17, 3 * MIB + 53);
    settle(&[&reader]);
    assert_eq!(endpoint.reads().0, before + 1);
    finish(reader, control);
}

/// A read across 2 or 4 lanes assembles each lane's stripes in file order,
/// crossing stripe and bank boundaries, and retries a damaged frame on its
/// lane; its cached bytes are read again, to the file's last byte.
pub(crate) fn striped_cache_assembly() {
    for count in [2u8, 4] {
        let size = u64::from(count) * 72 * MIB + 37;
        let family = striped(count, size);
        for (lane, endpoint) in family.endpoints().into_iter().enumerate() {
            endpoint.corrupt(1, (lane as u64 % 2 + 1) * 3, 1);
        }
        let reader = &family.primary;
        read(reader, 123, 12 * MIB - 19, u64::from(count) * 24 * MIB + 53);
        let members = family.members();
        settle(&members);
        read(reader, 123, 12 * MIB + 43, 12 * MIB + 71);
        read(reader, 123, size - 53, 53);
        settle(&members);
        let retries: u32 = family
            .endpoints()
            .iter()
            .map(|endpoint| endpoint.reads().1)
            .sum();
        assert_eq!(retries, u32::from(count), "{count} lanes");
        reader.quiesce();
        family.control.assert_closed();
        for control in &family.lane_controls {
            control.assert_closed();
        }
    }
}

/// Short forward runs stay demand-sized, a read the cache already holds
/// asks nothing, and scattered misses fetch what they demand and no more.
pub(crate) fn read_ahead_transitions() {
    let (reader, control) = single(256 * MIB);
    let endpoint = reader.endpoint();
    read(&reader, 123, 0, 65536);
    read(&reader, 123, 65536, 65536);
    settle(&[&reader]);
    let requests = endpoint.reads().0;
    read(&reader, 123, 0, 32768);
    settle(&[&reader]);
    assert_eq!(endpoint.reads().0, requests);
    let bytes = endpoint.traffic().1;
    read(&reader, 123, 100 * MIB, 65536);
    settle(&[&reader]);
    read(&reader, 123, 200 * MIB, 65536);
    settle(&[&reader]);
    assert_eq!(endpoint.reads().0, requests + 2);
    assert_eq!(endpoint.traffic().1, bytes + 131_072);
    finish(reader, control);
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
    let endpoint = reader.endpoint();
    let members = family.members();
    for offset in (0..size).step_by(MIB as usize) {
        read(reader, 123, offset, MIB);
    }
    settle(&members);
    let requests = endpoint.reads().0;
    let prefix = endpoint.traffic().1;
    read(reader, 123, 0, MIB);
    read(reader, 123, MIB, MIB);
    settle(&members);
    // Two adjacent reads stay demand-sized while the new run earns its
    // read-ahead.
    assert_eq!(endpoint.reads().0, requests + 2);
    assert_eq!(endpoint.traffic().1, prefix + 2 * MIB);
    for offset in (2 * MIB..size).step_by(MIB as usize) {
        read(reader, 123, offset, MIB);
    }
    settle(&members);
    let requests = endpoint.reads().0;
    let bytes = endpoint.traffic().1;
    read(reader, 123, 0, 65536);
    settle(&members);
    // The primary's next stripe.
    read(reader, 123, 2 * STRIPE, 65536);
    settle(&members);
    assert_eq!(endpoint.reads().0, requests + 2);
    assert_eq!(endpoint.traffic().1, bytes + 131_072);
    reader.quiesce();
    family.control.assert_closed();
    for control in &family.lane_controls {
        control.assert_closed();
    }
}
