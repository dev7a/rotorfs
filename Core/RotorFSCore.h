#ifndef RotorFSCore_h
#define RotorFSCore_h

/* The Rust core's C interface, as Swift imports it (module RotorFSCore,
 * Core/module.modulemap): the exports Swift calls, the tables Swift
 * implements, the values Swift reads and the records that cross between
 * them, with whatever those declarations name; an enum keeps every case when
 * Swift reads one. The four protocol sections (the share protocol, the range
 * protocol, the connection broker's protocol and the share server's local
 * control) declare their protocols whole, with the constants and wire records
 * only Rust reads, so that Swift's view checks every wire record's layout as
 * well. Outside them, a value or an export that only Rust or Rust's tests
 * read is declared in Rust alone. Declarations only. Rust is the source of
 * every value and layout here: each constant is a Rust constant of the same
 * name, C type and value (CoreRust/src/header_tests.rs reads this file as
 * text), and each record's size, alignment and member offsets are literals
 * that Rust's mirrors (CoreRust/src/layout.rs) and Swift's view of this
 * header (Tests/RotorFSCoreLayoutTests.swift) both check. */

#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* ---- The share protocol ---------------------------------------------------- */

// RotorFS's product protocol. The range protocol below holds the RDMA peer
// exchange record and the read slot, depth and payload geometry, which equal
// the share values.
enum {
    // Protocol 28: a bounded ReadBatch beside compact single-read frames;
    // reads striped in 4 MiB, so a 16 MiB read covers both lanes evenly;
    // per-transaction RDMA read/write control on the lane QP; a batch's
    // successor sent before its predecessor's ACK; operation 16, Changes,
    // the serving Mac's folder change journal, which names the files that
    // went away (TLShareChangeGone); an RDMA write that names its file ranges
    // in a table and sends each message at its own length; a file's creation
    // that opens the file and answers its read-write handle; and a data
    // header whose checksum covers the header on every message and its
    // payload on the messages it flags.
    TLShareProtocolVersion = 28,
    TLShareReadBatchMaximum = 12,
    TLShareMaximumReadLanes = 4,
    TLShareReadStripeBytes = 4 * 1024 * 1024,
    TLShareDefaultPort = 19820,
    TLShareMaximumPathBytes = 4096,
    TLShareMaximumSymlinkBytes = TLShareMaximumPathBytes,
    TLShareMaximumDirectoryBytes = 16 * 1024 * 1024,
    TLShareFrameBytes = 4096,
    TLShareSlotFrames = 257,
    TLShareSlotBytes = TLShareSlotFrames * TLShareFrameBytes,
    TLSharePayloadBytes = 1024 * 1024,
    TLShareDepth = 3,
    TLShareAckEveryBatches = 4,
    TLShareBufferBankCount = 8,
    TLShareMaximumReadBytes = 1024 * 1024 * 1024,
    TLShareMaximumWriteBytes = 1024 * 1024 * 1024,
    TLShareMaximumRetries = 3,
    TLShareMaximumWriteExtents = 4096,

    TLShareHelloMagic = 0x544c5348,
    TLShareConfigMagic = 0x544c5343,
    TLSharePeerMagic = 0x544c5350,
    TLShareRequestMagic = 0x544c5351,
    TLShareResponseMagic = 0x544c5359,
    TLShareDirectoryMagic = 0x544c5345,
    TLShareDataMagic = 0x544c5344,
    /* TLShareDataHeader.flags: the checksum covers the payload too. */
    TLShareDataPayloadChecked = 1,
    /* An RDMA sender checks every payload under
     * TLShareDataSmallPayloadBytes and about one in TLShareDataCheckEvery of
     * the rest; a TCP sender checks every payload. */
    TLShareDataCheckEvery = 64,
    TLShareDataSmallPayloadBytes = 64 * 1024,
    TLPeerProofMagic = 0x544c5052,
    TLPeerProofVersion = 1,
    TLShareRDMARouteListMagic = 0x544c524c,
    TLShareRDMAProofMagic = 0x544c5250,
    TLShareRDMAProofVersion = 1,
    TLShareMaximumRDMARoutes = 8,
    TLShareGIDBytes = 16,
    TLShareRDMAProofNonceBytes = 32,
    TLShareUplinkMagic = 0x544c5355,      /* 'TLSU' client -> server control */
    TLShareDownlinkMagic = 0x544c5357,    /* 'TLSW' server -> client write control */
    TLShareRefusalMagic = 0x544c5358,     /* 'TLSX' refused read, in data receives */
    TLShareControlFrameBytes = TLShareFrameBytes, /* one TN3205 frame */
    TLShareUplinkWorkID = TLShareUplinkMagic,     /* wr_id of U and uplink SENDs */
    TLShareDownlinkWorkID = TLShareDownlinkMagic, /* wr_id of downlink SEND/RECV */
    /* A server lane polls its uplink this long after each step, then sleeps
     * on TLS; a client idle for longer than the doorbell interval rings first. */
    TLShareUplinkKeepWarmMilliseconds = 1000,
    TLShareUplinkDoorbellMilliseconds = 500,
};

enum {
    TLShareItemTypeFile = 1,
    TLShareItemTypeDirectory = 2,
    TLShareItemTypeSymlink = 3,
};

typedef enum : uint32_t {
    TLShareOperationStat = 1,
    TLShareOperationList = 2,
    // Replies with the new file's read-write handle, as Open does.
    TLShareOperationCreateFile = 3,
    TLShareOperationCreateDirectory = 4,
    TLShareOperationRemove = 5,
    TLShareOperationRename = 6,
    TLShareOperationTruncate = 7,
    TLShareOperationSynchronize = 8,
    TLShareOperationRead = 9,
    TLShareOperationWrite = 10,
    TLShareOperationStatFS = 11,
    TLShareOperationOpen = 12,
    TLShareOperationClose = 13,
    TLShareOperationCreateSymlink = 14,
    TLShareOperationReadSymlink = 15,
    // The directories where names appeared since a cursor; see
    // TLShareChangesReset.
    TLShareOperationChanges = 16,
    TLShareOperationLookup = 17,
    TLShareOperationReadBatch = 18,
    // Wakes an RDMA lane's uplink polling; no reply. See TLShareUplinkWire.
    TLShareOperationDoorbell = 19,
} TLShareOperation;

enum {
    TLShareFlagReadWrite = 1u << 0,
    TLShareFlagResume = 1u << 1,
    TLShareFlagBulkTCP = 1u << 2,
    TLShareFlagAccessQuery = 1u << 3,
    TLShareFlagRequireRDMA = 1u << 4,
    TLShareFlagRouteList = 1u << 5,
    /* Independent lane group. ReadWrite additionally permits physical-range
     * write partitioning; it must match on the primary and every auxiliary. */
    TLShareFlagStripedRead = 1u << 6,
    // TLS-only metadata sibling of a live RDMA session; never a bulk lane.
    TLShareFlagMetadataOnly = 1u << 7,
    TLShareRequestFlagDirectory = 1u << 0,
    TLShareRequestFlagReplace = 1u << 1,
    TLShareRequestFlagOpenRead = 1u << 2,
    TLShareRequestFlagOpenWrite = 1u << 3,
};

// StatFS response.mode describes the backing volume. Zero is never a guess.
enum {
    TLShareCaseSensitive = 1,
    TLShareCaseInsensitivePreserving = 2,
};

/* A Changes request names the share's change journal it last saw in handle
 * (0 for none) and its cursor in generation; every other field is zero, with
 * no paths. The response names the journal in handle (never 0) and the cursor
 * to send next in bytesTransferred, and carries the size entries journaled
 * after the cursor (size at most TLShareMaximumChanges), back to back: each a
 * TLShareChangeWire and then its nameLength bytes of name, so payloadLength
 * is the sum of 16 + nameLength. An entry's flags are TLShareChangeSubtree,
 * TLShareChangeGone or 0, no other bit. Flags 0, with no name, say a name
 * appeared, or may have appeared, in the directory inode names, each such
 * directory once. Subtree, with a name of 1 to NAME_MAX bytes that is not "."
 * or ".." and holds no '/' or NUL, says the entry of that name in that
 * directory was a directory that moved away, went away or was replaced, so a
 * name may have changed anywhere below what a client held there; each
 * (directory, name) once, and the directory is journaled with flags 0 too.
 * Gone, with a name of the same form, says the entry of that name in that
 * directory was an item other than a directory that was removed, renamed
 * away or replaced, so a client may hold an item there that is gone from the
 * folder; each (directory, name) once, and the directory is journaled with
 * flags 0 too when a name may have appeared there. Gone with no name says
 * more such items went away in that directory than the server names, so a
 * client may hold any item there that is gone from the folder; once per
 * directory.
 * Reset in response.mode
 * says the cursor is another journal's, below the journal's floor (the
 * sequence of the last entry it dropped, or its head when it last reset) or
 * past its head, so any directory may have gained a name; it carries no
 * entries. A server whose folder no stream watches yet answers Reset and
 * starts one; one whose stream failed to start answers ENOTSUP. Its
 * generation is the session's, as in every response. */
enum {
    TLShareChangesReset = 1u << 0,
    TLShareMaximumChanges = 1024,
    TLShareChangeSubtree = 1u << 0,
    TLShareChangeGone = 1u << 1,
};

typedef enum : uint32_t {
    TLShareTransportRDMA = 1,
    TLShareTransportTCP = 2,
} TLShareTransport;

enum {
    TLShareSessionIDBytes = 16,
    TLShareSessionSecretBytes = 32,
    TLShareTrustIDBytes = 16,
    TLPeerProofUUIDBytes = 16,
    TLPeerProofChallengeBytes = 32,
    TLPeerProofCertificateBytes = 2048,
};

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint32_t requestedFlags;
    uint32_t reserved;
    uint8_t shareID[16];
    uint8_t trustID[TLShareTrustIDBytes];
    uint8_t sessionID[TLShareSessionIDBytes];
    uint8_t sessionSecret[TLShareSessionSecretBytes];
    uint8_t clientGID[TLShareGIDBytes];
    uint8_t serverGID[TLShareGIDBytes];
} TLShareHelloWire;

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint32_t count;
    uint32_t reserved;
    uint8_t gids[TLShareMaximumRDMARoutes][TLShareGIDBytes];
} TLShareRDMARouteListWire;

enum {
    TLShareRDMAProofChallenge = 0,
    TLShareRDMAProofClient = 1,
    TLShareRDMAProofServer = 2,
    TLShareRDMAProofConfirm = 3,
    TLShareRDMAProofAccepted = 4,
};

/* A separate, one-use nonce proves this QP. Never put a session resume
 * credential in an unencrypted RDMA frame. All integer fields are network
 * byte order; RDMA frames contain this record followed by zero padding. */
typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint32_t role;
    uint32_t reserved;
    uint8_t nonce[TLShareRDMAProofNonceBytes];
    uint8_t clientGID[TLShareGIDBytes];
    uint8_t serverGID[TLShareGIDBytes];
} TLShareRDMAProofWire;

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint32_t status;
    uint32_t grantedFlags;
    uint32_t slotBytes;
    uint32_t depth;
    uint32_t maximumRetries;
    uint32_t ackEveryBatches;
    uint32_t nameLength;
    uint64_t totalBytes;
    uint64_t freeBytes;
    char shareName[64];
    uint32_t selectedTransport;
    uint32_t reserved;
    uint8_t shareID[16];
    uint8_t trustID[TLShareTrustIDBytes];
    uint8_t sessionID[TLShareSessionIDBytes];
    uint8_t sessionSecret[TLShareSessionSecretBytes];
} TLShareConfigWire;

typedef enum : uint32_t {
    TLPeerProofRoleClient = 1,
    TLPeerProofRoleServer = 2,
} TLPeerProofRole;

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint32_t role;
    uint32_t reserved;
    uint8_t transactionID[TLPeerProofUUIDBytes];
    uint8_t trustID[TLPeerProofUUIDBytes];
    uint8_t challenge[TLPeerProofChallengeBytes];
    uint16_t certificateLength;
    uint16_t reserved16;
    uint8_t certificate[TLPeerProofCertificateBytes];
} TLPeerProofWire;

enum {
    TLPeerProofFrameBytes = TLShareFrameBytes,
};

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint16_t lid;
    uint16_t gidIndex;
    uint32_t queuePairNumber;
    uint32_t packetSequenceNumber;
    uint8_t gid[16];
} TLSharePeerWire;

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint32_t operation;
    uint32_t flags;
    uint64_t requestID;
    uint64_t handle;
    uint64_t generation;
    uint64_t offset;
    uint64_t length;
    uint32_t mode;
    uint32_t pathLength;
    uint32_t secondPathLength;
    uint32_t reserved;
} TLShareRequestWire;

/* A batch read names up to TLShareReadBatchMaximum entries in one uplink
 * BATCH frame. Each entry produces one data frame with the batch requestID and
 * its zero-based entry sequence, and one READ_ACK covers the complete (at most
 * 12-frame) window. A BATCH sent while another batch is in flight names it in
 * ackRequestID ("follows"); its first group's frames follow the final group of
 * that batch's pass in progress and precede everything the server does about
 * that pass's READ_ACK. */
typedef struct __attribute__((packed)) {
    uint64_t handle;
    uint64_t offset;
    uint32_t length;
    uint32_t reserved;
} TLShareReadBatchEntryWire;

/* One file range of an RDMA write: message 0 of the write is a table of the
 * WRITE frame's count of these, at most TLShareMaximumWriteExtents. The data
 * that follows is the ranges' bytes back to back in table order, and the
 * frame's length is the sum of their lengths. Each range is at least one byte
 * and ends at a signed file offset, and no two overlap, so a write split over
 * lanes can commit its parts at once. */
typedef struct __attribute__((packed)) {
    uint64_t offset;
    uint64_t length;
} TLShareWriteExtentWire;

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint32_t status;
    uint32_t itemType;
    uint64_t requestID;
    uint64_t handle;
    uint64_t generation;
    uint64_t bytesTransferred;
    uint64_t size;
    /// A StatFS answer carries the backing allocation unit here.
    uint64_t allocatedSize;
    uint64_t itemID;
    uint64_t parentID;
    uint32_t mode;
    uint32_t uid;
    uint32_t gid;
    uint32_t linkCount;
    int64_t modifySeconds;
    int32_t modifyNanoseconds;
    uint32_t payloadLength;
    uint64_t totalBytes;
    uint64_t freeBytes;
} TLShareResponseWire;

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t itemType;
    uint32_t mode;
    uint32_t nameLength;
    uint32_t uid;
    uint32_t gid;
    uint32_t linkCount;
    uint32_t reserved;
    uint64_t size;
    uint64_t allocatedSize;
    uint64_t itemID;
    uint64_t parentID;
    int64_t modifySeconds;
    int32_t modifyNanoseconds;
    uint32_t reserved2;
} TLShareDirectoryEntryWire;

/* The head of one entry of a Changes response's payload: a directory's
 * inode, the identity a response's itemID carries, its TLShareChangeSubtree
 * or TLShareChangeGone flag, and the length of the name that follows it, 0
 * unless a flag is set. */
typedef struct __attribute__((packed)) {
    uint64_t inode;
    uint32_t flags;
    uint32_t nameLength;
} TLShareChangeWire;

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint64_t requestID;
    uint64_t sequence;
    uint64_t logicalOffset;
    uint32_t payloadBytes;
    uint32_t checksum;
    uint32_t flags;
    uint8_t reserved[20];
} TLShareDataHeader;

/* RDMA control (share protocol 28). Every lane QP in an RDMA session carries
 * its per-transaction read and write control as fixed-size SEND frames of
 * exactly TLShareControlFrameBytes: the record, then zero padding. The server
 * keeps one standing receive (U) for the next uplink frame whenever that frame
 * can arrive, and never lets a data frame reach U or an uplink frame reach a
 * data receive. The records carry a CRC32 of every byte before the checksum,
 * a per-lane sequence (1 after the RDMA proof, +1 per uplink frame) and
 * increasing request IDs. They are not keyed: like the data, they rely on the
 * cable and the connection's nonce-bound RDMA proof. A lane carries at most
 * two read transactions: the one in flight and one successor batch. */
typedef enum : uint32_t {
    TLShareUplinkBatch = 1,
    TLShareUplinkRead = 2,
    TLShareUplinkWrite = 3,
    TLShareUplinkReadAck = 4,
    /* 5 is reserved and invalid. */
} TLShareUplinkKind;

typedef enum : uint32_t {
    TLShareDownlinkWindowAck = 1,
    TLShareDownlinkFinal = 2,
} TLShareDownlinkKind;

enum { TLShareDownlinkRefused = 1u << 0 };

/* Client -> server. BATCH carries count entries and, in ackRequestID, the
 * batch it follows (0 when sent to an idle lane); READ carries handle, offset
 * and length; WRITE carries handle, in count the ranges of its table and in
 * length its data bytes; READ_ACK names the request it acknowledges with the
 * window end (or first bad frame) and status. Every field a kind does not use
 * is zero. */
typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint32_t kind;
    uint32_t count;
    uint64_t sequence;
    uint64_t ackRequestID;
    uint64_t ackNext;
    uint32_t ackStatus;
    uint32_t reserved;
    uint64_t requestID;
    uint64_t handle;
    uint64_t offset;
    uint64_t length;
    TLShareReadBatchEntryWire entries[TLShareReadBatchMaximum];
    uint32_t reserved2;
    uint32_t checksum;
} TLShareUplinkWire;

/* Server -> client, writes only: a window acknowledgement, or the final
 * result carrying the response record a final TLS Write response carried. */
typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint32_t kind;
    uint32_t flags;
    uint64_t requestID;
    uint64_t next;
    uint32_t status;
    uint32_t reserved;
    TLShareResponseWire response;
    uint32_t reserved2;
    uint32_t checksum;
} TLShareDownlinkWire;

/* Server -> client in place of a data frame: a refused READ or BATCH fills
 * each receive the client posted for its first group with this header and
 * payloadBytes of zeros, so the frame is exactly the receive's length. Its
 * first 36 bytes line up with TLShareDataHeader; the magic tells them apart. */
typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint64_t requestID;
    uint64_t sequence;
    uint64_t logicalOffset;
    uint32_t payloadBytes;
    uint32_t status;
    uint8_t reserved[20];
    uint32_t checksum;
} TLShareRefusalWire;

/* A write is one uplink WRITE frame, then its messages in windows of
 * TLShareWindowMessages: message 0 holds its table of file ranges, and the
 * messages after it the data of those ranges back to back, a payload each and
 * the last one the rest (TLShareWriteExtentWire). Every message is sent at
 * exactly the length of its header and payload, which the frame's count and
 * length decide. The server posts a window's receives, at those lengths, only
 * after it admits the request; Thunderbolt holds each SEND until its receive
 * exists, so posting is both the readiness and the only flow control. Each
 * window but the last ends in a downlink WINDOW_ACK: status 0 with next at
 * the window end advances, EBADMSG with next inside the window resends from
 * it within the retry budget. The last window, a file error or a refusal ends
 * in the downlink FINAL, which carries the response a final Write response
 * carried. A refused write still sends its first window, which the server
 * absorbs. */
enum { TLShareWindowMessages = TLShareDepth * TLShareAckEveryBatches };

/* The client prepares the next write messages while up to TLShareDepth sends
 * are in flight, so its send ring is two batches deep; a slot is reused only
 * after the send that last used it completed. */
enum { TLShareWriteSendSlots = 2 * TLShareDepth };

/* ---- The range protocol: the RDMA peer exchange and the read geometry ------ */

enum {
    TLRangeProtocolVersion = 2,
    TLRangeFrameBytes = 4096,
    TLRangeSlotFrames = 257,
    TLRangeSlotBytes = TLRangeFrameBytes * TLRangeSlotFrames,
    TLRangePayloadBytes = 1024 * 1024,
    TLRangeDepth = 3,
    TLRangeAckEveryBatches = 4,
    TLRangeMaximumRetries = 3,
    TLRangePeerMagic = 0x544c5250,
};

typedef struct {
    uint32_t magic;
    uint32_t version;
    uint16_t lid;
    uint16_t gidIndex;
    uint32_t queuePairNumber;
    uint32_t packetSequenceNumber;
    uint8_t gid[16];
} TLRangePeerWire;

enum { TLRangeWindowMessages = TLRangeDepth * TLRangeAckEveryBatches };

/* ---- The connection broker's protocol -------------------------------------- */

enum {
    TLConnectionBrokerProtocolVersion = 15,
    // Explicit standing-volume access; the authenticated peer still grants it.
    TLConnectionBrokerReadOnlyIntentMagic = 0x544c494f,
    TLConnectionBrokerReadWriteIntentMagic = 0x544c4957,
    TLConnectionBrokerRequestMagic = 0x544c4351,
    TLConnectionBrokerTerminalMagic = 0x544c4354,
    TLConnectionBrokerResumeReportMagic = 0x544c4352,
    // The mounted volume's standing request to hear of a handover: the
    // broker keeps the connection and answers it only when the session is
    // about to hand the volume over for a resume on another route.
    TLConnectionBrokerHandoverNoticeMagic = 0x544c4348,
    // 0x544c434e is reserved and never valid.
    TLConnectionBrokerResponseMagic = 0x544c4353,
    TLConnectionBrokerAddressBytes = 64,
    TLConnectionBrokerFallbackHostBytes = 256,
    TLConnectionBrokerShareNameBytes = 64,
    TLConnectionBrokerDeviceNameBytes = 64,
    TLConnectionBrokerMaximumReadLanes = 4,
    TLConnectionBrokerSocketPathBytes = 104,
    TLConnectionBrokerFlagReadWrite = 1u << 0,
    TLConnectionBrokerFlagInitialTCP = 1u << 1,
};

