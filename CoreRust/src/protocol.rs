//! The wire RotorFS's processes and Macs exchange, and checked byte parsing.
//! The values and records below are the schema of the share, range, peer
//! proof and server control protocols. Core's header repeats the values it
//! declares with the C type each has here (header_tests.rs holds the two
//! equal) and declares each record as laid out here, which the literal
//! layouts below and wire_layout_tests.rs pin. Integer fields travel in
//! network byte order. Parsing performs no allocation, I/O, callbacks (other
//! than the caller's checksum), or DMA. A borrowed input never escapes.
#![forbid(unsafe_code)]
use crate::big_endian::{u32_at, u64_at};
use std::ffi::{c_char, c_int};

header_constants! {
    // The share protocol: bounded ReadBatch (ordinary product reads keep
    // compact frames); reads stripe in 4 MiB, so a 16 MiB read covers both
    // lanes evenly; per-transaction RDMA read/write control travels on the
    // lane QP; a batch's successor is sent while the batch is in flight;
    // operation 16 is Changes, the serving Mac's folder change journal; an
    // RDMA write names its file ranges in a table; a file's creation opens
    // the file and answers its read-write handle; a data header's checksum
    // covers the header on every message and its payload on the messages it
    // flags; Changes names the files that went away (`TLShareChangeGone`);
    // the server's config hands an RDMA lane a channel number; every
    // message on an RDMA lane's queue pair is a cell of one length,
    // `TLShareCellBytes` (`TLShareCellHeader`, cell.rs); an RDMA lane is a
    // channel on a link, the queue pair its config names by `linkID`; a
    // link is made only by a link hello (`TLShareFlagLink`), and every RDMA
    // lane's hello names its link with `TLShareFlagAttach`; a writable RDMA
    // session has write lanes (`TLShareFlagWriteLane`), each on the link of
    // one of its read lanes; and a stream READ's successor may be sent while
    // the READ is in flight, and a READ's window is 24 MiB
    // (`TLRangeWindowMessages`, 384 cells).
    TLShareProtocolVersion: c_int = 34;
    TLShareReadBatchMaximum: c_int = 12;
    TLShareMaximumReadLanes: c_int = 4;
    TLShareReadStripeBytes: c_int = 4 * 1024 * 1024;
    TLShareDefaultPort: c_int = 19820;
    TLShareMaximumPathBytes: c_int = 4096;
    TLShareMaximumSymlinkBytes: c_int = TLShareMaximumPathBytes;
    TLShareMaximumDirectoryBytes: c_int = 16 * 1024 * 1024;
    TLShareFrameBytes: c_int = 4096;
    TLShareSlotFrames: c_int = 257;
    TLShareSlotBytes: c_int = TLShareSlotFrames * TLShareFrameBytes;
    TLSharePayloadBytes: c_int = 1024 * 1024;
    TLShareDepth: c_int = 3;
    TLShareAckEveryBatches: c_int = 4;
    TLShareBufferBankCount: c_int = 8;
    TLShareMaximumReadBytes: c_int = 1024 * 1024 * 1024;
    TLShareMaximumWriteBytes: c_int = 1024 * 1024 * 1024;
    TLShareMaximumRetries: c_int = 3;
    /// The most file ranges one RDMA write names; see
    /// `TLShareWriteExtentWire`.
    TLShareMaximumWriteExtents: c_int = 4096;
    TLShareHelloMagic: c_int = 0x544c5348;
    TLShareConfigMagic: c_int = 0x544c5343;
    TLSharePeerMagic: c_int = 0x544c5350;
    TLShareRequestMagic: c_int = 0x544c5351;
    TLShareResponseMagic: c_int = 0x544c5359;
    TLShareDirectoryMagic: c_int = 0x544c5345;
    TLShareDataMagic: c_int = 0x544c5344;
    /// `TLShareDataHeader::flags`: the checksum covers the payload too.
    TLShareDataPayloadChecked: c_int = 1;
    /// An RDMA sender checks every payload under TLShareDataSmallPayloadBytes
    /// and about one in TLShareDataCheckEvery of the rest; a TCP sender
    /// checks every payload (frame.rs).
    TLShareDataCheckEvery: c_int = 64;
    TLShareDataSmallPayloadBytes: c_int = 64 * 1024;
    TLPeerProofMagic: c_int = 0x544c5052;
    TLPeerProofVersion: c_int = 1;
    TLShareRDMARouteListMagic: c_int = 0x544c524c;
    TLShareRDMAProofMagic: c_int = 0x544c5250;
    TLShareRDMAProofVersion: c_int = 1;
    TLShareMaximumRDMARoutes: c_int = 8;
    TLShareGIDBytes: c_int = 16;
    TLShareLinkIDBytes: c_int = 16;
    TLShareRDMAProofNonceBytes: c_int = 32;
    /// A server lane polls its receive queue this long after each step, then
    /// sleeps on TLS; a client idle for longer than the doorbell interval
    /// rings first.
    TLShareUplinkKeepWarmMilliseconds: c_int = 1000;
    TLShareUplinkDoorbellMilliseconds: c_int = 500;

    TLShareItemTypeFile: c_int = 1;
    TLShareItemTypeDirectory: c_int = 2;
    TLShareItemTypeSymlink: c_int = 3;

    // TLShareOperation.
    TLShareOperationStat: u32 = 1;
    TLShareOperationList: u32 = 2;
    /// Replies with the new file's read-write handle, as Open does.
    TLShareOperationCreateFile: u32 = 3;
    TLShareOperationCreateDirectory: u32 = 4;
    TLShareOperationRemove: u32 = 5;
    TLShareOperationRename: u32 = 6;
    TLShareOperationTruncate: u32 = 7;
    TLShareOperationSynchronize: u32 = 8;
    TLShareOperationRead: u32 = 9;
    TLShareOperationWrite: u32 = 10;
    TLShareOperationStatFS: u32 = 11;
    TLShareOperationOpen: u32 = 12;
    TLShareOperationClose: u32 = 13;
    TLShareOperationCreateSymlink: u32 = 14;
    TLShareOperationReadSymlink: u32 = 15;
    /// The directories where names appeared since a cursor; see
    /// `TLShareChangesReset`.
    TLShareOperationChanges: u32 = 16;
    TLShareOperationLookup: u32 = 17;
    TLShareOperationReadBatch: u32 = 18;
    /// Wakes an RDMA lane's server, which sleeps on TLS once it has polled
    /// its receive queue for `TLShareUplinkKeepWarmMilliseconds`; no reply.
    TLShareOperationDoorbell: u32 = 19;

    TLShareFlagReadWrite: c_int = 1 << 0;
    TLShareFlagResume: c_int = 1 << 1;
    TLShareFlagBulkTCP: c_int = 1 << 2;
    TLShareFlagAccessQuery: c_int = 1 << 3;
    TLShareFlagRequireRDMA: c_int = 1 << 4;
    TLShareFlagRouteList: c_int = 1 << 5;
    /// An independent lane group. ReadWrite additionally permits
    /// physical-range write partitioning; it must match on the primary and
    /// every auxiliary.
    TLShareFlagStripedRead: c_int = 1 << 6;
    /// The TLS-only metadata sibling of a live RDMA session; never a bulk
    /// lane.
    TLShareFlagMetadataOnly: c_int = 1 << 7;
    /// The hello opens a channel on the link its `linkID` names, a queue
    /// pair an earlier hello of the same peer made: only on an RDMA lane's
    /// hello.
    TLShareFlagAttach: c_int = 1 << 8;
    /// A link hello: the hello makes a link, a proved queue pair with no
    /// channel, and asks for no session. Only with `TLShareFlagAccessQuery`
    /// and `TLShareFlagRequireRDMA`, no other flag and a zero `linkID`. Its
    /// config names the new link's ID and channel 0; sessions then open
    /// channels on the link with `TLShareFlagAttach`.
    TLShareFlagLink: c_int = 1 << 9;
    /// A write lane of a live writable RDMA session: a lane that carries
    /// writes only, on the link of one of the session's read lanes. Only
    /// with `TLShareFlagReadWrite` and `TLShareFlagAttach`, the session's ID
    /// and secret, and that read lane's GIDs and `linkID`. `reserved` is
    /// `lanes << 16 | lane` as on a striped lane, and counts the session's
    /// write lanes, one for each of its read lanes, from 1.
    TLShareFlagWriteLane: c_int = 1 << 10;
    TLShareRequestFlagDirectory: c_int = 1 << 0;
    TLShareRequestFlagReplace: c_int = 1 << 1;
    TLShareRequestFlagOpenRead: c_int = 1 << 2;
    TLShareRequestFlagOpenWrite: c_int = 1 << 3;

    // A StatFS response's mode describes the backing volume. Zero is never a
    // guess.
    TLShareCaseSensitive: c_int = 1;
    TLShareCaseInsensitivePreserving: c_int = 2;

    /// A Changes request names the share's change journal it last saw in
    /// handle (0 for none) and its cursor in generation; every other field is
    /// zero, with no paths. The response names the journal in handle (never
    /// 0) and the cursor to send next in bytesTransferred, and carries the
    /// size entries journaled after the cursor (size at most
    /// `TLShareMaximumChanges`), back to back: each a `TLShareChangeWire`
    /// and then its nameLength bytes of name, so payloadLength is the sum of
    /// 16 + nameLength. An entry's flags are `TLShareChangeSubtree`,
    /// `TLShareChangeGone` or 0, no other bit. Flags 0, with no name, say a
    /// name appeared, or may have appeared, in the directory inode names,
    /// each such directory once. Subtree, with a name of 1 to NAME_MAX bytes
    /// that is not "." or ".." and holds no '/' or NUL, says the entry of
    /// that name in that directory was a directory that moved away, went away
    /// or was replaced, so a name may have changed anywhere below what a
    /// client held there; each (directory, name) once, and the directory is
    /// journaled with flags 0 too. Gone, with a name of the same form, says
    /// the entry of that name in that directory was an item other than a
    /// directory that was removed, renamed away or replaced, so a client may
    /// hold an item there that is gone from the folder; each (directory, name)
    /// once, and the directory is journaled with flags 0 too when a name may
    /// have appeared there. Gone with no name says more such items went away
    /// in that directory than the server names, so a client may hold any
    /// item there that is gone from the folder; once per directory. Reset
    /// in response.mode says the cursor is another journal's,
    /// below the journal's floor (the sequence of the last entry it dropped,
    /// or its head when it last reset) or past its head, so any directory may
    /// have gained a name; it carries no entries. A server whose folder no
    /// stream watches yet answers Reset and starts one; one whose stream
    /// failed to start answers ENOTSUP. Its generation is the session's, as
    /// in every response.
    TLShareChangesReset: c_int = 1 << 0;
    TLShareMaximumChanges: c_int = 1024;
    TLShareChangeSubtree: c_int = 1 << 0;
    TLShareChangeGone: c_int = 1 << 1;

    // TLShareTransport.
    TLShareTransportRDMA: u32 = 1;
    TLShareTransportTCP: u32 = 2;

    TLShareSessionIDBytes: c_int = 16;
    TLShareSessionSecretBytes: c_int = 32;
    TLShareTrustIDBytes: c_int = 16;
    TLPeerProofUUIDBytes: c_int = 16;
    TLPeerProofChallengeBytes: c_int = 32;
    TLPeerProofCertificateBytes: c_int = 2048;

    TLShareRDMAProofChallenge: c_int = 0;
    TLShareRDMAProofClient: c_int = 1;
    TLShareRDMAProofServer: c_int = 2;
    TLShareRDMAProofConfirm: c_int = 3;
    TLShareRDMAProofAccepted: c_int = 4;

    // TLPeerProofRole.
    TLPeerProofRoleClient: u32 = 1;
    TLPeerProofRoleServer: u32 = 2;
    TLPeerProofFrameBytes: c_int = TLShareFrameBytes;

    // The fixed-length cell (cell.rs): one RDMA message of the one length a
    // queue pair of cells carries, so a receive need not know what arrives
    // in it.
    /// 'TLSL': the first word of every cell.
    TLShareCellMagic: c_int = 0x544c534c;
    TLShareCellHeaderBytes: c_int = 64;
    /// The most payload a cell carries.
    TLShareCellPayloadBytes: c_int = 64 * 1024;
    /// The length of every SEND and every receive: the header, the payload,
    /// then padding, which the sender zeroes.
    TLShareCellBytes: c_int = TLShareCellHeaderBytes + TLShareCellPayloadBytes;
    /// Where a cell lives in a slab: 17 frames of the receive ring.
    TLShareCellSlotBytes: c_int = 17 * TLShareFrameBytes;
    /// The receives a Mac keeps posted.
    TLShareCellReceiveDepth: c_int = 60;
    /// The most SENDs a Mac keeps in flight.
    TLShareCellSendDepth: c_int = 48;
    // TLShareCellKind. REQUEST opens a request and carries its
    // `TLShareCellRequest`; DATA carries file bytes, or a write's table of
    // ranges, from the side that has them; ACK answers DATA from the side
    // that received it; FINAL is the server's end of a write, with its
    // response record, or of a refused or cancelled request; CANCEL is the
    // client's end of a request it gives up, a header alone.
    TLShareCellKindRequest: u32 = 1;
    TLShareCellKindData: u32 = 2;
    TLShareCellKindAck: u32 = 3;
    TLShareCellKindFinal: u32 = 4;
    TLShareCellKindCancel: u32 = 5;
    /// `TLShareCellHeader::flags`: payloadChecksum covers the payload.
    TLShareCellPayloadChecked: c_int = 1 << 0;
    /// `TLShareCellHeader::flags`: the server refused the request, on a FINAL
    /// only.
    TLShareCellRefused: c_int = 1 << 1;
    // TLShareCellOperation, a `TLShareCellRequest`'s.
    TLShareCellOperationBatch: u32 = 1;
    TLShareCellOperationRead: u32 = 2;
    TLShareCellOperationWrite: u32 = 3;

    /// A write's first window is its table and this many times
    /// `TLSharePayloadBytes`, 12 MiB or 192 cells, of data, and each window
    /// after it 12 MiB more; the server answers each window but the last with
    /// an ACK, and the write with its FINAL. A read's DATA cells travel in
    /// windows of `TLRangeWindowMessages` times `TLRangePayloadBytes`, 24 MiB
    /// or 384 cells.
    TLShareWindowMessages: c_int = TLShareDepth * TLShareAckEveryBatches;

    // The range protocol: the RDMA peer exchange record and the read slot,
    // depth, payload and read-window geometry.
    TLRangeProtocolVersion: c_int = 2;
    TLRangeFrameBytes: c_int = 4096;
    TLRangeSlotFrames: c_int = 257;
    TLRangeSlotBytes: c_int = TLRangeFrameBytes * TLRangeSlotFrames;
    TLRangePayloadBytes: c_int = 1024 * 1024;
    TLRangeDepth: c_int = 3;
    TLRangeAckEveryBatches: c_int = 8;
    TLRangeMaximumRetries: c_int = 3;
    TLRangePeerMagic: c_int = 0x544c5250;
    TLRangeWindowMessages: c_int = TLRangeDepth * TLRangeAckEveryBatches;

    // The Agent's local control of a running share server: one fixed-size
    // request on the server's control descriptor, which disconnects an
    // authenticated peer or adds or removes a trusted one.
    TLShareServerControlMagic: c_int = 0x52534643;
    TLShareServerControlVersion: c_int = 2;
    TLShareServerControlDisconnectPeer: c_int = 1;
    TLShareServerControlAddTrustedPeer: c_int = 2;
    TLShareServerControlRemoveTrustedPeer: c_int = 3;
    TLShareRDMADeviceBytes: c_int = 64;
}

