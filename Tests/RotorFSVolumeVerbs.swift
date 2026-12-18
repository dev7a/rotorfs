import Darwin
import Foundation
import RotorFSCore
import RotorFSTestVerbs
import Synchronization

// Made-up verbs for the queue pairs of the links this executable's readers'
// lanes run over, and the transfers over them, which the volume scenarios
// run over. This executable defines librdma's device and resource calls and
// its queue-pair transitions, so the static linker binds the Rust core's
// calls to them and no test reaches a device. Rust posts and polls a queue
// pair through its context's own ops, as the SDK's inline calls do, so the
// functions below see each work request and each poll.
//
// No reader opens a device. A lane's queue pair is the one of the Agent's
// link to the lane's peer over its route, and the Agent's part of this
// executable makes it (RotorFSVolumeBroker.swift, The Agent's links): the
// thread that makes a link arms a made-up device of the route's name and
// GIDs just before the core reads the device list for the link's endpoint,
// and that device answers the list. A device list read on a thread with no
// armed device holds the devices a case offered (offerDevices): the link's
// maker selects one of them by its device name and route. Either way the
// core connects the queue pair toward the server and proves the route, and
// every device answers the proof's frame after checking it against the
// route. The link's thread then runs every lane on the link over the
// device's transfers, one channel each. The core reaches a device's objects
// only through the Rust owner its link holds, and retiring that owner calls
// the destructors below.

let payloadBytes = Int(TLSharePayloadBytes)
let stripeBytes = Int(TLShareReadStripeBytes)
let batchMaximum = Int(TLShareReadBatchMaximum)
/// A cell: every message on a lane's queue pair, its header and the most
/// payload it carries, and the slab slot it lives in.
let cellBytes = Int(TLShareCellBytes)
let cellHeaderBytes = Int(TLShareCellHeaderBytes)
let cellPayloadBytes = Int(TLShareCellPayloadBytes)
let cellSlotBytes = Int(TLShareCellSlotBytes)
/// The receives a lane's end keeps posted, and the SENDs it keeps in flight
/// at most.
let receiveDepth = Int(TLShareCellReceiveDepth)
let sendDepth = Int(TLShareCellSendDepth)
/// The cells of one part of a read at most: a megabyte of a READ, or one
/// batch entry.
let partCells = payloadBytes / cellPayloadBytes
/// The parts of one group, which the server prepares and sends together: at
/// most 48 cells.
let groupParts = Int(TLShareDepth)
/// The cells of a WRITE's window (12 MiB, 192 cells), and of a READ's window
/// (24 MiB, 384 cells), which ends in the client's ACK.
let windowCells = groupParts * Int(TLShareAckEveryBatches) * partCells
let readWindowCells = groupParts * Int(TLRangeAckEveryBatches) * partCells
/// A batch's successor leaves once at most this much of the batch's payload
/// is still to land.
let successorLeadBytes = 3 * payloadBytes
/// The banks of a reader's cache: the Rust core's
/// TLRemoteReaderCacheBankCount, which CoreRust/src/cache_tests.rs holds this
/// line to.
let cacheBankCount = 48

/// The GIDs a fixture's RDMA route joins.
let clientGID = Data(repeating: 0x11, count: Int(TLShareGIDBytes))
let serverGID = Data(repeating: 0x22, count: Int(TLShareGIDBytes))
func gid(_ byte: UInt8) -> Data { Data(repeating: byte, count: Int(TLShareGIDBytes)) }

/// The nonce this executable's share servers challenge a route with.
let proofNonce = [UInt8](repeating: 0x63, count: Int(TLShareRDMAProofNonceBytes))

/// Checks a route proof record against the whole record a server expects,
/// rather than with the client's own validator.
func checkProof(
    _ proof: UnsafeRawPointer, role: Int, nonce: [UInt8], client: some Collection<UInt8>,
    server: some Collection<UInt8>, file: StaticString = #fileID, line: UInt = #line
) {
    var expected = TLShareRDMAProofWire()
    expected.magic = wire32(TLShareRDMAProofMagic)
    expected.version = wire32(TLShareRDMAProofVersion)
    expected.role = wire32(role)
    fill(&expected.nonce, with: nonce)
    fill(&expected.clientGID, with: client)
    fill(&expected.serverGID, with: server)
    check(
        memcmp(proof, [expected], MemoryLayout<TLShareRDMAProofWire>.size) == 0,
        "the route proof record", file: file, line: line)
}

/// One work completion.
func completion(
    _ status: ibv_wc_status, _ opcode: ibv_wc_opcode, _ identifier: UInt64, bytes: UInt32 = 0
) -> ibv_wc {
    var wc = ibv_wc()
    wc.status = status
    wc.opcode = opcode
    wc.wr_id = identifier
    wc.byte_len = bytes
    return wc
}

// MARK: - Cells

/// The cells `length` bytes of one range take: a full payload each, and the
/// last one the rest.
func cellCount(_ length: Int) -> Int { (length + cellPayloadBytes - 1) / cellPayloadBytes }

/// Whether the payload rule draws cell `sequence` of request `request`, a
/// payload of `length` bytes, for a check: every payload under a full cell,
/// and about one in TLShareDataCheckEvery of the full ones, by the hash
/// CoreRust/src/frame.rs draws them with. A sender flags the payloads the
/// rule draws, and a receiver requires the flag there.
func payloadCheckDrawn(request: UInt64, sequence: UInt64, length: Int) -> Bool {
    if length < Int(TLShareDataSmallPayloadBytes) { return true }
    var hash = request &* 0x9e37_79b9_7f4a_7c15 &+ sequence
    hash = (hash ^ (hash >> 30)) &* 0xbf58_476d_1ce4_e5b9
    hash = (hash ^ (hash >> 27)) &* 0x94d0_49bb_1331_11eb
    return (hash ^ (hash >> 31)) % UInt64(TLShareDataCheckEvery) == 0
}

/// A cell header's checksum: zlib's CRC-32 of the bytes before it.
func cellChecksum(_ header: TLShareCellHeader) -> UInt32 {
    withUnsafeBytes(of: header) {
        checksum(
            UnsafeRawBufferPointer(
                rebasing: $0[..<MemoryLayout<TLShareCellHeader>.offset(of: \.checksum)!]))
    }
}

/// A cell's worth of zeros, which a cell's padding is compared with.
private let zeroPayload = [UInt8](repeating: 0, count: cellPayloadBytes)

/// A cell the client sent, checked as the server's codec checks one
/// (CoreRust/src/cell.rs) before the link hands it to its channel's lane:
/// its magic, version and header checksum, a channel, its kind's rules,
/// where every field a kind does not use is zero, the payload check the rule
/// draws and that check's sum, and zero padding after the payload.
struct ClientCell {
    /// The header as it crossed, in wire order.
    let header: TLShareCellHeader
    let payload: UnsafeRawBufferPointer

    var kind: UInt32 { host32(header.kind) }
    var channel: UInt32 { host32(header.channel) }
    var request: UInt64 { host64(header.requestID) }
    var sequence: UInt64 { host64(header.sequence) }
    var status: UInt32 { host32(header.status) }
    var linkSequence: UInt32 { host32(header.linkSequence) }

    init(_ cell: UnsafeRawPointer) {
        header = cell.loadUnaligned(as: TLShareCellHeader.self)
        check(
            host32(header.magic) == UInt32(TLShareCellMagic)
                && host32(header.version) == UInt32(TLShareProtocolVersion)
                && host32(header.checksum) == cellChecksum(header),
            "a cell's magic, version and header checksum")
        check(header.channel != 0, "a cell names a channel")
        let bytes = Int(host32(header.payloadBytes))
        check(bytes <= cellPayloadBytes, "a cell's payload fits it")
        payload = UnsafeRawBufferPointer(start: cell + cellHeaderBytes, count: bytes)
        let flags = host32(header.flags)
        let checked = flags & UInt32(TLShareCellPayloadChecked) != 0
        let request = host64(header.requestID)
        let sequence = host64(header.sequence)
        // An empty payload has no check, any other has the one the rule
        // draws, and an unchecked one carries no sum. Only the server says
        // Refused.
        check(
            flags & ~UInt32(TLShareCellPayloadChecked) == 0 && (bytes != 0 || !checked)
                && (checked
                    || !(bytes != 0
                        && payloadCheckDrawn(request: request, sequence: sequence, length: bytes)))
                && (checked || header.payloadChecksum == 0),
            "a cell's flags and the payload check the rule draws")
        check(
            !checked || checksum(payload) == host32(header.payloadChecksum),
            "a cell's payload checksum")
        switch host32(header.kind) {
        case TLShareCellKindRequest.rawValue:
            check(
                header.sequence == 0 && header.offset == 0 && header.status == 0
                    && bytes == MemoryLayout<TLShareCellRequest>.size,
                "a REQUEST carries one request record and nothing else")
        case TLShareCellKindData.rawValue:
            check(header.status == 0 && bytes >= 1, "a DATA cell carries payload and no status")
        case TLShareCellKindAck.rawValue:
            check(
                header.offset == 0 && bytes == 0
                    && (header.status == 0 || host32(header.status) == UInt32(EBADMSG)),
                "an ACK carries the next cell and status 0 or EBADMSG")
        case TLShareCellKindCancel.rawValue:
            check(
                header.sequence == 0 && header.offset == 0 && header.status == 0 && bytes == 0,
                "a CANCEL is a header alone")
        default:
            fail("a client sends REQUEST, DATA, ACK and CANCEL cells")
        }
        let padded = zeroPayload.withUnsafeBytes {
            memcmp(cell + cellHeaderBytes + bytes, $0.baseAddress, cellPayloadBytes - bytes) == 0
        }
        check(padded, "a cell's padding is zero")
    }
}