// What the mounted folder's module made of the one credential a resume
// handed it. The module rebinds on that credential against the peer, and
// only the module knows whether the handshake took: a share renamed or
// downgraded to read-only, or a route that fails to come up, leaves the
// module failed and still polling. The resuming session waits for exactly
// one of these before it says the folder is back, so the reason is small
// enough to be a wire value and specific enough to be a sentence.
enum {
    TLConnectionBrokerResumeOutcomeResumed = 0,
    TLConnectionBrokerResumeOutcomeIdentityMismatch = 1,
    TLConnectionBrokerResumeOutcomeReadOnlyDowngrade = 2,
    TLConnectionBrokerResumeOutcomeTransportFailure = 3,
};

// A handover, one word each way on the notice connection. The broker sends
// Notice when its session is about to upgrade the folder's connection to a
// new route; the volume answers Drained once every operation admitted before
// it has run and every buffered write has gone out on the old session, which
// it has then let go of, or Refused when it cannot hand over.
enum {
    TLConnectionBrokerHandoverNotice = 1,
    TLConnectionBrokerHandoverDrained = 0,
    TLConnectionBrokerHandoverRefused = 1,
};

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint8_t connectionID[16];
} TLConnectionBrokerRequestWire;

// The resume report: a request with the module's answer appended, so the
// broker reads the request it already knows how to read and takes the
// outcome only once the magic says one is there.
typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint8_t connectionID[16];
    uint32_t outcome;
} TLConnectionBrokerResumeReportWire;

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint32_t status;
    uint32_t flags;
    uint16_t port;
    uint16_t addressLength;
    uint16_t fallbackHostLength;
    uint16_t deviceNameLength;
    uint32_t shareNameLength;
    uint32_t reserved;
    char address[TLConnectionBrokerAddressBytes];
    char fallbackHost[TLConnectionBrokerFallbackHostBytes];
    char shareName[TLConnectionBrokerShareNameBytes];
    uint8_t trustID[16];
    uint8_t shareID[16];
    char deviceName[TLConnectionBrokerDeviceNameBytes];
    uint8_t clientGID[16];
    uint8_t serverGID[16];
    uint32_t readLaneCount;
    char readLaneSockets[TLConnectionBrokerMaximumReadLanes - 1][TLConnectionBrokerSocketPathBytes];
    // One optional metadata-only sibling. It is not a data lane and owns no QP.
    char metadataSocket[TLConnectionBrokerSocketPathBytes];
} TLConnectionBrokerResponseWire;

/* ---- The share server's local control -------------------------------------- */

/* The Agent's local control of a running share server: one fixed-size
 * request on the server's control descriptor, integers in network byte order,
 * which disconnects an authenticated peer or adds or removes a trusted one. */
enum {
    TLShareServerControlMagic = 0x52534643,
    TLShareServerControlVersion = 2,
    TLShareServerControlDisconnectPeer = 1,
    TLShareServerControlAddTrustedPeer = 2,
    TLShareServerControlRemoveTrustedPeer = 3,
    TLShareRDMADeviceBytes = 64,
};

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint32_t command;
    uint8_t requestID[16];
    uint8_t shareID[16];
    uint8_t trustID[TLShareTrustIDBytes];
    char fingerprint[64];
    char rdmaDevice[TLShareRDMADeviceBytes];
} TLShareServerControlRequestWire;

/* ---- The TLS relay ---------------------------------------------------------- */

typedef struct RotorFSRelay RotorFSRelay;
typedef bool (*RotorFSRelayConsume)(void *, const void *, size_t);
typedef struct {
    bool (*writeRemote)(void *, const void *, size_t);
    int (*readRemote)(void *, void *, RotorFSRelayConsume);
    void (*cancelRemote)(void *);
    void (*releaseRemote)(void *);
} RotorFSRelayIO;
/* Success consumes fd and one retained remote reference; failure consumes neither.
 * fd is a Unix stream socket, which success makes non-blocking (O_NONBLOCK;
 * one that refuses the flag stays blocking, and the create still succeeds).
 * Rust reads it, waiting in poll(2) and never in read(2), and writes it with
 * send(2) and MSG_NOSIGNAL, which never raises SIGPIPE, waiting for room in
 * poll(2). The table holds only the remote side. Callbacks are copied and
 * remain callable until destroy. The remote supports concurrent
 * read/write/cancel. Read lends immutable bytes synchronously to consume; no
 * bytes/context escape that callback. No callback may unwind. Run at most one
 * pump per direction. The caller retains this handle through both calls and
 * records session completion before cancelling the sibling. Cancel is
 * thread-safe and idempotent, shuts fd down and cancels the remote outside any
 * state lock, and does NOT close the descriptor. Destroy consumes the unique
 * handle after both pumps return; a stuck native operation must retain its
 * handle. */
RotorFSRelay *RotorFSRelayCreate(int fd, void *retainedRemote, const RotorFSRelayIO *);
void RotorFSRelayPump(const RotorFSRelay *, bool upload);
void RotorFSRelayCancel(const RotorFSRelay *);
void RotorFSRelayDestroy(RotorFSRelay *);

/* ---- The performance page --------------------------------------------------- */

/* The performance page: 64 bytes that a data-plane process creates, maps
 * shared and counts its completed payload bytes into, and that the Agent maps
 * read-only. Rust creates, counts into and closes it in the FSKit extension's
 * share reader and in the share server, from the page path each is given. */
typedef struct RotorFSTelemetryPage RotorFSTelemetryPage;

/* The Agent's read-only mapping of a page. Open maps only this user's
 * single-link mode-0600 regular file of exactly 64 bytes, never blocking on a
 * FIFO, and returns 0, EINVAL (NULL or relative path, NULL reader; the reader
 * is left as it is), the errno of a failed open, fstat or mmap, EACCES (any
 * other file) or EPROTO (not a version-1 page). Read checks the page again:
 * EINVAL for a NULL argument, EPROTO for a closed reader or an invalid page.
 * Close unmaps and closes, and leaves the reader closed. */
typedef struct {
    int descriptor;
    const RotorFSTelemetryPage *page;
} RotorFSTelemetryReader;
int RotorFSTelemetryReaderOpen(const char *path, RotorFSTelemetryReader *reader);
int RotorFSTelemetryReaderRead(const RotorFSTelemetryReader *reader, uint8_t sessionID[16],
    uint64_t *readBytes, uint64_t *writtenBytes);
void RotorFSTelemetryReaderClose(RotorFSTelemetryReader *reader);

/* ---- The mount resource ----------------------------------------------------- */

/* Foundation supplies URL decomposition and UUID representation. Rust validates
 * the complete resource shape and selects the broker/synthetic route. Text is
 * immutable UTF-8 borrowed through Decode, including the socket output. */
typedef struct { const uint8_t *bytes; size_t length; } RotorFSMountText;
typedef struct { RotorFSMountText name, value; } RotorFSMountQuery;
typedef struct {
    RotorFSMountText scheme, host, firstPath;
    size_t pathCount, queryCount;
    RotorFSMountQuery query[2]; /* initialized only when queryCount == 2 */
    uint8_t connection[16];
    bool generic, user, password, port, fragment, validUUID;
} RotorFSMountResourceInput;
typedef struct {
    RotorFSMountText socket;
    uint8_t connection[16];
    int32_t broker;
    bool synthetic;
} RotorFSMountResource;
/* Writes output only on success. The validator borrows the socket's bytes
 * synchronously and cannot mutate input; Decode consults it only for a
 * well-formed broker resource. The extension's validator is the broker
 * client's socket check. */
bool RotorFSMountDecode(const RotorFSMountResourceInput *, void *context,
    bool (*validateSocket)(void *, RotorFSMountText), RotorFSMountResource *);

/* ---- The broker client ------------------------------------------------------ */

/* The two paths a broker request names, as Foundation spells them: the socket
 * path's fileSystemRepresentation, null when it has none or holds a NUL, and
 * the App Group container's b directory with symlinks resolved and then
 * standardized, in UTF-8, null when the container is not a file URL. Neither
 * is retained. */
typedef struct {
    const uint8_t *socket;
    size_t socketLength;
    const uint8_t *root;
    size_t rootLength;
} RotorFSBrokerPaths;
/* A decoded credential. Each string is the response's validated bytes and
 * their length, 0 for a field the credential leaves out: address, host and
 * device are ASCII, the share name and socket paths UTF-8, kept as sent. */
typedef struct {
    uint8_t address[TLConnectionBrokerAddressBytes];
    uint8_t host[TLConnectionBrokerFallbackHostBytes];
    uint8_t device[TLConnectionBrokerDeviceNameBytes];
    uint8_t name[TLConnectionBrokerShareNameBytes];
    uint8_t lanes[TLConnectionBrokerMaximumReadLanes - 1][TLConnectionBrokerSocketPathBytes];
    uint8_t metadataSocket[TLConnectionBrokerSocketPathBytes];
    uint8_t trust[16], share[16], client[16], server[16];
    uint32_t nameLength;
    uint32_t laneCount; /* the read lanes beside the primary */
    uint16_t addressLength, hostLength, deviceLength;
    uint16_t laneLengths[TLConnectionBrokerMaximumReadLanes - 1];
    uint16_t metadataSocketLength;
    uint16_t port;
    bool writable, tcp;
} RotorFSBrokerCredential;
typedef struct {
    int descriptor; /* owned only on successful credential exchange; otherwise -1 */
    int error;
    const char *message; /* static, null if error==0 */
    bool success;
} RotorFSBrokerResult;
/* Whether the paths name a socket a broker of this user bound in the
 * container: <root>/<six letters or digits>/s, resolved afresh, shorter than
 * sun_path before and after resolution, with the root and session directory
 * this user's and mode 0700 and the socket this user's and mode 0600. */
bool RotorFSBrokerValid(const RotorFSBrokerPaths *);
/* One request on a fresh connection to that socket, whose peer must be this
 * user's process pid. operation: 0 credential (argument = access intent
 * 0/1/2), 1 terminal, 2 reserved, 3 resume (argument = outcome). A successful
 * credential request writes *credential and returns the connection's
 * descriptor, close-on-exec and non-blocking; every other path closes it. */
RotorFSBrokerResult RotorFSBrokerExchange(const RotorFSBrokerPaths *, int pid,
    const uint8_t *connectionID, unsigned operation, uint32_t argument,
    RotorFSBrokerCredential *credential);

/* ---- The RDMA device inventory ---------------------------------------------- */