/// The largest request the client builds from coalesced write-behind data;
/// one control round trip per this many bytes.
#[allow(non_upper_case_globals)]
pub(crate) const TLShareMaximumCoalescedWriteBytes: c_int = 64 * 1024 * 1024;
/// A client requests a batch's successor once at most this much of the
/// batch's payload is not ready (cells/port_batch.rs): three full messages,
/// ~333 us of wire, against the ~120-200 us the server needs to take its
/// REQUEST, check it and prepare its first cells from cache. Both ends hold
/// it: the server's link polls for that REQUEST once the last cell of the
/// fewest entries after which this much or less of the batch is left has
/// crossed (cells/server.rs, `successor`), since none can come before.
pub(crate) const SUCCESSOR_LEAD_BYTES: usize = 3 * TLSharePayloadBytes as usize;
/// A client pre-stages a stream READ's successor once at least one group
/// (3 MiB bank) has landed and at most this many groups remain
/// (`cells/port_read.rs`): four groups (12 MiB, halfway through a 24 MiB
/// range), strictly above the server's three-group `HELD` preparation bound
/// so the successor's REQUEST lands while the predecessor still has more
/// than three groups left to transmit. Both ends hold it: the server's link
/// watches for that REQUEST from the group whose landing leaves at most
/// this many groups (`cells/server.rs`, `read_successor`).
pub(crate) const READ_SUCCESSOR_LEAD_GROUPS: usize = 4;
/// The bytes of one range of a write's table.
const EXTENT: usize = size_of::<TLShareWriteExtentWire>();

