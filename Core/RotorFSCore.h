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
    // Protocol 34: a bounded ReadBatch beside compact single-read frames;
    // reads striped in 4 MiB, so a 16 MiB read covers both lanes evenly;
    // per-transaction RDMA read/write control on the lane QP; a batch's or
    // stream read's successor sent while the current read is in flight;
    // operation 16, Changes, the serving Mac's folder change journal, which
    // names the files that went away (TLShareChangeGone); an RDMA write that
    // names its file ranges in a table; a file's creation that opens the file
    // and answers its read-write handle; a data header whose checksum covers
    // the header on every message and its payload on the messages it flags; a
    // channel number, which the server's config hands an RDMA lane;
    // fixed-length cells: every message on an RDMA lane's queue pair is a cell
    // of one length, TLShareCellBytes (TLShareCellHeader); links: an RDMA lane
    // is a channel on a link, a queue pair that a link hello made
    // (TLShareFlagLink) and that the lane's hello names by linkID
    // (TLShareFlagAttach), with no lane bringing a queue pair of its own;
    // write lanes (TLShareFlagWriteLane) on writable RDMA sessions, each on
    // the link of one of its read lanes; and a 24 MiB READ window
    // (TLRangeWindowMessages = 24, 384 cells).
    TLShareProtocolVersion = 34,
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
    TLShareLinkIDBytes = 16,
    TLShareRDMAProofNonceBytes = 32,
    /* A server lane polls its receive queue this long after each step, then
     * sleeps on TLS; a client idle for longer than the doorbell interval
     * rings first. */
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
    // Wakes an RDMA lane's server, which sleeps on TLS once it has polled
    // its receive queue for TLShareUplinkKeepWarmMilliseconds; no reply.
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
    /* The hello opens a channel on the link its linkID names, a queue pair
     * a link hello between the two Macs made: on every RDMA lane's hello,
     * and on no other. */
    TLShareFlagAttach = 1u << 8,
    /* A link hello: the hello makes a link, a proved queue pair with no
     * channel, and asks for no session. Only with TLShareFlagAccessQuery and
     * TLShareFlagRequireRDMA, no other flag and a zero linkID. Its config
     * names the new link's ID and channel 0; sessions then open channels on
     * the link with TLShareFlagAttach. */
    TLShareFlagLink = 1u << 9,
    /* A write lane of a live writable RDMA session: a lane that carries
     * writes only, on the link of one of the session's read lanes. Only with
     * TLShareFlagReadWrite and TLShareFlagAttach, the session's ID and
     * secret, and that read lane's GIDs and linkID. reserved is
     * lanes << 16 | lane as on a striped lane, and counts the session's
     * write lanes, one for each of its read lanes, from 1. */
    TLShareFlagWriteLane = 1u << 10,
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
    /* With TLShareFlagAttach, the ID of the link the hello opens a channel
     * on, never zero; zero in every other hello, a link hello's too. */
    uint8_t linkID[TLShareLinkIDBytes];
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
 * byte order; RDMA frames contain this record followed by zero padding. A
 * server that opened a channel for a hello with TLShareFlagAttach answers
 * its config and then this record over TLS, with the role Accepted, the
 * hello's GIDs and a zero nonce: no queue pair was proved. */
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
    /* The ID of the link the RDMA lane this connection serves is a channel
     * on: never zero, and the server's alone. Zero when the connection
     * serves none. */
    uint8_t linkID[TLShareLinkIDBytes];
    char shareName[64];
    uint32_t selectedTransport;
    /* The channel number of the RDMA lane this connection serves: nonzero,
     * and no other channel of its link has it. 0 when the connection serves
     * none. */
    uint32_t channel;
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

/* A batch read names up to TLShareReadBatchMaximum entries in one BATCH
 * request (TLShareCellRequest). The server sends the entries in order as DATA
 * cells under the batch's requestID: each entry starts a new cell and the
 * sequence counts cells across the batch, and one ACK closes it. A BATCH may
 * be sent while another batch is in flight; the server sends its cells after
 * the last cell of that batch's pass in progress. */
typedef struct __attribute__((packed)) {
    uint64_t handle;
    uint64_t offset;
    uint32_t length;
    uint32_t reserved;
} TLShareReadBatchEntryWire;

/* One file range of an RDMA write: DATA cell 0 of the write is a table of the
 * WRITE request's count of these, at most TLShareMaximumWriteExtents. The data
 * that follows is the ranges' bytes back to back in table order, and the
 * request's length is the sum of their lengths. Each range is at least one
 * byte and ends at a signed file offset, and no two overlap, so a write split
 * over lanes can commit its parts at once. */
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

/* The fixed-length cell: one RDMA message of the one length a queue pair of
 * cells carries, so a receive need not know what arrives in it. Every cell is
 * exactly TLShareCellBytes on the wire: the header, the payload, then
 * padding, which the sender zeroes. A cell lives in a slab slot of
 * TLShareCellSlotBytes, 17 frames of the receive ring. A Mac keeps up to
 * TLShareCellReceiveDepth receives posted, 1,020 frames of the ring's 1,024,
 * and at most TLShareCellSendDepth SENDs in flight. */
enum {
    TLShareCellMagic = 0x544c534c, /* 'TLSL', the first word of every cell */
    TLShareCellHeaderBytes = 64,
    TLShareCellPayloadBytes = 64 * 1024,
    TLShareCellBytes = TLShareCellHeaderBytes + TLShareCellPayloadBytes,
    TLShareCellSlotBytes = 17 * TLShareFrameBytes,
    TLShareCellReceiveDepth = 60,
    TLShareCellSendDepth = 48,
};