/* The names of the RDMA devices whose transport is Thunderbolt and whose port
 * is active, as ibv_devinfo would list them: each NUL-terminated within
 * `nameBytes` of `names + index * nameBytes`. Returns the count, or -1 with
 * errno: EINVAL for no storage, librdma's when the device list cannot be
 * read, ENAMETOOLONG for a name that does not fit, E2BIG for more than
 * `capacity` active devices, or the device open's or port query's (EIO when
 * it set none). A Thunderbolt device that cannot be read fails the whole
 * inventory. A sandboxed process enumerates here rather than through a child,
 * which would hold no RDMA entitlement. */
int TLActiveThunderboltRDMADevices(char *names, size_t nameBytes, int capacity);

/* ---- RDMA resources and endpoints ------------------------------------------- */

/* Rust selects the device and creates, owns and retires every librdma
 * resource of a queue pair (RotorFSCreateEndpoint creates them). Native code
 * reads borrowed aliases only, and stops every borrower before the owner is
 * destroyed. Any alias may be null. The slab's data slots take its first
 * dataBytes; control frames, if any, follow them. */
typedef struct {
    void *queuePair, *memoryRegion, *sendQueue, *receiveQueue;
    void *protectionDomain, *context, *deviceList, *slab, *staging;
    size_t slabBytes, dataBytes, stagingBytes;
} RotorFSRDMAResources;
typedef struct {
    size_t remaining; /* process-local retired resource groups */
    int error;
    unsigned stage; /* 1 QP, 2 MR, 3 send CQ, 4 receive CQ, 5 PD, 6 device */
} RotorFSRDMARetirement;

typedef struct RotorFSRDMAOwner RotorFSRDMAOwner;
typedef struct {
    RotorFSRDMAOwner *owner;
    RotorFSRDMAResources view; /* borrowed aliases, never retire/free this copy */
    int error;
    unsigned stage; /* 0 a group awaiting its reap; 1 slab, 2 staging, 3 PD,
                      4 MR, 5 send CQ, 6 receive CQ, 7 QP, 8 capacity, 9 INIT */
    size_t retained;
    uint32_t sendWR, receiveWR;
} RotorFSRDMACreated;
/* Consume the unique owner exactly once after all borrowers stop and aliases
 * are cleared. Null is allowed. Failed destruction moves ownership to retirement.
 * Only tests call this: the volume concurrency suite's made-up verbs and
 * CoreRust/tests/verbs_resources.rs; the reader's cleanup destroys its owner
 * inside Rust. */
RotorFSRDMARetirement RotorFSDestroyRDMAOwner(RotorFSRDMAOwner *);
/* The owner's aliases, at an address that stays put until the owner is
 * destroyed; NULL for a NULL owner. Transfer loops read the queue pair, memory
 * region, completion queues and slab here instead of keeping copies. */
const RotorFSRDMAResources *RotorFSRDMAOwnerView(const RotorFSRDMAOwner *);

/* Rust creates every RDMA endpoint and brings every queue pair up: reader and
 * server lanes, peer proofs and route probes. A setup carries the owner and
 * its view, or the failed step, and the local peer record: the port's LID,
 * GID index 1, the queue pair's number, a random initial packet sequence
 * number and the GID. */
typedef struct {
    RotorFSRDMACreated created;
    TLRangePeerWire peer;
    const char *name; /* borrowed from the successfully owned device list */
    int error;
    unsigned stage; /* 1 prior retirement, 2 device list, 3 selection, 4 configuration, 5 allocation */
} RotorFSEndpointSetup;

/* An endpoint of the caller's geometry. Only tests call this: the volume
 * concurrency suite's made-up verbs (Tests/RotorFSVolumeVerbs.swift) lay its
 * readers' transports out with it, as CoreRust/tests/verbs_*.rs do theirs; the
 * reader's handshake, the peer proof and the route probe create theirs the
 * same way inside Rust. With a GID, the one active port 1 that carries it
 * at index 1 is selected, and must belong to the named device when a name is
 * given; without one, the one device by the name whose port 1 is active with
 * a valid GID is selected. The slab is zeroed, page-aligned and registered for
 * local write; its data slots take its first dataBytes, at most slabBytes. A
 * nonzero staging buffer is zeroed and page-aligned. Both queues take
 * workRequests and both completion queues take entries; verifyCapacity reads
 * the queue pair's capacity back and requires workRequests. The queue pair is
 * left in INIT. Name and GID are borrowed for the call. A failure reports the
 * step's own errno: librdma's for the device list, the step's for
 * allocation. */
typedef struct {
    const char *name;
    const uint8_t *gid;
    size_t slabBytes, dataBytes, stagingBytes;
    uint32_t workRequests, entries;
    bool verifyCapacity;
} RotorFSEndpointConfig;
RotorFSEndpointSetup RotorFSCreateEndpoint(const RotorFSEndpointConfig *);

/* ---- The share reader ------------------------------------------------------- */

/* A reader's session: failure, resume and verifier epochs, all Rust's. The
 * reader's monitor is a plain Rust mutex that one thread holds for a whole
 * operation and never enters twice. */
typedef struct RotorFSReaderSession RotorFSReaderSession;
/* An atomic status read; null before native initialization has completed
 * reads as healthy. Only the tests read it: the volume concurrency suite's
 * fixtures and the reader session tests. */
bool RotorFSSessionFailed(const RotorFSReaderSession *);

typedef struct RotorFSReader RotorFSReader;
/* A failure as plain values: an errno and static text, or no text for the
 * server's own errno, which native words with strerror. Code 0 means none. */
typedef struct { int code; const char *message; } RotorFSReaderFailure;
/* Up to 32 bytes as given, and whether they were given at all. */
typedef struct { uint8_t bytes[32]; size_t length; bool present; } RotorFSReaderBytes;
typedef struct { const uint8_t *bytes; size_t length; } RotorFSReaderText;
/* A device or share name, up to 64 bytes of UTF-8. */
typedef struct { uint8_t bytes[64]; size_t length; } RotorFSReaderName;
/* The RDMA route native holds for a reader: the device it asked for, empty
 * for none, and the client and server GIDs. */
typedef struct {
    RotorFSReaderName device;
    RotorFSReaderBytes client, server;
} RotorFSReaderRoute;
/* A reader's identity and configuration, copied at creation. The broker
 * socket and root are as RotorFSBrokerPaths spells them (a socket path's
 * UTF-8, null bytes for a path that has none); brokerPresent says the reader
 * has a broker at all: a connection and a socket path. A lane carries its
 * primary's session ID and secret as its parent's. */
typedef struct {
    uint8_t trust[16], share[16], connection[16];
    RotorFSReaderBytes parentID, parentSecret;
    RotorFSReaderText brokerSocket, brokerRoot;
    const char *telemetryPath; /* NULL for none */
    int brokerPID;
    uint32_t laneCount, laneIndex;
    bool trustPresent, sharePresent, brokerPresent, write, tcp;
} RotorFSReaderConfig;
/* A lane reader native made: its owner, +1, and that owner's Rust reader. */
typedef struct { void *native; RotorFSReader *core; } RotorFSReaderChild;
/* What the reader's native owner (Extension/RotorFSShareReader.swift) does for
 * its Rust reader. Each may run under the reader's monitor, and none enters
 * that reader again: child connects a new lane reader under the lane's
 * own monitor, and release can drop a lane reader's last reference, whose
 * dealloc destroys the lane's core.
 * route/select: the RDMA route native holds, and its replacement by a resumed
 * credential's. device: the requested device's name, which native keeps
 * through endpoint creation. publish: native takes the created owner and
 * publishes its view in RotorFSReaderStorage.transport; take: after cleanup's
 * join it clears the view and hands the owner back, or NULL, for Rust to
 * retire (RotorFSDestroyRDMAOwner). child: a connected lane reader from the
 * lane's configuration and route, consuming the descriptor; a NULL owner
 * reports the lane's RotorFSReaderConnect failure. event: a telemetry event,
 * its detail, fixed words and numbers the log carries public, and its text,
 * free-form words the log carries private, or NULL for none; all borrowed. */
typedef struct {
    void (*release)(void *);
    RotorFSReaderRoute (*route)(void *native);
    void (*select)(void *native, const RotorFSReaderRoute *);
    const char *(*device)(void *native);
    void (*publish)(void *native, const RotorFSEndpointSetup *);
    RotorFSRDMAOwner *(*take)(void *native);
    RotorFSReaderChild (*child)(void *native, const RotorFSReaderConfig *, const RotorFSReaderRoute *,
        int descriptor, RotorFSReaderFailure *);
    void (*event)(const char *event, const char *detail, const char *text);
} RotorFSReaderNativeIO;
typedef struct { uint64_t committed, released; } RotorFSReaderCounters;
typedef struct RotorFSMetadataState RotorFSMetadataState;
typedef struct {
    /* Read only by CoreRust/tests/reader_session and the volume concurrency
     * suite, for the session exports they drive; the extension's reader
     * borrows the transport slot alone. */
    RotorFSReaderSession *session;
    /* Read and written only by the volume concurrency suite's fixtures
     * (struct RotorFSMetadataState below). */
    RotorFSMetadataState *metadata;
    /* The view of the RDMA owner native holds, NULL without one; the reader
     * posts and polls through it. Native sets it when the handshake publishes
     * the owner (RotorFSRDMAOwnerView) and clears it when take hands the owner
     * back. */
    const RotorFSRDMAResources **transport;
} RotorFSReaderStorage;
/* One owner for session, worker/cache, accounting, identity, names and
 * operation records. native is the Objective-C object that owns the reader:
 * Rust's stream jobs retain it from submission through return, and its watch
 * events and resume polls load it weakly and hold it through the call, so
 * native must allow weak references. The worker's executor, its condition,
 * the watches' sources and queues, the resume queue and poll, the broker
 * requests and the operation monitor are Rust's. A failed primary's resume
 * poll asks the broker every two seconds; a granted credential goes to the
 * volume made over this reader (RotorFSVolumeCreate), which runs the attempt
 * on its executor, or rebinds on the resume queue when there is none.
 * Destroy follows cancellation, worker join and DMA retirement, including
 * when the final native release occurs on the worker executor. The reader
 * creates its performance page at telemetryPath, counts its completed reads
 * and writes into it, creates a fresh one for each resumed session, and
 * closes it when it is invalidated or destroyed. */
RotorFSReader *RotorFSReaderCreate(void *native, const RotorFSReaderConfig *,
    const RotorFSReaderNativeIO *);
RotorFSReaderStorage RotorFSReaderBorrowStorage(RotorFSReader *);
/* The share's name as its server spelled it, and the transport's: the RDMA
 * device the endpoint opened, or authenticated_tcp. Empty until the handshake
 * names them. Only the tests read the transport's. */
RotorFSReaderName RotorFSReaderShareName(const RotorFSReader *);
RotorFSReaderName RotorFSReaderDeviceName(const RotorFSReader *);
/* Atomic reads of the reader's state, zero for a null reader during partial
 * initialization: the server's write grant, and the case behavior StatFS
 * reported (zero before it did). */
bool RotorFSReaderWritable(const RotorFSReader *);
uint32_t RotorFSReaderCaseFormat(const RotorFSReader *);