/// Darwin's longest name of a path component (`<sys/syslimits.h>`), which
/// the libc crate lacks.
pub const NAME_MAX: c_int = 255;
/// The longest share name a config record carries.
pub const SHARE_NAME_BYTES: usize = 64;

const _: () = {
    assert!(TLShareReadBatchMaximum <= TLShareWindowMessages);
    assert!(TLShareReadBatchMaximum <= TLRangeWindowMessages);
    assert!(size_of::<TLPeerProofWire>() <= TLPeerProofFrameBytes as usize);
    // A lane rings well before the server stops polling.
    assert!(2 * TLShareUplinkDoorbellMilliseconds <= TLShareUplinkKeepWarmMilliseconds);
    // A payload fits one registered slot, and the receive ring stays below
    // 1024 frames.
    assert!(
        size_of::<TLShareDataHeader>() + TLSharePayloadBytes as usize <= TLShareSlotBytes as usize
    );
    assert!(TLShareSlotFrames * TLShareDepth < 1024);
    // A read's banks hold two windows.
    assert!(TLShareBufferBankCount >= 2 * TLShareAckEveryBatches);
    // A maximum read or write is whole payloads, and a coalesced write is at
    // most a maximum write and at least one window.
    assert!(TLShareMaximumReadBytes % TLSharePayloadBytes == 0);
    assert!(TLShareMaximumWriteBytes % TLSharePayloadBytes == 0);
    assert!(TLShareMaximumCoalescedWriteBytes <= TLShareMaximumWriteBytes);
    // A write's whole table is one cell.
    assert!(
        TLShareMaximumWriteExtents as usize * size_of::<TLShareWriteExtentWire>()
            <= TLShareCellPayloadBytes as usize
    );
    assert!(
        TLShareMaximumCoalescedWriteBytes as u64
            >= TLShareWindowMessages as u64 * TLSharePayloadBytes as u64
    );
    // The same for the range protocol, whose messages each hold a 1 MiB
    // FSKit callback.
    assert!(
        size_of::<TLShareDataHeader>() + TLRangePayloadBytes as usize <= TLRangeSlotBytes as usize
    );
    assert!(TLRangeSlotFrames * TLRangeDepth < 1024);
    assert!(TLRangePayloadBytes >= 1024 * 1024);
    // A cell is its header and a full payload, and fits a slot of whole
    // frames; the receives a Mac keeps posted stay below the ring's 1024
    // frames, and no Mac holds more SENDs than its peer keeps receives.
    assert!(size_of::<TLShareCellHeader>() == TLShareCellHeaderBytes as usize);
    assert!(TLShareCellBytes == TLShareCellHeaderBytes + TLShareCellPayloadBytes);
    assert!(TLShareCellBytes <= TLShareCellSlotBytes);
    assert!(TLShareCellSlotBytes % TLShareFrameBytes == 0);
    assert!(TLShareCellSlotBytes / TLShareFrameBytes * TLShareCellReceiveDepth < 1024);
    assert!(TLShareCellSendDepth <= TLShareCellReceiveDepth);
    // Only a full cell's payload can go unchecked, and a batch entry's or a
    // message's payload is whole cells.
    assert!(TLShareCellPayloadBytes == TLShareDataSmallPayloadBytes);
    assert!(TLSharePayloadBytes % TLShareCellPayloadBytes == 0);
    // A request record, a write's response and a write's whole table are
    // each one cell's payload.
    assert!(size_of::<TLShareCellRequest>() <= TLShareCellPayloadBytes as usize);
    assert!(size_of::<TLShareResponseWire>() <= TLShareCellPayloadBytes as usize);
    assert!(
        TLShareMaximumWriteExtents as usize * size_of::<TLShareWriteExtentWire>()
            <= TLShareCellPayloadBytes as usize
    );
};

