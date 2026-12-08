//! Shared stream data-header codec. No packed foreign references or I/O.
//! A header's checksum is the CRC-32 of its other bytes, continued over its
//! payload when it flags `TLShareDataPayloadChecked`. Thunderbolt checks
//! every packet on the link, so on RDMA the payload check guards against
//! faults past the link (a slot reused too early, a driver, DMA or memory
//! fault). An RDMA sender checks every payload under
//! TLShareDataSmallPayloadBytes and one in TLShareDataCheckEvery of the rest,
//! drawn from a hash of the request and sequence so the sample moves across
//! slots and banks; a fault that repeats shows within a few hundred
//! messages. TCP's own check is a 16-bit sum, so a TCP sender checks every
//! payload. A receiver requires the flag wherever the rule draws it, so a
//! sender that stops flagging fails rather than going unchecked.
#![forbid(unsafe_code)]
use crate::big_endian::{u32_at, u64_at};
use crate::protocol::{
    self, TLShareDataCheckEvery, TLShareDataMagic, TLShareDataPayloadChecked,
    TLShareDataSmallPayloadBytes, TLShareProtocolVersion,
};

const HEADER: usize = size_of::<protocol::TLShareDataHeader>();

/// Whether the rule draws message `sequence` of request `request_id`, a
/// payload of `length` bytes, for a payload check: every small payload, and
/// one in TLShareDataCheckEvery of the rest by a splitmix64 hash. A cell's
/// payload follows the same rule (cell.rs).
pub(crate) fn required(request_id: u64, sequence: u64, length: u32) -> bool {
    if length < TLShareDataSmallPayloadBytes as u32 {
        return true;
    }
    let mut z = request_id
        .wrapping_mul(0x9e37_79b9_7f4a_7c15)
        .wrapping_add(sequence);
    z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    (z ^ (z >> 31)).is_multiple_of(TLShareDataCheckEvery as u64)
}

