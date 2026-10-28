import Darwin
import Foundation
import RotorFSCore
import RotorFSTestVerbs
import Synchronization

// Made-up verbs for the transports installed on readers and the transfers
// over them, which the volume scenarios in this executable run over, and for
// the devices a case offers to readers that make their own endpoints. This
// executable defines librdma's device and resource calls and its queue-pair
// transitions, so the static linker binds the Rust core's calls to them and
// no test reaches a device. Rust posts and polls a reader's queue pair
// through its context's own ops, as the SDK's inline calls do, so the
// functions below see each work request and each poll. A fixture armed on a
// thread answers for the next device list read there: installTransport arms
// one for the endpoint it creates for a reader through RotorFSCreateEndpoint.
// A device list read on a thread with no armed fixture holds the devices a
// case offered (offerDevices): a reader selects one of them by its own device
// name and route, connects its queue pair toward the server and proves it,
// and these devices answer the proof's frame after checking it against the
// route. A reader reaches the fixture's objects only through the Rust owner
// it holds, and retiring that owner calls the destructors below.

let rangeDepth = Int(TLRangeDepth)
let slotBytes = Int(TLRangeSlotBytes)
let payloadBytes = Int(TLSharePayloadBytes)
let stripeBytes = Int(TLShareReadStripeBytes)
let batchMaximum = Int(TLShareReadBatchMaximum)
let dataHeaderBytes = MemoryLayout<TLShareDataHeader>.size
let controlFrameBytes = Int(TLShareControlFrameBytes)
/// The banks of a reader's cache: the Rust core's
/// TLRemoteReaderCacheBankCount, which CoreRust/src/cache_tests.rs holds this
/// line to.
let cacheBankCount = 48
/// A reader's whole cache: every bank's slots.
let cacheBytes = slotBytes * rangeDepth * cacheBankCount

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

/// A data frame's header for `payload`.
func dataHeader(
    request: UInt64, sequence: UInt64, offset: UInt64, payload: UnsafeRawBufferPointer
) -> TLShareDataHeader {
    var header = TLShareDataHeader()
    header.magic = wire32(TLShareDataMagic)
    header.version = wire32(TLShareProtocolVersion)
    header.requestID = request.bigEndian
    header.sequence = sequence.bigEndian
    header.logicalOffset = offset.bigEndian
    header.payloadBytes = wire32(payload.count)
    header.checksum = checksum(payload).bigEndian
    return header
}

/// A batch's entries, as its uplink frame or request record carries them.
func batchEntries(_ frame: TLShareUplinkWire, count: Int) -> [TLShareReadBatchEntryWire] {
    withUnsafeBytes(of: frame.entries) { raw in
        (0..<count).map {
            raw.loadUnaligned(
                fromByteOffset: $0 * MemoryLayout<TLShareReadBatchEntryWire>.size,
                as: TLShareReadBatchEntryWire.self)
        }
    }
}

/// A READ or BATCH as the server's preflight reads it: its request record,
/// and a batch's entries.
struct ReadRecord: Sendable {
    var request: TLShareRequestWire
    var entries: [TLShareReadBatchEntryWire]

    var operation: UInt32 { host32(request.operation) }
    var count: UInt64 { host64(request.length) }

    /// What the server answers in the receives the client posted for
    /// `frame`: its own frames, or its successor's.
    init(_ frame: TLShareUplinkWire) {
        let batch = host32(frame.kind) != TLShareUplinkRead.rawValue
        let count = batch ? Int(host32(frame.count)) : 0
        request = TLShareRequestWire()
        request.magic = wire32(TLShareRequestMagic)
        request.version = wire32(TLShareProtocolVersion)
        request.operation = wire32(
            batch ? TLShareOperationReadBatch.rawValue : TLShareOperationRead.rawValue)
        request.requestID = frame.requestID
        request.handle = frame.handle
        request.offset = frame.offset
        request.length = batch ? UInt64(count).bigEndian : frame.length
        entries = []
        if batch {
            check(count > 0 && count <= batchMaximum, "a batch names 1 to 12 entries")
            entries = batchEntries(frame, count: count)
            for entry in entries {
                check(
                    host32(entry.length) > 0 && host32(entry.length) <= TLSharePayloadBytes
                        && entry.reserved == 0, "a batch entry's length")
            }
        }
    }
}