// The records. Each is packed as the header declares it, except
// TLRangePeerWire, which has its natural C layout.

#[allow(non_snake_case)]
#[repr(C, packed)]
pub struct TLShareHelloWire {
    pub magic: u32,
    pub version: u32,
    pub requestedFlags: u32,
    pub reserved: u32,
    pub shareID: [u8; 16],
    pub trustID: [u8; TLShareTrustIDBytes as usize],
    pub sessionID: [u8; TLShareSessionIDBytes as usize],
    pub sessionSecret: [u8; TLShareSessionSecretBytes as usize],
    pub clientGID: [u8; TLShareGIDBytes as usize],
    pub serverGID: [u8; TLShareGIDBytes as usize],
    /// With `TLShareFlagAttach`, the ID of the link the hello opens a
    /// channel on, never zero; zero in every other hello, a link hello's
    /// too.
    pub linkID: [u8; TLShareLinkIDBytes as usize],
}

#[allow(non_snake_case)]
#[repr(C, packed)]
pub struct TLShareRDMARouteListWire {
    pub magic: u32,
    pub version: u32,
    pub count: u32,
    pub reserved: u32,
    pub gids: [[u8; TLShareGIDBytes as usize]; TLShareMaximumRDMARoutes as usize],
}

/// A separate, one-use nonce proves this QP. Never put a session resume
/// credential in an unencrypted RDMA frame. RDMA frames contain this record
/// followed by zero padding. A server that opened a channel for a hello
/// with `TLShareFlagAttach` answers its config and then this record over
/// TLS, with the role Accepted, the hello's GIDs and a zero nonce: no queue
/// pair was proved.
#[allow(non_snake_case)]
#[repr(C, packed)]
pub struct TLShareRDMAProofWire {
    pub magic: u32,
    pub version: u32,
    pub role: u32,
    pub reserved: u32,
    pub nonce: [u8; TLShareRDMAProofNonceBytes as usize],
    pub clientGID: [u8; TLShareGIDBytes as usize],
    pub serverGID: [u8; TLShareGIDBytes as usize],
}

#[allow(non_snake_case)]
#[repr(C, packed)]
pub struct TLShareConfigWire {
    pub magic: u32,
    pub version: u32,
    pub status: u32,
    pub grantedFlags: u32,
    pub slotBytes: u32,
    pub depth: u32,
    pub maximumRetries: u32,
    pub ackEveryBatches: u32,
    pub nameLength: u32,
    /// The ID of the link the RDMA lane this connection serves is a channel
    /// on: never zero, and the server's alone. Zero when the connection
    /// serves none.
    pub linkID: [u8; TLShareLinkIDBytes as usize],
    pub shareName: [c_char; SHARE_NAME_BYTES],
    pub selectedTransport: u32,
    /// The channel number of the RDMA lane this connection serves: nonzero,
    /// and no other channel of its link has it. 0 when the connection
    /// serves none.
    pub channel: u32,
    pub shareID: [u8; 16],
    pub trustID: [u8; TLShareTrustIDBytes as usize],
    pub sessionID: [u8; TLShareSessionIDBytes as usize],
    pub sessionSecret: [u8; TLShareSessionSecretBytes as usize],
}

