//! Shared stream data-header codec. No packed foreign references or I/O.
#![forbid(unsafe_code)]
use crate::big_endian::{u32_at, u64_at};
use crate::protocol::{self, TLShareDataMagic, TLShareProtocolVersion};

pub(crate) struct DataHeader {
    pub magic: u32,
    pub version: u32,
    pub request_id: u64,
    pub sequence: u64,
    pub offset: u64,
    pub length: u32,
    pub checksum: u32,
}
impl DataHeader {
    pub fn new(request_id: u64, sequence: u64, offset: u64, length: u32, checksum: u32) -> Self {
        Self {
            magic: TLShareDataMagic as u32,
            version: TLShareProtocolVersion as u32,
            request_id,
            sequence,
            offset,
            length,
            checksum,
        }
    }
    pub fn decode(bytes: &[u8]) -> Option<Self> {
        if bytes.len() < size_of::<protocol::TLShareDataHeader>() {
            return None;
        }
        Some(Self {
            magic: u32_at(bytes, 0),
            version: u32_at(bytes, 4),
            request_id: u64_at(bytes, 8),
            sequence: u64_at(bytes, 16),
            offset: u64_at(bytes, 24),
            length: u32_at(bytes, 32),
            checksum: u32_at(bytes, 36),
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
        let bytes = &mut bytes[..size_of::<protocol::TLShareDataHeader>()];
        bytes.fill(0);
        bytes[0..4].copy_from_slice(&self.magic.to_be_bytes());
        bytes[4..8].copy_from_slice(&self.version.to_be_bytes());
        bytes[8..16].copy_from_slice(&self.request_id.to_be_bytes());
        bytes[16..24].copy_from_slice(&self.sequence.to_be_bytes());
        bytes[24..32].copy_from_slice(&self.offset.to_be_bytes());
        bytes[32..36].copy_from_slice(&self.length.to_be_bytes());
        bytes[36..40].copy_from_slice(&self.checksum.to_be_bytes());
    }
}