/* REQUEST opens a request and carries its TLShareCellRequest; DATA carries
 * file bytes, or a write's table of ranges, from the side that has them; ACK
 * answers DATA from the side that received it; FINAL is the server's end of a
 * write, with its response record, or of a refused or cancelled request;
 * CANCEL is the client's end of a request it gives up, a header alone. */
typedef enum : uint32_t {
    TLShareCellKindRequest = 1,
    TLShareCellKindData = 2,
    TLShareCellKindAck = 3,
    TLShareCellKindFinal = 4,
    TLShareCellKindCancel = 5,
} TLShareCellKind;

/* TLShareCellHeader.flags: payloadChecksum covers the payload; the server
 * refused the request, on a FINAL only. */
enum {
    TLShareCellPayloadChecked = 1u << 0,
    TLShareCellRefused = 1u << 1,
};

/* TLShareCellRequest.operation. */
typedef enum : uint32_t {
    TLShareCellOperationBatch = 1,
    TLShareCellOperationRead = 2,
    TLShareCellOperationWrite = 3,
} TLShareCellOperation;

/* The first TLShareCellHeaderBytes of every cell. version is
 * TLShareProtocolVersion and channel the lane's, from its TLShareConfigWire,
 * never 0. sequence is a DATA cell's index in its request's data and the next
 * index an ACK wants; offset is the offset of a DATA cell's first payload
 * byte; status is an ACK's or a FINAL's, 0 or an errno. linkSequence is 1 on
 * the first cell a Mac sends after the RDMA proof, then one more per cell of
 * any kind, and 0 follows 0xFFFFFFFF. payloadChecksum is the CRC32 of the
 * payload when the flags say TLShareCellPayloadChecked, by the rule of
 * TLShareDataCheckEvery, and checksum the CRC32 of the 60 bytes before it.
 * Every field a kind does not use is zero. */
typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint32_t kind;
    uint32_t channel;
    uint64_t requestID;
    uint64_t sequence;
    uint64_t offset;
    uint32_t payloadBytes;
    uint32_t flags;
    uint32_t status;
    uint32_t linkSequence;
    uint32_t payloadChecksum;
    uint32_t checksum;
} TLShareCellHeader;

/* A REQUEST cell's payload. BATCH carries count entries, at most
 * TLShareReadBatchMaximum; READ carries handle, offset and length; WRITE
 * carries handle, in count the ranges of its table and in length its data
 * bytes. Every field an operation does not use is zero, and so is every
 * entry past count. */
typedef struct __attribute__((packed)) {
    uint32_t operation;
    uint32_t count;
    uint64_t handle;
    uint64_t offset;
    uint64_t length;
    TLShareReadBatchEntryWire entries[TLShareReadBatchMaximum];
} TLShareCellRequest;

/* A read's DATA cells travel in windows of TLRangeWindowMessages times
 * TLRangePayloadBytes, 24 MiB or 384 cells, and the client answers each
 * window with an ACK. A write's first window is its table and
 * TLShareWindowMessages times TLSharePayloadBytes (12 MiB or 192 cells) of
 * data, and each window after it 12 MiB more; the server answers each window
 * but the last with an ACK, and the write with its FINAL. */
enum { TLShareWindowMessages = TLShareDepth * TLShareAckEveryBatches };

/* ---- The range protocol: the RDMA peer exchange and the read geometry ------ */