#[allow(non_snake_case)]
#[repr(C, packed)]
pub struct TLPeerProofWire {
    pub magic: u32,
    pub version: u32,
    pub role: u32,
    pub reserved: u32,
    pub transactionID: [u8; TLPeerProofUUIDBytes as usize],
    pub trustID: [u8; TLPeerProofUUIDBytes as usize],
    pub challenge: [u8; TLPeerProofChallengeBytes as usize],
    pub certificateLength: u16,
    pub reserved16: u16,
    pub certificate: [u8; TLPeerProofCertificateBytes as usize],
}

#[allow(non_snake_case)]
#[repr(C, packed)]
pub struct TLSharePeerWire {
    pub magic: u32,
    pub version: u32,
    pub lid: u16,
    pub gidIndex: u16,
    pub queuePairNumber: u32,
    pub packetSequenceNumber: u32,
    pub gid: [u8; 16],
}

#[allow(non_snake_case)]
#[repr(C, packed)]
pub struct TLShareRequestWire {
    pub magic: u32,
    pub version: u32,
    pub operation: u32,
    pub flags: u32,
    pub requestID: u64,
    pub handle: u64,
    pub generation: u64,
    pub offset: u64,
    pub length: u64,
    pub mode: u32,
    pub pathLength: u32,
    pub secondPathLength: u32,
    pub reserved: u32,
}

/// A batch read names up to `TLShareReadBatchMaximum` entries in one BATCH
/// request (`TLShareCellRequest`). The server sends the entries in order as
/// DATA cells under the batch's requestID: each entry starts a new cell and
/// the sequence counts cells across the batch, and one ACK closes it. A BATCH
/// may be sent while another batch is in flight; the server sends its cells
/// after the last cell of that batch's pass in progress.
#[repr(C, packed)]
pub struct TLShareReadBatchEntryWire {
    pub handle: u64,
    pub offset: u64,
    pub length: u32,
    pub reserved: u32,
}

/// One file range of an RDMA write: DATA cell 0 of the write is a table of
/// the WRITE request's count of these, at most `TLShareMaximumWriteExtents`.
/// The data that follows is the ranges' bytes back to back in table order,
/// and the request's length is the sum of their lengths. Each range is at
/// least one byte and ends at a signed file offset, and no two overlap, so a
/// write split over lanes can commit its parts at once.
#[repr(C, packed)]
pub struct TLShareWriteExtentWire {
    pub offset: u64,
    pub length: u64,
}

#[allow(non_snake_case)]
#[repr(C, packed)]
pub struct TLShareResponseWire {
    pub magic: u32,
    pub version: u32,
    pub status: u32,
    pub itemType: u32,
    pub requestID: u64,
    pub handle: u64,
    pub generation: u64,
    pub bytesTransferred: u64,
    pub size: u64,
    /// A StatFS answer carries the backing allocation unit here.
    pub allocatedSize: u64,
    pub itemID: u64,
    pub parentID: u64,
    pub mode: u32,
    pub uid: u32,
    pub gid: u32,
    pub linkCount: u32,
    pub modifySeconds: i64,
    pub modifyNanoseconds: i32,
    pub payloadLength: u32,
    pub totalBytes: u64,
    pub freeBytes: u64,
}

#[allow(non_snake_case)]
#[repr(C, packed)]
pub struct TLShareDirectoryEntryWire {
    pub magic: u32,
    pub itemType: u32,
    pub mode: u32,
    pub nameLength: u32,
    pub uid: u32,
    pub gid: u32,
    pub linkCount: u32,
    pub reserved: u32,
    pub size: u64,
    pub allocatedSize: u64,
    pub itemID: u64,
    pub parentID: u64,
    pub modifySeconds: i64,
    pub modifyNanoseconds: i32,
    pub reserved2: u32,
}

/// The head of one entry of a Changes response's payload: a directory's
/// inode, the identity a response's itemID carries, its
/// `TLShareChangeSubtree` or `TLShareChangeGone` flag, and the length of the
/// name that follows it, 0 unless a flag is set.
#[allow(non_snake_case)]
#[repr(C, packed)]
pub struct TLShareChangeWire {
    pub inode: u64,
    pub flags: u32,
    pub nameLength: u32,
}

#[allow(non_snake_case)]
#[repr(C, packed)]
pub struct TLShareDataHeader {
    pub magic: u32,
    pub version: u32,
    pub requestID: u64,
    pub sequence: u64,
    pub logicalOffset: u64,
    pub payloadBytes: u32,
    pub checksum: u32,
    pub flags: u32,
    pub reserved: [u8; 20],
}

/// The first `TLShareCellHeaderBytes` of every cell. version is
/// `TLShareProtocolVersion` and channel the lane's, from its
/// `TLShareConfigWire`, never 0. sequence is a DATA cell's index in its
/// request's data and the next index an ACK wants; offset is the offset of a
/// DATA cell's first payload byte; status is an ACK's or a FINAL's, 0 or an
/// errno. linkSequence is 1 on the first cell a Mac sends after the RDMA
/// proof, then one more per cell of any kind, and 0 follows 0xFFFFFFFF.
/// payloadChecksum is the CRC32 of the payload when the flags say
/// `TLShareCellPayloadChecked`, by the rule of `TLShareDataCheckEvery`, and
/// checksum the CRC32 of the 60 bytes before it. Every field a kind does not
/// use is zero (cell.rs).
#[allow(non_snake_case)]
#[repr(C, packed)]
pub struct TLShareCellHeader {
    pub magic: u32,
    pub version: u32,
    pub kind: u32,
    pub channel: u32,
    pub requestID: u64,
    pub sequence: u64,
    pub offset: u64,
    pub payloadBytes: u32,
    pub flags: u32,
    pub status: u32,
    pub linkSequence: u32,
    pub payloadChecksum: u32,
    pub checksum: u32,
}

/// A REQUEST cell's payload. BATCH carries count entries, at most
/// `TLShareReadBatchMaximum`; READ carries handle, offset and length; WRITE
/// carries handle, in count the ranges of its table and in length its data
/// bytes. Every field an operation does not use is zero, and so is every
/// entry past count.
#[repr(C, packed)]
pub struct TLShareCellRequest {
    pub operation: u32,
    pub count: u32,
    pub handle: u64,
    pub offset: u64,
    pub length: u64,
    pub entries: [TLShareReadBatchEntryWire; TLShareReadBatchMaximum as usize],
}