// The transfers behind a reader's queue pair: the server's side of the
// production Rust read and uplink loops. Protocol batching, posting order,
// WC validation and registered address arithmetic are real. The file oracle
// fills buffers only when SDK completion is delivered. Read requests and
// read ACKs arrive as uplink SENDs; nothing about a transfer crosses the
// control socket but doorbells. No case here writes over RDMA, so a WRITE
// or a downlink receive is a failure. A batch's successor BATCH may arrive
// while the batch is in flight: its frames fill the receives
// the client posted for it once the batch's pass retired. Its state belongs
// to whichever thread owns the lane's queue pair, as the server's would.
final class ReadVerbs: @unchecked Sendable {
    let qp = UnsafeMutablePointer<ibv_qp>.allocate(capacity: 1)
    let send = UnsafeMutablePointer<ibv_cq>.allocate(capacity: 1)
    let receive = UnsafeMutablePointer<ibv_cq>.allocate(capacity: 1)
    let lkey: UInt32
    unowned(unsafe) var reader: StripeReader?
    var count: UInt32 = 0
    var posted: UInt32 = 0
    var identifiers = [UInt64](repeating: 0, count: rangeDepth)
    var receiveLengths = [UInt32](repeating: 0, count: rangeDepth)
    var receiveSlots = [UnsafeMutableRawPointer?](repeating: nil, count: rangeDepth)
    var receiveSlotIndices = [UInt32](repeating: 0, count: rangeDepth)
    var uplinkPending = false
    var prime = false
    var primeSlots = [UnsafeMutableRawPointer?](repeating: nil, count: rangeDepth)
    var bank: UInt32 = 0
    var sequence: UInt64 = 0
    var requestID: UInt64 = 0
    var record = ReadRecord(TLShareUplinkWire.idle)
    var entryCount: UInt32 { UInt32(record.entries.count) }
    /// Whether DMA has completed for the posted group: a real poll returns at
    /// once when it has not.
    var receiveReady: (() -> Bool)?
    var receiveDeliveryLimit: UInt32 = 0
    var bufferedCount: UInt32 = 0
    var deliveredCount: UInt32 = 0
    var reverseReceiveOrder = false
    var bufferedReceives = [ibv_wc](repeating: ibv_wc(), count: rangeDepth)
    // The transaction the next read ACK belongs to. A successor's BATCH and
    // its first receives, sent before that transaction's ACK, do not change it.
    var ackRequestID: UInt64 = 0
    var ackEntryCount: UInt32 = 0
    var awaitingAck = false
    // That transaction's request, and the successor BATCH sent behind it:
    // the successor becomes the transaction at a success ACK, and a failed
    // pass drops it (the client sends it again under a new ID).
    var current = TLShareUplinkWire.idle
    var successor = TLShareUplinkWire.idle
    var successorPending = false
    // The ACK being delivered follows a successor BATCH, whose first group
    // is posted; and successor BATCHes seen.
    var following = false
    var successors: UInt32 = 0
    // Uplink frames this QP has seen, and the last one's sequence.
    var uplinkFrames: UInt32 = 0
    var uplinkSequence: UInt64 = 0
    // The next uplink SEND post fails with this errno.
    var failUplink: Int32 = 0

    init(lkey: UInt32) {
        self.lkey = lkey
        for pointer in [qp] { pointer.initialize(to: ibv_qp()) }
        for pointer in [send, receive] { pointer.initialize(to: ibv_cq()) }
        let context = Unmanaged.passUnretained(self).toOpaque()
        qp.pointee.qp_context = context
        send.pointee.cq_context = context
        receive.pointee.cq_context = context
    }

    deinit {
        qp.deallocate()
        send.deallocate()
        receive.deallocate()
    }

    static func from(_ pointer: UnsafeMutableRawPointer?) -> ReadVerbs {
        Unmanaged<ReadVerbs>.fromOpaque(pointer!).takeUnretainedValue()
    }

    /// The request whose frames fill the posted receives.
    var request: TLShareRequestWire { record.request }