enum {
    TLRangeProtocolVersion = 2,
    TLRangeFrameBytes = 4096,
    TLRangeSlotFrames = 257,
    TLRangeSlotBytes = TLRangeFrameBytes * TLRangeSlotFrames,
    TLRangePayloadBytes = 1024 * 1024,
    TLRangeDepth = 3,
    TLRangeAckEveryBatches = 8,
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
    TLConnectionBrokerProtocolVersion = 17,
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
    // A region's name as a credential carries it: a C string, zero padded,
    // of at most TLRegionNameBytes bytes before its terminator.
    TLConnectionBrokerRegionNameBytes = 32,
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
    // The region an RDMA lane shares with the Agent, which runs the lane's
    // cells on its link: the name of its shared memory object, a C string,
    // zero padded, its length in bytes, and the ID of the link. Every RDMA
    // lane's credential has one: the extension refuses one whose regionBytes
    // is zero. A TCP session's credential and the metadata sibling's never
    // have one, and their name and link ID are zero.
    char regionName[TLConnectionBrokerRegionNameBytes];
    uint64_t regionBytes;
    uint8_t linkID[16];
    // The session's write lanes: none, or one for each read lane, the primary
    // among them, in the read lanes' order. Write lane n is on the route of
    // read lane n. Only a primary's credential for a session that writes over
    // RDMA lists any.
    uint32_t writeLaneCount;
    char writeLaneSockets[TLConnectionBrokerMaximumReadLanes][TLConnectionBrokerSocketPathBytes];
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

/* ---- The shared region ------------------------------------------------------ */

/* The memory one mounted folder's lane shares with the Agent
 * (CoreRust/src/region.rs): one POSIX shared memory object, which the Agent
 * creates and the folder's extension maps. It is a head of TLRegionHeadBytes
 * and then the extension's cache slab, slots of one length that each hold a
 * cell as a slab holds it: TLRegionSlots slots of TLShareCellSlotBytes, so
 * TLRegionBytes in all. The head is a ring of TLRegionRingDescriptors
 * descriptors, by which the extension hands the Agent its requests, and
 * TLRegionSeats seats, one for each request a lane has open: two reads and
 * one write. Every integer is in native byte order, and the two processes
 * read and write each one atomically. Like the protocol sections, this one
 * declares the region whole, so that Swift's view checks its layout. A name
 * of a shared memory object is at most TLRegionNameBytes long. */
enum {
    TLRegionMagic = 0x544c5247, /* 'TLRG', the first word of a region */
    TLRegionVersion = 3,
    TLRegionHeadBytes = 16 * 1024,
    TLRegionRingDescriptors = 32,
    TLRegionSeats = 3,
    /* The slots a seat lists for a read: one for each cell of the longest
     * read, TLShareBufferBankCount banks. */
    TLRegionSeatSlots = 384,
    /* The slots a seat lists for a write's cells that the Agent has not
     * taken yet. */
    TLRegionSeatFeed = 128,
    TLRegionSlots = 2468,
    TLRegionBytes = TLRegionHeadBytes + TLRegionSlots * TLShareCellSlotBytes,
    TLRegionNameBytes = 31,
};

/* TLRegionHead.state, which the Agent writes. Pending: no channel is bound to
 * the region yet. Attached: the Agent serves the ring. Lost: the link the
 * folder ran on is retired. Failed: the Agent stopped serving the region,
 * and error says why: it could bind no channel to it, or the extension broke
 * the ring's rules or fed its write nothing in time. Detached: the Agent let
 * the region go. Faulted: the Agent closed the folder's channel, alone, for
 * a fault of the peer's, and error is its errno: a cell no open request
 * expects, a read whose passes kept failing their checks, or no cell in
 * time. The link is up. After Lost, Failed and Detached the lane has lost
 * its transport; after Faulted it has not, and its session ended for the
 * fault. */
typedef enum : uint32_t {
    TLRegionStatePending = 0,
    TLRegionStateAttached = 1,
    TLRegionStateLost = 2,
    TLRegionStateFailed = 3,
    TLRegionStateDetached = 4,
    TLRegionStateFaulted = 5,
} TLRegionState;

/* TLRegionDescriptor.operation. Open: the seat's request, and for a read its
 * slots, are written, a is how many slots the seat lists, and b is
 * CLOCK_UPTIME_RAW in nanoseconds at the push, which the Agent reads only to
 * time the descriptor's wait in the ring. Feed: the seat's feed lists b more
 * cells of its write, from the cell whose sequence is a. Cancel: the
 * extension gives the seat's request up. */
typedef enum : uint32_t {
    TLRegionOperationOpen = 1,
    TLRegionOperationFeed = 2,
    TLRegionOperationCancel = 3,
} TLRegionOperation;

/* TLRegionSeat.flags, which the Agent writes. Done: the request ended, and
 * status holds its errno, 0 for success. Response: response holds a response
 * record, a write's. Refused: the server refused the request. The Agent sets
 * Done last, once status, ready or taken and the response are in place. */
enum {
    TLRegionSeatDone = 1u << 0,
    TLRegionSeatResponse = 1u << 1,
    TLRegionSeatRefused = 1u << 2,
};

/* One entry of the ring, which the extension writes and the Agent copies out
 * and checks. id is the request's ID, which the extension draws, ascending
 * and never 0. */
typedef struct __attribute__((packed)) {
    uint32_t operation;
    uint32_t seat;
    uint64_t id;
    uint64_t a;
    uint64_t b;
} TLRegionDescriptor;

/* One open request's place in the head. The extension writes request, slots,
 * feed and sleeping, and the Agent reads them as untrusted input: request is
 * the record as a REQUEST cell carries it; slots[i] is the slab slot that
 * the read's DATA cell i is handed over under; feed[i % TLRegionSeatFeed] is the slot that
 * holds the payload of the write's cell i; sleeping is nonzero while the
 * extension sleeps on event. The Agent writes the rest, and the extension
 * reads it: event counts the Agent's changes to this seat and to the head's
 * state, and is the word the extension waits on; ready is the read's cells
 * that are verified and handed over under their slots (TLRegionHead.cells),
 * counted in order; status is the
 * request's errno once it ended; taken is the write's cells the Agent copied
 * out of their slots; rewind is the cell a write goes on from after a bad
 * window, and pass counts those windows; retries counts the passes of a read
 * the Agent asked for again; flags are the bits above; response is a write's
 * response record; serving is the ID of the request all of these describe,
 * and 0 while the seat serves none. When the Agent takes an OPEN it zeroes
 * the words and the response of the request before, then stores serving,
 * then counts the change in event, and the extension reads the words of the
 * request it opened only once serving is that request's ID. The two
 * processes' words lie on separate 128-byte cache lines. */
typedef struct __attribute__((packed)) {
    TLShareCellRequest request;
    uint16_t slots[TLRegionSeatSlots];
    uint16_t feed[TLRegionSeatFeed];
    uint32_t sleeping;
    uint8_t reservedExtension[60];
    uint32_t event;
    uint32_t ready;
    uint32_t status;
    uint32_t taken;
    uint32_t rewind;
    uint32_t pass;
    uint32_t retries;
    uint32_t flags;
    uint64_t serving;
    uint8_t reservedWords[24];
    TLShareResponseWire response;
    uint8_t reserved[448];
} TLRegionSeat;

/* The head. The Agent writes magic, version, regionBytes, slotBytes and slots
 * once, before it hands the region's name out, then channel, state and error;
 * the extension checks the first five when it maps the region and reads the
 * rest. tail is the extension's count of the descriptors it wrote into ring,
 * and head the Agent's count of those it took; a descriptor's place is its
 * count modulo TLRegionRingDescriptors. waiting is the Agent's: the number of
 * the wait its link's thread is about to begin, never 0, and 0 while it does
 * not wait. rung is the extension's: the number of the last wait it rang the
 * folder's bell for. The Agent stores waiting and then loads tail; the
 * extension stores tail and then loads waiting, and rings once for each wait
 * it finds there. cells is the Agent's too, and holds an entry for each slab
 * slot: where the cell is that the Agent verified for that slot, as a read's
 * DATA cell. The cell is not in the region. It stays in the slab of the
 * folder's link, in the slot where it landed, which the extension maps
 * read-only, and the entry is that slot's number plus one, or 0 for a slot
 * the Agent handed no cell for. The extension reads the entry of a slot only
 * for a cell that the seat's ready counts, and until it lists the slot for
 * another cell.
 *
 * The kernel read-ahead advice block starts on its own cache line behind
 * cells: adviceEnable is Agent-owned on one 128-byte line, and adviceSequence
 * through advicePath start on the next line and are written by the extension
 * under the volume condition. */
typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint64_t regionBytes;
    uint32_t slotBytes;
    uint32_t slots;
    uint32_t channel;
    uint32_t state;
    uint32_t error;
    uint32_t waiting;
    uint8_t reservedAgent[24];
    uint32_t tail;
    uint32_t head;
    uint32_t rung;
    uint8_t reservedRing[52];
    TLRegionDescriptor ring[TLRegionRingDescriptors];
    TLRegionSeat seats[TLRegionSeats];
    uint16_t cells[TLRegionSlots];
    uint8_t reservedCells[56];
    uint32_t adviceEnable;
    uint8_t reservedAdviceEnable[124];
    uint32_t adviceSequence;
    uint32_t reservedAdviceSequence;
    uint64_t adviceFile;
    uint64_t adviceSize;
    uint64_t adviceOffset;
    uint64_t adviceIssuedNS;
    uint64_t advicePathLength;
    uint8_t advicePath[1024];
    uint64_t reserved[362];
} TLRegionHead;