#[allow(non_snake_case)]
#[repr(C)]
pub struct TLRangePeerWire {
    pub magic: u32,
    pub version: u32,
    pub lid: u16,
    pub gidIndex: u16,
    pub queuePairNumber: u32,
    pub packetSequenceNumber: u32,
    pub gid: [u8; 16],
}

#[allow(non_snake_case)]
#[repr(C, packed)]
pub struct TLShareServerControlRequestWire {
    pub magic: u32,
    pub version: u32,
    pub command: u32,
    pub requestID: [u8; 16],
    pub shareID: [u8; 16],
    pub trustID: [u8; TLShareTrustIDBytes as usize],
    pub fingerprint: [c_char; 64],
    pub rdmaDevice: [c_char; TLShareRDMADeviceBytes as usize],
}

pub fn relative_path(path: &[u8], allow_root: bool) -> bool {
    if path.len() > TLShareMaximumPathBytes as usize || path.contains(&0) {
        return false;
    }
    if path.is_empty() {
        return allow_root;
    }
    path.split(|&b| b == b'/').all(|part| {
        !part.is_empty() && part.len() <= NAME_MAX as usize && part != b"." && part != b".."
    })
}

pub fn gid_valid(gid: &[u8]) -> bool {
    gid.len() == 16 && gid[0] != 0xff && gid.iter().any(|&b| b != 0)
}

pub fn rdma_proof(
    proof: &[u8],
    role: u32,
    nonce: Option<&[u8]>,
    client: &[u8],
    server: &[u8],
) -> bool {
    proof.len() == 80
        && u32_at(proof, 0) as u64 == TLShareRDMAProofMagic as u64
        && u32_at(proof, 4) as u64 == TLShareRDMAProofVersion as u64
        && u32_at(proof, 8) == role
        && role as u64 <= TLShareRDMAProofAccepted as u64
        && u32_at(proof, 12) == 0
        && proof[16..48].iter().any(|&b| b != 0)
        && nonce.is_none_or(|expected| proof[16..48] == *expected)
        && gid_valid(&proof[48..64])
        && gid_valid(&proof[64..80])
        && proof[48..64] == *client
        && proof[64..80] == *server
}

pub fn proof_padding(frame: &[u8]) -> bool {
    frame.len() == TLShareFrameBytes as usize && frame[80..].iter().all(|&b| b == 0)
}

/// Host-order fields only; this is an in-process C adapter value, never wire layout.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(C)]
pub struct Request {
    pub request_id: u64,
    pub handle: u64,
    pub generation: u64,
    pub offset: u64,
    pub length: u64,
    pub operation: u32,
    pub flags: u32,
    pub mode: u32,
    pub path_length: u32,
    pub second_path_length: u32,
}

core_layout! {
    TLShareHelloWire(TLShareHelloWire): size 144, align 1 {
        magic: 0,
        version: 4,
        requestedFlags: 8,
        reserved: 12,
        shareID: 16,
        trustID: 32,
        sessionID: 48,
        sessionSecret: 64,
        clientGID: 96,
        serverGID: 112,
        linkID: 128,
    }
    TLShareRDMARouteListWire(TLShareRDMARouteListWire): size 144, align 1 {
        magic: 0,
        version: 4,
        count: 8,
        reserved: 12,
        gids: 16,
    }
    TLShareRDMAProofWire(TLShareRDMAProofWire): size 80, align 1 {
        magic: 0,
        version: 4,
        role: 8,
        reserved: 12,
        nonce: 16,
        clientGID: 48,
        serverGID: 64,
    }
    TLShareConfigWire(TLShareConfigWire): size 204, align 1 {
        magic: 0,
        version: 4,
        status: 8,
        grantedFlags: 12,
        slotBytes: 16,
        depth: 20,
        maximumRetries: 24,
        ackEveryBatches: 28,
        nameLength: 32,
        linkID: 36,
        shareName: 52,
        selectedTransport: 116,
        channel: 120,
        shareID: 124,
        trustID: 140,
        sessionID: 156,
        sessionSecret: 172,
    }
    TLPeerProofWire(TLPeerProofWire): size 2132, align 1 {
        magic: 0,
        version: 4,
        role: 8,
        reserved: 12,
        transactionID: 16,
        trustID: 32,
        challenge: 48,
        certificateLength: 80,
        reserved16: 82,
        certificate: 84,
    }
    TLSharePeerWire(TLSharePeerWire): size 36, align 1 {
        magic: 0,
        version: 4,
        lid: 8,
        gidIndex: 10,
        queuePairNumber: 12,
        packetSequenceNumber: 16,
        gid: 20,
    }
    TLShareRequestWire(TLShareRequestWire): size 72, align 1 {
        magic: 0,
        version: 4,
        operation: 8,
        flags: 12,
        requestID: 16,
        handle: 24,
        generation: 32,
        offset: 40,
        length: 48,
        mode: 56,
        pathLength: 60,
        secondPathLength: 64,
        reserved: 68,
    }
    TLShareReadBatchEntryWire(TLShareReadBatchEntryWire): size 24, align 1 {
        handle: 0,
        offset: 8,
        length: 16,
        reserved: 20,
    }
    TLShareWriteExtentWire(TLShareWriteExtentWire): size 16, align 1 {
        offset: 0,
        length: 8,
    }
    TLShareResponseWire(TLShareResponseWire): size 128, align 1 {
        magic: 0,
        version: 4,
        status: 8,
        itemType: 12,
        requestID: 16,
        handle: 24,
        generation: 32,
        bytesTransferred: 40,
        size: 48,
        allocatedSize: 56,
        itemID: 64,
        parentID: 72,
        mode: 80,
        uid: 84,
        gid: 88,
        linkCount: 92,
        modifySeconds: 96,
        modifyNanoseconds: 104,
        payloadLength: 108,
        totalBytes: 112,
        freeBytes: 120,
    }
    TLShareDirectoryEntryWire(TLShareDirectoryEntryWire): size 80, align 1 {
        magic: 0,
        itemType: 4,
        mode: 8,
        nameLength: 12,
        uid: 16,
        gid: 20,
        linkCount: 24,
        reserved: 28,
        size: 32,
        allocatedSize: 40,
        itemID: 48,
        parentID: 56,
        modifySeconds: 64,
        modifyNanoseconds: 72,
        reserved2: 76,
    }
    TLShareChangeWire(TLShareChangeWire): size 16, align 1 {
        inode: 0,
        flags: 8,
        nameLength: 12,
    }
    TLShareDataHeader(TLShareDataHeader): size 64, align 1 {
        magic: 0,
        version: 4,
        requestID: 8,
        sequence: 16,
        logicalOffset: 24,
        payloadBytes: 32,
        checksum: 36,
        flags: 40,
        reserved: 44,
    }
    TLShareCellHeader(TLShareCellHeader): size 64, align 1 {
        magic: 0,
        version: 4,
        kind: 8,
        channel: 12,
        requestID: 16,
        sequence: 24,
        offset: 32,
        payloadBytes: 40,
        flags: 44,
        status: 48,
        linkSequence: 52,
        payloadChecksum: 56,
        checksum: 60,
    }
    TLShareCellRequest(TLShareCellRequest): size 320, align 1 {
        operation: 0,
        count: 4,
        handle: 8,
        offset: 16,
        length: 24,
        entries: 32,
    }
    TLRangePeerWire(TLRangePeerWire): size 36, align 4 {
        magic: 0,
        version: 4,
        lid: 8,
        gidIndex: 10,
        queuePairNumber: 12,
        packetSequenceNumber: 16,
        gid: 20,
    }
    TLShareServerControlRequestWire(TLShareServerControlRequestWire): size 188, align 1 {
        magic: 0,
        version: 4,
        command: 8,
        requestID: 12,
        shareID: 28,
        trustID: 44,
        fingerprint: 60,
        rdmaDevice: 124,
    }
    RotorFSShareRequest(Request): size 64, align 8 {
        requestID = request_id: 0,
        handle: 8,
        generation: 16,
        offset: 24,
        length: 32,
        operation: 40,
        flags: 44,
        mode: 48,
        pathLength = path_length: 52,
        secondPathLength = second_path_length: 56,
    }
}