pub(crate) struct DataHeader {
    pub magic: u32,
    pub version: u32,
    pub request_id: u64,
    pub sequence: u64,
    pub offset: u64,
    pub length: u32,
    pub checksum: u32,
    pub flags: u32,
    /// The header's reserved bytes are zero and its flags known: false for a
    /// decoded header that a later protocol, or damage, filled in.
    pub plain: bool,
}
impl DataHeader {
    /// Message `sequence`'s header, its payload checked where the rule
    /// draws it, and its checksum still to seal.
    pub fn new(request_id: u64, sequence: u64, offset: u64, length: u32) -> Self {
        let flags = if required(request_id, sequence, length) {
            TLShareDataPayloadChecked as u32
        } else {
            0
        };
        Self {
            magic: TLShareDataMagic as u32,
            version: TLShareProtocolVersion as u32,
            request_id,
            sequence,
            offset,
            length,
            checksum: 0,
            flags,
            plain: true,
        }
    }
    /// The header with its payload checked whatever the rule draws.
    pub fn checked(mut self) -> Self {
        self.flags |= TLShareDataPayloadChecked as u32;
        self
    }
    /// Whether the checksum covers the payload.
    pub fn checks_payload(&self) -> bool {
        self.flags & TLShareDataPayloadChecked as u32 != 0
    }
    /// The CRC-32 of the header's bytes but its checksum.
    pub fn head_sum(&self) -> u32 {
        let mut bytes = [0; HEADER];
        self.encode(&mut bytes);
        let sum = crate::crc::checksum(&bytes[..36]);
        crate::crc::continued(sum, &bytes[40..])
    }
    /// The checksum of this header with `payload`.
    pub fn sum(&self, payload: &[u8]) -> u32 {
        let head = self.head_sum();
        if self.checks_payload() {
            crate::crc::continued(head, payload)
        } else {
            head
        }
    }
    /// Seals the header for `payload`.
    pub fn sealed(mut self, payload: &[u8]) -> Self {
        self.checksum = self.sum(payload);
        self
    }
    /// Whether the header is plain, flags its payload wherever the rule
    /// draws it, and its checksum holds for `payload`.
    pub fn intact(&self, payload: &[u8]) -> bool {
        self.plain
            && (self.checks_payload() || !required(self.request_id, self.sequence, self.length))
            && self.sum(payload) == self.checksum
    }
    pub fn decode(bytes: &[u8]) -> Option<Self> {
        if bytes.len() < HEADER {
            return None;
        }
        let flags = u32_at(bytes, 40);
        Some(Self {
            magic: u32_at(bytes, 0),
            version: u32_at(bytes, 4),
            request_id: u64_at(bytes, 8),
            sequence: u64_at(bytes, 16),
            offset: u64_at(bytes, 24),
            length: u32_at(bytes, 32),
            checksum: u32_at(bytes, 36),
            flags,
            plain: flags & !(TLShareDataPayloadChecked as u32) == 0
                && bytes[44..HEADER].iter().all(|&byte| byte == 0),
        })
    }
    pub fn matches(&self, id: u64, sequence: u64, offset: u64, length: usize) -> bool {
        self.magic as u64 == TLShareDataMagic as u64
            && self.version as u64 == TLShareProtocolVersion as u64
            && self.request_id == id
            && self.sequence == sequence
            && self.offset == offset
            && self.length as usize == length
    }
    pub fn encode(&self, bytes: &mut [u8]) {
        let bytes = &mut bytes[..HEADER];
        bytes.fill(0);
        bytes[0..4].copy_from_slice(&self.magic.to_be_bytes());
        bytes[4..8].copy_from_slice(&self.version.to_be_bytes());
        bytes[8..16].copy_from_slice(&self.request_id.to_be_bytes());
        bytes[16..24].copy_from_slice(&self.sequence.to_be_bytes());
        bytes[24..32].copy_from_slice(&self.offset.to_be_bytes());
        bytes[32..36].copy_from_slice(&self.length.to_be_bytes());
        bytes[36..40].copy_from_slice(&self.checksum.to_be_bytes());
        bytes[40..44].copy_from_slice(&self.flags.to_be_bytes());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const LARGE: u32 = protocol::TLSharePayloadBytes as u32;

    /// A large message the rule leaves unchecked, for request 1.
    fn unchecked_sequence() -> u64 {
        (0..)
            .find(|&sequence| !required(1, sequence, LARGE))
            .unwrap()
    }

    /// Small payloads are always checked; large ones about one in
    /// TLShareDataCheckEvery, spread over every slot position of both read
    /// banks (sequence modulo 2 × TLShareDepth) and every batch entry.
    #[test]
    fn the_rule_checks_small_payloads_and_spreads_its_sample() {
        let small = TLShareDataSmallPayloadBytes as u32;
        assert!((0..1000).all(|sequence| required(7, sequence, small - 1)));
        let every = TLShareDataCheckEvery as u64;
        let drawn = (0..1u64 << 16)
            .filter(|&sequence| required(3, sequence, LARGE))
            .count() as u64;
        assert!(drawn > (1 << 16) / every * 9 / 10 && drawn < (1 << 16) / every * 11 / 10);
        let positions = 2 * protocol::TLShareDepth as u64;
        for position in 0..positions {
            assert!((0..4096).any(|request| required(request, position, LARGE)));
            assert!(
                (0..64)
                    .flat_map(|request| (0..1024).map(move |sequence| (request, sequence)))
                    .filter(|&(_, sequence)| sequence % positions == position)
                    .any(|(request, sequence)| required(request, sequence, LARGE))
            );
        }
        for entry in 0..protocol::TLShareReadBatchMaximum as u64 {
            assert!((0..4096).any(|request| required(request, entry, LARGE)));
        }
    }

    /// The checksum covers every header byte but itself, and the payload
    /// where the header flags it.
    #[test]
    fn checksums_cover_the_header_and_any_flagged_payload() {
        let payload = vec![7u8; LARGE as usize];
        let mut damaged = payload.clone();
        damaged[LARGE as usize / 2] ^= 1;
        let checked = DataHeader::new(1, 2, 3, LARGE).checked().sealed(&payload);
        assert!(checked.intact(&payload) && !checked.intact(&damaged));
        let sequence = unchecked_sequence();
        let unchecked = DataHeader::new(1, sequence, 3, LARGE).sealed(&payload);
        assert!(!unchecked.checks_payload());
        assert!(unchecked.intact(&payload) && unchecked.intact(&damaged));
        let mut bytes = [0; HEADER];
        unchecked.encode(&mut bytes);
        for at in (0..HEADER).filter(|at| !(36..40).contains(at)) {
            let mut flipped = bytes;
            flipped[at] ^= 1;
            assert!(
                !DataHeader::decode(&flipped).unwrap().intact(&payload),
                "byte {at}"
            );
        }
        // Clearing the flag breaks the checksum, and so does a resealed
        // header that drops a flag the rule draws.
        let mut cleared = DataHeader::new(1, 2, 3, LARGE).checked().sealed(&payload);
        cleared.flags = 0;
        assert!(!cleared.intact(&payload));
        let small = DataHeader::new(1, 2, 3, 4);
        assert!(small.checks_payload());
        let mut dropped = small;
        dropped.flags = 0;
        let dropped = dropped.sealed(&payload[..4]);
        assert!(!dropped.intact(&payload[..4]));
    }
}