    func checkPostedReadLengths() {
        check(posted > 0 && posted <= rangeDepth, "a posted group of 1 to 3 receives")
        let total = host64(request.length)
        check(
            host32(request.magic) == UInt32(TLShareRequestMagic)
                && host32(request.version) == UInt32(TLShareProtocolVersion)
                && (record.operation == TLShareOperationRead.rawValue
                    || record.operation == TLShareOperationReadBatch.rawValue)
                && host64(request.requestID) == requestID,
            "the posted group belongs to the request in flight")
        for index in 0..<Int(posted) {
            let sequence = self.sequence + UInt64(index)
            check(identifiers[index] == requestID << 32 | sequence, "a receive's work request ID")
            let expected: UInt32
            if entryCount != 0 {
                check(sequence < UInt64(entryCount), "a batch receive within its entries")
                expected = UInt32(dataHeaderBytes) + host32(record.entries[Int(sequence)].length)
                check(
                    receiveSlotIndices[index] % UInt32(rangeDepth) == 0,
                    "a batch receive's bank slot")
                for prior in 0..<index {
                    check(
                        receiveSlots[prior] != receiveSlots[index],
                        "batch receives use distinct banks")
                }
            } else {
                let relative = sequence * UInt64(payloadBytes)
                check(relative < total, "a receive within the read")
                expected =
                    UInt32(dataHeaderBytes) + UInt32(min(total - relative, UInt64(payloadBytes)))
                check(
                    receiveSlotIndices[index] == bank * UInt32(rangeDepth) + UInt32(index),
                    "a read's receives fill one bank in order")
            }
            // The SGE of the receive actually posted, independently of the
            // made-up payload headers and completion byte_len. The registered
            // slot stride stays fixed even when the final frame or a retry
            // posts a shorter receive.
            check(receiveLengths[index] == expected, "a receive's posted length")
        }
    }

    /// A READ or BATCH taken by an idle lane, or a successor once the
    /// transaction ahead of it succeeded: its first group is already posted,
    /// as the server's refusal or data expects, and its ACK is the next one.
    private func apply(_ frame: TLShareUplinkWire) {
        check(!awaitingAck, "an idle lane takes a read")
        current = frame
        record = ReadRecord(frame)
        ackRequestID = host64(frame.requestID)
        ackEntryCount = entryCount
        awaitingAck = true
        checkPostedReadLengths()
    }

    private func observe(_ frame: TLShareUplinkWire) {
        if prime { return }
        reader?.observeReadRequest(ReadRecord(frame))
    }