/* shm_open(2) with its mode as an argument like any other: the descriptor, or
 * -1 with errno set. Swift cannot call a variadic function, and shm_open's
 * mode is variadic. No product code calls it: the product core's tests make a
 * region's name exist with it, and ask whether it does
 * (Tests/TLProductCoreTests.swift): a test-only export. */
int RotorFSSharedMemoryOpen(const char *name, int flags, int mode);

/* Names the App Group that this process creates shared memory under, once,
 * before it makes a link: a link's slab is a shared memory object
 * (CoreRust/src/slab.rs), and in the sandbox such an object's name starts
 * with one of the process's App Groups and a slash. 0, or EINVAL for no
 * group, an empty one, or one that leaves a name fewer than eight characters
 * of its own, and EALREADY when another group was named before. A process
 * that names none is not sandboxed. */
int RotorFSSetSharedMemoryGroup(const char *group);

/* Names the Thunderbolt ports that carry no folder from now on, by their
 * RDMA devices ("rdma_en5"): `count` terminated names, which replace those
 * of the call before, and none for every port on. A port that is off has no
 * route in a route list this process answers with, the share server makes no
 * queue pair on it, RotorFSLinkProved finds no link on it and none is made
 * on it. A link that is up on it stays up until RotorFSRetireFolderPorts.
 * TLActiveThunderboltRDMADevices still lists the port: discovery and pairing
 * use it as before. 0, or EINVAL for a count with no names, or a null name.
 * One call at a time. */
int RotorFSSetFolderPortsOff(const char *const *devices, size_t count);

/* Retires every link that is up on a port that is off, so each folder still
 * on it is interrupted, and records each such port once, in this process,
 * as a link that ended (RotorFSLinkLostSince). The Agent calls it after it
 * handed the folders on the port over to their other links, or stopped
 * waiting for them. One call at a time, with RotorFSSetFolderPortsOff's,
 * and never from a link's thread: the call waits for each link it
 * retires. */
void RotorFSRetireFolderPorts(void);

/* How many links are up on a port that is off. A link goes when its last
 * channel is detached, so one whose folders were all handed over is not
 * counted; one that is held for a channel still to come, or that nothing
 * was attached to yet, is. Zero after RotorFSRetireFolderPorts. Any
 * thread. */
size_t RotorFSFolderPortLinksUp(void);

/* Makes the process's links wait `seconds` for a peer that went quiet, and
 * its lanes' ports as long for their link to answer, in place of ten. No
 * product code calls it: only the volume concurrency suite sets it, longer
 * than any of its gates holds a lane's cells, a test-only export. */
void RotorFSSetPeerWait(double seconds);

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
 * handle.
 *
 * The upload begins with the hello of the folder's extension
 * (TLShareHelloWire), which reaches the server over a connection that
 * presents the Agent's certificate. The relay passes its bytes on as they
 * come, up to the last byte of the hello's flags, and passes that byte and
 * what follows only if the flags have neither TLShareFlagLink nor
 * TLShareFlagAttach: a link hello is the Agent's own to send, and an
 * attaching hello passes only a relay bound to its attachment
 * (RotorFSRelayCreateBound). A hello with either stops the relay, as cancel
 * does, before the server has it whole, and the upload's pump returns. */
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
 * device are ASCII, the share name and socket paths UTF-8, kept as sent. The
 * region the lane shares with the Agent is the ID of the Agent's link, the
 * name of the region's shared memory object, terminated and zero padded, and
 * its length in bytes: all zero for a credential with no region. */