/* Cleanup retires a reader whose native initialization failed; the caller
 * excludes every other operation. Invalidate stops a mounted reader for good,
 * from a retained native owner, and enters the reader's monitor. DestroyCore
 * runs only from native dealloc: cleanup joins every CPU user, has native hand
 * the RDMA owner back (RotorFSReaderNativeIO.take) and retires it, then the
 * core's allocations go. None of them retains the native owner, and stream
 * jobs keep only the retain they took at submission: a job may be finishing
 * on its executor, where the join returns at once. All accept NULL. */
void RotorFSReaderCleanup(RotorFSReader *);
void RotorFSReaderInvalidate(RotorFSReader *);
void RotorFSReaderDestroyCore(RotorFSReader *);

/* Each enters the reader's monitor, which the caller does not hold, with the
 * reader's native owner retained through the call, and reports a failure in
 * the optional output. */
/* Authenticates the reader's first control channel, which the call consumes,
 * over the route native holds; a primary then starts its control watch. */
bool RotorFSReaderConnect(RotorFSReader *, int descriptor, RotorFSReaderFailure *);
/* Admits the read lanes whose broker sockets are the count UTF-8 paths in
 * sockets, borrowed for the call: Rust asks the broker for each lane's
 * credential, checks its share, access and a route no other member uses, and
 * has native connect a lane reader over it (RotorFSReaderNativeIO.child).
 * The whole family is published or none of it; a failure fails the session
 * terminally. */
bool RotorFSReaderAdmitLanes(RotorFSReader *, const RotorFSReaderText *sockets, size_t count,
    RotorFSReaderFailure *);
/* Attaches the metadata sibling at the broker socket socket, a UTF-8 path
 * borrowed for the call, empty for none: none for authenticated TCP, required
 * for RDMA. A path that names an admitted data relay is refused before the
 * broker is asked, since asking for it would replace that relay. The sibling
 * allocates no RDMA reader or cache. */
bool RotorFSReaderAttachMetadata(RotorFSReader *, RotorFSReaderText socket, RotorFSReaderFailure *);
/* Rebinds a failed primary onto a credential and its control descriptor,
 * which the call consumes (-1 for none), outside the resume poll and any
 * volume: no outcome is reported and no poll follows a refusal. No product
 * code calls it: only the volume concurrency suite's fixture
 * (Tests/RotorFSVolumeConcurrencyFixture.swift) rebinds this way: a
 * test-only export. */
bool RotorFSSessionRebind(const RotorFSReaderSession *, const RotorFSBrokerCredential *, int descriptor,
    RotorFSReaderFailure *);

/* The Rust reader owns these fields; its monitor protects mutations, and
 * stream workers read activeHandle only while their operation owns the
 * reader. Resume resets activeHandle but preserves the mounted case-format
 * contract. Native product code reads the atomic fields only through the
 * RotorFSReader accessors above. The record is declared here, and borrowed
 * through RotorFSReaderStorage.metadata, only because the volume concurrency
 * suite's fixtures (Tests/RotorFSVolumeConcurrencyFixture.swift) read and
 * write it directly: a test-only declaration. */
struct RotorFSMetadataState {
    _Atomic uint64_t activeHandle;
    _Atomic uint64_t fileSize;
    _Atomic uint32_t caseFormat;
    uint32_t laneCount, laneIndex, slotBytes, depth, maximumRetries;
    _Atomic bool writable;
    bool tcp;
    uint8_t sessionID[TLShareSessionIDBytes], sessionSecret[TLShareSessionSecretBytes];
};
/* Metadata adapter value, not a network structure. Inputs remain
 * immutable and allocated through each synchronous call. Output is exclusive,
 * aligned and disjoint from input. No call retains pointers or starts work. */
typedef struct {
    uint64_t requestID, handle, generation, offset, length;
    uint32_t operation, flags, mode, pathLength, secondPathLength;
} RotorFSShareRequest;
typedef struct {
    RotorFSShareRequest request;
    RotorFSReaderText path, second;
    uint64_t previousAllocated;
    bool validPaths, pathNonempty, handleTruncate, directoryAttributes;
} RotorFSMetadataInput;
/* What an operation produced, Rust-owned until RotorFSMetadataProjectionRelease. */
typedef struct RotorFSMetadataProjection RotorFSMetadataProjection;
/* One record: a complete TLShareResponseWire, unaligned, and a lookup's
 * canonical spelling or a directory entry's name when named. A NULL wire
 * means none. Borrowed until the projection's release. */
typedef struct {
    const uint8_t *wire;
    const uint8_t *name;
    size_t nameLength;
    bool named;
} RotorFSMetadataItem;
typedef struct {
    bool success;
    RotorFSReaderFailure failure; /* code 0 on success */
    RotorFSMetadataProjection *value; /* +1, NULL for none */
    uint64_t handle, generation, total, free, block;
    RotorFSReaderCounters counters;
} RotorFSMetadataResult;
/* One whole operation under the reader's monitor, which the caller does not
 * hold. The input is copied; the paths stay readable until return. */
RotorFSMetadataResult RotorFSReaderMetadata(RotorFSReader *, const RotorFSMetadataInput *);
/* 0 no value, 1 attributes, 2 a directory listing, 3 a symbolic link's text,
 * 4 folder changes (TLShareOperationChanges), which have no records. */
uint32_t RotorFSMetadataProjectionKind(const RotorFSMetadataProjection *);
/* One record for attributes, one per entry for a listing; the mount reads the
 * root's one item. */
RotorFSMetadataItem RotorFSMetadataProjectionItem(const RotorFSMetadataProjection *, size_t index);
void RotorFSMetadataProjectionRelease(RotorFSMetadataProjection *);

/* RotorFSReaderReadHandle's outcome; failure's code is 0 on success. */
typedef struct { bool success; RotorFSReaderFailure failure; } RotorFSReaderReadResult;
/* Reads enter the reader's monitor, which the caller does not hold, with the
 * native owner retained through return; internal streaming runs on Rust's
 * serial worker executor, which never takes that monitor, under Rust's worker
 * condition. The payload pointer is a synchronous borrow and never escapes.
 * Rust posts and polls the lane's queue pair directly, through the view in
 * RotorFSReaderStorage.transport. Only the reader session tests and the
 * volume suites call it; the volume reads through the core directly. The
 * suites take its declaration from here rather than declaring it in Swift:
 * it returns a C record by value, which only a C declaration receives. */
RotorFSReaderReadResult RotorFSReaderReadHandle(RotorFSReader *, uint64_t handle,
    uint64_t offset, void *, size_t);

/* ---- Read diagnostics ------------------------------------------------------- */

/* Process-cumulative diagnostics; relaxed loads are not one atomic transaction.
 * Subtract snapshots from the same process. Times are nanoseconds and overlap:
 * read execution includes cache/handle waits; concurrent lane times can exceed
 * wall time. These counters do not change the performance page or wire layout. */
typedef struct {
    /* Submitted native read blocks that began execution; rejected work is absent. */
    uint64_t queuedReads, queueWaitNS;
    /* Complete volume reads, including open/refresh, EOF and failures. */
    uint64_t executedReads, readExecutionNS, readBytes, failedReads;
    /* One initial cache lookup per prepare call (bank), not per FSKit request.
     * Miss time spans first unavailable lookup through return, including failed
     * admission and condition wake/recheck overhead; unavailable sessions omit lookup. */
    uint64_t cacheHits, cacheMisses, cacheWaitNS;
    /* Actual read handle changes, including first selection; whole family drain. */
    uint64_t handleSwitches, handleDrainNS;
    /* Admitted cache ranges and requested payload bytes, including later failures
     * or unused prefetch. Retransmission bytes are not counted again. */
    uint64_t demandRanges, demandBytes, prefetchRanges, prefetchBytes;
    /* RDMA read setup: initial receive post, control write and response.
     * DMA wait sums receive-batch poll calls, including failures and retries. */
    uint64_t controlRequests, controlSetupNS, dmaWaitNS;
    /* Foreground groups of 2..12 original requests, including all-hit/error
     * groups. Entries count original members; failures count whole groups.
     * Requests/miss entries count engine attempts, including rejected attempts;
     * retries do not increment them. All-hit groups have zero engine attempts. */
    uint64_t batchCohorts, batchEntries, batchFailures, batchRequests, batchMissEntries;
    /* Join waits for the prior worker. Engine includes validation and all
     * control/post/receive/verify/ACK work, including failed attempts and retries.
     * Post sums groups of <=3 receive posts; verify includes header+CRC checks.
     * ACK includes SEND posting and synchronous completion, including retry ACKs.
     * Hit/miss copy sums cache lookup/copy/accounting calls before/after engine;
     * these exclude file selection and cache publication and contain no engine.
     * Batch control/receive are subsets of the existing global fields above.
     * Control also includes initial receive posting: do not add control+post
     * as disjoint phases. Concurrent lane sums may exceed elapsed wall time. */
    uint64_t batchJoinNS, batchEngineNS, batchPostNS, batchVerifyNS, batchAckNS;
    uint64_t batchHitCopyNS, batchMissCopyNS, batchControlNS, batchReceiveNS;
    uint64_t batchEarlyPolls, batchEarlyRetiredGroups, batchEarlyNS;
    /* Gaps between consecutive RotorFSVolumeReadAsync calls on one volume:
     * <10 us, <50 us, <100 us, <250 us, <1 ms, >=1 ms. */
    uint64_t arrivalGaps[6];
    /* Lane-owner turns by requests served together: 1, 2, 3-4, 5-8, 9-11 and
     * 12, with the total requests they carried. */
    uint64_t laneGroups[6], laneGroupJobs;
    /* Read callbacks replied once their bytes were verified, before their lane's
     * transaction returned, and the summed time from each such reply's submission
     * to that return: the latency the early reply saved at most. */
    uint64_t verifiedReplies, verifiedReplyLeadNS;
} RotorFSReadProfileSnapshot;

RotorFSReadProfileSnapshot RotorFSReadProfileReadSnapshot(void);

/* The extension's read report (CoreRust/src/read_report.rs): the FSKit read
 * callbacks the volume admitted and answered over one window, the peak of
 * reads in flight, the request sizes it saw (zero for none), the totals since
 * the process started, and its rates over the window's wall time on the raw
 * monotonic clock, the process's CPU time among them. */
typedef struct {
    uint64_t callbacks, bytes, requestMinimum, requestMaximum, requestLatest;
    uint64_t maximumConcurrency, totalCallbacks, totalBytes;
    double callbacksPerSecond, gigabytesPerSecond, cpuPercent;
} RotorFSReadReport;
/* Opens the first window, unless one is open. */
void RotorFSReadReportOpen(void);
/* Closes the window into *report and opens the next when a report is due: when
 * force asks for one, or a second after the window opened. Without force, a
 * report another thread is taking is not waited for. A first report opens the
 * first window and covers nothing. */
