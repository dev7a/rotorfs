use super::*;
use std::ptr::{self, NonNull};

/// A segment that claims `length` bytes at an address it never reads.
fn claimed(length: usize) -> Segment {
    Segment {
        bytes: NonNull::dangling().as_ptr(),
        length,
    }
}
fn of(bytes: &[u8]) -> Segment {
    Segment {
        bytes: bytes.as_ptr(),
        length: bytes.len(),
    }
}
/// The bytes a layout's segments hold, in order.
fn contents(buffers: &Buffers) -> Vec<u8> {
    buffers
        .segments()
        .iter()
        // SAFETY: each segment lies inside a slice this test owns.
        .flat_map(|segment| unsafe { std::slice::from_raw_parts(segment.bytes, segment.length) })
        .copied()
        .collect()
}

/// A layout carries at most isize::MAX bytes in all, and a segment with
/// bytes to give has an address: a longer layout, a sum that overflows, or
/// a nonempty segment without bytes is refused (EINVAL) before any byte is
/// read. Empty segments need no address.
#[test]
fn a_layout_is_bounded_before_its_bytes_are_read() {
    let limit = isize::MAX as usize;
    // SAFETY: borrowed only checks lengths and addresses; no byte is read.
    unsafe {
        for refused in [
            vec![claimed(usize::MAX)],
            vec![claimed(limit), claimed(1)],
            vec![claimed(usize::MAX), claimed(1)],
            vec![claimed(usize::MAX), claimed(usize::MAX)],
            vec![
                claimed(1),
                Segment {
                    bytes: ptr::null(),
                    length: 1,
                },
            ],
        ] {
            assert_eq!(Buffers::borrowed(refused).err(), Some(libc::EINVAL));
        }
        let at_limit = Buffers::borrowed(vec![claimed(limit - 7), claimed(7)]).unwrap();
        assert_eq!(at_limit.info().length, limit as u64);
        assert_eq!(at_limit.info().error, 0);
        let empty = Buffers::borrowed(vec![
            Segment {
                bytes: ptr::null(),
                length: 0,
            },
            claimed(0),
        ])
        .unwrap();
        assert_eq!((empty.info().length, empty.info().error), (0, 0));
        assert_eq!(Buffers::borrowed(Vec::new()).unwrap().info().length, 0);
    }
}

/// A slice takes the bytes of a range across segments, empty ones skipped;
/// a range past the end stops at the end, and a range that overflows, or
/// one of a refused layout, holds nothing.
#[test]
fn slices_take_their_range_across_segments() {
    let (first, second) = (b"abc".to_vec(), b"defg".to_vec());
    // SAFETY: the segments borrow slices that outlive the layout.
    let buffers = unsafe { Buffers::borrowed(vec![of(&first), of(&[]), of(&second)]) }.unwrap();
    assert_eq!(buffers.info().length, 7);
    for (offset, length, expected) in [
        (0, 7, &b"abcdefg"[..]),
        (2, 3, b"cde"),
        (3, 4, b"defg"),
        (1, 1, b"b"),
        (5, 10, b"fg"),
        (7, 1, b""),
        (u64::MAX, 2, b""),
    ] {
        let slice = buffers.slice(offset, length);
        assert_eq!(contents(&slice), expected, "{offset}+{length}");
        assert_eq!(slice.info().length, expected.len() as u64);
        assert_eq!(slice.info().error, 0);
    }
    assert_eq!(buffers.slice(2, 3).segments().len(), 2);
    let refused = Buffers::refused(libc::ENOMEM);
    assert_eq!(
        (refused.info().length, refused.info().error),
        (u64::MAX, libc::ENOMEM)
    );
    assert!(refused.slice(0, 1).segments().is_empty());
}