pub fn request(bytes: &[u8], auxiliary: bool) -> Option<Request> {
    if bytes.len() != 72
        || u32_at(bytes, 0) as u64 != TLShareRequestMagic as u64
        || u32_at(bytes, 4) as u64 != TLShareProtocolVersion as u64
    {
        return None;
    }
    let r = Request {
        request_id: u64_at(bytes, 16),
        handle: u64_at(bytes, 24),
        generation: u64_at(bytes, 32),
        offset: u64_at(bytes, 40),
        length: u64_at(bytes, 48),
        operation: u32_at(bytes, 8),
        flags: u32_at(bytes, 12),
        mode: u32_at(bytes, 56),
        path_length: u32_at(bytes, 60),
        second_path_length: u32_at(bytes, 64),
    };
    let doorbell = r.operation as u64 == TLShareOperationDoorbell as u64;
    // Batches travel only on the RDMA queue pair; auxiliary lanes carry no
    // metadata, so their TLS channel carries nothing but doorbells.
    if r.request_id == 0
        || !(1..=TLShareOperationDoorbell).contains(&r.operation)
        || r.operation as u64 == TLShareOperationReadBatch as u64
        || r.path_length as u64 > TLShareMaximumPathBytes as u64
        || r.second_path_length as u64 > TLShareMaximumPathBytes as u64
        || (auxiliary && !doorbell)
        || (doorbell && bytes[12..16].iter().chain(&bytes[24..]).any(|&b| b != 0))
    {
        return None;
    }
    // Other reserved bytes keep their existing acceptance.
    Some(r)
}