    /// One uplink frame, checked as the server's codec would, then served.
    func uplink(_ wr: UnsafeMutablePointer<ibv_send_wr>?) -> Int32 {
        guard let wr, wr.pointee.next == nil, wr.pointee.num_sge == 1,
            wr.pointee.sg_list.pointee.length == UInt32(controlFrameBytes)
        else { fail("an uplink SEND is one control frame") }
        check(
            wr.pointee.wr_id == UInt64(TLShareUplinkWorkID) && wr.pointee.opcode == IBV_WR_SEND
                && wr.pointee.send_flags == IBV_SEND_SIGNALED.rawValue && !uplinkPending,
            "an uplink SEND's work request")
        guard let reader, let view = transportView(reader) else {
            fail("the reader holds its transport")
        }
        // The frame leaves from the first control frame after the data banks.
        let bytes = UnsafeRawPointer(bitPattern: UInt(wr.pointee.sg_list.pointee.addr))!
        check(
            bytes == UnsafeRawPointer(view.pointee.slab!) + Int(view.pointee.dataBytes),
            "the uplink frame leaves from its control frame")
        let frame = bytes.loadUnaligned(as: TLShareUplinkWire.self)
        let checksumOffset = MemoryLayout<TLShareUplinkWire>.offset(of: \.checksum)!
        check(
            host32(frame.magic) == UInt32(TLShareUplinkMagic)
                && host32(frame.version) == UInt32(TLShareProtocolVersion)
                && host32(frame.checksum)
                    == checksum(UnsafeRawBufferPointer(start: bytes, count: checksumOffset))
                && frame.reserved == 0 && frame.reserved2 == 0,
            "an uplink frame's framing and checksum")
        for at in MemoryLayout<TLShareUplinkWire>.size..<controlFrameBytes {
            check(bytes.load(fromByteOffset: at, as: UInt8.self) == 0, "uplink padding is zero")
        }
        let sequence = host64(frame.sequence)
        check(uplinkSequence == 0 || sequence == uplinkSequence + 1, "uplink sequence")
        // A failed post still spent its sequence on the client.
        uplinkSequence = sequence
        if failUplink != 0 {
            defer { failUplink = 0 }
            return failUplink
        }
        uplinkFrames += 1
        let kind = host32(frame.kind)
        let follows = host64(frame.ackRequestID)
        let read = kind == TLShareUplinkRead.rawValue || kind == TLShareUplinkBatch.rawValue
        if read && awaitingAck {
            // A successor: a BATCH behind the batch in flight, which it names.
            // Its first receives are posted once that batch's pass retired.
            check(
                kind == TLShareUplinkBatch.rawValue && ackEntryCount != 0 && !successorPending,
                "only a batch follows a batch in flight")
            check(follows == ackRequestID, "a successor names the batch it follows")
            successor = frame
            successorPending = true
            successors += 1
            observe(frame)
        } else if read {
            check(follows == 0, "a read on an idle lane follows nothing")
            apply(frame)
            observe(frame)
        } else {
            check(kind == TLShareUplinkReadAck.rawValue, "the uplink carries reads and their ACKs")
            check(awaitingAck && follows == ackRequestID, "an ACK names its transaction")
            following = successorPending
            if !prime && !reader.sendReadAcknowledgement(frame) { return EIO }
            following = false
            let next = host64(frame.ackNext)
            let length = host64(current.length)
            let end =
                ackEntryCount != 0
                ? UInt64(ackEntryCount)
                : length / UInt64(payloadBytes) + (length % UInt64(payloadBytes) != 0 ? 1 : 0)
            if frame.ackStatus == 0 && next == end { awaitingAck = false }
            if successorPending && frame.ackStatus != 0 {
                // The client absorbed the successor's first group before this
                // retry ACK; the server drops the successor.
                successorPending = false
            } else if successorPending && !awaitingAck {
                successorPending = false
                apply(successor)
            }
        }
        uplinkPending = true
        return 0
    }

    func postReceive(_ wr: UnsafeMutablePointer<ibv_recv_wr>?) -> Int32 {
        guard let wr else { fail("a receive work request") }
        check(wr.pointee.wr_id != UInt64(TLShareDownlinkWorkID), "no case writes over RDMA")
        check(
            wr.pointee.next == nil && wr.pointee.num_sge == 1
                && wr.pointee.sg_list.pointee.lkey == lkey,
            "a receive is one SGE in the registered region")
        let length = wr.pointee.sg_list.pointee.length
        check(
            length > UInt32(dataHeaderBytes) && length <= UInt32(slotBytes),
            "a receive holds one data frame")
        guard let reader, let view = transportView(reader), let slab = view.pointee.slab else {
            fail("the reader holds its transport")
        }
        let address = UInt(wr.pointee.sg_list.pointee.addr)
        check(address >= UInt(bitPattern: slab), "a receive within the slab")
        let at = Int(address - UInt(bitPattern: slab))
        let registered = Int(view.pointee.dataBytes)
        check(
            at % slotBytes == 0 && at <= registered && slotBytes <= registered - at,
            "a receive starts one registered slot")
        let slot = UInt32(at / slotBytes)
        let sequence = wr.pointee.wr_id & UInt64(UInt32.max)
        if posted == 0 {
            if !prime && !reader.willPostRead() { return EIO }
            bank = slot / UInt32(rangeDepth)
            self.sequence = sequence
            requestID = wr.pointee.wr_id >> 32
        }
        check(
            posted < rangeDepth && sequence == self.sequence + UInt64(posted)
                && wr.pointee.wr_id >> 32 == requestID,
            "receives post in order within one request")
        let index = Int(posted)
        receiveSlots[index] = UnsafeMutableRawPointer(bitPattern: address)
        receiveSlotIndices[index] = slot
        if prime { primeSlots[index] = UnsafeMutableRawPointer(bitPattern: address) }
        receiveLengths[index] = length
        identifiers[index] = wr.pointee.wr_id
        posted += 1
        return 0
    }