bool RotorFSReadReportTake(bool force, RotorFSReadReport *report);

/* Client read timeline: events as three words each (CLOCK_UPTIME_RAW
 * nanoseconds; kind << 56 | lane << 48 | value; id), oldest first. Drain
 * returns how many it copied and adds events lost to overrun to *dropped. */
size_t RotorFSReadTraceDrain(uint64_t *out, size_t capacity, uint64_t *dropped);
uint64_t RotorFSReadTracePending(void);

/* ---- File state and the namespace ------------------------------------------- */

/* Native object projection visitor. Borrowed inputs live only through the
 * synchronous callback; retaining an output must take an independent lease. */
typedef void (*RotorFSFileStateEmit)(void *context, void *object);

typedef struct {
    uint64_t identity, parentIdentity, size, allocated;
    uint32_t type, mode, uid, gid, links;
    int64_t modifiedSeconds;
    int32_t modifiedNanoseconds;
} RotorFSFileFacts;
typedef struct RotorFSFileRecord RotorFSFileRecord;
typedef struct { void *object; uint64_t identifier; } RotorFSFileRef;
typedef struct { uint64_t identifier; uint32_t type; } RotorFSFileIdentity;
typedef struct {
    void (*release)(void *object);
    /* ARC weak references remain native. Lookup/create return an owned (+1)
     * object or null. Lookup initializes identity only on success. Create stores
     * the object weakly under remote; forget only removes that weak association.
     * All other index/identity policy belongs to Rust. */
    void *(*lookupIdentity)(void *, uint64_t remote, RotorFSFileIdentity *);
    void *(*createIdentity)(void *, uint64_t remote, RotorFSFileIdentity);
    void (*forgetIdentity)(void *, uint64_t remote);
    /* Fact access is synchronous. Constructors return owned (+1) objects.
     * A file retains its identity; an item retains its file. */
    void *(*createFile)(void *identity, const RotorFSFileFacts *);
    void *(*createItem)(void *file);
    RotorFSFileRecord *(*record)(void *file); /* borrowed owner; no reentry */
} RotorFSNamespaceIO;

/* Mutable file state belongs to Rust. The native file owns this allocation
 * independently of namespace/kernel retention and destroys it exactly once,
 * when it goes. Every access is serialized by the SAME volume condition;
 * initialization/destruction require exclusive use. Failure is the errno of
 * the failure the record holds, 0 for none. Read, SetObserved and Failure
 * are for the volume suites alone; the volume's core reads and writes a
 * record itself. */
typedef struct {
    RotorFSFileFacts facts;
    uint64_t observed, handle, revocation;
    bool writable;
} RotorFSFileRecordData;
RotorFSFileRecord *RotorFSFileRecordCreate(void);
void RotorFSFileRecordDestroy(RotorFSFileRecord *);
RotorFSFileRecordData RotorFSFileRecordRead(const RotorFSFileRecord *);
void RotorFSFileRecordSetFacts(RotorFSFileRecord *, RotorFSFileFacts);
void RotorFSFileRecordSetObserved(RotorFSFileRecord *, uint64_t);
int RotorFSFileRecordFailure(const RotorFSFileRecord *);

/* ---- The share volume ------------------------------------------------------- */

enum { RotorFSVolumeAdmissionSeconds = 60 };
/* How long a session over more than one link that failed waits to learn
 * whether one of its links went down: the module holds its volume's
 * operations that long, and the Agent's session waits as long before it
 * names the interruption's cause. */
enum { RotorFSLaneLossSettleMilliseconds = 1000 };
typedef struct RotorFSVolumeCore RotorFSVolumeCore;
enum { RotorFSVolumeCacheNone, RotorFSVolumeCacheRead, RotorFSVolumeCacheWrite };
/* What a kernel cache call does to an item: revoke a file the share lost, or
 * invalidate a directory's names because the share's change journal named the
 * directory (Changed), named a subtree that covers it, a name at which a
 * directory moved away, went away or was replaced (Subtree), or reset
 * (Reset), because the share keeps no journal and the directory's latest
 * miss is old enough (Due), because a top-level directory's name resolves
 * again after its purge waited for it (TopLevel), or because no lookup missed
 * in the directory for ten minutes, after which it is disarmed (Expired). */
enum { RotorFSVolumeMissingItemRevoke, RotorFSVolumeDirectoryChanged, RotorFSVolumeDirectoryReset,
    RotorFSVolumeDirectoryDue, RotorFSVolumeDirectoryTopLevel, RotorFSVolumeDirectorySubtree,
    RotorFSVolumeDirectoryExpired };
/* The key of the user's folder-updates switch in the App Group's suite, which
 * followChanges reads (RotorFSFolderUpdatesPreference in the App). */
#define RotorFSVolumeFolderUpdatesKey "folderUpdates"
/* The key of the user's removals switch in the App Group's suite, which
 * followRemovals reads (RotorFSRemovalsPreference in the App): on, the volume
 * polls the share's change journal while it runs and has the kernel forget
 * the items the share took away. */
#define RotorFSVolumeRemovalsKey "removals"
/* The key of the user's "Use an extra processor core for small reads"
 * switch in the App Group's suite, which smallReads reads
 * (RotorFSSmallReadsPreference in the App). */
#define RotorFSVolumeSmallReadsKey "smallReads"
/* The first macOS whose directory invalidation also drops the names a lookup
 * missed (macOS 27.2; 27.0 keeps them). Below it the folder-updates
 * switch is off, and followChanges answers false whatever the suite holds. */
enum { RotorFSVolumeFolderUpdatesMinimumMajor = 27, RotorFSVolumeFolderUpdatesMinimumMinor = 2 };
/* Why an operation failed, as plain values; code 0 for none. Native builds
 * the reply's NSError from it, in the POSIX domain: with no description for
 * RotorFSVolumeWordsNone, the static text for RotorFSVolumeWordsText, and
 * "share <text> failed: <strerror(code)>" for RotorFSVolumeWordsOperation,
 * whose text names the operation. */
enum { RotorFSVolumeWordsNone, RotorFSVolumeWordsText, RotorFSVolumeWordsOperation };
typedef struct { int code; uint32_t words; const char *text; } RotorFSVolumeFailure;
typedef struct { uint64_t total, free, unit, growth, released; } RotorFSVolumeSpace;
/* The attributes FSKit is handed for a file: its facts, with the bytes still
 * buffered for it, and its own and its parent's identifiers. */
typedef struct {
    RotorFSFileFacts facts;
    uint64_t identifier, parent;
} RotorFSVolumeAttributes;
/* A name's UTF-8 bytes. FSKit's names are lent for the call, and null bytes
 * stand for a name with no text; a result's names are owned by the result. */
typedef struct { const uint8_t *bytes; size_t length; } RotorFSVolumeText;
/* What a namespace operation hands back on success: the item (+1) a lookup or
 * a creation found, the name FSKit is handed (a lookup, a creation or a
 * rename) or a link's contents, and the projections its reply describes.
 * parent is the source for a rename, and destination and replaced are set
 * only for one. consumed says the request's size or mode was applied, even
 * when the operation failed later. RotorFSVolumeNameResultRelease releases
 * the item and the texts. */
typedef struct {
    void *item;
    RotorFSVolumeText name, contents;
    RotorFSVolumeAttributes file, parent, destination, replaced;
    bool hasReplaced, consumed;
} RotorFSVolumeNameResult;
void RotorFSVolumeNameResultRelease(RotorFSVolumeNameResult *);
/* A read's reply as native moves it into RotorFSVolumeReadAsync: two words
 * Rust holds without reading them, until readReply moves them out again. */
typedef struct { void *words[2]; } RotorFSVolumeReply;
/* FSKit's object effects, which native performs for Rust. None runs under the
 * volume's condition unless it says so, and none may unwind.
 * itemFile: an FSItem's file after the native class check, or an empty
 * reference, under the condition; Rust validates namespace membership.
 * reference: a record's identity, its object and identifier, under the
 * condition. record: a record's Rust state, borrowed, under the condition.
 * visitItems: emits each item an operation names, under the condition.
 * run: runs an admitted operation on the serial executor; it may leave a
 * completion, which complete invokes once the operation's fences retired.
 * reject: refuses an operation that was not admitted. reply: answers a stop
 * or a revocation waiter. These may reenter the volume.
 * cacheState: the platform's kernel cache call for an item, synchronous on a
 * read worker: the revoke of a file the share lost
 * (RotorFSVolumeMissingItemRevoke), or the invalidation of a directory's
 * names, for the reason its action names (the other actions above). 0 when
 * it succeeded, else the error's code, or -1 for an error with none.
 * readResult: a read's FSKit result (+1) for its file's attributes and the
 * bytes read, made while the read holds back conflicting writes, on any
 * thread.
 * readReply: answers a read with the result (+1, or null) or the failure,
 * moving its reply out; it may reenter.
 * report: every 256th admitted read, the read report may be due
 * (RotorFSReadReportTake); native logs it if a second has passed.
 * pack: FSKit's packer, with the name, its attributes (when asked for) and
 * the next cookie; borrows every input until return.
 * followChanges: the user's folder-updates switch, on the serial executor
 * with no condition held, at most once a second: at a lookup that missed and
 * at each folder-change tick. Off, a miss arms nothing, and the volume drops
 * the directories it armed, with no invalidation, and polls no more.
 * storedFailure: a read is answered, before it reads anything, with the
 * failure its file's record held, which an earlier write or close of the file
 * left there: the file's identifier and the errno, which native logs.
 * smallReads: the user's small-reads switch, on the serial executor with no
 * condition held, at most once a second, as a read drain starts. On, a drain
 * spins briefly for the next read while reads come in a stream.
 * followRemovals: the user's removals switch, on the serial executor with no
 * condition held, at most once a second: at each folder-change tick, and as
 * an operation ends while no tick is due. On, the volume polls the share's
 * change journal while it runs and revokes the items the kernel holds where
 * the share took one away; off, it polls only while a miss armed a
 * directory. */