/// A READ or BATCH as the server's checks read it: its ID, its request
/// record, held to its operation's rules, and a batch's entries.
struct ReadRecord: Sendable {
    let id: UInt64
    /// The record as it crossed, in wire order.
    let request: TLShareCellRequest
    let entries: [TLShareReadBatchEntryWire]

    var operation: UInt32 { host32(request.operation) }
    var batch: Bool { operation == TLShareCellOperationBatch.rawValue }
    var count: UInt64 { UInt64(entries.count) }

    init(id: UInt64, _ payload: UnsafeRawBufferPointer) {
        self.id = id
        request = payload.loadUnaligned(as: TLShareCellRequest.self)
        let entryBytes = MemoryLayout<TLShareReadBatchEntryWire>.size
        let named = Int(host32(request.count))
        var entries: [TLShareReadBatchEntryWire] = []
        var used = 0
        switch host32(request.operation) {
        case TLShareCellOperationBatch.rawValue:
            check(
                named >= 1 && named <= batchMaximum && request.handle == 0 && request.offset == 0
                    && request.length == 0, "a batch names 1 to 12 entries and nothing else")
            used = named
            withUnsafeBytes(of: request.entries) { raw in
                for index in 0..<named {
                    entries.append(
                        raw.loadUnaligned(
                            fromByteOffset: index * entryBytes, as: TLShareReadBatchEntryWire.self))
                }
            }
            for entry in entries {
                check(
                    entry.handle != 0 && host32(entry.length) > 0
                        && host32(entry.length) <= TLSharePayloadBytes && entry.reserved == 0
                        && host64(entry.offset) <= UInt64(Int64.max) - UInt64(host32(entry.length)),
                    "a batch entry's handle and range")
            }
        case TLShareCellOperationRead.rawValue:
            let length = host64(request.length)
            check(
                named == 0 && request.handle != 0 && length >= 1
                    && length <= UInt64(TLShareMaximumReadBytes)
                    && host64(request.offset) <= UInt64(Int64.max) - length,
                "a READ names a handle's range")
        default:
            // A read lane takes no WRITE: a session's writes travel on its
            // write lane.
            fail("a lane reads with READ or BATCH")
        }
        let unused = withUnsafeBytes(of: request.entries) { raw in
            raw[(used * entryBytes)...].allSatisfy { $0 == 0 }
        }
        check(unused, "every entry a record does not use is zero")
        self.entries = entries
    }

    /// The cells of the read's data.
    var cells: UInt64 {
        batch
            ? entries.reduce(0) { $0 + UInt64(cellCount(Int(host32($1.length)))) }
            : UInt64(cellCount(Int(host64(request.length))))
    }

    /// What DATA cell `sequence` carries: its part of the read, a megabyte of
    /// a READ or a batch's entry, whether it is that part's first cell, the
    /// handle and the offset of its first byte, and its payload's bytes. A
    /// batch's entries travel in order, each from a new cell, and the
    /// sequence counts cells across the batch.
    func cell(_ sequence: UInt64) -> (
        part: Int, first: Bool, handle: UInt64, offset: UInt64, bytes: Int
    ) {
        if !batch {
            let start = Int(sequence) * cellPayloadBytes
            let length = Int(host64(request.length))
            check(start < length, "a cell within the READ")
            return (
                Int(sequence) / partCells, Int(sequence) % partCells == 0, host64(request.handle),
                host64(request.offset) + UInt64(start), min(length - start, cellPayloadBytes)
            )
        }
        var ahead = Int(sequence)
        for (index, entry) in entries.enumerated() {
            let length = Int(host32(entry.length))
            let start = ahead * cellPayloadBytes
            if start < length {
                return (
                    index, ahead == 0, host64(entry.handle), host64(entry.offset) + UInt64(start),
                    min(length - start, cellPayloadBytes)
                )
            }
            ahead -= cellCount(length)
        }
        fail("a cell within the batch")
    }
}

/// A WRITE as a write lane's server holds it: its ID and handle, the file
/// ranges its table named, and the bytes its cells brought, the ranges'
/// back to back.
struct WriteRecord: Sendable {
    let id: UInt64
    let handle: UInt64
    var extents: [TLShareWriteExtentWire] = []
    var data: [UInt8]

    /// The end of the write's last range in the file.
    var reach: UInt64 {
        extents.map { host64($0.offset) + host64($0.length) }.max() ?? 0
    }
}

/// How a write lane's server ends a write: its FINAL's response record, and
/// whether it refused the write.
struct WriteEnd: Sendable {
    var response: TLShareResponseWire
    var refused = false

    /// The server committed all of `write`, at generation `generation`, and
    /// the file is `size` bytes long.
    static func committed(_ write: WriteRecord, size: UInt64, generation: UInt64) -> WriteEnd {
        var response = TLShareResponseWire()
        response.magic = wire32(TLShareResponseMagic)
        response.version = wire32(TLShareProtocolVersion)
        response.itemType = wire32(TLShareItemTypeFile)
        response.requestID = write.id.bigEndian
        response.handle = write.handle.bigEndian
        response.generation = generation.bigEndian
        response.bytesTransferred = UInt64(write.data.count).bigEndian
        response.size = size.bigEndian
        response.allocatedSize = ((size + 4095) / 4096 * 4096).bigEndian
        return WriteEnd(response: response)
    }
}

/// A WRITE a write lane has open: the cells it sent and the end of the
/// window it is in.
private struct WriteFlight {
    var record: WriteRecord
    let count: Int
    let cells: UInt64
    var sent: UInt64 = 0
    var window: UInt64
}

/// A cell a write lane's server has still to send: a window's ACK, which
/// asks for the cells from `next`, or the write's FINAL.
private enum WriteAnswer {
    case ack(request: UInt64, next: UInt64)
    case final(WriteRecord)
}

// MARK: - A link's transfers

/// One receive a link's client posted: its work request ID, its slot and the
/// length it was posted at.
private struct PostedReceive {
    var id: UInt64
    var slot: UnsafeMutableRawPointer
    var length: UInt32
}

/// One read the server has open.
private struct Transaction {
    let record: ReadRecord
    /// The cells of the pass the server sends: a READ's window, or a batch
    /// from its first entry or a retry's.
    var pass: Range<UInt64>
    /// The next cell of the pass to land: every cell before it has.
    var landed: UInt64
    var retries = 0
}

/// One cell the server has still to send on a lane: a DATA cell of its
/// request, with its sequence and the group it was prepared in, or the FINAL
/// that answers a request the client gave up.
private struct Outgoing {
    var request: UInt64
    var sequence: UInt64
    var group: UInt64
    var final = false
}

// The transfers of one lane: the server's end of a channel on a link over
// fixed-length cells, against the production Rust client, which is the
// Agent's part of the lane (CoreRust/src/cells/agent_client.rs) on the link's
// queue pair, hosted in this process. The server takes REQUEST, ACK and
// CANCEL cells and holds each to the read it belongs to; it answers a READ in
// windows and a BATCH in one pass, the batch's successor behind the batch in
// flight, with DATA cells flagged for a payload check where the rule draws
// one, and a CANCEL with one FINAL. A retry ACK sends a pass again from the
// cell it names, behind whatever is already on its way. Nothing about a
// transfer crosses the control socket but doorbells. No case here is refused
// a read, and a read lane takes no WRITE: a session that writes over RDMA has
// a write lane.
//
// A write lane is another channel of its session on the link, which the
// server opens for the write lane's hello. It takes a WRITE and its DATA
// cells, cell 0 the table of ranges, in windows: it answers each window with
// an ACK and the last with the write's FINAL, which carries the response
// record. A case can keep a FINAL back, and the link's thread then goes on
// with every other lane's cells. A write lane serves no read and consults no
// reader.
//
// The server sends a read as its production counterpart prepares it: in
// groups of up to three parts, a megabyte of a READ or one batch entry each,
// at most 48 cells. A group's cells land together, at one poll while the
// client has the receives. Each group first meets its reader's gate, where a
// case holds the lane's DMA, or fails it: the lane then sends a cell its read
// does not expect, which fails that lane and no other (deliverFault). The client is the link's
// thread, which polls for as long as its link is warm and never waits in a
// poll: a poll returns nothing for a held group, and a later one lands it
// once the gate lets it. A poll by a client that posted a receive or a SEND
// since its last one may precede a cell the client has still to send, so a
// held group has arrived at its gate only at a poll that follows one with
// nothing posted between them. The file oracle fills a cell only as it
// lands.
//
// A lane's reader is the fixture's reader whose lane this is, once the
// fixture bound it (bind): the transfers ask it for each cell's bytes and
// tell it of each REQUEST, group and ACK. A lane with no reader serves no
// read. A lane whose reader is gone, or whose control channel ended, is
// closed: the server drops what it had to send, and the cells the client
// still sends for it, as a share server drops the cells of a channel it
// closed.
//
// The lane's state belongs to the link's thread, which alone posts on the
// queue pair and polls it. What a case sets or reads from its own thread is
// atomic.
final class LaneVerbs: @unchecked Sendable {
    /// The number the server drew for the lane's channel, which every cell
    /// of the lane carries.
    let channel: UInt32
    /// The lane is a session's write lane: it takes WRITEs and no read.
    let writer: Bool
    /// The write in flight, and the cells the server owes it.
    private var writing: WriteFlight?
    private var answers: [WriteAnswer] = []
    private let taken = Atomic<Int>(0)
    private var generation: UInt64 = 1
    /// How the server ends a write. With none it commits the write whole
    /// and reports the file as long as the write reaches.
    @Guarded var endWrite: (@Sendable (WriteRecord) -> WriteEnd)? = nil
    /// The next FINAL is kept back: `finalDue` is signalled once a poll
    /// finds it due, and it lands after `finalReleased` is.
    let holdFinal = Atomic<Bool>(false)
    private var finalHeld = false
    @Guarded var finalDue: DispatchSemaphore? = nil
    @Guarded var finalReleased: DispatchSemaphore? = nil
    private weak var reader: StripeReader?
    private let bound = Atomic<Bool>(false)
    private let closed = Atomic<Bool>(false)
    private var lastRequest: UInt64 = 0
    /// The reads in flight, oldest first: one, or a batch and its successor.
    private var transactions: [Transaction] = []
    /// The cells to send, in the order they go.
    fileprivate var outbox: [Outgoing] = []
    /// The groups prepared so far, and the one its reader's gate let through.
    private var groups: UInt64 = 0
    private var admittedGroup: UInt64 = 0
    /// The group at the head of the outbox met its reader's gate and has
    /// not landed, and what takes it from the gate when it never will.
    private var atGate = false
    private var leaveGate: (@Sendable () -> Void)?
    /// A successor's ACK that came ahead of the end of the batch it follows.
    private var heldAck: ClientCell?
    /// The pass whose last cell landed at the last poll, a batch's or a
    /// READ's, until its reader was told.
    private var endedPass: Bool?
    private let priming = Atomic<Bool>(false)
    private let deliveryLimit = Atomic<Int>(0)
    private let sendFailure = Atomic<Int32>(0)
    private let failedSendHold = Mutex<(@Sendable () -> Void)?>(nil)
    private let controls = Atomic<Int>(0)
    private let working = Atomic<Bool>(false)

