//! Request/response wire records used inside whole client operations.
#![forbid(unsafe_code)]
use crate::{
    big_endian,
    protocol::{self, TLShareProtocolVersion, TLShareRequestMagic, TLShareResponseMagic},
};

pub(crate) struct Response(pub [u8; size_of::<protocol::TLShareResponseWire>()]);
impl Response {
    pub fn valid(&self, id: u64) -> bool {
        self.u32(0) as u64 == TLShareResponseMagic as u64
            && self.u32(4) as u64 == TLShareProtocolVersion as u64
            && self.u64(16) == id
    }
    pub fn status(&self) -> i32 {
        self.u32(8) as i32
    }
    pub fn handle(&self) -> u64 {
        self.u64(24)
    }
    pub fn transferred(&self) -> u64 {
        self.u64(40)
    }
    pub(crate) fn u32(&self, offset: usize) -> u32 {
        big_endian::u32_at(&self.0, offset)
    }
    pub(crate) fn u64(&self, offset: usize) -> u64 {
        big_endian::u64_at(&self.0, offset)
    }
}
pub(crate) fn transfer_request(
    operation: u64,
    id: u64,
    handle: u64,
    offset: u64,
    length: u64,
) -> [u8; size_of::<protocol::TLShareRequestWire>()] {
    let mut bytes = [0; size_of::<protocol::TLShareRequestWire>()];
    bytes[0..4].copy_from_slice(&(TLShareRequestMagic as u32).to_be_bytes());
    bytes[4..8].copy_from_slice(&(TLShareProtocolVersion as u32).to_be_bytes());
    bytes[8..12].copy_from_slice(&(operation as u32).to_be_bytes());
    bytes[16..24].copy_from_slice(&id.to_be_bytes());
    bytes[24..32].copy_from_slice(&handle.to_be_bytes());
    bytes[40..48].copy_from_slice(&offset.to_be_bytes());
    bytes[48..56].copy_from_slice(&length.to_be_bytes());
    bytes
}
