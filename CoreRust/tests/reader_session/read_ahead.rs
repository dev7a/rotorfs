//! Bounded TCP read-ahead over the decrypted TCP server (tcp.rs): which reads
//! earn a speculative range and how large it grows, what retires the range
//! (a write through an alias, a truncate, a close), the file's end as an
//! alias knows it, and fairness between two files' runs.
use crate::tcp::TcpFiles;
use rotorfs_core::protocol;

const MIB: u64 = 1 << 20;
const PAYLOAD: usize = protocol::TLSharePayloadBytes as usize;
const SIZE: u64 = 256 * MIB + 17;
fn code<T>(failure: Option<(i32, T)>) -> Option<i32> {
    failure.map(|(code, _)| code)
}

/// Sparse reads never grow a speculative range; a dense run grows one up to
/// 8 MiB, and reads inside it ask nothing. A write through another handle of
/// the file retires the file's cached range, a read of another file asks
/// for itself and keeps the first file's verified bytes, and a truncate
/// through the alias retires them. A stat refreshes the handle's size, a
/// read across the new end's partial frame and past the largest range is
/// served whole, and a close forgets the handle.
pub(crate) fn tcp_read_ahead_ranges_and_invalidation() {
    let files = TcpFiles::new(SIZE);
    for index in 0..10 {
        files.read_pattern(123, index * 8 * MIB, PAYLOAD);
    }
    assert_eq!((files.reads(), files.longest()), (10, PAYLOAD as u64));
    for index in 0..104 {
        files.read_pattern(123, index * MIB, PAYLOAD);
    }
    assert_eq!(files.longest(), 8 * MIB);
    // Whole reads are served without asking the server.
    assert!(files.reads() < 90);
    let before = files.reads();
    files.read_pattern(123, 104 * MIB, PAYLOAD);
    assert_eq!(files.reads(), before);

    let written = files.reader.write(789, 0, &[&[9]], 0);
    assert!(written.success && written.written == Some(1));
    files.read_pattern(123, 105 * MIB, PAYLOAD);
    assert_eq!(files.reads(), before + 1);

    for index in 106..181 {
        files.read_pattern(123, index * MIB, PAYLOAD);
    }
    let before = files.reads();
    files.read_pattern(456, 181 * MIB, PAYLOAD);
    assert_eq!(files.reads(), before + 1);
    files.read_pattern(123, 180 * MIB, PAYLOAD);
    assert_eq!(files.reads(), before + 1);
    files.read_pattern(123, 181 * MIB, PAYLOAD);
    let before = files.reads();
    files.read_pattern(123, 182 * MIB, PAYLOAD);
    assert_eq!(files.reads(), before);
    let truncated = files.reader.truncate_handle(789, 189 * MIB + 17, SIZE);
    assert!(truncated.failure.is_none());
    files.read_pattern(123, 183 * MIB, PAYLOAD);
    assert_eq!(files.reads(), before + 1);
    assert!(files.reader.stat_handle(123).failure.is_none());
    files.read_pattern(123, 180 * MIB, 9 * PAYLOAD + 17);
    assert_eq!(files.last().1, 9 * MIB + 17);
    files.read_pattern(123, 189 * MIB, 17);
    assert!(files.reader.close(123).failure.is_none());
    assert_eq!(code(files.reader.read(123, 0, 1).err()), Some(libc::EBADF));
    files.stop();
}

/// A handle that still knows an older, longer size earns a range that
/// crosses the file's end as the server knows it, where the server stops.
/// The short final frame is cached and every demand inside it is served,
/// and nothing past it is: a read beyond the server's end asks and fails
/// (EPROTO), copying nothing.
pub(crate) fn tcp_read_ahead_alias_end_of_file() {
    let files = TcpFiles::new(SIZE);
    let truncated = files.reader.truncate_handle(789, 80 * MIB + 17, SIZE);
    assert!(truncated.failure.is_none());
    for index in 0..80 {
        files.read_pattern(123, index * MIB, PAYLOAD);
    }
    let (offset, length) = files.last();
    assert!(offset < files.size() && length > files.size() - offset);
    assert!(length <= 8 * MIB && length <= SIZE - offset);
    let before = files.reads();
    files.read_pattern(123, 80 * MIB, 17);
    assert_eq!(files.reads(), before);
    let mut output = [0x5a];
    let refused = files
        .reader
        .read_into(123, 80 * MIB + 17, &mut output)
        .err();
    assert_eq!(code(refused), Some(libc::EPROTO));
    assert_eq!(output, [0x5a]);
    assert_eq!(files.reads(), before + 1);
    files.stop();
}

/// Two runs that alternate, of two files or two places in one, keep their
/// earned ranges without turning every alternating read into a fresh 8 MiB
/// transfer: the bytes fetched stay within the demand and one range.
pub(crate) fn tcp_read_ahead_interleaved_demand() {
    for same_file in [false, true] {
        let files = TcpFiles::new(SIZE);
        if !same_file {
            for index in 0..105 {
                files.read_pattern(456, index * MIB, PAYLOAD);
            }
        }
        for index in 0..105 {
            files.read_pattern(123, index * MIB, PAYLOAD);
        }
        let (bytes, requests) = (files.bytes(), files.reads());
        let count = 96;
        for index in 105..105 + count {
            files.read_pattern(123, index * MIB, PAYLOAD);
            let (handle, shift) = if same_file { (123, 12) } else { (456, 0) };
            files.read_pattern(handle, (index + shift) * MIB, PAYLOAD);
        }
        assert!(files.bytes() - bytes <= (2 * count + 8) * MIB);
        assert!(files.reads() - requests < 2 * count);
        files.stop();
    }
}

/// A file whose verified range is never read again does not hold the cache
/// for good: a competing run reads by demand for one cache budget, then
/// earns its own range.
pub(crate) fn tcp_read_ahead_abandoned_range_yields() {
    let files = TcpFiles::new(SIZE);
    for handle in [456, 123] {
        for index in 0..105 {
            files.read_pattern(handle, index * MIB, PAYLOAD);
        }
    }
    let before = files.bytes();
    for index in 105..113 {
        files.read_pattern(456, index * MIB, PAYLOAD);
        assert_eq!(files.last().1, PAYLOAD as u64);
    }
    assert_eq!(files.bytes() - before, 8 * MIB);
    files.read_pattern(456, 113 * MIB, PAYLOAD);
    assert!(files.last().1 > PAYLOAD as u64);
    let requests = files.reads();
    files.read_pattern(456, 114 * MIB, PAYLOAD);
    assert_eq!(files.reads(), requests);
    files.stop();
}