    fileprivate init(channel: UInt32, writer: Bool) {
        self.channel = channel
        self.writer = writer
    }

    /// The WRITEs this write lane has taken.
    var writesTaken: Int { taken.load(ordering: .sequentiallyConsistent) }

    /// The server answers with zeros and consults neither its reader's gate
    /// nor its checks: read-ahead priming.
    var prime: Bool {
        get { priming.load(ordering: .sequentiallyConsistent) }
        set { priming.store(newValue, ordering: .sequentiallyConsistent) }
    }
    /// The most cells of the lane one poll lands; 0 for a whole group.
    var receiveDeliveryLimit: Int {
        get { deliveryLimit.load(ordering: .sequentiallyConsistent) }
        set { deliveryLimit.store(newValue, ordering: .sequentiallyConsistent) }
    }
    /// The post of the lane's next cell fails with this errno.
    var failSend: Int32 {
        get { sendFailure.load(ordering: .sequentiallyConsistent) }
        set { sendFailure.store(newValue, ordering: .sequentiallyConsistent) }
    }
    /// Runs on the link's thread ahead of the post that `failSend` fails,
    /// which fails once it returns.
    var beforeFailedSend: (@Sendable () -> Void)? {
        get { failedSendHold.withLock { $0 } }
        set { failedSendHold.withLock { $0 = newValue } }
    }
    /// The REQUEST and ACK cells this lane has taken.
    var controlCells: Int { controls.load(ordering: .sequentiallyConsistent) }
    /// No read is open and nothing is on its way.
    var idle: Bool { !working.load(ordering: .sequentiallyConsistent) }

    /// Makes `reader` the lane's reader, before the reader's first request.
    func bind(_ reader: StripeReader) {
        self.reader = reader
        bound.store(true, ordering: .sequentiallyConsistent)
    }

    /// Closes the lane, as the server closes a channel whose session ended.
    /// The link's thread drops what the lane had to send at its next post or
    /// poll.
    func close() { closed.store(true, ordering: .sequentiallyConsistent) }

    /// The lane's reader for a call the server makes of it, or nil for a
    /// lane that is closed or whose reader is gone, which closes it. A lane
    /// no reader was bound to serves no read.
    private func serving() -> StripeReader? {
        if closed.load(ordering: .sequentiallyConsistent) { return nil }
        check(bound.load(ordering: .sequentiallyConsistent), "a lane with no reader serves no read")
        guard let reader else {
            close()
            return nil
        }
        return reader
    }

    /// Drops what a closed lane had to send. A group that met its gate
    /// leaves it: its DMA is no longer in flight.
    private func settleClosed() -> Bool {
        guard closed.load(ordering: .sequentiallyConsistent) else { return false }
        if atGate {
            atGate = false
            leaveGate?()
        }
        transactions.removeAll()
        outbox.removeAll()
        heldAck = nil
        writing = nil
        answers.removeAll()
        finalHeld = false
        working.store(false, ordering: .sequentiallyConsistent)
        return true
    }

    private func noteWork() {
        working.store(
            !(transactions.isEmpty && outbox.isEmpty && writing == nil && answers.isEmpty),
            ordering: .sequentiallyConsistent)
    }

    /// One cell the client sent on a write lane: a WRITE's REQUEST, or the
    /// next DATA cell of the write in flight, held to the write's place for
    /// it. A window whose last cell is in owes its answer.
    private func takeWrite(_ cell: ClientCell) {
        switch cell.kind {
        case TLShareCellKindRequest.rawValue:
            check(cell.request > lastRequest, "request IDs ascend")
            lastRequest = cell.request
            let request = cell.payload.loadUnaligned(as: TLShareCellRequest.self)
            let count = Int(host32(request.count))
            let length = host64(request.length)
            let unused = withUnsafeBytes(of: request.entries) { $0.allSatisfy { $0 == 0 } }
            check(
                host32(request.operation) == TLShareCellOperationWrite.rawValue
                    && request.handle != 0 && request.offset == 0 && unused
                    && count >= 1 && count <= Int(TLShareMaximumWriteExtents)
                    && length >= 1 && length <= UInt64(TLShareMaximumWriteBytes),
                "a write lane takes a WRITE of a handle's ranges")
            check(writing == nil, "one write at a time")
            let cells = UInt64(1 + cellCount(Int(length)))
            writing = WriteFlight(
                record: WriteRecord(
                    id: cell.request, handle: host64(request.handle),
                    data: [UInt8](repeating: 0, count: Int(length))),
                count: count, cells: cells,
                // The first window carries the table too.
                window: min(cells, UInt64(1 + windowCells)))
            taken.add(1, ordering: .sequentiallyConsistent)
            controls.add(1, ordering: .sequentiallyConsistent)
        case TLShareCellKindData.rawValue:
            guard var flight = writing else { fail("a DATA cell of a write in flight") }
            check(
                cell.request == flight.record.id && cell.sequence == flight.sent
                    && flight.sent < flight.window,
                "a write's cells in order, none past its window before the answer")
            let offset = Int(host64(cell.header.offset))
            let extent = MemoryLayout<TLShareWriteExtentWire>.size
            if cell.sequence == 0 {
                check(
                    offset == 0 && cell.payload.count == flight.count * extent,
                    "a write's table is its first cell")
                for index in 0..<flight.count {
                    flight.record.extents.append(
                        cell.payload.loadUnaligned(
                            fromByteOffset: index * extent, as: TLShareWriteExtentWire.self))
                }
                let named = flight.record.extents.reduce(0) { $0 + host64($1.length) }
                check(named == UInt64(flight.record.data.count), "the table names the data")
            } else {
                let at = Int(cell.sequence - 1) * cellPayloadBytes
                check(
                    offset == at
                        && cell.payload.count == min(cellPayloadBytes, flight.record.data.count - at),
                    "a write cell's place in the data")
                flight.record.data.replaceSubrange(at..<at + cell.payload.count, with: cell.payload)
            }
            flight.sent += 1
            if flight.sent < flight.window {
                writing = flight
            } else if flight.sent < flight.cells {
                flight.window = min(flight.window + UInt64(windowCells), flight.cells)
                answers.append(.ack(request: flight.record.id, next: flight.sent))
                writing = flight
            } else {
                answers.append(.final(flight.record))
                writing = nil
            }
        default: fail("a write lane takes a WRITE and its DATA cells")
        }
    }

    /// Writes a write lane's next answer into `slot`, a posted receive's, as
    /// cell `linkSequence` of the server's link: a window's ACK, a header
    /// alone, or the write's FINAL with its response record.
    private func landAnswer(
        _ answer: WriteAnswer, in slot: UnsafeMutableRawPointer, linkSequence: UInt32
    ) {
        memset(slot + cellHeaderBytes, 0, cellPayloadBytes)
        var header: TLShareCellHeader
        switch answer {
        case .ack(let request, let next):
            header = self.header(TLShareCellKindAck, request: request)
            header.sequence = next.bigEndian
        case .final(let write):
            generation += 1
            let end =
                endWrite?(write)
                ?? .committed(write, size: write.reach, generation: generation)
            let bytes = MemoryLayout<TLShareResponseWire>.size
            withUnsafeBytes(of: end.response) {
                (slot + cellHeaderBytes).copyMemory(from: $0.baseAddress!, byteCount: bytes)
            }
            header = self.header(TLShareCellKindFinal, request: write.id)
            header.status = end.response.status
            header.payloadBytes = wire32(bytes)
            header.flags = wire32(
                UInt32(TLShareCellPayloadChecked) | (end.refused ? UInt32(TLShareCellRefused) : 0))
            header.payloadChecksum = checksum(
                UnsafeRawBufferPointer(start: slot + cellHeaderBytes, count: bytes)
            ).bigEndian
        }
        header.linkSequence = linkSequence.bigEndian
        header.checksum = cellChecksum(header).bigEndian
        slot.storeBytes(of: header, as: TLShareCellHeader.self)
    }

