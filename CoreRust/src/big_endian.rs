//! Big-endian integers at byte offsets of the wire's records, which every
//! record's codec reads and writes. Each panics, as slice indexing does, when
//! the integer does not fit in the bytes at that offset.
#![forbid(unsafe_code)]

#[inline]
pub(crate) fn u16_at(bytes: &[u8], at: usize) -> u16 {
    u16::from_be_bytes(bytes[at..][..2].try_into().unwrap())
}
#[inline]
pub(crate) fn u32_at(bytes: &[u8], at: usize) -> u32 {
    u32::from_be_bytes(bytes[at..][..4].try_into().unwrap())
}
#[inline]
pub(crate) fn u64_at(bytes: &[u8], at: usize) -> u64 {
    u64::from_be_bytes(bytes[at..][..8].try_into().unwrap())
}
#[inline]
pub(crate) fn put_u32(bytes: &mut [u8], at: usize, value: u32) {
    bytes[at..][..4].copy_from_slice(&value.to_be_bytes());
}
#[inline]
pub(crate) fn put_u64(bytes: &mut [u8], at: usize, value: u64) {
    bytes[at..][..8].copy_from_slice(&value.to_be_bytes());
}

#[cfg(test)]
#[path = "big_endian_tests.rs"]
mod tests;
