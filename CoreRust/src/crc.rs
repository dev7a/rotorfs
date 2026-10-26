//! CRC-32 of wire payloads and control records: the system zlib's crc32, the
//! one declaration of it in the core. libc does not provide it, and a staticlib
//! carries no link requirement, so every final link of the core passes -lz.
use std::ffi::{c_uint, c_ulong};

#[link(name = "z")]
unsafe extern "C" {
    /// zlib: uLong crc32(uLong crc, const Bytef *buf, uInt len).
    fn crc32(crc: c_ulong, buf: *const u8, len: c_uint) -> c_ulong;
}

/// The CRC-32 of `bytes` continued from `seed`, the CRC-32 of the bytes before
/// them (0 to start). zlib takes at most `uInt` bytes a call, so a longer range
/// is fed in parts; its result fits in 32 bits.
pub(crate) fn continued(seed: u32, bytes: &[u8]) -> u32 {
    bytes.chunks(c_uint::MAX as usize).fold(seed, |crc, part| {
        // SAFETY: zlib reads exactly this initialized, borrowed part and
        // keeps no pointer once it returns.
        unsafe { crc32(c_ulong::from(crc), part.as_ptr(), part.len() as c_uint) as u32 }
    })
}

/// The CRC-32 of `bytes`.
pub(crate) fn checksum(bytes: &[u8]) -> u32 {
    continued(0, bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The check value of the CRC-32 that zlib and the wire use,
    /// and a checksum continued across a split equals the whole one.
    #[test]
    fn zlib_crc32() {
        assert_eq!(checksum(b"123456789"), 0xcbf4_3926);
        assert_eq!(checksum(&[]), 0);
        let bytes: Vec<u8> = (0..4099u32).map(|i| (i * 31 + 7) as u8).collect();
        for split in [0, 1, 1024, 4098, 4099] {
            let (head, tail) = bytes.split_at(split);
            assert_eq!(continued(checksum(head), tail), checksum(&bytes));
        }
    }
}