    /// One cell the client sent on the lane: 0, or the errno its post fails
    /// with.
    fileprivate func take(_ cell: ClientCell) -> Int32 {
        if settleClosed() { return 0 }
        let failure = sendFailure.exchange(0, ordering: .sequentiallyConsistent)
        if failure != 0 {
            beforeFailedSend?()
            return failure
        }
        if writer {
            takeWrite(cell)
            noteWork()
            return 0
        }
        let error: Int32
        switch cell.kind {
        case TLShareCellKindRequest.rawValue: error = serveRequest(cell)
        case TLShareCellKindAck.rawValue: error = serveAck(cell)
        case TLShareCellKindCancel.rawValue:
            serveCancel(cell)
            noteWork()
            return 0
        default: fail("a read lane takes no WRITE: a session's writes travel on its write lane")
        }
        if error == 0 { controls.add(1, ordering: .sequentiallyConsistent) }
        noteWork()
        return error
    }

    /// A READ, which travels alone, or a BATCH: on an idle lane, or behind
    /// the one batch in flight, as its successor.
    private func serveRequest(_ cell: ClientCell) -> Int32 {
        check(cell.request > lastRequest, "request IDs ascend")
        lastRequest = cell.request
        let record = ReadRecord(id: cell.request, cell.payload)
        if let ahead = transactions.first {
            // In protocol 34, either a batch follows a batch in flight (within
            // successorLeadBytes) or a stream READ follows a stream READ in
            // flight (within 4 banks of its end).
            check(
                transactions.count == 1 && ahead.record.batch == record.batch,
                "only a same-kind read follows a read in flight")
            if ahead.record.batch {
                var end: UInt64 = 0
                var unlanded = 0
                for entry in ahead.record.entries {
                    end += UInt64(cellCount(Int(host32(entry.length))))
                    if end > ahead.landed { unlanded += Int(host32(entry.length)) }
                }
                check(
                    ahead.landed > ahead.pass.lowerBound && unlanded <= successorLeadBytes,
                    "a batch successor leaves within its lead of the batch in flight")
            } else {
                check(
                    ahead.landed > ahead.pass.lowerBound
                        && ahead.record.cells - ahead.landed <= UInt64(4 * groupParts * partCells),
                    "a stream read successor leaves within four banks of the read in flight")
            }
        }
        if !prime {
            guard let reader = serving() else { return 0 }
            if !reader.willSendRequest(behind: !transactions.isEmpty) { return EIO }
            reader.observeReadRequest(record)
        }
        transactions.append(Transaction(record: record, pass: 0..<0, landed: 0))
        queuePass(transactions.count - 1, from: 0)
        return 0
    }

    /// Queues the pass of the read at `index` that starts at cell `first`: a
    /// READ's window or the rest of a batch, in groups of up to three parts
    /// from its first one.
    private func queuePass(_ index: Int, from first: UInt64) {
        let record = transactions[index].record
        let end = record.batch ? record.cells : min(first + UInt64(readWindowCells), record.cells)
        transactions[index].pass = first..<end
        transactions[index].landed = first
        let firstPart = record.cell(first).part
        var group = -1
        for sequence in first..<end {
            let next = (record.cell(sequence).part - firstPart) / groupParts
            if next != group {
                group = next
                groups += 1
            }
            outbox.append(Outgoing(request: record.id, sequence: sequence, group: groups))
        }
    }

    /// A read's ACK, once every cell of its pass has landed. The Agent's
    /// part answers each of a lane's two batches as its own pass ends, so a
    /// successor's ACK can come ahead of the last ACK of the batch it
    /// follows, whose pass a retry sent again behind the successor's cells:
    /// it waits for that batch's end, as it does at a share server.
    private func serveAck(_ cell: ClientCell) -> Int32 {
        guard let index = transactions.firstIndex(where: { $0.record.id == cell.request }) else {
            fail("an ACK names a read in flight")
        }
        check(
            transactions[index].landed == transactions[index].pass.upperBound,
            "an ACK once its pass has landed")
        if index != 0 {
            check(index == 1 && heldAck == nil, "one ACK of a successor waits for its batch")
            heldAck = cell
            return 0
        }
        let error = answerAck(cell)
        guard error == 0, let held = heldAck, transactions.first?.record.id == held.request else {
            return error
        }
        heldAck = nil
        return answerAck(held)
    }

    /// The ACK of the lane's oldest read: a success at the pass's end, which
    /// asks for a READ's next window or closes the read, or a retry from a
    /// bank's or an entry's first cell in the pass.
    private func answerAck(_ cell: ClientCell) -> Int32 {
        let index = 0
        let record = transactions[index].record
        let pass = transactions[index].pass
        if !prime {
            // The REQUEST of the batch's successor came ahead of this ACK.
            guard let reader = serving() else { return 0 }
            if !reader.sendReadAcknowledgement(
                cell.header, of: record, following: transactions.count == 2)
            {
                return EIO
            }
        }
        if cell.status == 0 {
            check(cell.sequence == pass.upperBound, "a success ACK names its pass's end")
            if pass.upperBound == record.cells {
                transactions.remove(at: index)
            } else {
                transactions[index].retries = 0
                queuePass(index, from: pass.upperBound)
            }
        } else {
            check(
                pass.contains(cell.sequence) && record.cell(cell.sequence).first
                    && (record.batch || Int(cell.sequence) % (groupParts * partCells) == 0),
                "a retry ACK names a bank's or an entry's first cell in its pass")
            check(
                transactions[index].retries < Int(TLShareMaximumRetries),
                "a retry the server still takes")
            transactions[index].retries += 1
            // The pass goes again behind the cells already on their way, a
            // successor's among them.
            queuePass(index, from: cell.sequence)
        }
        return 0
    }

    /// A request the client gave up. For one the server still has open, it
    /// drops the request's cells that wait and answers with one FINAL, whose
    /// status is ECANCELED. One that ended already crossed its own end, and
    /// is answered with nothing.
    private func serveCancel(_ cell: ClientCell) {
        check(cell.request <= lastRequest, "a CANCEL names a request the lane carried")
        guard let index = transactions.firstIndex(where: { $0.record.id == cell.request }) else {
            return
        }
        if atGate, outbox.first?.request == cell.request {
            atGate = false
            leaveGate?()
        }
        transactions.remove(at: index)
        outbox.removeAll { $0.request == cell.request }
        if heldAck?.request == cell.request { heldAck = nil }
        // A FINAL is a control cell, which goes ahead of the DATA cells.
        outbox.insert(Outgoing(request: cell.request, sequence: 0, group: 0, final: true), at: 0)
    }

    /// A cell's header for this lane, before its seal.
    private func header(_ kind: TLShareCellKind, request: UInt64) -> TLShareCellHeader {
        var header = TLShareCellHeader()
        header.magic = wire32(TLShareCellMagic)
        header.version = wire32(TLShareProtocolVersion)
        header.kind = kind.rawValue.bigEndian
        header.channel = channel.bigEndian
        header.requestID = request.bigEndian
        return header
    }

    /// Writes cell `next` into `slot`, a posted receive's, as cell
    /// `linkSequence` of the server's link: a DATA cell's payload from its
    /// reader's oracle, zero padding, and the sealed header; or a FINAL, a
    /// header alone.
    private func land(
        _ next: Outgoing, in slot: UnsafeMutableRawPointer, linkSequence: UInt32,
        reader: StripeReader?
    ) {
        if next.final {
            memset(slot + cellHeaderBytes, 0, cellPayloadBytes)
            var header = header(TLShareCellKindFinal, request: next.request)
            header.status = wire32(ECANCELED)
            header.linkSequence = linkSequence.bigEndian
            header.checksum = cellChecksum(header).bigEndian
            slot.storeBytes(of: header, as: TLShareCellHeader.self)
            return
        }
        guard let index = transactions.firstIndex(where: { $0.record.id == next.request }) else {
            fail("a cell of a read in flight")
        }
        let record = transactions[index].record
        let place = record.cell(next.sequence)
        let payload = UnsafeMutableRawBufferPointer(
            start: slot + cellHeaderBytes, count: place.bytes)
        var spoiled = false
        if let reader {
            reader.fill(handle: place.handle, offset: place.offset, into: payload)
            spoiled = record.batch && place.first && reader.spoilsEntry(place.part)
        } else {
            payload.initializeMemory(as: UInt8.self, repeating: 0)
        }
        memset(slot + cellHeaderBytes + place.bytes, 0, cellPayloadBytes - place.bytes)
        var header = header(TLShareCellKindData, request: next.request)
        header.sequence = next.sequence.bigEndian
        header.offset = place.offset.bigEndian
        header.payloadBytes = wire32(place.bytes)
        if payloadCheckDrawn(request: next.request, sequence: next.sequence, length: place.bytes) {
            header.flags = wire32(TLShareCellPayloadChecked)
            header.payloadChecksum = checksum(UnsafeRawBufferPointer(payload)).bigEndian
        }
        header.linkSequence = linkSequence.bigEndian
        header.checksum = cellChecksum(header).bigEndian
        slot.storeBytes(of: header, as: TLShareCellHeader.self)
        // Damage after the checksums: the payload's no longer holds.
        if spoiled {
            check(header.flags != 0, "a spoiled cell's payload is checked")
            payload[place.bytes / 2] ^= 1
        }
        transactions[index].landed = next.sequence + 1
    }

    /// What a poll may do for the lane's next cell.
    fileprivate enum Turn {
        /// Nothing waits, or the cell's group is held at its gate.
        case nothing
        /// The cell lands.
        case cell
        /// The group's transfer fails, for this lane alone.
        case failed
    }

