//! The helpers against literal bytes, so the tests that read and write wire
//! records through them still check the wire's byte order.
use super::*;
use std::panic::{self, AssertUnwindSafe};

#[test]
fn integers_are_most_significant_byte_first_at_their_offset() {
    let bytes = [0xee, 1, 2, 3, 4, 5, 6, 7, 8, 0xee];
    assert_eq!(u16_at(&bytes, 1), 0x0102);
    assert_eq!(u32_at(&bytes, 1), 0x0102_0304);
    assert_eq!(u64_at(&bytes, 1), 0x0102_0304_0506_0708);
    let mut written = [0xee; 10];
    put_u32(&mut written, 1, 0x0102_0304);
    assert_eq!(written, [0xee, 1, 2, 3, 4, 0xee, 0xee, 0xee, 0xee, 0xee]);
    put_u64(&mut written, 1, 0x0102_0304_0506_0708);
    assert_eq!(written, bytes);
}

/// An integer that runs past the bytes' end panics, at any offset.
#[test]
fn an_integer_past_the_end_panics() {
    let mut bytes = [0; 8];
    for at in [5, 8, 9, usize::MAX] {
        assert!(panic::catch_unwind(|| u32_at(&bytes, at)).is_err(), "{at}");
        assert!(panic::catch_unwind(AssertUnwindSafe(|| put_u32(&mut bytes, at, 0))).is_err());
    }
    assert!(panic::catch_unwind(|| u16_at(&bytes, 7)).is_err());
    assert!(panic::catch_unwind(|| u64_at(&bytes, 1)).is_err());
    assert!(panic::catch_unwind(AssertUnwindSafe(|| put_u64(&mut bytes, 1, 0))).is_err());
    assert_eq!(bytes, [0; 8]);
}