/// The attached TLS role can change the handle ledger, never file contents.
/// Check this immediately after the fixed header, before consuming any body.
pub(crate) fn metadata_request(r: &Request) -> bool {
    const OPEN: u64 = TLShareOperationOpen as u64;
    const CLOSE: u64 = TLShareOperationClose as u64;
    const SYNCHRONIZE: u64 = TLShareOperationSynchronize as u64;
    const LOOKUP: u64 = TLShareOperationLookup as u64;
    const READ_SYMLINK: u64 = TLShareOperationReadSymlink as u64;
    const STAT_FS: u64 = TLShareOperationStatFS as u64;
    const STAT: u64 = TLShareOperationStat as u64;
    const LIST: u64 = TLShareOperationList as u64;
    const CHANGES: u64 = TLShareOperationChanges as u64;
    if r.offset != 0 || r.length != 0 || r.mode != 0 || r.second_path_length != 0 {
        return false;
    }
    match r.operation as u64 {
        OPEN => {
            r.flags as u64 == TLShareRequestFlagOpenRead as u64
                && r.handle == 0
                && r.generation == 0
                && r.path_length != 0
        }
        CLOSE | SYNCHRONIZE => {
            r.flags == 0 && r.handle != 0 && r.generation == 0 && r.path_length == 0
        }
        LOOKUP | READ_SYMLINK | STAT_FS => r.flags == 0 && r.handle == 0 && r.generation == 0,
        STAT => r.flags == 0 && r.generation == 0,
        LIST => r.flags == 0 && r.handle == 0,
        // The handle names a change journal and the generation its cursor.
        CHANGES => r.flags == 0 && r.path_length == 0,
        _ => false,
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ReadBatchEntry {
    pub handle: u64,
    pub offset: u64,
    pub length: u32,
}

/// One 24-byte batch entry. No descriptor lookup or DMA occurs until every
/// entry of a request has passed this syntax and signed-offset validation.
pub(crate) fn batch_entry(entry: &[u8]) -> Option<ReadBatchEntry> {
    let handle = u64_at(entry, 0);
    let offset = u64_at(entry, 8);
    let length = u32_at(entry, 16);
    (handle != 0
        && length != 0
        && length as u64 <= TLSharePayloadBytes as u64
        && offset <= i64::MAX as u64 - length as u64
        && u32_at(entry, 20) == 0)
        .then_some(ReadBatchEntry {
            handle,
            offset,
            length,
        })
}

/// One file range of an RDMA write, host order (`TLShareWriteExtentWire`).
/// RotorFSReaderWrite takes an array of them.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct WriteExtent {
    pub offset: u64,
    pub length: u64,
}
/// The ranges data bytes `start..start + length` of `extents` fill, cut to
/// those bytes: the table of that part of the write.
pub fn write_extents_part(extents: &[WriteExtent], start: u64, length: u64) -> Vec<WriteExtent> {
    let end = start.saturating_add(length);
    let mut first = 0_u64;
    let mut part = Vec::new();
    for extent in extents {
        let last = first + extent.length;
        let (from, to) = (start.max(first), end.min(last));
        if from < to {
            part.push(WriteExtent {
                offset: extent.offset + (from - first),
                length: to - from,
            });
        }
        first = last;
    }
    part
}
/// The file end the first `written` data bytes of `extents` reach: the
/// furthest end of the ranges, or parts of ranges, they filled.
pub fn write_extents_reach(extents: &[WriteExtent], written: u64) -> u64 {
    let mut left = written;
    let mut reach = 0;
    for extent in extents {
        if left == 0 {
            break;
        }
        let filled = left.min(extent.length);
        reach = reach.max(extent.offset + filled);
        left -= filled;
    }
    reach
}
/// Seals `extents` into a write's table, `out`, which holds exactly them.
pub fn encode_write_extents(extents: &[WriteExtent], out: &mut [u8]) {
    for (extent, at) in extents.iter().zip(out.as_chunks_mut::<EXTENT>().0) {
        at[..8].copy_from_slice(&extent.offset.to_be_bytes());
        at[8..].copy_from_slice(&extent.length.to_be_bytes());
    }
}
/// Whether `extents` can be a write's table for `length` data bytes: 1 to
/// `TLShareMaximumWriteExtents` ranges of at least a byte, each ending at a
/// signed file offset, no two overlapping, whose lengths add up to `length`.
pub fn write_extents_valid(extents: &[WriteExtent], length: u64) -> bool {
    let mut total = 0_u64;
    if !(1..=TLShareMaximumWriteExtents as usize).contains(&extents.len())
        || !extents.iter().all(|extent| {
            total = total.saturating_add(extent.length);
            extent.length != 0
                && extent.length <= i64::MAX as u64
                && extent.offset <= i64::MAX as u64 - extent.length
        })
        || total != length
    {
        return false;
    }
    let mut spans: Vec<_> = extents
        .iter()
        .map(|extent| (extent.offset, extent.offset + extent.length))
        .collect();
    spans.sort_unstable();
    spans.windows(2).all(|pair| pair[0].1 <= pair[1].0)
}
/// The table of a write whose WRITE request names `count` ranges and `length`
/// data bytes, when it is one (`write_extents_valid`).
pub fn write_extents(table: &[u8], count: usize, length: u64) -> Option<Vec<WriteExtent>> {
    if table.len() != count.checked_mul(EXTENT)? {
        return None;
    }
    let extents: Vec<_> = table
        .as_chunks::<EXTENT>()
        .0
        .iter()
        .map(|at| WriteExtent {
            offset: u64_at(at, 0),
            length: u64_at(at, 8),
        })
        .collect();
    write_extents_valid(&extents, length).then_some(extents)
}

/// Validate one listing record before native code reads its fixed-size fields.
/// Returns the complete record length, borrowing (and never copying) the name.
pub fn directory_entry(bytes: &[u8]) -> Option<usize> {
    if bytes.len() < 80
        || bytes.len() > TLShareMaximumDirectoryBytes as usize
        || u32_at(bytes, 0) as u64 != TLShareDirectoryMagic as u64
    {
        return None;
    }
    let count = u32_at(bytes, 12) as usize;
    let end = 80_usize.checked_add(count)?;
    let name = bytes.get(80..end)?;
    if count == 0
        || name == b"."
        || name == b".."
        || name.contains(&0)
        || name.contains(&b'/')
        || std::str::from_utf8(name).is_err()
    {
        return None;
    }
    Some(end)
}

#[cfg(test)]
#[allow(non_upper_case_globals)]
mod metadata_tests {
    use super::*;
    #[test]
    fn metadata_role_only_admits_read_metadata_and_target_handle_retirement() {
        for operation in 1..=TLShareOperationDoorbell {
            let mut q = Request {
                request_id: 1,
                operation,
                ..Default::default()
            };
            if operation == TLShareOperationOpen {
                q.flags = TLShareRequestFlagOpenRead as u32;
                q.path_length = 1;
            }
            if operation == TLShareOperationClose || operation == TLShareOperationSynchronize {
                q.handle = 1;
            }
            if operation == TLShareOperationChanges {
                q.handle = 1;
                q.generation = 1;
            }
            let allowed = matches!(
                operation,
                TLShareOperationOpen
                    | TLShareOperationLookup
                    | TLShareOperationStat
                    | TLShareOperationList
                    | TLShareOperationReadSymlink
                    | TLShareOperationStatFS
                    | TLShareOperationClose
                    | TLShareOperationSynchronize
                    | TLShareOperationChanges
            );
            assert_eq!(metadata_request(&q), allowed, "opcode {operation}");
            if allowed {
                for field in 0..4 {
                    let mut bad = q;
                    match field {
                        0 => bad.offset = 1,
                        1 => bad.length = 1,
                        2 => bad.mode = 1,
                        _ => bad.second_path_length = 1,
                    }
                    assert!(!metadata_request(&bad));
                }
            }
            if operation == TLShareOperationOpen {
                q.flags |= TLShareRequestFlagOpenWrite as u32;
                assert!(!metadata_request(&q));
            }
            if operation == TLShareOperationClose || operation == TLShareOperationSynchronize {
                q.handle = 0;
                assert!(!metadata_request(&q));
            }
            if operation == TLShareOperationChanges {
                for field in 0..2 {
                    let mut bad = q;
                    match field {
                        0 => bad.flags = 1,
                        _ => bad.path_length = 1,
                    }
                    assert!(!metadata_request(&bad));
                }
            }
        }
    }
}
