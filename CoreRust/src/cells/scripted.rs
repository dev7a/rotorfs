//! A scripted server on one end of a made-up wire (ibv_fake.rs), for the
//! tests of the Agent's client channel against a server that answers what
//! the test tells it to (port_agent_tests.rs): a started link over its own
//! pool and slab, which the test turns, and the bytes of a made-up file.
use super::{link::Link, pool::Pool};
use crate::{cell, crc, ibv::fake::Device, protocol, queue, verbs};
use std::{ffi::c_int, ptr, slice, sync::LazyLock};

const SLOT: usize = protocol::TLShareCellSlotBytes as usize;
const HEADER: usize = protocol::TLShareCellHeaderBytes as usize;
const CELL: usize = protocol::TLShareCellBytes as usize;
/// The channel the server's queue pair carries.
pub(crate) const CHANNEL: u32 = 0x1717;
pub(crate) const KIND_REQUEST: u32 = protocol::TLShareCellKindRequest;
pub(crate) const KIND_DATA: u32 = protocol::TLShareCellKindData;
pub(crate) const KIND_ACK: u32 = protocol::TLShareCellKindAck;
pub(crate) const KIND_FINAL: u32 = protocol::TLShareCellKindFinal;

/// The bytes of a made-up file from `position`: a pattern that repeats every
/// 257 * 256 bytes, which no cell's length divides.
pub(crate) fn file(position: u64, length: usize) -> Vec<u8> {
    const PERIOD: usize = 257 * 256;
    static RUN: LazyLock<Vec<u8>> = LazyLock::new(|| {
        (0..PERIOD as u64)
            .map(|at| at.wrapping_mul(31).wrapping_add(at / 257) as u8)
            .collect()
    });
    let mut bytes = Vec::with_capacity(length);
    let mut at = (position % PERIOD as u64) as usize;
    while bytes.len() < length {
        let count = (length - bytes.len()).min(PERIOD - at);
        bytes.extend_from_slice(&RUN[at..at + count]);
        at = 0;
    }
    bytes
}

/// One cell that landed at the server: its header and its payload.
pub(crate) type Arrived = (cell::Header, Vec<u8>);

/// The scripted server: a started link on the wire's other end, over its
/// own pool and slab, posting as a share server lane does.
pub(crate) struct Server {
    link: Link,
    pool: Pool,
    context: verbs::Context,
    /// What retired its link, or zero.
    pub(crate) failed: c_int,
    /// The channels its queue pair carries beside CHANNEL.
    pub(crate) carried: Vec<u32>,
    _queue: Box<queue::Queue>,
    _device: Box<Device>,
    _slab: Vec<u8>,
}
impl Server {
    /// A started server on `device`, one end of a wire, over `slots` slots.
    pub(crate) fn new(mut device: Box<Device>, slots: u16) -> Self {
        let mut slab = vec![0; SLOT * slots as usize];
        let (base, bytes) = (slab.as_mut_ptr(), slab.len());
        let mut queue = Box::new(device.queue(base, bytes, 0, CELL as u32));
        let context = verbs::Context {
            native: (&raw mut *queue).cast(),
            send: (&raw mut device.send).cast(),
            receive: (&raw mut device.receive).cast(),
            slab: base,
            data: bytes,
            slab_bytes: bytes,
            slot: SLOT as u32,
            stop: ptr::null(),
            control: ptr::null(),
            fence: &raw const device.fence,
        };
        let mut server = Self {
            link: Link::new(),
            pool: Pool::new(base, bytes, SLOT, slots).unwrap(),
            context,
            failed: 0,
            carried: Vec::new(),
            _queue: queue,
            _device: device,
            _slab: slab,
        };
        // SAFETY: the device, its queue and the slab outlive the context,
        // and this thread alone posts and polls them.
        let r = unsafe { verbs::Runtime::direct(&server.context) };
        server.link.start(&r, &server.pool).unwrap();
        server
    }
    /// One turn: the cells that landed, each with its payload, their slots
    /// back in the pool. A retired link lands nothing more.
    pub(crate) fn turn(&mut self) -> Vec<Arrived> {
        let mut cells = Vec::new();
        // SAFETY: as in new().
        let r = unsafe { verbs::Runtime::direct(&self.context) };
        let also = &self.carried;
        let mut landed = |cell: super::link::Landed| {
            // The fixture's queue pair carries its one channel, and those a
            // test added.
            let carried = cell.header.channel == CHANNEL || also.contains(&cell.header.channel);
            if carried {
                cells.push(cell);
            }
            carried
        };
        let turned = self.link.collect(&r, &self.pool, &mut landed);
        if let Err(code) = turned.and_then(|_| self.link.post(&r, &self.pool)) {
            self.failed = code;
        }
        cells
            .into_iter()
            .map(|cell| {
                // SAFETY: a slot of the live slab, which the server holds.
                let payload = unsafe {
                    slice::from_raw_parts(
                        self.pool.at(cell.slot).add(HEADER),
                        cell.header.payload as usize,
                    )
                }
                .to_vec();
                self.pool.give(&[cell.slot]);
                (cell.header, payload)
            })
            .collect()
    }
    /// Queues one cell: `payload` in a free slot, under `header`.
    pub(crate) fn queue(&mut self, header: cell::Header, payload: &[u8]) {
        let mut slot = [0];
        assert!(self.pool.take(&mut slot), "the server's pool has a slot");
        let end = HEADER + payload.len();
        self.pool.mark(slot[0], self.pool.dirty(slot[0]).max(end));
        // SAFETY: a slot the server holds, at least a cell long.
        unsafe {
            ptr::copy_nonoverlapping(
                payload.as_ptr(),
                self.pool.at(slot[0]).add(HEADER),
                payload.len(),
            )
        };
        if header.kind == KIND_DATA {
            self.link.data(slot[0], header);
        } else {
            self.link.control(slot[0], header);
        }
    }
    /// Drops the DATA cells of `channel`'s request `id` that wait, as a
    /// server does ahead of the FINAL that ends a request early: how many.
    pub(crate) fn drop_data(&mut self, channel: u32, id: u64) -> usize {
        self.link.drop_data(channel, id, &self.pool)
    }
    /// Queues DATA cell `sequence` of read `id`, its payload checked. A
    /// damaged one carries a payload that its header's checksum does not
    /// cover.
    pub(crate) fn data(
        &mut self,
        id: u64,
        sequence: u64,
        offset: u64,
        payload: &[u8],
        damaged: bool,
    ) {
        let header =
            cell::Header::data(CHANNEL, id, sequence, offset, payload, true, crc::checksum);
        if damaged {
            let mut payload = payload.to_vec();
            let middle = payload.len() / 2;
            payload[middle] ^= 0x80;
            self.queue(header, &payload);
        } else {
            self.queue(header, payload);
        }
    }
}