typedef struct {
    uint8_t address[TLConnectionBrokerAddressBytes];
    uint8_t host[TLConnectionBrokerFallbackHostBytes];
    uint8_t device[TLConnectionBrokerDeviceNameBytes];
    uint8_t name[TLConnectionBrokerShareNameBytes];
    uint8_t lanes[TLConnectionBrokerMaximumReadLanes - 1][TLConnectionBrokerSocketPathBytes];
    uint8_t metadataSocket[TLConnectionBrokerSocketPathBytes];
    uint8_t trust[16], share[16], client[16], server[16];
    uint8_t link[16];
    uint8_t regionName[TLConnectionBrokerRegionNameBytes];
    uint64_t regionBytes;
    uint32_t nameLength;
    uint32_t laneCount; /* the read lanes beside the primary */
    uint16_t addressLength, hostLength, deviceLength;
    uint16_t laneLengths[TLConnectionBrokerMaximumReadLanes - 1];
    uint16_t metadataSocketLength;
    uint16_t port;
    bool writable, tcp;
    uint32_t writerCount; /* the write lanes: none, or as many as the read lanes */
    uint16_t writerLengths[TLConnectionBrokerMaximumReadLanes];
    uint8_t writers[TLConnectionBrokerMaximumReadLanes][TLConnectionBrokerSocketPathBytes];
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
/* The region a reader's lane shares with the Agent, as its credential names
 * it: the name of the region's shared memory object, terminated and zero
 * padded, its length in bytes, and the ID of the Agent's link. All zero for a
 * session over TCP, which has no RDMA lane. */
typedef struct {
    uint8_t name[TLConnectionBrokerRegionNameBytes];
    uint64_t bytes;
    uint8_t link[16];
} RotorFSReaderRegion;
/* The RDMA route native holds for a reader: the device it asked for, empty
 * for none, the client and server GIDs, and the region its credential named.
 * Native keeps the region as the core hands it over and gives it back with
 * the route. */
typedef struct {
    RotorFSReaderName device;
    RotorFSReaderBytes client, server;
    RotorFSReaderRegion region;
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
    /* writeLane: the reader is a write lane of its parent session. laneCount
     * then counts the session's write lanes and laneIndex is the lane's
     * number among them, from 0, which is the number of the read lane whose
     * link it is on. */
    bool trustPresent, sharePresent, brokerPresent, write, tcp, writeLane;
} RotorFSReaderConfig;
/* A lane reader native made: its owner, +1, and that owner's Rust reader. */
typedef struct { void *native; RotorFSReader *core; } RotorFSReaderChild;
/* What the reader's native owner (Extension/RotorFSShareReader.swift) does for
 * its Rust reader. Each may run under the reader's monitor, and none enters
 * that reader again: child connects a new lane reader under the lane's
 * own monitor, and release can drop a lane reader's last reference, whose
 * dealloc destroys the lane's core.
 * route/select: the RDMA route native holds, and its replacement by a resumed
 * credential's. The reader opens no RDMA device and holds no queue pair: its
 * lane runs through the Agent's link. child: a connected lane reader from the
 * lane's configuration and route, consuming the descriptor; a NULL owner
 * reports the lane's RotorFSReaderConnect failure. event: a telemetry event,
 * its detail, fixed words and numbers the log carries public, and its text,
 * free-form words the log carries private, or NULL for none; all borrowed. */
typedef struct {
    void (*release)(void *);
    RotorFSReaderRoute (*route)(void *native);
    void (*select)(void *native, const RotorFSReaderRoute *);
    RotorFSReaderChild (*child)(void *native, const RotorFSReaderConfig *, const RotorFSReaderRoute *,
        int descriptor, RotorFSReaderFailure *);
    void (*event)(const char *event, const char *detail, const char *text);
} RotorFSReaderNativeIO;
typedef struct { uint64_t committed, released; } RotorFSReaderCounters;
typedef struct RotorFSMetadataState RotorFSMetadataState;
typedef struct {
    /* Read only by CoreRust/tests/reader_session and the volume concurrency
     * suite, for the session exports they drive; the extension's reader
     * borrows nothing here. */
    RotorFSReaderSession *session;
    /* Read and written only by the volume concurrency suite's fixtures
     * (struct RotorFSMetadataState below). */
    RotorFSMetadataState *metadata;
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
 * Destroy follows cancellation, the worker's join and the unmapping of the
 * lane's region, including when the final native release occurs on the
 * worker executor. The reader
 * creates its performance page at telemetryPath, counts its completed reads
 * and writes into it, creates a fresh one for each resumed session, and
 * closes it when it is invalidated or destroyed. */
RotorFSReader *RotorFSReaderCreate(void *native, const RotorFSReaderConfig *,
    const RotorFSReaderNativeIO *);
RotorFSReaderStorage RotorFSReaderBorrowStorage(RotorFSReader *);
/* The share's name as its server spelled it, and the transport's: the RDMA
 * device the lane's link is on, or authenticated_tcp. Empty until the handshake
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
 * runs only from native dealloc: cleanup joins every CPU user and lets the
 * lane's port to the Agent go, which unmaps its region, then the core's
 * allocations go. None of them retains the native owner, and stream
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
/* Admits the session's write lanes at count broker sockets, UTF-8 paths
 * borrowed for the call, one for each read lane in the read lanes' order,
 * after RotorFSReaderAdmitLanes: Rust asks the broker for each lane's
 * credential, checks that it writes and names the route and the link of the
 * read lane of its number, and has native connect a lane reader over it
 * (RotorFSReaderNativeIO.child, with writeLane set). All of them are
 * published or none; a failure fails the session terminally. A count of 0
 * admits none, for a session that does not write or runs over TCP. */
bool RotorFSReaderAdmitWriteLanes(RotorFSReader *, const RotorFSReaderText *sockets, size_t count,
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
 * An RDMA lane's cells reach it through its port to the Agent, which owns
 * the queue pair they travel on. Only the reader session tests and the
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
    /* The extension's waits for a seat's count of changes that did not find it
     * changed at once, those of them that slept in the kernel after their spin,
     * and the time those sleeps took (CoreRust/src/region.rs, await_event). */
    uint64_t eventWaits, eventSleeps, eventSleepNS;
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

/* Process-cumulative write diagnostics (CoreRust/src/write_profile.rs); relaxed
 * loads are not one atomic transaction. Subtract snapshots from the same
 * process. Times are nanoseconds. These counters change nothing a write does,
 * nor the performance page or the wire layout. */
typedef struct {
    /* The writes the volume admitted into its buffer, and their bytes. */
    uint64_t writes, writeBytes;
    /* The writes that waited on FSKit's queue before the volume admitted or
     * refused them, the time they waited, and the longest wait since the
     * previous snapshot taken, which starts again from zero with each. */
    uint64_t waits, waitNS, waitLineMaxNS;
    /* Those waits by what the write found when its wait began: a buffer with
     * no room, a read of its file that it conflicts with, or an operation on
     * the volume or its file, or a hold. */
    uint64_t waitsFull, waitsReads, waitsFenced;
    /* The flushes that sent at least one batch, and the time each held the
     * volume's executor, its waits included. */
    uint64_t flushes, flushNS;
    /* The batches sent, their bytes, and those that failed. */
    uint64_t batches, batchBytes, batchFailures;
    /* The batches' time on the executor: waiting for a first write's copy,
     * waiting for the reads in flight to retire, and sending, the open of the
     * file's handle included. */
    uint64_t batchCopyWaitNS, batchReadWaitNS, batchSendNS;
    /* The times a write ended the reads on its lanes before it went out, and
     * the time that took, which lies within the batches' sending. */
    uint64_t drains, drainNS;
} RotorFSWriteProfileSnapshot;
/* Writes the counters to *snapshot when a line is due, which none is before
 * the process's first write: when force asks for one, or when a write was
 * admitted, waited or sent since the latest snapshot taken and a second has
 * passed since it. Without force, a snapshot another thread is taking is not
 * waited for. */
bool RotorFSWriteProfileTake(bool force, RotorFSWriteProfileSnapshot *snapshot);

/* Read warmth (CoreRust/src/read_warmth.rs): while reads of a mounted folder
 * stream, one thread of the process stays busy, which keeps the processor's
 * clock up where macOS runs the read path. This lets the process do so, or
 * not; it may until told otherwise. A read that starts after a change follows
 * it. */
void RotorFSReadWarmthAllow(bool allowed);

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
bool RotorFSVolumePrepare(RotorFSVolumeCore *, void *item, bool write, bool writeCache, void **file,
    RotorFSVolumeFailure *error);
uint32_t RotorFSVolumeCoherency(RotorFSVolumeCore *, void *file, uint32_t requested);
/* Thread-safe: whether the kernel read-ahead scan tracker is currently
 * tracking a candidate or holding an active hint. Only the volume concurrency
 * suite reads it. */
bool RotorFSVolumeScanEngaged(const RotorFSVolumeCore *);
/* Thread-safe: holds the kernel read-ahead scan tracker's clock at the current
 * instant, so no gap between read callbacks reaches an idle limit. No product
 * code calls it: only the volume concurrency suite pins it, a test-only
 * export. */
void RotorFSVolumePinScanClock(RotorFSVolumeCore *);
/* Thread-safe: holds the time the read intake reads for every arrival at the
 * current instant, so no batch grows too old for the next read. No product
 * code calls it: only the volume suite pins it, a test-only export. */
void RotorFSVolumePinIntakeClock(RotorFSVolumeCore *);
/* Thread-safe: holds the volume's folder-change clock at `nanoseconds`, no
 * earlier than any time the volume read on the raw monotonic clock: from then
 * on the folder changes read that time, which only the next call moves. No
 * product code calls it: only the volume suite holds it, a test-only export.
 * The suite also reads when the scheduled tick is due on that clock, 0 while
 * none is, and whether the folder changes have nothing under way until the
 * next tick: no purge being made or queued, no check queued and no turn of
 * their pump waiting. */
void RotorFSVolumeHoldChangesClock(RotorFSVolumeCore *, uint64_t nanoseconds);
uint64_t RotorFSVolumeChangesTickDue(const RotorFSVolumeCore *);
bool RotorFSVolumeChangesSettled(const RotorFSVolumeCore *);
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
/* Makes the process's share servers give each control phase `seconds` in
 * place of TLControlPhaseTimeoutSeconds: the read of a hello, the write of
 * its config or refusal, an RDMA lane's proof, and each request, reply and
 * lane wait of a session. 0 keeps TLControlPhaseTimeoutSeconds. No product
 * code calls it: only the service suite sets it, to the guard it gives the
 * steps of its sessions, a test-only export. */
void RotorFSSetServerControlPhase(double seconds);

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
 * device and GID it started on, and writes the first proven one. A probe that
 * fails with ENOMEM says one thing: the RDMA device refused one of the
 * probe's own queue pairs with ENOMEM, because other processes hold those the
 * port gives. Any other step that fails with ENOMEM answers ENOBUFS. */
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

/* ---- The Agent's links ------------------------------------------------------ */

/* A Mac that mounts a peer's folders keeps one link to that peer over each
 * route: one proved queue pair, which the Agent owns, and on which each
 * folder's lane is a channel (CoreRust/src/link_client.rs). A folder's
 * extension reaches its channel through a region of shared memory, which the
 * Agent creates and the extension maps (the shared region, above). The
 * extension still sends its own hello, with TLShareFlagAttach and the link's
 * ID, through the Agent's relay, and the server's config names the channel.
 * The Agent takes the channel's number from that config as it passes the
 * relay, never from the extension. */

/* One folder's attachment to a link: its region and, once bound, its channel.
 * RotorFSLinkAttach hands out one reference to it, which RotorFSLinkDetach
 * takes back. From its making until it is detached, or until its bind fails,
 * the attachment holds its link: the link does not retire for want of a
 * channel while it is held, as it otherwise does when its last channel is
 * detached. */
typedef struct RotorFSLinkFolder RotorFSLinkFolder;

/* One folder's attachment, as its host asks for it. The link goes to the peer
 * whose TLS sessions present the certificate peerFingerprint, 64 hex digits
 * in either case, from this Mac's RDMA device `device` and its GID localGID
 * there to the peer's GID remoteGID. share and trust name a share of that
 * peer this Mac's certificate is trusted on, and the trust: the link hello is
 * sent to that share's port, at address and port. connect opens an
 * authenticated channel to address and port pinned to peerFingerprint within
 * timeout milliseconds, retained for Rust, which cancels and releases it: the
 * channel, or NULL with *error set. It has a route probe's shape, and it is
 * called only when a link has to be made, at most once per call, on the
 * calling thread. regionName is the name of the shared memory object the
 * folder's region is created as, which must not exist: 1 to
 * TLRegionNameBytes bytes, in the sandbox under the shared-memory App Group.
 * A link hello's reads end with EINTR once *stop is nonzero, each within 250
 * ms, and so does each wait of the call; stop may be NULL. deadline is a time
 * of the raw monotonic clock (CLOCK_MONOTONIC_RAW), in seconds, by which the
 * call's waits end, with ETIMEDOUT, or zero for none. stop and deadline are
 * this call's own: they end no other call that waits for the same link. Rust
 * keeps no pointer of the configuration after the call returns. */
typedef struct {
    const char *address;
    uint16_t port;
    const char *device;
    const char *peerFingerprint;
    uint8_t localGID[16], remoteGID[16], trust[16], share[16];
    const char *regionName;
    const RotorFSChannelIO *channelIO;
    void *context;
    void *(*connect)(void *context, const char *address, uint16_t port,
        const char *peerFingerprint, int timeout, int *error);
    const atomic_int *stop;
    double deadline;
} RotorFSLinkConfig;

/* What an attach hands its host: the attachment, the length of the folder's
 * region, and the ID of the link. The folder's credential carries the
 * region's name, that length and that ID to the extension, which maps the
 * region and names the ID in its attaching hello. */
typedef struct {
    RotorFSLinkFolder *folder;
    uint64_t regionBytes;
    uint8_t linkID[16];
} RotorFSLinkAttachment;

/* Ensures this Mac's link to the peer over the route, and makes the folder's
 * attachment to it: 0 with *out filled, or an errno with *out zeroed. A link
 * that is up is used as it is, with no channel opened. Otherwise the call
 * makes one: it calls connect, sends a link hello, and runs the route
 * exchange and the proof on a new queue pair, which takes at most 2 s for the
 * connect and 2 s for the rest. Any thread may call this, and several at
 * once: one call at a time makes a link to a peer over a route, and the
 * others wait for it and take the link it made, or its error. An error that
 * call's own stop or deadline caused is that call's alone: a call that waited
 * for it makes the link itself. A call that gave way to the peer's link hello
 * waits up to 10 s for the link the peer brings. With a deadline, each of
 * these waits ends by it; a link that is up is taken whatever it says. The
 * region is created in the state TLRegionStatePending. A link that retired
 * between the moment the call found it and the moment its attachment held it
 * is ensured again: one call makes one link at most.
 *
 * EINVAL is an incomplete configuration, a fingerprint that is not 64 hex
 * digits, a GID that is none, or a zero share or trust; ENAMETOOLONG a region
 * name longer than TLRegionNameBytes; EEXIST a region name that exists. EACCES
 * is a channel whose TLS peer presents another certificate, and a share that
 * does not trust this Mac's. ENOMEM is a queue pair the RDMA device refused
 * with ENOMEM, and nothing else: a Thunderbolt port gives all the processes
 * of a Mac a few queue pairs between them, and other processes hold them.
 * The host then connects the folder over a slower route, and says why. Any
 * other step that fails with ENOMEM answers ENOBUFS: a slab or a region that
 * could not be allocated, the host's connect, a transfer, the peer's status.
 * ETIMEDOUT is a wait that reached the deadline, or 10 s with no link from a
 * peer the call gave way to; EINTR a call whose stop was set. Any other errno
 * is that of the step that failed. A new link that nothing holds and no folder is bound
 * to within 10 s retires. */
int RotorFSLinkAttach(const RotorFSLinkConfig *, RotorFSLinkAttachment *out);
/* Ensures the link as RotorFSLinkAttach does and makes the attachment of a
 * folder's write lane to it: the link is the one the folder's read lane on
 * the same route is on. The attachment's channel opens writes only, so the
 * link adds no extent of its slab for it, and the relay bound to it
 * (RotorFSRelayCreateBound) passes the lane's extension the folder's bell
 * alone, with no slab and no pipe. Everything else is as for
 * RotorFSLinkAttach. */
int RotorFSLinkAttachWriter(const RotorFSLinkConfig *, RotorFSLinkAttachment *out);

/* Binds a folder's attachment to the channel that config names: the
 * TLShareConfigWire the server sent in answer to the attaching hello of the
 * folder's extension, length bytes, which must be the record's size. The
 * config must be this build's, with no status, for the RDMA transport, on
 * the attachment's link, with a channel number. On success the folder's
 * channel is open on the link, the region reads TLRegionStateAttached, and
 * its name is unlinked: the extension maps the region before it sends its
 * hello. On any failure the region reads TLRegionStateFailed with the errno,
 * its name is unlinked, the attachment holds its link no longer, and it
 * stays failed with that errno:
 * the config's status when it has one, EPROTO for a config that is not as
 * above, or what the link refused the channel with. ESTALE says the server
 * no longer has the link: the link is then retired, every other folder on it
 * reads TLRegionStateLost, and the next RotorFSLinkAttach for the peer and
 * route makes a new link. A bound attachment answers EALREADY and stays
 * bound, and a detached one ECANCELED; EINVAL is a NULL argument or another
 * length, and changes nothing.
 *
 * Any thread may call this while the caller holds the attachment. It waits
 * for the link's thread, which applies it between two turns. A relay made
 * with RotorFSRelayCreateBound makes this call itself. */
int RotorFSLinkBind(RotorFSLinkFolder *, const uint8_t *config, size_t length);

/* Wakes the thread of the attachment's link, which then polls for its
 * keep-warm time. Any thread may call this; it never waits. A NULL
 * attachment is ignored. */
void RotorFSLinkWake(const RotorFSLinkFolder *);

/* Starts at most one optional worker on the RDMA mount's primary
 * attachment. Both strings come from the verified system mount record
 * and are copied during this call. readAhead, when non-NULL, answers the
 * "Read ahead in large files" setting from the worker thread at most once
 * a second (on when NULL). Returns true when a worker was started, false
 * when refused. Detach cancels the worker. */
bool RotorFSLinkStartAdvice(RotorFSLinkFolder *, const char *mountPath, const char *source,
    bool (*readAhead)(void));

/* Whether the first open of a connection's volume, by a worker that
 * RotorFSLinkStartAdvice started, has not returned yet. The connection is the
 * text of the UUID that the worker's source names, in either case. It is true
 * from before that call returns, and stays true after the attachment is
 * detached and after a forced unmount takes the volume out of the mount table.
 * macOS holds the open while its Network Volumes prompt waits for an answer,
 * and the volume cannot unmount until the open returns. Any thread may call
 * this; it never waits for a volume. False for NULL. */
bool RotorFSAdviceIsOpening(const char *connection);

/* Lets a folder's attachment go, and takes back the reference
 * RotorFSLinkAttach handed out: the caller uses the pointer no more. A bound
 * attachment's channel is detached from the link, and the attachment's hold
 * on the link is given back. The link retires, and its queue pair is
 * destroyed, when that leaves it with no channel and no attachment that
 * holds it; a link nothing was ever bound to is left as new, and retires
 * 10 s after it was made. An attachment that was never bound reads
 * TLRegionStateDetached. The region's name is unlinked if it still was
 * linked. The call waits for the link's thread, which drops the channel
 * before the call returns, so nothing is handed over under the region's
 * slots afterwards;
 * the call that retires the link returns once the queue pair is destroyed. Any thread may call it, for each attachment once; a relay the
 * attachment was given to may still run, and binds nothing afterwards. A
 * NULL attachment is ignored. */
void RotorFSLinkDetach(RotorFSLinkFolder *);

/* Whether this Mac has a link up to the peer whose TLS sessions present
 * peerFingerprint, 64 hex digits in either case, that it made from its RDMA
 * device `device`: the route is proved, and a probe of it needs no queue
 * pair of its own. On true the route's GIDs are copied to localGID and
 * remoteGID, 16 bytes each, where they are not NULL. Any thread may call
 * this; it never waits. The link may retire at any moment afterwards. */
bool RotorFSLinkProved(const char *peerFingerprint, const char *device,
    uint8_t *localGID, uint8_t *remoteGID);

/* RotorFSRelayCreate, for the relay of the connection on which a folder's
 * extension sends its attaching hello. Everything RotorFSRelayCreate says
 * holds, but for the hello, whose rule is the one below; failure, which a
 * NULL attachment is too, consumes nothing. The relay
 * takes a reference of its own to the attachment, so RotorFSLinkDetach may
 * come before or after RotorFSRelayDestroy.
 *
 * Its upload holds the extension's hello until it has all of it, the size
 * of TLShareHelloWire, and passes it on, with what follows, only if it is
 * the attachment's own: one with TLShareFlagAttach, with neither
 * TLShareFlagLink nor TLShareFlagAccessQuery, whose clientGID, serverGID and
 * linkID are the two GIDs and the ID of the attachment's link. Any other
 * hello stops the relay, as cancel does, with nothing passed to the remote,
 * and both pumps return. So the ESTALE a bind then answers (RotorFSLinkBind)
 * is the server's word about that link, and about none the extension chose.
 *
 * Beyond the hello the relay moves the same bytes, none changed and none
 * held back. Its download copies its first bytes as they pass, the size of
 * TLShareConfigWire:
 * the server's answer to the extension's hello. Once the last of them is
 * written to the local socket it binds the attachment, as RotorFSLinkBind
 * does, on the download's thread, and it writes the byte behind the config
 * only when the bind has returned 0. So the extension reads nothing the
 * server sent after its config, its Accepted first, before the folder's
 * channel is open on the link and the region reads TLRegionStateAttached; it
 * may read the config itself sooner. A bind that fails ends the download as
 * a failed write does: the pump returns with the config passed on and
 * nothing behind it.
 *
 * Its upload wakes the link's thread, as RotorFSLinkWake does, for each read
 * of the local socket that brought bytes, before it writes them to the
 * remote: the extension's doorbell passes there. */
RotorFSRelay *RotorFSRelayCreateBound(int fd, void *retainedRemote,
    const RotorFSRelayIO *, const RotorFSLinkFolder *);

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
