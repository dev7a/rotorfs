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
    // lane QP; a batch's successor is sent before its predecessor's ACK;
    // operation 16 is Changes, the serving Mac's folder change journal; an
    // RDMA write names its file ranges in a table and sends each message at
    // its own length; a file's creation opens the file and answers its
    // read-write handle; a data header's checksum covers the header on every
    // message and its payload on the messages it flags; Changes names the
    // files that went away (`TLShareChangeGone`).
    TLShareProtocolVersion: c_int = 28;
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
    TLShareRDMAProofNonceBytes: c_int = 32;
    /// 'TLSU': client to server control.
    TLShareUplinkMagic: c_int = 0x544c5355;
    /// 'TLSW': server to client write control.
    TLShareDownlinkMagic: c_int = 0x544c5357;
    /// 'TLSX': a refused read, in data receives.
    TLShareRefusalMagic: c_int = 0x544c5358;
    /// One TN3205 frame.
    TLShareControlFrameBytes: c_int = TLShareFrameBytes;
    /// The wr_id of U and uplink SENDs.
    TLShareUplinkWorkID: c_int = TLShareUplinkMagic;
    /// The wr_id of downlink SENDs and RECVs.
    TLShareDownlinkWorkID: c_int = TLShareDownlinkMagic;
    /// A server lane polls its uplink this long after each step, then sleeps
    /// on TLS; a client idle for longer than the doorbell interval rings
    /// first.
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
    /// Wakes an RDMA lane's uplink polling; no reply. See
    /// `TLShareUplinkWire`.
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

    // TLShareUplinkKind. Kind 5 is reserved and invalid.
    TLShareUplinkBatch: u32 = 1;
    TLShareUplinkRead: u32 = 2;
    TLShareUplinkWrite: u32 = 3;
    TLShareUplinkReadAck: u32 = 4;
    // TLShareDownlinkKind.
    TLShareDownlinkWindowAck: u32 = 1;
    TLShareDownlinkFinal: u32 = 2;
    TLShareDownlinkRefused: c_int = 1 << 0;

    /// A write is one uplink WRITE frame, then its messages in windows of
    /// this many messages: message 0 holds its table of file ranges, and the
    /// messages after it the data of those ranges back to back, a payload
    /// each and the last one the rest (`TLShareWriteExtentWire`). Every
    /// message is sent at exactly the length of its header and payload, which
    /// the frame's count and length decide. The server posts a window's
    /// receives, at those lengths, only after it admits the request;
    /// Thunderbolt holds each SEND until its receive exists, so posting is
    /// both the readiness and the only flow control. Each window but the
    /// last ends in a downlink WINDOW_ACK: status 0 with next at the window
    /// end advances, EBADMSG with next inside the window resends from it
    /// within the retry budget. The last window, a file error or a refusal
    /// ends in the downlink FINAL, which carries the response a final Write
    /// response carried. A refused write still sends its first window, which
    /// the server absorbs.
    TLShareWindowMessages: c_int = TLShareDepth * TLShareAckEveryBatches;
    /// The client prepares the next write messages while up to
    /// `TLShareDepth` sends are in flight, so its send ring is two batches
    /// deep; a slot is reused only after the send that last used it
    /// completed.
    TLShareWriteSendSlots: c_int = 2 * TLShareDepth;

    // The range protocol: the RDMA peer exchange record and the read slot,
    // depth and payload geometry, which equal the share values above.
    TLRangeProtocolVersion: c_int = 2;
    TLRangeFrameBytes: c_int = 4096;
    TLRangeSlotFrames: c_int = 257;
    TLRangeSlotBytes: c_int = TLRangeFrameBytes * TLRangeSlotFrames;
    TLRangePayloadBytes: c_int = 1024 * 1024;
    TLRangeDepth: c_int = 3;
    TLRangeAckEveryBatches: c_int = 4;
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
/// The bytes of one entry of a batch read.
#[allow(non_upper_case_globals)]
const TLShareReadBatchEntryBytes: c_int = size_of::<TLShareReadBatchEntryWire>() as c_int;
/// The bytes of one range of a write's table.
const EXTENT: usize = size_of::<TLShareWriteExtentWire>();

