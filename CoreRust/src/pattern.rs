//! Generated-file bytes. Byte N belongs to a 1 MiB logical chunk and holds its
//! chunk index modulo 256: deterministic at any offset, and cheap enough not to
//! hide FSKit's own data-path ceiling. Logical offsets wrap modulo 2^64; whole
//! runs fill at a time so no call is paid for individual bytes.
use std::ffi::c_void;
pub const CHUNK_BYTES: u64 = 1024 * 1024;
pub unsafe fn fill(destination: *mut c_void, length: usize, mut offset: u64) {
    let mut written = 0;
    while written < length {
        let chunk = offset / CHUNK_BYTES;
        let position = (offset % CHUNK_BYTES) as usize;
        let run = (length - written).min(CHUNK_BYTES as usize - position);
        // SAFETY: caller grants exclusive writable storage covering length bytes.
        // Zero length permits a null pointer and performs no pointer arithmetic.
        unsafe {
            destination
                .cast::<u8>()
                .add(written)
                .write_bytes(chunk as u8, run);
        }
        offset = offset.wrapping_add(run as u64);
        written += run;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // Written out rather than taken from CHUNK_BYTES, so a change to the
    // generated layout fails here.
    const MIB: u64 = 1024 * 1024;

    fn filled(length: usize, offset: u64) -> Vec<u8> {
        let mut bytes = vec![0xff; length];
        // SAFETY: the vector covers length writable bytes.
        unsafe { fill(bytes.as_mut_ptr().cast(), length, offset) };
        bytes
    }

    #[test]
    fn chunks_are_one_mib() {
        assert_eq!(CHUNK_BYTES, MIB);
    }

    #[test]
    fn a_fill_crosses_a_chunk_boundary() {
        let bytes = filled(19, MIB - 7);
        assert_eq!(bytes[..7], [0u8; 7]);
        assert_eq!(bytes[7..], [1u8; 12]);
    }

    #[test]
    fn every_byte_of_a_multi_chunk_fill_holds_its_chunk_index() {
        let offset = 257 * MIB + 123;
        let bytes = filled(2 * MIB as usize + 333, offset);
        for (index, byte) in bytes.iter().enumerate() {
            let logical = offset + index as u64;
            assert_eq!(*byte, (logical / MIB) as u8, "offset {logical}");
        }
        // Chunks 257 through 259 wrap to byte values 1 through 3.
        assert_eq!((bytes[0], bytes[bytes.len() - 1]), (1, 3));
    }

    #[test]
    fn offsets_wrap_and_an_empty_fill_needs_no_storage() {
        // SAFETY: a zero length touches no storage.
        unsafe { fill(std::ptr::null_mut(), 0, u64::MAX) };
        let bytes = filled(12, u64::MAX - 4);
        assert_eq!(bytes[..5], [255u8; 5]);
        assert_eq!(bytes[5..], [0u8; 7]);
    }
}