    func poll(
        _ cq: UnsafeMutablePointer<ibv_cq>?, _ limit: Int32, _ out: UnsafeMutablePointer<ibv_wc>?
    )
        -> Int32
    {
        guard let out else { fail("a poll's completions") }
        if cq == send {
            check(limit >= 1 && uplinkPending, "a send poll after an uplink SEND")
            out[0] = completion(IBV_WC_SUCCESS, IBV_WC_SEND, UInt64(TLShareUplinkWorkID))
            uplinkPending = false
            return 1
        }
        check(
            cq == receive && posted > 0 && posted <= rangeDepth && limit > 0,
            "a receive poll after a posted group")
        // A real CQ poll returns at once when DMA has not completed. A case
        // may hold that effect without blocking the caller inside the SDK.
        if let ready = receiveReady, !ready() { return 0 }
        // The posted group is the successor's first when it names the
        // successor.
        record = ReadRecord(
            successorPending && requestID == host64(successor.requestID) ? successor : current)
        checkPostedReadLengths()
        count = posted
        if entryCount != 0 {
            if bufferedCount == 0 {
                guard reader?.completeReadBatch(self) == true else {
                    // A failed WC defines status only; production must not
                    // consume a header, wr_id or byte_len from this poisoned
                    // completion.
                    memset(out, 0xa5, MemoryLayout<ibv_wc>.size)
                    out[0].status = IBV_WC_GENERAL_ERR
                    return 1
                }
                bufferedCount = posted
                for index in 0..<Int(posted) {
                    let source = reverseReceiveOrder ? Int(posted) - index - 1 : index
                    bufferedReceives[index] = completion(
                        IBV_WC_SUCCESS, IBV_WC_RECV, identifiers[source],
                        bytes: receiveLengths[source])
                }
            }
            var delivered = min(bufferedCount - deliveredCount, UInt32(limit))
            if receiveDeliveryLimit != 0 { delivered = min(delivered, receiveDeliveryLimit) }
            for index in 0..<Int(delivered) {
                out[index] = bufferedReceives[Int(deliveredCount) + index]
            }
            deliveredCount += delivered
            if deliveredCount == bufferedCount {
                posted = 0
                count = 0
                bufferedCount = 0
                deliveredCount = 0
            }
            return Int32(delivered)
        }
        let total = host64(request.length)
        if prime {
            for index in 0..<Int(count) {
                let sequence = self.sequence + UInt64(index)
                let length = Int(min(total - sequence * UInt64(payloadBytes), UInt64(payloadBytes)))
                let frame = primeSlots[index]!
                let payload = UnsafeMutableRawBufferPointer(
                    start: frame + dataHeaderBytes, count: length)
                payload.initializeMemory(as: UInt8.self, repeating: 0)
                frame.storeBytes(
                    of: dataHeader(
                        request: requestID, sequence: sequence,
                        offset: host64(request.offset) + sequence * UInt64(payloadBytes),
                        payload: UnsafeRawBufferPointer(payload)),
                    as: TLShareDataHeader.self)
            }
        } else {
            check(host64(request.requestID) == requestID, "the posted group's request")
            guard
                reader?.postReceives(
                    count: count, requestID: requestID, firstSequence: sequence, bank: bank,
                    request: request) == true,
                reader?.pollReceives(count) == true
            else { return -1 }
        }
        let polled = count
        for index in 0..<Int(polled) {
            let relative = (sequence + UInt64(index)) * UInt64(payloadBytes)
            check(relative < total, "a completion within the read")
            let frameBytes =
                UInt32(dataHeaderBytes) + UInt32(min(total - relative, UInt64(payloadBytes)))
            out[index] = completion(
                IBV_WC_SUCCESS, IBV_WC_RECV, identifiers[index], bytes: frameBytes)
        }
        posted = 0
        count = 0
        return Int32(polled)
    }
}