    /// Whether the lane's next cell may land at this poll, which has landed
    /// `landed` of the lane's cells and `others` of other lanes'. A group
    /// lands at one poll, once its reader's gate lets it, and a group meets
    /// its gate only at a poll that has landed nothing yet. `waiting`: the
    /// client posted nothing since its last poll.
    fileprivate func turn(landed: Int, others: Int, waiting: Bool) -> Turn {
        if settleClosed() { return .nothing }
        if writer {
            guard let answer = answers.first else { return .nothing }
            if case .final = answer {
                if holdFinal.exchange(false, ordering: .sequentiallyConsistent) {
                    finalHeld = true
                    finalDue?.signal()
                }
                if finalHeld {
                    guard finalReleased!.wait(timeout: .now()) == .success else { return .nothing }
                    finalHeld = false
                }
            }
            return .cell
        }
        guard let next = outbox.first else { return .nothing }
        let limit = receiveDeliveryLimit
        if limit != 0 && landed == limit { return .nothing }
        if next.final || next.group == admittedGroup { return .cell }
        // One group lands at a poll.
        if landed != 0 || others != 0 { return .nothing }
        if !prime {
            guard let reader = serving() else { return .nothing }
            if !atGate {
                guard reader.groupArrives(wait: waiting) else { return .nothing }
                atGate = true
                leaveGate = reader.groupAbandonment()
            }
            guard reader.groupMayLand() else { return .nothing }
            atGate = false
            let batch = transactions.contains { $0.record.id == next.request && $0.record.batch }
            if !reader.completeGroup(batch: batch) { return .failed }
        }
        admittedGroup = next.group
        return .cell
    }

    /// Lands the lane's next cell in `slot` as cell `linkSequence` of the
    /// link: whether it was the last cell of its read's pass.
    fileprivate func deliver(into slot: UnsafeMutableRawPointer, linkSequence: UInt32) -> Bool {
        if writer {
            landAnswer(answers.removeFirst(), in: slot, linkSequence: linkSequence)
            noteWork()
            return false
        }
        let next = outbox.removeFirst()
        land(next, in: slot, linkSequence: linkSequence, reader: prime ? nil : reader)
        noteWork()
        guard !next.final, !prime,
            let read = transactions.first(where: { $0.record.id == next.request }),
            read.landed == read.pass.upperBound
        else { return false }
        endedPass = read.record.batch
        return true
    }

    /// Fails the lane's transfer, and the lane alone: in place of the next
    /// cell of the read at the head of the lane, `slot` takes a DATA cell of
    /// that read past its pass, sealed as cell `linkSequence` of the link.
    /// The cell is a whole one of the link's, so the link goes on, and it
    /// is not the cell the read expects next, so the Agent's part closes
    /// the lane's channel, and the lane's reader finds its read failed, with
    /// no link lost. The server serves the lane no more.
    fileprivate func deliverFault(into slot: UnsafeMutableRawPointer, linkSequence: UInt32) {
        guard let next = outbox.first,
            let read = transactions.first(where: { $0.record.id == next.request })
        else { fail("a failed group is a read's") }
        let sequence = read.pass.upperBound + 1
        memset(slot + cellHeaderBytes, 0, cellPayloadBytes)
        var header = header(TLShareCellKindData, request: next.request)
        header.sequence = sequence.bigEndian
        header.payloadBytes = wire32(cellPayloadBytes)
        if payloadCheckDrawn(request: next.request, sequence: sequence, length: cellPayloadBytes) {
            header.flags = wire32(TLShareCellPayloadChecked)
            header.payloadChecksum = checksum(
                UnsafeRawBufferPointer(start: slot + cellHeaderBytes, count: cellPayloadBytes)
            ).bigEndian
        }
        header.linkSequence = linkSequence.bigEndian
        header.checksum = cellChecksum(header).bigEndian
        slot.storeBytes(of: header, as: TLShareCellHeader.self)
        close()
    }

    /// Tells the lane's reader that the pass whose last cell just landed is
    /// with the client, which has not answered it yet.
    fileprivate func passLanded() {
        guard let batch = endedPass else { return }
        endedPass = nil
        if !closed.load(ordering: .sequentiallyConsistent) { reader?.passLanded(batch: batch) }
    }
}

// The transfers behind a link's queue pair: the server's end of the link,
// whose lanes are its channels. Every SEND and every receive is one cell. A
// receive takes any cell, and one posted at another length fails with a
// local length error, and its queue pair with it, as the device fails it. A
// SEND completes once the peer has a receive for it, which this server always
// has. The server holds each cell the client sends to the cell header's
// rules and to the link's sequence, which counts every cell of the link from
// 1 whatever its channel, and hands it to the lane its channel names; a cell
// for a channel the server never opened is a failure. The cells it sends
// count the same way. At a poll each lane with cells to send lands what its
// own rules allow, the lanes in turn from the one after the last poll's
// first.
//
// The channel table is locked: a share server's thread opens a channel while
// the link's thread posts and polls.
final class LinkVerbs: @unchecked Sendable {
    let lkey: UInt32
    /// The registered slab, which the queue pair's owner allocates.
    fileprivate var slab: UnsafeMutableRawPointer?
    fileprivate var slabBytes = 0
    /// The extents the owner registered behind the slab, one for each
    /// mounted folder's channel, each a memory region of its own with a key
    /// of its own: its length and its region.
    private var extents: [(bytes: Int, region: UnsafeMutablePointer<ibv_mr>)] = []
    private let table = NSLock()
    private var lanes: [UInt32: LaneVerbs] = [:]
    private var order: [LaneVerbs] = []
    private var nextChannel: UInt32
    private var first = 0
    private var receives: [PostedReceive] = []
    /// The SENDs whose completions the client has not polled.
    private var completedSends: [UInt64] = []
    /// The link sequence of the last cell each way: the first is 1.
    private var linkReceived: UInt32 = 0
    private var linkSent: UInt32 = 0
    /// The client posted a receive or a SEND since its last receive poll.
    private var postedSincePoll = false
    /// A cell landed in a receive of another length: the queue pair ended.
    private var errored = false
    private let failing = Atomic<Bool>(false)
    /// The lanes a pass of whose read ended at the last poll, until the
    /// client's next receive.
    private var endedPasses: [LaneVerbs] = []

    /// The server's end of a link between the GIDs `client` and `server`.
    /// Each end draws every other channel number, the end with the lower GID
    /// the odd ones.
    init(lkey: UInt32, client: [UInt8], server: [UInt8]) {
        self.lkey = lkey
        nextChannel = server.lexicographicallyPrecedes(client) ? 1 : 2
    }

    deinit {
        for extent in extents { extent.region.deallocate() }
    }

    /// Every poll of the queue pair fails from here, as one in error does.
    func failPolls() { failing.store(true, ordering: .sequentiallyConsistent) }

    /// The bytes registered from the slab's start: the slab's and its
    /// extents'.
    private var registeredBytes: Int { extents.reduce(slabBytes) { $0 + $1.bytes } }

    /// Whether `start` is where the link's next extent starts: right behind
    /// what is registered.
    fileprivate func follows(_ start: UnsafeMutableRawPointer?) -> Bool {
        guard let slab, let start else { return false }
        return start == slab + registeredBytes
    }

    /// Registers the next extent, `bytes` behind what is registered: its
    /// memory region, with the next key.
    fileprivate func extend(_ bytes: Int) -> UnsafeMutablePointer<ibv_mr> {
        check(bytes > 0 && bytes % cellSlotBytes == 0, "an extent is whole slots")
        let region = UnsafeMutablePointer<ibv_mr>.allocate(capacity: 1)
        region.initialize(to: ibv_mr())
        region.pointee.lkey = lkey + UInt32(extents.count) + 1
        extents.append((bytes, region))
        return region
    }

    /// The key that registered the range a work request starts at: the
    /// slab's, or its extent's.
    private func key(at address: UInt64) -> UInt32? {
        guard let slab, UInt(address) >= UInt(bitPattern: slab) else { return nil }
        var at = Int(UInt(address) - UInt(bitPattern: slab))
        if at < slabBytes { return lkey }
        at -= slabBytes
        for extent in extents {
            if at < extent.bytes { return extent.region.pointee.lkey }
            at -= extent.bytes
        }
        return nil
    }

    /// Opens the link's next channel, as the server does for a lane that
    /// attaches: a read lane, or a session's write lane when `writer`.
    func open(writer: Bool = false) -> LaneVerbs {
        table.withLock {
            let lane = LaneVerbs(channel: nextChannel, writer: writer)
            nextChannel += 2
            lanes[lane.channel] = lane
            order.append(lane)
            return lane
        }
    }

    /// The channels the server opened on the link, closed ones among them.
    var channels: Int { table.withLock { order.count } }

    /// The slot a work request's one registered range starts, with its index
    /// in the slab.
    private func slot(at address: UInt64) -> (index: Int, start: UnsafeMutableRawPointer) {
        guard let slab, let start = UnsafeMutableRawPointer(bitPattern: UInt(address)) else {
            fail("the link's slab is registered")
        }
        check(UInt(address) >= UInt(bitPattern: slab), "a cell within the slab")
        let at = Int(UInt(address) - UInt(bitPattern: slab))
        let registered = registeredBytes
        check(
            at % cellSlotBytes == 0 && at <= registered && cellSlotBytes <= registered - at,
            "a cell starts one registered slot")
        return (at / cellSlotBytes, start)
    }