typedef struct {
    RotorFSFileRef (*itemFile)(void *item);
    void (*run)(void *work);
    void (*complete)(void *work);
    void (*reject)(void *work, RotorFSVolumeFailure);
    void (*visitItems)(void *work, void *, RotorFSFileStateEmit);
    void (*reply)(void *reply, RotorFSVolumeFailure);
    RotorFSFileRecord *(*record)(void *file);
    long (*cacheState)(void *native, void *item, uint32_t action);
    void *(*readResult)(const RotorFSVolumeAttributes *, size_t amount);
    void (*readReply)(RotorFSVolumeReply *, void *result, RotorFSVolumeFailure);
    void (*report)(void);
    RotorFSFileRef (*reference)(void *file);
    bool (*pack)(void *packer, const uint8_t *name, size_t length, const RotorFSVolumeAttributes *,
        uint64_t cookie, bool attributes);
    bool (*followChanges)(void *native);
    void (*storedFailure)(uint64_t file, int code);
    bool (*smallReads)(void *native);
    bool (*followRemovals)(void *native);
} RotorFSVolumeIO;
/* Copies IO. All callbacks must remain callable through Destroy. Record and
 * namespace callbacks cannot reenter this owner. Work, completion and reply
 * callbacks MAY reenter: Rust holds neither its condition nor a mutable
 * state borrow across them. Native objects are retained and released with
 * the Objective-C runtime's own calls.
 * The volume's condition (a std mutex and condition variable), its serial
 * executor, labeled com.dev7a.RotorFS.filesystem, and its foreground read
 * workers, on the global queue, are Rust's, all at the user-initiated QoS
 * class the read lanes run at. Every job retains the native volume through
 * its return and runs in its own autorelease pool, so a final native release
 * on a job is safe; the native volume destroys the core from its deinit. A
 * folder-change tick holds the native volume only weakly until it runs, so a
 * pending tick never keeps a stopped volume alive.
 * admissionNanoseconds bounds how long admission and a write wait for room.
 * Names, writes and records share the volume's condition. The core retains
 * the reader's native owner from creation through Destroy, so the native
 * volume holds no reader of its own; Rust calls the reader under its
 * operation monitor, outside the volume condition and without live state
 * borrows. From creation until it stops, the volume coordinates the reader's
 * resumes: a credential the reader's poll is granted becomes a job on the
 * serial executor, behind every operation admitted before it, which retires
 * the old session's handles and pending writes and then rebinds the reader.
 * The volume's native owner is loaded weakly for the handoff, so the native
 * volume must allow weak references.
 * A read callback may reply once its bytes are verified and copied, while its
 * lanes are still in their transactions; metadata barriers still wait for those
 * lanes and the reply's result. */
RotorFSVolumeCore *RotorFSVolumeCreate(RotorFSReader *, void *, const RotorFSVolumeIO *, bool readOnly, bool shareWritable,
    uint64_t admissionNanoseconds, void *nativeFiles, const RotorFSNamespaceIO *, const RotorFSFileFacts *root,
    uint64_t rootIdentifier);
/* Borrowed root FSItem; activation result retains its own lifetime. */
void *RotorFSVolumeRoot(const RotorFSVolumeCore *);
void RotorFSVolumeDestroy(RotorFSVolumeCore *);
bool RotorFSVolumeReadOnly(const RotorFSVolumeCore *); /* immutable */
/* Read barriers are separate from admission fences for buffered writes. */
enum { RotorFSVolumeReadBarrierNone, RotorFSVolumeReadBarrierFiles, RotorFSVolumeReadBarrierAll };
void RotorFSVolumeSubmit(RotorFSVolumeCore *, void *work, bool global, uint32_t readBarrier);
/* A write admission placed in the volume's buffer, which
 * RotorFSVolumeWriteCopy fills and answers. */
typedef struct RotorFSVolumePendingWrite RotorFSVolumePendingWrite;
/* Admits a write of length bytes at offset, in the order the caller sends
 * writes, once the buffer has room. On success *pending holds the admitted
 * write, which the caller must pass to RotorFSVolumeWriteCopy, which fills
 * it and answers it, or, for an empty write, NULL, with attributes holding
 * the file's projection. item is borrowed through return. */
RotorFSVolumeFailure RotorFSVolumeWrite(RotorFSVolumeCore *, void *item, int64_t offset, size_t length,
    RotorFSVolumePendingWrite **pending, RotorFSVolumeAttributes *attributes);
/* Copies the admitted write's length bytes from data into the buffer, on any
 * thread and outside the volume's condition, then calls reply with context
 * and the file's projection, and consumes pending. A batch waits for its
 * writes' copies, and the write counts as admitted until reply returns, so a
 * stop completes only after it. data is borrowed through return; reply may
 * reenter the volume. */
void RotorFSVolumeWriteCopy(RotorFSVolumePendingWrite *pending, const uint8_t *data,
    void (*reply)(void *context, const RotorFSVolumeAttributes *attributes), void *context);
void RotorFSVolumeStop(RotorFSVolumeCore *, void *reply);
/* Starts or joins the cache revocation of item, whose file Prepare handed
 * back; the reply gets ENOENT once the platform's revoke returned. */
void RotorFSVolumeRevoke(RotorFSVolumeCore *, void *item, void *file, void *reply);
/* Backend operations run on the serial executor unless stated otherwise. Inputs
 * are borrowed through return; file outputs transfer +1. Rust never holds
 * state borrows or the condition during reader I/O. */
RotorFSVolumeFailure RotorFSVolumeSynchronize(RotorFSVolumeCore *);
void RotorFSVolumeClose(RotorFSVolumeCore *, void *file);
void RotorFSVolumeSampleSpace(RotorFSVolumeCore *);
/* Thread-safe observation schedules sampling on the executor when stale. */
RotorFSVolumeSpace RotorFSVolumeStatistics(RotorFSVolumeCore *);
/* Retains item and buffer through complete demand retirement, and moves the
 * reply out of *reply: the caller never touches it again, whatever happens.
 * Preparation and metadata barriers remain on the serial volume executor; the
 * buffer's bytes are read with -[FSMutableFileDataBuffer mutableBytes]. */
void RotorFSVolumeReadAsync(RotorFSVolumeCore *, void *item, int64_t offset, size_t length,
    void *buffer, size_t capacity, RotorFSVolumeReply *reply);
/* true: the adapter must start/join a cache revoke (RotorFSVolumeRevoke)
 * before replying; false: immediate completion with the owned file and the
 * failure, after this operation's fences retire. */
bool RotorFSVolumePrepare(RotorFSVolumeCore *, void *item, bool write, void **file, RotorFSVolumeFailure *error);
uint32_t RotorFSVolumeCoherency(RotorFSVolumeCore *, void *file, uint32_t requested);
/* Thread-safe: the projection FSKit would be handed for file under parent, or
 * under its namespace parent for NULL. Only the volume suites read it. */
RotorFSVolumeAttributes RotorFSVolumeAttributesForFile(RotorFSVolumeCore *, void *file, void *parent);
/* Namespace operations run on the serial executor. Results are initialized
 * even on failure and are released with RotorFSVolumeNameResultRelease. */
RotorFSVolumeFailure RotorFSVolumeChecked(RotorFSVolumeCore *, void *item, void **file);
void RotorFSVolumeReclaimAccepted(RotorFSVolumeCore *, void *item, void *file);
/* *lost: NULL, or the file (+1) of a directory the share lost, whose
 * revocation the adapter must start/join (RotorFSVolumeRevoke) before it
 * replies. */
RotorFSVolumeFailure RotorFSVolumeLookup(RotorFSVolumeCore *, void *directory, RotorFSVolumeText name,
    void **lost, RotorFSVolumeNameResult *);
/* *lost: NULL, or the file (+1) of an item the share lost, whose revocation
 * the adapter must start/join (RotorFSVolumeRevoke) before it replies. */
RotorFSVolumeFailure RotorFSVolumeGetAttributes(RotorFSVolumeCore *, void *item, void **lost,
    RotorFSVolumeNameResult *);
RotorFSVolumeFailure RotorFSVolumeSetAttributes(RotorFSVolumeCore *, void *item, bool hasSize, uint64_t size,
    RotorFSVolumeNameResult *);
RotorFSVolumeFailure RotorFSVolumeCreateItem(RotorFSVolumeCore *, void *directory, RotorFSVolumeText name,
    uint32_t kind, bool hasMode, uint32_t mode, RotorFSVolumeText target, RotorFSVolumeNameResult *);
RotorFSVolumeFailure RotorFSVolumeReadLink(RotorFSVolumeCore *, void *item, RotorFSVolumeNameResult *);
RotorFSVolumeFailure RotorFSVolumeRemoveItem(RotorFSVolumeCore *, void *item, void *directory,
    RotorFSVolumeText name, RotorFSVolumeNameResult *);
RotorFSVolumeFailure RotorFSVolumeRenameItem(RotorFSVolumeCore *, void *item, void *source, RotorFSVolumeText name,
    void *destination, RotorFSVolumeText newName, void *over, RotorFSVolumeNameResult *);
/* *lost: NULL, or the file (+1) of a directory the share lost, whose
 * revocation the adapter must start/join (RotorFSVolumeRevoke) before it
 * replies. */
RotorFSVolumeFailure RotorFSVolumeEnumerate(RotorFSVolumeCore *, void *directory, uint64_t cookie,
    uint64_t verifier, bool attributes, void *packer, void **lost, uint64_t *token);

/* ---- The synthetic volume --------------------------------------------------- */

/* Immutable core and platform-neutral metadata, copied by the FSKit volume
 * (Extension/RotorFSSyntheticVolume.swift).
 * kind: 0 other, 1 directory, 2 file. IDs are opaque native facts. */
typedef struct {
    uint64_t fileSize, rootID, fileID, verifier;
    uint32_t blockSize, ioSize, maximumLinks, maximumName;
    int mutationError, readlinkError;
    bool restrictOwnership, truncateNames, readOnly, inhibitDataCache;
    bool persistentIDs, symbolicLinks, hardLinks, sparseFiles, fastStatFS;
    bool largeFiles, wideIDs, immutableUnsupported, permissionsUnsupported, caseSensitive;
} RotorFSSyntheticCore;
typedef struct {
    uint64_t itemID, parentID, size;
    int64_t epoch;
    uint32_t mode, links, kind;
    bool inhibitOffloadedIO;
} RotorFSSyntheticItem;
typedef struct {
    RotorFSSyntheticItem item;
    size_t length;
    int error;
} RotorFSSyntheticRead;

RotorFSSyntheticCore RotorFSSyntheticCreate(uint64_t fileSize, uint64_t rootID);
/* core and outputs must be valid, distinct storage for this synchronous call.
 * No pointer is retained. name is UTF-8 with explicit length (NUL is data).
 * Null names are allowed only with zero length. */
int RotorFSSyntheticAttributes(const RotorFSSyntheticCore *, bool valid,
    uint64_t itemID, unsigned kind, RotorFSSyntheticItem *);
int RotorFSSyntheticLookup(const RotorFSSyntheticCore *, bool root,
    const void *name, size_t length, RotorFSSyntheticItem *);
/* Callback borrows static NUL-terminated name and stack metadata through return.
 * It must not throw/unwind; false stops packing, without consuming that cookie.
 * ESTALE maps to FSKit's invalid-directory-cookie error in the native adapter.
 * Incoming verifier is deliberately ignored. */
typedef bool (*RotorFSSyntheticPack)(void *, const char *, const RotorFSSyntheticItem *,
    uint64_t nextCookie, bool attributes);
int RotorFSSyntheticEnumerate(const RotorFSSyntheticCore *, bool root,
    bool initialCookie, uint64_t cookie, bool attributes, void *, RotorFSSyntheticPack);