extension TLShareUplinkWire {
    /// No transaction: an empty READ.
    static var idle: TLShareUplinkWire {
        var frame = TLShareUplinkWire()
        frame.kind = TLShareUplinkRead.rawValue.bigEndian
        return frame
    }
}

// The endpoint behind a transport installed on a reader: its device,
// resources and the transfers above. An offered device has no transfers: a
// reader that selects it proves the route its server GID ends, and the
// device records the selection and the proof.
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
    /// The device list a fixture's device list read returns: this device.
    let devices = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 2)
    var queues = 0
    let transfers: ReadVerbs?
    let selections = Atomic<Int>(0)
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
        transfers = offered ? nil : ReadVerbs(lkey: 1)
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

    /// A fixture for a reader, whose device list read answers this device
    /// alone.
    static func fixture(_ reader: StripeReader, name: String, gid: Data) -> EndpointOwner {
        let owner = EndpointOwner(name: name, gid: gid, server: serverGID, offered: false)
        owner.transfers!.reader = reader
        return owner
    }

    /// A device a case offers: `name`, whose port carries `gid`, on a route
    /// to the server GID `server`.
    static func offered(_ name: String, gid: Data, server: Data) -> EndpointOwner {
        EndpointOwner(name: name, gid: gid, server: server, offered: true)
    }

    static func from(_ pointer: UnsafeRawPointer?) -> EndpointOwner {
        Unmanaged<EndpointOwner>.fromOpaque(pointer!).takeUnretainedValue()
    }

    // A fixture's single device is the fixture itself, and its context
    // names it.
    static func from(context: UnsafeMutablePointer<ibv_context>?) -> EndpointOwner {
        from(UnsafeRawPointer(context!.pointee.device))
    }
}

/// The fixture armed for the next device list this thread reads, unretained.
private let armedEndpointKey: pthread_key_t = {
    var key = pthread_key_t()
    precondition(pthread_key_create(&key, nil) == 0)
    return key
}()

/// The devices a case offered, for the device lists read on threads with
/// no armed fixture.
private struct OfferedDevices: @unchecked Sendable {
    var owners: [EndpointOwner] = []
    var list = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 4)
}
private let offeredDevices = Mutex(OfferedDevices())

/// Offers `devices` to the device lists read where no fixture is armed, or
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

// A made-up handle's destructor succeeds; retirement order and failed
// destructors are CoreRust/tests/reader_session's retirement case.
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
            "an endpoint is created over an armed fixture or offered devices")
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
    check(port == 1, "the reader queries port 1")
    attributes!.assumingMemoryBound(to: ibv_port_attr.self).pointee.state = IBV_PORT_ACTIVE
    return 0
}

@_cdecl("ibv_query_gid")
func fixtureQueryGID(
    _ context: UnsafeMutablePointer<ibv_context>?, _ port: UInt8, _ index: Int32,
    _ gid: UnsafeMutablePointer<ibv_gid>?
) -> Int32 {
    check(port == 1 && index == 1, "the reader queries GID index 1 of port 1")
    fill(&gid!.pointee.raw, with: EndpointOwner.from(context: context).gid)
    return 0
}

@_cdecl("ibv_alloc_pd")
func fixtureAllocatePD(_ context: UnsafeMutablePointer<ibv_context>?) -> UnsafeMutablePointer<
    ibv_pd
>? {
    let owner = EndpointOwner.from(context: context)
    // A reader allocates its protection domain on the device it selected.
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
    return EndpointOwner.from(context: pd!.pointee.context).mr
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
    released(UnsafeMutableRawPointer(cq))
}

@_cdecl("ibv_create_qp")
func fixtureCreateQP(
    _ pd: UnsafeMutablePointer<ibv_pd>?, _ attributes: UnsafeMutablePointer<ibv_qp_init_attr>?
) -> UnsafeMutablePointer<ibv_qp>? {
    check(attributes!.pointee.qp_type == IBV_QPT_UC, "an unreliable-connected queue pair")
    return EndpointOwner.from(context: pd!.pointee.context).qp
}

@_cdecl("ibv_destroy_qp")
func fixtureDestroyQP(_ qp: UnsafeMutablePointer<ibv_qp>?) -> Int32 {
    released(UnsafeMutableRawPointer(qp))
}