    /// One receive. The client keeps up to the receive depth posted, each in
    /// a slot of its own, under that slot's index.
    func postReceive(_ wr: UnsafeMutablePointer<ibv_recv_wr>?) -> Int32 {
        guard let wr, wr.pointee.next == nil, wr.pointee.num_sge == 1,
            wr.pointee.sg_list.pointee.lkey == key(at: wr.pointee.sg_list.pointee.addr)
        else { fail("a receive is one range of the region that registered it") }
        if errored {
            errno = EINVAL
            return EINVAL
        }
        let slot = slot(at: wr.pointee.sg_list.pointee.addr)
        check(wr.pointee.wr_id == UInt64(slot.index), "a receive's work request ID is its slot's")
        check(receives.count < receiveDepth, "no more receives than the depth")
        check(!receives.contains { $0.id == wr.pointee.wr_id }, "a slot has one receive")
        receives.append(
            PostedReceive(
                id: wr.pointee.wr_id, slot: slot.start, length: wr.pointee.sg_list.pointee.length))
        postedSincePoll = true
        // The client tops its receives up after it took the cells a poll
        // landed and before it answers them: a pass whose last cell landed
        // is with the client, unanswered.
        let ended = endedPasses
        endedPasses = []
        for lane in ended { lane.passLanded() }
        return 0
    }

    /// One SEND: a cell, checked as the server's codec and link check it,
    /// then served by its channel's lane.
    func postSend(_ wr: UnsafeMutablePointer<ibv_send_wr>?) -> Int32 {
        guard let wr, wr.pointee.next == nil, wr.pointee.num_sge == 1,
            wr.pointee.sg_list.pointee.lkey == key(at: wr.pointee.sg_list.pointee.addr),
            wr.pointee.opcode == IBV_WR_SEND,
            wr.pointee.send_flags == IBV_SEND_SIGNALED.rawValue
        else { fail("a SEND is one signalled range of the region that registered it") }
        if errored {
            errno = EINVAL
            return EINVAL
        }
        // The server's receives are a cell long: a SEND of another length
        // would fail one with a local length error.
        check(wr.pointee.sg_list.pointee.length == UInt32(cellBytes), "a SEND is one cell")
        let slot = slot(at: wr.pointee.sg_list.pointee.addr)
        check(wr.pointee.wr_id == UInt64(slot.index), "a SEND's work request ID is its slot's")
        check(completedSends.count < sendDepth, "no more SENDs in flight than the depth")
        check(receives.count == receiveDepth, "the receives are posted before a SEND")
        let cell = ClientCell(slot.start)
        // A cell is the next one its end sent, even one whose post fails.
        check(cell.linkSequence == linkReceived &+ 1, "a cell's link sequence")
        linkReceived = cell.linkSequence
        guard let lane = table.withLock({ lanes[cell.channel] }) else {
            fail("a cell names a channel the server opened")
        }
        let error = lane.take(cell)
        if error != 0 { return error }
        // The server has a receive for every cell: the SEND completes.
        completedSends.append(wr.pointee.wr_id)
        postedSincePoll = true
        return 0
    }

    /// Completes every posted receive of a queue pair that ended as flushed,
    /// as far as `limit` allows.
    private func flush(_ limit: Int, _ out: UnsafeMutablePointer<ibv_wc>) -> Int {
        let count = min(limit, receives.count)
        for index in 0..<count {
            out[index] = completion(
                IBV_WC_WR_FLUSH_ERR, IBV_WC_RECV, receives[index].id, bytes: receives[index].length)
        }
        receives.removeFirst(count)
        return count
    }

    func poll(send: Bool, _ limit: Int32, _ out: UnsafeMutablePointer<ibv_wc>?) -> Int32 {
        guard let out, limit > 0 else { fail("a poll asks for completions") }
        if failing.load(ordering: .sequentiallyConsistent) { return -1 }
        if send {
            let count = min(completedSends.count, Int(limit))
            for index in 0..<count {
                out[index] = completion(IBV_WC_SUCCESS, IBV_WC_SEND, completedSends[index])
            }
            completedSends.removeFirst(count)
            return Int32(count)
        }
        // A client that posted nothing since its last poll has nothing to
        // send that it knows of.
        let waiting = !postedSincePoll
        postedSincePoll = false
        if errored { return Int32(flush(Int(limit), out)) }
        let turn = table.withLock { order }
        guard !turn.isEmpty else { return 0 }
        first = (first + 1) % turn.count
        var landed = 0
        for offset in 0..<turn.count {
            let lane = turn[(first + offset) % turn.count]
            var own = 0
            while landed < Int(limit), !receives.isEmpty {
                switch lane.turn(landed: own, others: landed - own, waiting: waiting) {
                case .nothing:
                    break
                case .failed:
                    let receive = receives.removeFirst()
                    linkSent &+= 1
                    lane.deliverFault(into: receive.slot, linkSequence: linkSent)
                    out[landed] = completion(
                        IBV_WC_SUCCESS, IBV_WC_RECV, receive.id, bytes: UInt32(cellBytes))
                    landed += 1
                case .cell:
                    let receive = receives.removeFirst()
                    guard receive.length == UInt32(cellBytes) else {
                        // A cell fails a receive of another length, and the
                        // queue pair with it, which flushes its other
                        // receives.
                        out[landed] = completion(
                            IBV_WC_LOC_LEN_ERR, IBV_WC_RECV, receive.id, bytes: receive.length)
                        errored = true
                        return Int32(
                            landed + 1 + flush(Int(limit) - landed - 1, out + landed + 1))
                    }
                    linkSent &+= 1
                    if lane.deliver(into: receive.slot, linkSequence: linkSent) {
                        endedPasses.append(lane)
                    }
                    out[landed] = completion(
                        IBV_WC_SUCCESS, IBV_WC_RECV, receive.id, bytes: UInt32(cellBytes))
                    landed += 1
                    own += 1
                    continue
                }
                break
            }
        }
        return Int32(landed)
    }
}

// MARK: - Devices

/// The queue pairs this executable's made-up devices created and destroyed.
/// The Agent's part of the executable makes every one of them: a reader
/// opens no RDMA device.
let queuePairsCreated = Atomic<Int>(0)
let queuePairsDestroyed = Atomic<Int>(0)
/// How many of the next queue pairs the made-up devices refuse with ENOMEM,
/// as a Thunderbolt port does whose queue pairs other processes hold.
let queuePairRefusals = Atomic<Int>(0)

/// The link a thread is making: where the device its queue pair is created
/// on goes, for the share server that answers its link hello.
final class LinkMaking: @unchecked Sendable {
    private let lock = NSLock()
    private var device: EndpointOwner?

    /// The device of the link's queue pair, once the queue pair exists.
    var owner: EndpointOwner? {
        get { lock.withLock { device } }
        set { lock.withLock { device = newValue } }
    }
}

// A made-up device and the resources of the queue pair the Agent's part of
// this executable creates on it for a link. The thread that makes a link
// selects it by its device name and route, and proves the route its server
// GID ends; the device records the selection and the proof, and then carries
// the link's cells over the transfers above.
final class EndpointOwner: @unchecked Sendable {
    let name: UnsafeMutablePointer<CChar>
    let gid: [UInt8]
    let routeServerGID: [UInt8]
    let offered: Bool
    let context = UnsafeMutablePointer<ibv_context>.allocate(capacity: 1)
    let pd = UnsafeMutablePointer<ibv_pd>.allocate(capacity: 1)
    let mr = UnsafeMutablePointer<ibv_mr>.allocate(capacity: 1)
    let qp = UnsafeMutablePointer<ibv_qp>.allocate(capacity: 1)
    let send = UnsafeMutablePointer<ibv_cq>.allocate(capacity: 1)
    let receive = UnsafeMutablePointer<ibv_cq>.allocate(capacity: 1)
    /// The device list an armed device's device list read returns: this
    /// device.
    let devices = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 2)
    var queues = 0
    /// The transfers of the queue pair the device carries, a new server's
    /// end for each queue pair created on it.
    @Guarded var transfers: LinkVerbs
    /// The capacity the queue pair was created with, which it reads back.
    var capacity: (send: UInt32, receive: UInt32) = (0, 0)
    let selections = Atomic<Int>(0)
    /// The queue pairs created on the device, and the ones destroyed, with
    /// a signal as each one is destroyed, after every count of it.
    let created = Atomic<Int>(0)
    let destroyed = Atomic<Int>(0)
    let queuePairDestroyed = DispatchSemaphore(value: 0)
    var proofReceive: UnsafeMutablePointer<UInt8>?
    var proofSendPending = false
    var proofReceivePending = false
    let proved = Atomic<Bool>(false)

    private init(name: String, gid: Data, server: Data, offered: Bool) {
        check(
            !name.isEmpty && gid.count == 16 && server.count == 16, "an endpoint's device and GIDs")
        self.name = strdup(name)
        self.gid = Array(gid)
        self.routeServerGID = Array(server)
        self.offered = offered
        _transfers = Guarded(
            wrappedValue: LinkVerbs(lkey: 1, client: Array(gid), server: Array(server)))
        context.initialize(to: ibv_context())
        pd.initialize(to: ibv_pd())
        mr.initialize(to: ibv_mr())
        qp.initialize(to: ibv_qp())
        send.initialize(to: ibv_cq())
        receive.initialize(to: ibv_cq())
        let me = Unmanaged.passUnretained(self).toOpaque()
        devices[0] = me
        devices[1] = nil
        context.pointee.device = me.assumingMemoryBound(to: ibv_device.self)
        context.pointee.ops.post_recv = endpointPostReceive
        context.pointee.ops.post_send = endpointPostSend
        context.pointee.ops.poll_cq = endpointPoll
        pd.pointee.context = context
        mr.pointee.lkey = 1
        qp.pointee.context = context
        qp.pointee.qp_context = me
        send.pointee.context = context
        receive.pointee.context = context
        send.pointee.cq_context = me
        receive.pointee.cq_context = me
    }

    deinit {
        free(name)
        context.deallocate()
        pd.deallocate()
        mr.deallocate()
        qp.deallocate()
        send.deallocate()
        receive.deallocate()
        devices.deallocate()
    }

    /// A link's device: `name`, whose port carries `gid`, on a route to the
    /// server GID `server`. The link's thread uses its records until the
    /// link retires, whenever that is, so it lives as long as the process.
    static func link(name: String, gid: Data, server: Data) -> EndpointOwner {
        let owner = EndpointOwner(name: name, gid: gid, server: server, offered: false)
        linkDevices.withLock { $0.append(owner) }
        return owner
    }

    /// A device a case offers: `name`, whose port carries `gid`, on a route
    /// to the server GID `server`. A link made on it retires after its case
    /// ended, so it lives as long as the process too.
    static func offered(_ name: String, gid: Data, server: Data) -> EndpointOwner {
        let owner = EndpointOwner(name: name, gid: gid, server: server, offered: true)
        linkDevices.withLock { $0.append(owner) }
        return owner
    }

    static func from(_ pointer: UnsafeRawPointer?) -> EndpointOwner {
        Unmanaged<EndpointOwner>.fromOpaque(pointer!).takeUnretainedValue()
    }

    // A device's context names it.
    static func from(context: UnsafeMutablePointer<ibv_context>?) -> EndpointOwner {
        from(UnsafeRawPointer(context!.pointee.device))
    }

    /// The queue pair's state reads ERR from here, as one the device failed
    /// does: the link's thread finds it at its next check.
    func failQueuePair() { qp.pointee.state = IBV_QPS_ERR }

    /// Whether the device carries a queue pair now.
    var carriesQueuePair: Bool {
        created.load(ordering: .sequentiallyConsistent)
            != destroyed.load(ordering: .sequentiallyConsistent)
    }

    /// Waits for the device to carry no queue pair: once it does, the
    /// executable's count of destroyed queue pairs holds its last one.
    func awaitNoQueuePair(_ what: String, file: StaticString = #fileID, line: UInt = #line) {
        awaitSignals(
            queuePairDestroyed, until: { !carriesQueuePair }, what, file: file, line: line)
    }
}