/* buffer is FSKit's read buffer (FSMutableFileDataBuffer) of capacity bytes,
 * borrowed for the call; Rust reads its bytes with -mutableBytes for a
 * positive read only. Null is accepted for zero-length/EOF reads; positive
 * null or over-isize reads fail before the buffer is touched. */
RotorFSSyntheticRead RotorFSSyntheticReadFile(const RotorFSSyntheticCore *, bool file,
    int64_t offset, size_t length, void *buffer, size_t capacity);
int RotorFSSyntheticOpen(const RotorFSSyntheticCore *, bool writing,
    bool cacheRequested, bool *readCache);

/* ---- The share server ------------------------------------------------------- */

enum {
    TLControlPhaseTimeoutSeconds = 10,
    TLShareMaximumAuthorizedPeers = 128,
};

/* The share server a host runs. The host opens the share's root, listens for
 * authenticated channels and accepts them; Rust owns everything after that:
 * admission, sessions and their threads, the 188-byte control records
 * (TLShareServerControlRequestWire) it reads from the control descriptor, and
 * the JSON event lines it writes to the event descriptor. */
typedef struct RotorFSServer RotorFSServer;

typedef struct {
    uint8_t trust[16], fingerprint[64];
    char device[64];
} RotorFSServerPeer;

/* The host's authenticated channels, each an opaque pointer the host retains
 * (one retain per channel it accepts). Every entry is required. Timeouts are
 * in milliseconds; a channel call may run on any server thread, and cancel
 * from any thread interrupts every other call on that channel.
 *  read: fills up to length bytes: the count, 0 when none arrived before the
 *    timeout, or a negated errno (ECONNRESET after the peer's end).
 *  write: writes the whole range, never an empty one: 0 or errno.
 *  finish: ends successful output and half-closes: 0 or errno.
 *  waitReadable: 1 when bytes can be read (buffered bytes count, even after
 *    EOF), 0 after the timeout, or a negated errno.
 *  peerClosed: 0 while open, else the receive error or ECONNRESET, even
 *    behind buffered bytes; it never blocks and never consumes bytes.
 *  cancel: aborts the channel. retain: another retain of it, or NULL; the
 *    result is the pointer cancel and release take. release: drops a retain.
 *  linkClass: "ethernet", "wifi", "thunderbolt", or NULL without evidence.
 *  peerFingerprint: the peer's 64 hex digits and a NUL: 0 or errno.
 *  peerCertificate: the peer's DER certificate, *certificateBytes in and out:
 *    0 or errno.
 *  arrivalInterface: the name of the local interface the channel arrived
 *    over and a NUL, within IF_NAMESIZE (16) bytes: 0, or ENOENT when the
 *    host names none, as for a channel it opened itself. */
typedef struct {
    intptr_t (*read)(void *channel, void *bytes, size_t length, int timeout);
    int (*write)(void *channel, const void *bytes, size_t length, int timeout);
    int (*finish)(void *channel, int timeout);
    int (*waitReadable)(void *channel, int timeout);
    int (*peerClosed)(void *channel);
    void (*cancel)(void *channel);
    void *(*retain)(void *channel);
    void (*release)(void *channel);
    const char *(*linkClass)(void *channel);
    int (*peerFingerprint)(void *channel, char fingerprint[65]);
    int (*peerCertificate)(void *channel, uint8_t *certificate, size_t *certificateBytes);
    int (*arrivalInterface)(void *channel, char name[16]);
} RotorFSChannelIO;

enum {
    /* The log callback's levels. */
    RotorFSServerLogInfo = 0,
    RotorFSServerLogError = 1,
};

/* The faults a host injects; a production host leaves them zeroed.
 * injectedStatus answers, before a request of a share operation does its
 * work, the errno it fails with, or 0. */
typedef struct {
    int (*injectedStatus)(void *context, uint32_t operation);
} RotorFSServerFaults;

/* One share server. Create duplicates root, events and control; the host
 * keeps its own descriptors. root is the share's directory, opened
 * O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC. name is 1 to 64 bytes. address
 * and port are where the host's listener binds; port is nonzero. peers are
 * the trusted peers the registry starts with. telemetry is the performance
 * page's path, or NULL for none. channel is the host's channel table. Rust
 * calls log, fastReads and faults.injectedStatus with context, from any server
 * thread, until Destroy returns: log takes one line of fixed stages and
 * numbers; fastReads answers the serving Mac's "Use extra processor cores
 * for shared folders" setting, on when NULL. */
typedef struct {
    int root;
    uint8_t share[16];
    const char *name;
    bool readOnly;
    const char *address;
    uint16_t port;
    const RotorFSServerPeer *peers;
    size_t peerCount;
    const char *telemetry;
    int events, control;
    const RotorFSChannelIO *channel;
    void *context;
    void (*log)(void *context, int level, const char *message);
    bool (*fastReads)(void *context);
    RotorFSServerFaults faults;
} RotorFSServerHostConfig;

/* Starts the server: its control loop reads the control descriptor, and
 * share_ready is on the event descriptor when it returns. NULL with *error
 * set (EINVAL for an incomplete configuration) otherwise. */
RotorFSServer *RotorFSServerCreate(const RotorFSServerHostConfig *, int *error);
/* Hands one accepted channel to the server, which takes the host's retain
 * only on success; failure leaves the channel with the host. */
int RotorFSServerAccept(RotorFSServer *, void *channel);
/* Joins finished workers and expires idle sessions; the accept loop calls it
 * between accepts. */
int RotorFSServerMaintain(RotorFSServer *);
/* Whether the server's journal of the directories where names appeared wants
 * the share's FSEvents stream: from a poll until none came for 600 s. While
 * no stream runs, a poll answers Reset and wants one, or ENOTSUP once the
 * stream it wanted failed to start. A journal that stops wanting it resets as
 * it answers false, and the host stops the stream; the accept loop asks
 * between accepts. Never beside Destroy. */
bool RotorFSServerChangesWanted(RotorFSServer *);
/* One event of the share's FSEvents stream: its path, terminated and spelled
 * as the stream spells it, and its kFSEventStreamEventFlag bits. */
typedef struct {
    const char *path;
    uint32_t flags;
} RotorFSServerChange;
/* What the share's FSEvents stream saw, for the server's journal. count 0
 * with watching true: a stream started, and the journal resets. watching
 * false: a wanted stream failed to start, or the host stopped watching for
 * good, and the journal refuses polls with ENOTSUP until a stream starts or
 * 600 s pass without a poll, when it goes dormant and answers Reset; after
 * the host's final stop nothing asks RotorFSServerChangesWanted, so the
 * refusal lasts. Otherwise one batch in delivery order, whose paths are lent
 * for the call. One call at a time, after Create and never beside Destroy. */
void RotorFSServerNoteChanges(RotorFSServer *, const RotorFSServerChange *changes,
    size_t count, bool watching);
/* Stops the control loop and every session, joins every thread and releases
 * the server. Failure keeps the server for another try; no other call may
 * race it. */
int RotorFSServerDestroy(RotorFSServer *);

/* ---- The peer proof and the route probe ------------------------------------- */

/* The physical peer proof and the authenticated RDMA route probe, which Rust
 * runs over the host's authenticated channels (RotorFSChannelIO). Each run
 * writes its JSON records, one line each, to the host's event descriptor,
 * which it does not close, and returns 0 or an errno with the failure text
 * in failure, a NUL-terminated string cut to failureBytes; the text is empty
 * when the errno alone describes the failure. Diagnostics on the way, such
 * as a device that is not uniquely active, go to standard error. A run stops
 * once *stop is nonzero (RotorFSHelperRequestStop sets it): every blocking
 * step checks the flag at least every 250 ms or ends within
 * TLControlPhaseTimeoutSeconds. */

/* One physical peer proof, as the client or the server. The host opens the
 * authenticated channel (the client connects, the server accepts after
 * RotorFSPeerProofReady) and keeps it: Rust neither cancels nor releases
 * it. localCertificate copies the DER of the certificate this Mac presents
 * over TLS, *certificateBytes in and out, and returns 0 or an errno with a
 * diagnostic in message. */
typedef struct {
    const char *device;
    uint8_t transaction[16], trust[16], challenge[32];
    bool server;
    int events;
    const RotorFSChannelIO *channelIO;
    void *channel;
    const atomic_int *stop;
    void *context;
    int (*localCertificate)(void *context, uint8_t *certificate,
        size_t *certificateBytes, char *message, size_t messageBytes);
} RotorFSPeerProofConfig;

/* Writes the server's peer_proof_ready record for the bound port: 0, or
 * EINVAL for an incomplete configuration or port zero, or the write's errno.
 * The channel is not needed yet. */
int RotorFSPeerProofReady(const RotorFSPeerProofConfig *, uint16_t port);

/* Swaps queue-pair endpoints over the channel, connects the queue pair, and
 * exchanges one 4096-byte frame each way over RDMA: this Mac's certificate,
 * the challenge, the transaction ID and the trust ID. The other Mac's frame
 * must be this build's version and the other role, name the same
 * transaction, trust ID and challenge, and carry exactly the certificate the
 * channel's TLS peer presented. Writes the receipt with the peer's
 * fingerprint on success. */
int RotorFSPeerProofRun(const RotorFSPeerProofConfig *, char *failure,
    size_t failureBytes);

/* The authenticated RDMA route probe toward one share. connect opens an
 * authenticated channel to address and port pinned to peerFingerprint
 * within timeout milliseconds, retained for Rust, which cancels and
 * releases it: the channel, or NULL with *error set. The probe fetches the
 * server's route list, then proves the routes in order from the exact local
 * device and GID it started on, and writes the first proven one. */
typedef struct {
    const char *address;
    uint16_t port;
    const char *device;
    const char *peerFingerprint;
    uint8_t trust[16], share[16];
    int events;
    const RotorFSChannelIO *channelIO;
    void *context;
    void *(*connect)(void *context, const char *address, uint16_t port,
        const char *peerFingerprint, int timeout, int *error);
    const atomic_int *stop;
} RotorFSRouteProbeConfig;
int RotorFSRouteProbeRun(const RotorFSRouteProbeConfig *, char *failure,
    size_t failureBytes);

/* Sets a run's stop flag. Safe from any thread, and idempotent. */
void RotorFSHelperRequestStop(atomic_int *stop);

/* ---- The link watcher -------------------------------------------------------- */

/* The process's link watcher (CoreRust/src/link_watch.rs), which notes each
 * RDMA device whose Thunderbolt peer ends. Start starts it if nothing in the
 * process has. LostSince answers whether the peer of the device named
 * `device`, an rdma_enN name, ended at or after `since`, on the
 * CLOCK_UPTIME_RAW clock in nanoseconds (DispatchTime's uptimeNanoseconds),
 * as this process's watcher saw it: false for a NULL name. */
void RotorFSLinkWatchStart(void);
bool RotorFSLinkLostSince(const char *device, uint64_t since);

#endif