@_cdecl("ibv_query_qp")
func fixtureQueryQP(
    _ qp: UnsafeMutableRawPointer?, _ attributes: UnsafeMutableRawPointer?, _ mask: Int32,
    _ initial: UnsafeMutableRawPointer?
) -> Int32 {
    fail("a reader's queue pair keeps the capacity it was created with")
}

// INIT as creation leaves every queue pair; an installed transport is never
// connected to a peer. An offered device's queue pair then makes the RTR and
// RTS moves toward its route's peer, each from the state before it, and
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
    check(EndpointOwner.from(qp.pointee.qp_context).offered, "only an offered device connects")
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

// An offered device's queue pair carries the route proof alone: the case
// that offers it reads nothing over the route.
private func endpointPostReceive(
    _ qp: UnsafeMutablePointer<ibv_qp>?, _ wr: UnsafeMutablePointer<ibv_recv_wr>?,
    _ bad: UnsafeMutablePointer<UnsafeMutablePointer<ibv_recv_wr>?>?
) -> Int32 {
    let owner = EndpointOwner.from(qp!.pointee.qp_context)
    if let transfers = owner.transfers { return transfers.postReceive(wr) }
    check(
        qp!.pointee.state == IBV_QPS_RTS && !owner.proved.load(ordering: .sequentiallyConsistent)
            && owner.proofReceive == nil, "the proof's receive posts once in RTS")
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
    if let transfers = owner.transfers { return transfers.uplink(wr) }
    check(
        qp!.pointee.state == IBV_QPS_RTS && !owner.proved.load(ordering: .sequentiallyConsistent)
            && owner.proofReceive != nil && !owner.proofSendPending,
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
    if let transfers = owner.transfers {
        return transfers.poll(cq == owner.send ? transfers.send : transfers.receive, limit, out)
    }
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
    return 0
}

// MARK: - A reader's transport

/// The view of the transport a reader holds, through the slot its core
/// borrows it from.
func transportView(_ reader: some ReaderOwner) -> UnsafePointer<RotorFSRDMAResources>? {
    RotorFSReaderBorrowStorage(reader.rustOwner()).transport.pointee
}

/// Gives a reader, idle on any session, a transport over a fixture's
/// made-up verbs: dataBytes of data slots and the two control frames, as a
/// reader lane's endpoint lays them out. Any transport it held is retired
/// first. The reader takes and publishes it through its own methods, as its
/// cleanup and handshake do.
func installTransport(_ reader: StripeReader, dataBytes: Int) {
    let retired = RotorFSDestroyRDMAOwner(reader.takeOwnTransport())
    check(retired.error == 0 && retired.remaining == 0, "the old transport retires")
    let owner = EndpointOwner.fixture(reader, name: "rdma_fixture", gid: clientGID)
    reader.endpoint = owner
    pthread_setspecific(armedEndpointKey, Unmanaged.passUnretained(owner).toOpaque())
    var setup = owner.gid.withUnsafeBufferPointer { gid in
        var config = RotorFSEndpointConfig()
        config.gid = gid.baseAddress
        config.slabBytes = dataBytes + 2 * controlFrameBytes
        config.dataBytes = dataBytes
        config.workRequests = UInt32(TLShareSlotFrames) * UInt32(TLShareDepth)
        config.entries = UInt32(TLShareDepth) + 8
        return RotorFSCreateEndpoint(&config)
    }
    check(
        setup.error == 0 && setup.created.view.queuePair == UnsafeMutableRawPointer(owner.qp),
        "the fixture's endpoint is created over its device")
    reader.publish(&setup)
    reader.verbs = owner.transfers
}

/// The transfers of the fixture behind a reader's transport, installing a
/// cache's worth of reader banks when the reader holds none.
func installReadVerbs(_ reader: StripeReader) {
    guard let view = transportView(reader) else {
        installTransport(reader, dataBytes: cacheBytes)
        return
    }
    guard let qp = view.pointee.queuePair?.assumingMemoryBound(to: ibv_qp.self),
        let context = qp.pointee.qp_context
    else { fail("the reader's queue pair is a fixture's") }
    reader.verbs = EndpointOwner.from(context).transfers
}