/// The devices of the links this process made, and the ones its cases
/// offered.
private let linkDevices = Mutex<[EndpointOwner]>([])

/// The device armed for the next device list this thread reads, unretained.
private let armedEndpointKey: pthread_key_t = {
    var key = pthread_key_t()
    precondition(pthread_key_create(&key, nil) == 0)
    return key
}()

/// The link this thread is making, retained, until its queue pair exists.
private let linkMakingKey: pthread_key_t = {
    var key = pthread_key_t()
    precondition(pthread_key_create(&key, nil) == 0)
    return key
}()

/// Arms `device`, a link's, for the next device list this thread reads,
/// which answers it alone.
func armEndpoint(_ device: EndpointOwner) {
    check(!device.offered, "a link's own device is armed")
    pthread_setspecific(armedEndpointKey, Unmanaged.passUnretained(device).toOpaque())
}

/// Notes that this thread is making the link `making`: the next queue pair
/// the thread creates is that link's.
func beginLink(_ making: LinkMaking) {
    if let previous = pthread_getspecific(linkMakingKey) {
        Unmanaged<LinkMaking>.fromOpaque(previous).release()
    }
    pthread_setspecific(linkMakingKey, Unmanaged.passRetained(making).toOpaque())
}

/// The devices a case offered, for the device lists read on threads with
/// no armed device.
private struct OfferedDevices: @unchecked Sendable {
    var owners: [EndpointOwner] = []
    var list = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 4)
}
private let offeredDevices = Mutex(OfferedDevices())

/// Offers `devices` to the device lists read where no device is armed, or
/// withdraws them for none.
func offerDevices(_ devices: [EndpointOwner]) {
    offeredDevices.withLock { offered in
        check(devices.count < 4, "at most three offered devices")
        offered.owners = devices
        for index in 0..<4 {
            offered.list[index] =
                index < devices.count ? Unmanaged.passUnretained(devices[index]).toOpaque() : nil
        }
    }
}

/// Whether a case offers devices now.
var devicesOffered: Bool { offeredDevices.withLock { !$0.owners.isEmpty } }

// A made-up handle's destructor succeeds; retirement order and failed
// destructors are CoreRust/tests/verbs_resources.rs's cases.
private func released(_ handle: UnsafeMutableRawPointer?) -> Int32 { 0 }

@_cdecl("ibv_get_device_list")
func fixtureDeviceList(_ count: UnsafeMutablePointer<Int32>?) -> UnsafeMutableRawPointer? {
    if let armed = pthread_getspecific(armedEndpointKey) {
        pthread_setspecific(armedEndpointKey, nil)
        count?.pointee = 1
        return UnsafeMutableRawPointer(EndpointOwner.from(armed).devices)
    }
    return offeredDevices.withLock { offered in
        check(
            !offered.owners.isEmpty,
            "an endpoint is created over an armed device or offered devices")
        count?.pointee = Int32(offered.owners.count)
        return UnsafeMutableRawPointer(offered.list)
    }
}

@_cdecl("ibv_free_device_list")
func fixtureFreeDeviceList(_ list: UnsafeMutableRawPointer?) {
    check(released(list) == 0, "the device list is released")
}

@_cdecl("ibv_get_device_name")
func fixtureDeviceName(_ device: UnsafeMutableRawPointer?) -> UnsafePointer<CChar>? {
    UnsafePointer(EndpointOwner.from(device).name)
}