/// Darwin's longest name of a path component (`<sys/syslimits.h>`), which
/// the libc crate lacks.
pub const NAME_MAX: c_int = 255;
/// The longest share name a config record carries.
pub const SHARE_NAME_BYTES: usize = 64;

const _: () = {
    assert!(TLShareReadBatchMaximum <= TLShareWindowMessages);
    assert!(size_of::<TLShareUplinkWire>() <= TLShareControlFrameBytes as usize);
    assert!(size_of::<TLShareDownlinkWire>() <= TLShareControlFrameBytes as usize);
    assert!(size_of::<TLPeerProofWire>() <= TLPeerProofFrameBytes as usize);
    // A lane rings well before the server stops polling.
    assert!(2 * TLShareUplinkDoorbellMilliseconds <= TLShareUplinkKeepWarmMilliseconds);
    // A payload fits one registered slot, and the receive ring stays below
    // 1024 frames.
    assert!(
        size_of::<TLShareDataHeader>() + TLSharePayloadBytes as usize <= TLShareSlotBytes as usize
    );
    assert!(TLShareSlotFrames * TLShareDepth < 1024);
    // Two bounded control windows, and the write send ring, fit the client
    // slab.
    assert!(TLShareBufferBankCount >= 2 * TLShareAckEveryBatches);
    assert!(TLShareWriteSendSlots <= TLShareBufferBankCount * TLShareDepth);
    // A maximum read or write is whole payloads, and a coalesced write is at
    // most a maximum write and at least one window.
    assert!(TLShareMaximumReadBytes % TLSharePayloadBytes == 0);
    assert!(TLShareMaximumWriteBytes % TLSharePayloadBytes == 0);
    assert!(TLShareMaximumCoalescedWriteBytes <= TLShareMaximumWriteBytes);
    // A write's whole table is one message.
    assert!(
        TLShareMaximumWriteExtents as usize * size_of::<TLShareWriteExtentWire>()
            <= TLSharePayloadBytes as usize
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
/// followed by zero padding.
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
    pub totalBytes: u64,
    pub freeBytes: u64,
    pub shareName: [c_char; SHARE_NAME_BYTES],
    pub selectedTransport: u32,
    pub reserved: u32,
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

/// A batch read names up to `TLShareReadBatchMaximum` entries in one uplink
/// BATCH frame. Each entry produces one data frame with the batch requestID
/// and its zero-based entry sequence, and one READ_ACK covers the complete
/// (at most 12-frame) window. A BATCH sent while another batch is in flight
/// names it in ackRequestID ("follows"); its first group's frames follow the
/// final group of that batch's pass in progress and precede everything the
/// server does about that pass's READ_ACK.
#[repr(C, packed)]
pub struct TLShareReadBatchEntryWire {
    pub handle: u64,
    pub offset: u64,
    pub length: u32,
    pub reserved: u32,
}

/// One file range of an RDMA write: message 0 of the write is a table of
/// the WRITE frame's count of these, at most `TLShareMaximumWriteExtents`.
/// The data that follows is the ranges' bytes back to back in table order,
/// and the frame's length is the sum of their lengths. Each range is at least
/// one byte and ends at a signed file offset, and no two overlap, so a write
/// split over lanes can commit its parts at once.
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

/// Client to server, on a lane QP of an RDMA session, as one fixed-size SEND
/// frame of exactly `TLShareControlFrameBytes`: the record, then zero
/// padding. BATCH carries count entries and, in ackRequestID, the batch it
/// follows (0 when sent to an idle lane); READ carries handle, offset and
/// length; WRITE carries handle, in count the ranges of its table and in
/// length its data bytes; READ_ACK names the request it acknowledges with the
/// window end (or first bad frame) and status. Every field a kind does not
/// use is zero.
/// The checksum is a CRC32 of every byte before it; sequence is per lane (1
/// after the RDMA proof, +1 per uplink frame).
#[allow(non_snake_case)]
#[repr(C, packed)]
pub struct TLShareUplinkWire {
    pub magic: u32,
    pub version: u32,
    pub kind: u32,
    pub count: u32,
    pub sequence: u64,
    pub ackRequestID: u64,
    pub ackNext: u64,
    pub ackStatus: u32,
    pub reserved: u32,
    pub requestID: u64,
    pub handle: u64,
    pub offset: u64,
    pub length: u64,
    pub entries: [TLShareReadBatchEntryWire; TLShareReadBatchMaximum as usize],
    pub reserved2: u32,
    pub checksum: u32,
}

/// Server to client, writes only: a window acknowledgement, or the final
/// result carrying the response record a final TLS Write response carried.
#[allow(non_snake_case)]
#[repr(C, packed)]
pub struct TLShareDownlinkWire {
    pub magic: u32,
    pub version: u32,
    pub kind: u32,
    pub flags: u32,
    pub requestID: u64,
    pub next: u64,
    pub status: u32,
    pub reserved: u32,
    pub response: TLShareResponseWire,
    pub reserved2: u32,
    pub checksum: u32,
}

/// Server to client in place of a data frame: a refused READ or BATCH fills
/// each receive the client posted for its first group with this header and
/// payloadBytes of zeros, so the frame is exactly the receive's length. Its
/// first 36 bytes line up with `TLShareDataHeader`; the magic tells them
/// apart.
#[allow(non_snake_case)]
#[repr(C, packed)]
pub struct TLShareRefusalWire {
    pub magic: u32,
    pub version: u32,
    pub requestID: u64,
    pub sequence: u64,
    pub logicalOffset: u64,
    pub payloadBytes: u32,
    pub status: u32,
    pub reserved: [u8; 20],
    pub checksum: u32,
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
    TLShareHelloWire(TLShareHelloWire): size 128, align 1 {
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
        totalBytes: 36,
        freeBytes: 44,
        shareName: 52,
        selectedTransport: 116,
        reserved: 120,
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
    TLShareUplinkWire(TLShareUplinkWire): size 376, align 1 {
        magic: 0,
        version: 4,
        kind: 8,
        count: 12,
        sequence: 16,
        ackRequestID: 24,
        ackNext: 32,
        ackStatus: 40,
        reserved: 44,
        requestID: 48,
        handle: 56,
        offset: 64,
        length: 72,
        entries: 80,
        reserved2: 368,
        checksum: 372,
    }
    TLShareDownlinkWire(TLShareDownlinkWire): size 176, align 1 {
        magic: 0,
        version: 4,
        kind: 8,
        flags: 12,
        requestID: 16,
        next: 24,
        status: 32,
        reserved: 36,
        response: 40,
        reserved2: 168,
        checksum: 172,
    }
    TLShareRefusalWire(TLShareRefusalWire): size 64, align 1 {
        magic: 0,
        version: 4,
        requestID: 8,
        sequence: 16,
        logicalOffset: 24,
        payloadBytes: 32,
        status: 36,
        reserved: 40,
        checksum: 60,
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
    // Batches travel only on the RDMA uplink; auxiliary lanes carry no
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
/// entry of a frame has passed this syntax and signed-offset validation.
fn batch_entry(entry: &[u8]) -> Option<ReadBatchEntry> {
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

const FRAME: usize = TLShareControlFrameBytes as usize;
const UPLINK: usize = size_of::<TLShareUplinkWire>();
const ENTRIES: usize = 80;
const BATCH: usize = TLShareReadBatchMaximum as usize;

/// One uplink frame, host order.
/// Fields a kind does not use are zero.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Uplink {
    pub kind: u32,
    pub sequence: u64,
    pub ack_request: u64,
    pub ack_next: u64,
    pub ack_status: u32,
    pub request: u64,
    pub handle: u64,
    pub offset: u64,
    pub length: u64,
    pub count: usize,
    pub entries: [ReadBatchEntry; BATCH],
}
impl Uplink {
    /// A BATCH's entries; none for every other kind.
    pub fn entries(&self) -> &[ReadBatchEntry] {
        if self.kind as u64 == TLShareUplinkBatch as u64 {
            &self.entries[..self.count.min(BATCH)]
        } else {
            &[]
        }
    }
}

/// A complete uplink frame: exact length, magic, version, CRC32 over every
/// record byte before the checksum, zero reserved words and padding, and each
/// kind's field rules. The server checks sequence and request order itself.
pub fn uplink(frame: &[u8], crc: impl Fn(&[u8]) -> u32) -> Option<Uplink> {
    const UPLINK_BATCH: u64 = TLShareUplinkBatch as u64;
    const UPLINK_READ: u64 = TLShareUplinkRead as u64;
    const UPLINK_WRITE: u64 = TLShareUplinkWrite as u64;
    const UPLINK_READ_ACK: u64 = TLShareUplinkReadAck as u64;
    if frame.len() != FRAME
        || u32_at(frame, 0) as u64 != TLShareUplinkMagic as u64
        || u32_at(frame, 4) as u64 != TLShareProtocolVersion as u64
        || u32_at(frame, 44) != 0
        || u32_at(frame, UPLINK - 8) != 0
        || frame[UPLINK..].iter().any(|&b| b != 0)
        || crc(&frame[..UPLINK - 4]) != u32_at(frame, UPLINK - 4)
    {
        return None;
    }
    let mut u = Uplink {
        kind: u32_at(frame, 8),
        count: u32_at(frame, 12) as usize,
        sequence: u64_at(frame, 16),
        ack_request: u64_at(frame, 24),
        ack_next: u64_at(frame, 32),
        ack_status: u32_at(frame, 40),
        request: u64_at(frame, 48),
        handle: u64_at(frame, 56),
        offset: u64_at(frame, 64),
        length: u64_at(frame, 72),
        entries: [ReadBatchEntry::default(); BATCH],
    };
    let kind = u.kind as u64;
    let batch = kind == UPLINK_BATCH;
    let write = kind == UPLINK_WRITE;
    let entries = if batch { u.count } else { 0 };
    let size = TLShareReadBatchEntryBytes as usize;
    if (batch && !(1..=BATCH).contains(&u.count))
        || (write && !(1..=TLShareMaximumWriteExtents as usize).contains(&u.count))
        || (!batch && !write && u.count != 0)
        || frame[ENTRIES + entries * size..ENTRIES + BATCH * size]
            .iter()
            .any(|&b| b != 0)
    {
        return None;
    }
    for (index, entry) in u.entries[..entries].iter_mut().enumerate() {
        let at = ENTRIES + index * size;
        *entry = batch_entry(&frame[at..at + size])?;
    }
    let range = |maximum: u64| {
        u.handle != 0 && (1..=maximum).contains(&u.length) && u.offset <= i64::MAX as u64 - u.length
    };
    let no_ack = u.ack_request == 0 && u.ack_next == 0 && u.ack_status == 0;
    let no_range = u.handle == 0 && u.offset == 0 && u.length == 0;
    let valid = match kind {
        // A BATCH's ack_request names the batch it follows (0 at an idle lane).
        UPLINK_BATCH => u.ack_next == 0 && u.ack_status == 0 && no_range && u.request != 0,
        UPLINK_READ => no_ack && u.request != 0 && range(TLShareMaximumReadBytes as u64),
        UPLINK_WRITE => {
            no_ack
                && u.request != 0
                && u.handle != 0
                && u.offset == 0
                && (1..=TLShareMaximumWriteBytes as u64).contains(&u.length)
        }
        UPLINK_READ_ACK => {
            u.ack_request != 0
                && (u.ack_status == 0 || u.ack_status as u64 == libc::EBADMSG as u64)
                && u.request == 0
                && no_range
        }
        _ => false,
    };
    valid.then_some(u)
}

/// Seals `u` into one complete frame, padding included.
pub fn encode_uplink(u: &Uplink, frame: &mut [u8; FRAME], crc: impl Fn(&[u8]) -> u32) {
    frame.fill(0);
    for (at, value) in [
        (0, TLShareUplinkMagic as u32),
        (4, TLShareProtocolVersion as u32),
        (8, u.kind),
        (12, u.count as u32),
        (40, u.ack_status),
    ] {
        frame[at..at + 4].copy_from_slice(&value.to_be_bytes());
    }
    for (at, value) in [
        (16, u.sequence),
        (24, u.ack_request),
        (32, u.ack_next),
        (48, u.request),
        (56, u.handle),
        (64, u.offset),
        (72, u.length),
    ] {
        frame[at..at + 8].copy_from_slice(&value.to_be_bytes());
    }
    let size = TLShareReadBatchEntryBytes as usize;
    for (index, entry) in u.entries().iter().enumerate() {
        let at = ENTRIES + index * size;
        frame[at..at + 8].copy_from_slice(&entry.handle.to_be_bytes());
        frame[at + 8..at + 16].copy_from_slice(&entry.offset.to_be_bytes());
        frame[at + 16..at + 20].copy_from_slice(&entry.length.to_be_bytes());
    }
    let checksum = crc(&frame[..UPLINK - 4]);
    frame[UPLINK - 4..UPLINK].copy_from_slice(&checksum.to_be_bytes());
}

/// One file range of an RDMA write, host order (`TLShareWriteExtentWire`).
/// RotorFSReaderWrite takes an array of them.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct WriteExtent {
    pub offset: u64,
    pub length: u64,
}
/// The messages of a write of `length` data bytes: its table, then its data.
pub fn write_messages(length: u64) -> u64 {
    1 + length.div_ceil(TLSharePayloadBytes as u64)
}
/// The payload bytes of message `sequence` of a write whose table names
/// `count` ranges and whose data is `length` bytes: the table, then a
/// payload of data each, the last message the rest.
pub fn write_payload(sequence: u64, count: usize, length: u64) -> usize {
    if sequence == 0 {
        return count * EXTENT;
    }
    let start = (sequence - 1).saturating_mul(TLSharePayloadBytes as u64);
    length.saturating_sub(start).min(TLSharePayloadBytes as u64) as usize
}
/// The data offset of message `sequence`'s first byte, which its header
/// carries: 0 for the table.
pub fn write_data_offset(sequence: u64) -> u64 {
    sequence.saturating_sub(1) * TLSharePayloadBytes as u64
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
/// The table of a write whose WRITE frame names `count` ranges and `length`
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

const DOWNLINK: usize = size_of::<TLShareDownlinkWire>();
const RESPONSE: usize = size_of::<TLShareResponseWire>();

/// One downlink frame, host order.
/// `response` is a FINAL's response record, and zero in a WINDOW_ACK.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Downlink {
    pub kind: u32,
    pub flags: u32,
    pub request: u64,
    pub next: u64,
    pub status: u32,
    pub response: [u8; RESPONSE],
}
impl Downlink {
    /// A WINDOW_ACK: `next` is the window end (status 0) or the first
    /// message that failed verification (EBADMSG).
    pub fn window(request: u64, next: u64, status: u32) -> Self {
        Self {
            kind: TLShareDownlinkWindowAck,
            flags: 0,
            request,
            next,
            status,
            response: [0; RESPONSE],
        }
    }
    /// A FINAL carrying `response`, whose status is the frame's.
    pub fn last(request: u64, refused: bool, response: [u8; RESPONSE]) -> Self {
        Self {
            kind: TLShareDownlinkFinal,
            flags: if refused {
                TLShareDownlinkRefused as u32
            } else {
                0
            },
            request,
            next: 0,
            status: u32_at(&response, 8),
            response,
        }
    }
}

/// Seals `d` into one complete frame, padding included.
pub fn encode_downlink(d: &Downlink, frame: &mut [u8; FRAME], crc: impl Fn(&[u8]) -> u32) {
    frame.fill(0);
    for (at, value) in [
        (0, TLShareDownlinkMagic as u32),
        (4, TLShareProtocolVersion as u32),
        (8, d.kind),
        (12, d.flags),
        (32, d.status),
    ] {
        frame[at..at + 4].copy_from_slice(&value.to_be_bytes());
    }
    frame[16..24].copy_from_slice(&d.request.to_be_bytes());
    frame[24..32].copy_from_slice(&d.next.to_be_bytes());
    frame[40..40 + RESPONSE].copy_from_slice(&d.response);
    let checksum = crc(&frame[..DOWNLINK - 4]);
    frame[DOWNLINK - 4..DOWNLINK].copy_from_slice(&checksum.to_be_bytes());
}

/// A complete downlink frame for the write `request`: exact length, magic,
/// version, CRC32, zero reserved words and padding, and each kind's rules.
/// A FINAL's response names the request and carries the frame's status; a
/// refused FINAL has a nonzero status and no handle or transferred bytes.
pub fn downlink(frame: &[u8], request: u64, crc: impl Fn(&[u8]) -> u32) -> Option<Downlink> {
    const WINDOW_ACK: u64 = TLShareDownlinkWindowAck as u64;
    const FINAL: u64 = TLShareDownlinkFinal as u64;
    if frame.len() != FRAME
        || u32_at(frame, 0) as u64 != TLShareDownlinkMagic as u64
        || u32_at(frame, 4) as u64 != TLShareProtocolVersion as u64
        || u32_at(frame, 36) != 0
        || u32_at(frame, DOWNLINK - 8) != 0
        || frame[DOWNLINK..].iter().any(|&b| b != 0)
        || crc(&frame[..DOWNLINK - 4]) != u32_at(frame, DOWNLINK - 4)
    {
        return None;
    }
    let d = Downlink {
        kind: u32_at(frame, 8),
        flags: u32_at(frame, 12),
        request: u64_at(frame, 16),
        next: u64_at(frame, 24),
        status: u32_at(frame, 32),
        response: frame[40..40 + RESPONSE].try_into().unwrap(),
    };
    let r = &d.response;
    let valid = d.request == request
        && match d.kind as u64 {
            WINDOW_ACK => {
                d.flags == 0
                    && (d.status == 0 || d.status as u64 == libc::EBADMSG as u64)
                    && r.iter().all(|&b| b == 0)
            }
            FINAL => {
                let refused = d.flags as u64 == TLShareDownlinkRefused as u64;
                (d.flags == 0 || refused)
                    && d.next == 0
                    && d.status <= i32::MAX as u32
                    && u32_at(r, 0) as u64 == TLShareResponseMagic as u64
                    && u32_at(r, 4) as u64 == TLShareProtocolVersion as u64
                    && u64_at(r, 16) == request
                    && u32_at(r, 8) == d.status
                    && (!refused || (d.status != 0 && u64_at(r, 24) == 0 && u64_at(r, 40) == 0))
            }
            _ => false,
        };
    valid.then_some(d)
}

const REFUSAL: usize = size_of::<TLShareRefusalWire>();

/// Writes the 64-byte header of a refusal frame. The caller zeroes the
/// `length` payload bytes that follow it in the same receive-sized frame.
pub fn encode_refusal(
    header: &mut [u8],
    request: u64,
    sequence: u64,
    offset: u64,
    length: u32,
    status: u32,
    crc: impl Fn(&[u8]) -> u32,
) {
    let header = &mut header[..REFUSAL];
    header.fill(0);
    header[0..4].copy_from_slice(&(TLShareRefusalMagic as u32).to_be_bytes());
    header[4..8].copy_from_slice(&(TLShareProtocolVersion as u32).to_be_bytes());
    header[8..16].copy_from_slice(&request.to_be_bytes());
    header[16..24].copy_from_slice(&sequence.to_be_bytes());
    header[24..32].copy_from_slice(&offset.to_be_bytes());
    header[32..36].copy_from_slice(&length.to_be_bytes());
    header[36..40].copy_from_slice(&status.to_be_bytes());
    let checksum = crc(&header[..REFUSAL - 4]);
    header[REFUSAL - 4..].copy_from_slice(&checksum.to_be_bytes());
}

/// The refused request's nonzero errno, when `header` is the exact refusal
/// the server sends into the receive posted for this frame.
pub fn refusal(
    header: &[u8],
    request: u64,
    sequence: u64,
    offset: u64,
    length: u32,
    crc: impl Fn(&[u8]) -> u32,
) -> Option<i32> {
    let status = (header.len() >= REFUSAL).then(|| u32_at(header, 36))?;
    (u32_at(header, 0) as u64 == TLShareRefusalMagic as u64
        && u32_at(header, 4) as u64 == TLShareProtocolVersion as u64
        && u64_at(header, 8) == request
        && u64_at(header, 16) == sequence
        && u64_at(header, 24) == offset
        && u32_at(header, 32) == length
        && status != 0
        && status <= i32::MAX as u32
        && header[40..REFUSAL - 4].iter().all(|&b| b == 0)
        && crc(&header[..REFUSAL - 4]) == u32_at(header, REFUSAL - 4))
    .then_some(status as i32)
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