@_cdecl("ibv_open_device")
func fixtureOpenDevice(_ device: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<ibv_context>? {
    EndpointOwner.from(device).context
}

@_cdecl("ibv_close_device")
func fixtureCloseDevice(_ context: UnsafeMutablePointer<ibv_context>?) -> Int32 {
    released(UnsafeMutableRawPointer(context))
}

// The exported entry the SDK's ibv_query_port macro reaches for a context
// that is not extended, as every made-up context is.
@_cdecl("ibv_query_port")
func fixtureQueryPort(
    _ context: UnsafeMutablePointer<ibv_context>?, _ port: UInt8,
    _ attributes: UnsafeMutableRawPointer?
) -> Int32 {
    check(port == 1, "the link queries port 1")
    attributes!.assumingMemoryBound(to: ibv_port_attr.self).pointee.state = IBV_PORT_ACTIVE
    return 0
}

@_cdecl("ibv_query_gid")
func fixtureQueryGID(
    _ context: UnsafeMutablePointer<ibv_context>?, _ port: UInt8, _ index: Int32,
    _ gid: UnsafeMutablePointer<ibv_gid>?
) -> Int32 {
    check(port == 1 && index == 1, "the link queries GID index 1 of port 1")
    fill(&gid!.pointee.raw, with: EndpointOwner.from(context: context).gid)
    return 0
}

@_cdecl("ibv_alloc_pd")
func fixtureAllocatePD(_ context: UnsafeMutablePointer<ibv_context>?) -> UnsafeMutablePointer<
    ibv_pd
>? {
    let owner = EndpointOwner.from(context: context)
    // A link's protection domain is allocated on the device its maker
    // selected.
    owner.selections.add(1, ordering: .sequentiallyConsistent)
    return owner.pd
}

@_cdecl("ibv_dealloc_pd")
func fixtureDeallocatePD(_ pd: UnsafeMutablePointer<ibv_pd>?) -> Int32 {
    released(UnsafeMutableRawPointer(pd))
}

@_cdecl("ibv_reg_mr")
func fixtureRegisterMR(
    _ pd: UnsafeMutablePointer<ibv_pd>?, _ slab: UnsafeMutableRawPointer?, _ bytes: Int,
    _ access: Int32
) -> UnsafeMutablePointer<ibv_mr>? {
    check(
        access == Int32(IBV_ACCESS_LOCAL_WRITE.rawValue), "the slab is registered for local write")
    let owner = EndpointOwner.from(context: pd!.pointee.context)
    // A link that is up registers an extent of its slab's shared memory,
    // right behind what it registered, for each mounted folder's channel.
    if owner.proved.load(ordering: .sequentiallyConsistent), owner.transfers.follows(slab) {
        return owner.transfers.extend(bytes)
    }
    // The queue pair that follows is a new one: a new server's end, over
    // this slab.
    let transfers = LinkVerbs(lkey: 1, client: owner.gid, server: owner.routeServerGID)
    transfers.slab = slab
    transfers.slabBytes = bytes
    owner.transfers = transfers
    return owner.mr
}

@_cdecl("ibv_dereg_mr")
func fixtureDeregisterMR(_ mr: UnsafeMutablePointer<ibv_mr>?) -> Int32 {
    released(UnsafeMutableRawPointer(mr))
}

@_cdecl("ibv_create_cq")
func fixtureCreateCQ(
    _ context: UnsafeMutablePointer<ibv_context>?, _ entries: Int32,
    _ queueContext: UnsafeMutableRawPointer?,
    _ channel: UnsafeMutableRawPointer?, _ vector: Int32
) -> UnsafeMutablePointer<ibv_cq>? {
    check(queueContext == nil && channel == nil && vector == 0, "a plain completion queue")
    let owner = EndpointOwner.from(context: context)
    check(owner.queues < 2, "two completion queues per queue pair")
    defer { owner.queues += 1 }
    return owner.queues == 0 ? owner.send : owner.receive
}

@_cdecl("ibv_destroy_cq")
func fixtureDestroyCQ(_ cq: UnsafeMutablePointer<ibv_cq>?) -> Int32 {
    EndpointOwner.from(cq!.pointee.cq_context).queues -= 1
    return released(UnsafeMutableRawPointer(cq))
}

@_cdecl("ibv_create_qp")
func fixtureCreateQP(
    _ pd: UnsafeMutablePointer<ibv_pd>?, _ attributes: UnsafeMutablePointer<ibv_qp_init_attr>?
) -> UnsafeMutablePointer<ibv_qp>? {
    check(attributes!.pointee.qp_type == IBV_QPT_UC, "an unreliable-connected queue pair")
    let owner = EndpointOwner.from(context: pd!.pointee.context)
    check(!owner.carriesQueuePair, "a device carries one queue pair at a time")
    // A port with no queue pair to give refuses the next one. The count is
    // one case's, whose attach is the only creation while it is armed.
    if queuePairRefusals.load(ordering: .sequentiallyConsistent) > 0 {
        queuePairRefusals.subtract(1, ordering: .sequentiallyConsistent)
        errno = ENOMEM
        return nil
    }
    // Only a thread that makes a link creates a queue pair: no reader does.
    guard let making = pthread_getspecific(linkMakingKey) else {
        fail("a queue pair is created by the thread that makes a link")
    }
    pthread_setspecific(linkMakingKey, nil)
    Unmanaged<LinkMaking>.fromOpaque(making).takeRetainedValue().owner = owner
    owner.capacity = (attributes!.pointee.cap.max_send_wr, attributes!.pointee.cap.max_recv_wr)
    owner.qp.pointee.state = IBV_QPS_RESET
    owner.proofReceive = nil
    owner.proofSendPending = false
    owner.proofReceivePending = false
    owner.proved.store(false, ordering: .sequentiallyConsistent)
    owner.created.add(1, ordering: .sequentiallyConsistent)
    queuePairsCreated.add(1, ordering: .sequentiallyConsistent)
    return owner.qp
}

@_cdecl("ibv_destroy_qp")
func fixtureDestroyQP(_ qp: UnsafeMutablePointer<ibv_qp>?) -> Int32 {
    let owner = EndpointOwner.from(qp!.pointee.qp_context)
    // The executable's count first: a device that carries no queue pair
    // has its destruction counted there too.
    queuePairsDestroyed.add(1, ordering: .sequentiallyConsistent)
    owner.destroyed.add(1, ordering: .sequentiallyConsistent)
    owner.queuePairDestroyed.signal()
    return released(UnsafeMutableRawPointer(qp))
}

// A link's queue pair reads back the capacity it was created with.
@_cdecl("ibv_query_qp")
func fixtureQueryQP(
    _ qp: UnsafeMutablePointer<ibv_qp>?, _ attributes: UnsafeMutableRawPointer?, _ mask: Int32,
    _ initial: UnsafeMutablePointer<ibv_qp_init_attr>?
) -> Int32 {
    let owner = EndpointOwner.from(qp!.pointee.qp_context)
    initial!.pointee.cap.max_send_wr = owner.capacity.send
    initial!.pointee.cap.max_recv_wr = owner.capacity.receive
    return 0
}

// INIT as creation leaves every queue pair. A queue pair then makes the RTR
// and RTS moves toward its route's peer, each from the state before it, and
// posts the route proof only once in RTS.
@_cdecl("ibv_modify_qp")
func fixtureModifyQP(
    _ qp: UnsafeMutablePointer<ibv_qp>?, _ attributes: UnsafeMutablePointer<ibv_qp_attr>?,
    _ mask: Int32
) -> Int32 {
    let qp = qp!
    let attributes = attributes!.pointee
    let mask = UInt32(bitPattern: mask)
    if attributes.qp_state == IBV_QPS_INIT {
        check(qp.pointee.state == IBV_QPS_RESET, "INIT from RESET")
        check(
            attributes.pkey_index == 0 && attributes.port_num == 1
                && attributes.qp_access_flags == 0,
            "INIT's port and access")
        check(
            mask == IBV_QP_STATE.rawValue | IBV_QP_PKEY_INDEX.rawValue | IBV_QP_PORT.rawValue
                | IBV_QP_ACCESS_FLAGS.rawValue, "INIT's mask")
        qp.pointee.state = IBV_QPS_INIT
        return 0
    }
    if attributes.qp_state == IBV_QPS_RTR {
        check(qp.pointee.state == IBV_QPS_INIT, "RTR from INIT")
        check(
            attributes.path_mtu == IBV_MTU_4096 && attributes.ah_attr.is_global == 1
                && attributes.ah_attr.port_num == 1 && attributes.ah_attr.grh.sgid_index == 1
                && attributes.ah_attr.grh.hop_limit == 1, "RTR's route")
        check(
            mask == IBV_QP_STATE.rawValue | IBV_QP_AV.rawValue | IBV_QP_PATH_MTU.rawValue
                | IBV_QP_DEST_QPN.rawValue | IBV_QP_RQ_PSN.rawValue, "RTR's mask")
    } else {
        check(qp.pointee.state == IBV_QPS_RTR, "RTS from RTR")
        check(
            attributes.qp_state == IBV_QPS_RTS
                && mask == IBV_QP_STATE.rawValue | IBV_QP_SQ_PSN.rawValue, "RTS's mask")
    }
    qp.pointee.state = attributes.qp_state
    return 0
}

// A queue pair carries the route proof first, in frames of its own length:
// its receive, then its send. It then carries its link's cells.
private func endpointPostReceive(
    _ qp: UnsafeMutablePointer<ibv_qp>?, _ wr: UnsafeMutablePointer<ibv_recv_wr>?,
    _ bad: UnsafeMutablePointer<UnsafeMutablePointer<ibv_recv_wr>?>?
) -> Int32 {
    let owner = EndpointOwner.from(qp!.pointee.qp_context)
    if owner.proved.load(ordering: .sequentiallyConsistent) {
        return owner.transfers.postReceive(wr)
    }
    check(
        qp!.pointee.state == IBV_QPS_RTS && owner.proofReceive == nil,
        "the proof's receive posts once in RTS")
    guard let wr, wr.pointee.next == nil, wr.pointee.num_sge == 1, wr.pointee.wr_id == 2,
        wr.pointee.sg_list.pointee.length == UInt32(TLShareFrameBytes),
        wr.pointee.sg_list.pointee.lkey == owner.mr.pointee.lkey
    else { fail("the proof's receive is one frame") }
    owner.proofReceive = UnsafeMutablePointer(bitPattern: UInt(wr.pointee.sg_list.pointee.addr))
    return 0
}

private func endpointPostSend(
    _ qp: UnsafeMutablePointer<ibv_qp>?, _ wr: UnsafeMutablePointer<ibv_send_wr>?,
    _ bad: UnsafeMutablePointer<UnsafeMutablePointer<ibv_send_wr>?>?
) -> Int32 {
    let owner = EndpointOwner.from(qp!.pointee.qp_context)
    if owner.proved.load(ordering: .sequentiallyConsistent) {
        return owner.transfers.postSend(wr)
    }
    check(
        qp!.pointee.state == IBV_QPS_RTS && owner.proofReceive != nil && !owner.proofSendPending,
        "the proof's send follows its receive in RTS")
    guard let wr, wr.pointee.next == nil, wr.pointee.num_sge == 1, wr.pointee.wr_id == 1,
        wr.pointee.opcode == IBV_WR_SEND, wr.pointee.send_flags == IBV_SEND_SIGNALED.rawValue,
        wr.pointee.sg_list.pointee.length == UInt32(TLShareFrameBytes),
        wr.pointee.sg_list.pointee.lkey == owner.mr.pointee.lkey
    else { fail("the proof's send is one signalled frame") }
    let frame = UnsafeMutablePointer<UInt8>(bitPattern: UInt(wr.pointee.sg_list.pointee.addr))!
    check(frame != owner.proofReceive, "the proof's send and receive are distinct frames")
    // The client's proof: the challenge's nonce between this device's GID
    // and its route's server, in the client's role, then zero padding.
    checkProof(
        frame, role: Int(TLShareRDMAProofClient), nonce: proofNonce, client: owner.gid,
        server: owner.routeServerGID)
    for at in MemoryLayout<TLShareRDMAProofWire>.size..<Int(TLShareFrameBytes) {
        check(frame[at] == 0, "the proof frame's padding")
    }
    owner.proofReceive!.update(from: frame, count: Int(TLShareFrameBytes))
    UnsafeMutableRawPointer(owner.proofReceive!).storeBytes(
        of: wire32(TLShareRDMAProofServer),
        toByteOffset: MemoryLayout<TLShareRDMAProofWire>.offset(of: \.role)!, as: UInt32.self)
    owner.proofSendPending = true
    owner.proofReceivePending = true
    return 0
}

private func endpointPoll(
    _ cq: UnsafeMutablePointer<ibv_cq>?, _ limit: Int32, _ out: UnsafeMutablePointer<ibv_wc>?
) -> Int32 {
    let owner = EndpointOwner.from(cq!.pointee.cq_context)
    check(limit > 0, "a poll asks for a completion")
    if cq == owner.send && owner.proofSendPending {
        out![0] = completion(IBV_WC_SUCCESS, IBV_WC_SEND, 1)
        owner.proofSendPending = false
        return 1
    }
    if cq == owner.receive && owner.proofReceivePending {
        out![0] = completion(IBV_WC_SUCCESS, IBV_WC_RECV, 2, bytes: UInt32(TLShareFrameBytes))
        owner.proofReceivePending = false
        owner.proved.store(true, ordering: .sequentiallyConsistent)
        return 1
    }
    if owner.proved.load(ordering: .sequentiallyConsistent) {
        return owner.transfers.poll(send: cq == owner.send, limit, out)
    }
    return 0
}
