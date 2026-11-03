import Darwin
import Dispatch
import FSKit
import Foundation
import ObjectiveC
import RotorFSCore
import Synchronization

// The volume's concurrency over reader lanes, through FSKit's handlers. The
// concurrent-volume mode runs the concurrent reads
// (RotorFSVolumeConcurrentReadTests.swift); the default mode runs the
// extension's reader (RotorFSShareReader) as the mount runs it, then the
// metadata file barriers below, with the metadata sibling's peers
// (RotorFSVolumeMetadataChannel.swift). Each volume runs over production Rust
// readers whose control channels this executable serves on socket pairs,
// owned by fixtures (StripeReader), with RDMA transports over made-up verbs
// (RotorFSVolumeVerbs.swift), and a credential broker in this process
// (RotorFSVolumeBroker.swift). Naming cases on the command line runs those
// alone.
//
// One effect of the kernel's own is replaced for the whole run, through the
// Objective-C runtime, since no test can make the kernel take it:
// -[FSItem tryReclaimWithBlock:], which runs the block.

// MARK: - The extension's reader

/// The extension's reader as the mount runs it, which no other case here
/// runs unmodified. An RDMA primary connects through RotorFSShareReader and
/// selects the device its route names, the one device of that name whose
/// port carries its route's GID; the share's name it reports keeps a leading
/// byte-order mark, as the broker client's decoding of the credential's name
/// does, which the mount compares it with. A lane admitted through
/// RotorFSReaderAdmitLanes connects as the reader's lane, over the lane
/// credential's route: its hello sends that route's GIDs and it selects that
/// route's device.
private func readerShellTests() {
    let laneClient = gid(0x31)
    let laneServer = gid(0x41)
    let devices = [
        EndpointOwner.offered("rdma_other", gid: gid(0x12), server: serverGID),
        EndpointOwner.offered("rdma_test", gid: clientGID, server: serverGID),
        EndpointOwner.offered("rdma_lane1", gid: laneClient, server: laneServer),
    ]
    offerDevices(devices)
    let name = Data([0xef, 0xbb, 0xbf, 0x48, 0x69])
    let credentialName = String(decoding: name, as: UTF8.self)
    let trust = UUID()
    let share = UUID()
    let connection = UUID()
    let (primaryEnd, primaryPeer) = socketPair()
    let primaryServed = serveRDMALane(
        primaryPeer, trust: trust, share: share, name: name, count: 2, index: 0, client: clientGID,
        server: serverGID)
    var reader: RotorFSShareReader?
    let setup = RotorFSShareReader.Setup(
        trust: trust, share: share, connection: connection, brokerSocket: brokerSocketPath(),
        brokerPID: getpid(), brokerRoot: brokerRoot(), telemetryPath: "", device: "rdma_test",
        clientGID: clientGID, serverGID: serverGID, write: false, tcp: false, lanes: 2)
    do throws(RotorFSReaderError) {
        reader = try RotorFSShareReader.connect(setup, control: primaryEnd)
    } catch {
        fail("the RDMA primary connects: \(error.error)")
    }
    // The reader goes once it is invalidated, before its servers are
    // waited for.
    let laneServed: DispatchSemaphore
    let lanePeer: Int32
    do {
        guard let primary = reader else { fail("the RDMA primary connects") }
        check(
            devices[1].selections.load(ordering: .sequentiallyConsistent) == 1
                && devices[1].proved.load(ordering: .sequentiallyConsistent),
            "the primary selects and proves its device")
        check(
            devices[0].selections.load(ordering: .sequentiallyConsistent) == 0
                && devices[2].selections.load(ordering: .sequentiallyConsistent) == 0,
            "no other device")
        guard let shareName = primary.shareName else { fail("the primary names its share") }
        check(
            shareName.utf16.count == 3 && shareName.utf16.first == 0xfeff
                && Array(shareName.utf16) == Array(credentialName.utf16),
            "the share's name keeps its byte-order mark")
        check(!primary.shareWritable, "the share is read-only")

        let (laneEnd, peer) = socketPair()
        lanePeer = peer
        let credential = makeCredential(
            trust: trust, share: share, name: credentialName, descriptor: laneEnd, initialTCP: false
        )
        credential.readWrite = false
        credential.rdmaDevice = "rdma_lane1"
        credential.clientGID = laneClient
        credential.serverGID = laneServer
        laneServed = serveRDMALane(
            lanePeer, trust: trust, share: share, name: name, count: 2, index: 1,
            client: laneClient,
            server: laneServer)
        let socket = brokerSocket(named: "SHELL1")
        let asked = Counter()
        let outer = swapBrokerSpy(
            BrokerSpy(connection: connection) { path, intent, _, _ in
                check(path == socket && intent == .readOnly, "the lane asks for read-only access")
                check(asked.add() == 0, "the lane asks once")
                return credential
            })
        do { try primary.connectReadLaneSockets([socket]) } catch {
            fail("the lane is admitted: \(error)")
        }
        swapBrokerSpy(outer)
        check(asked.count == 1 && !primary.sessionFailed, "the lane joined the session")
        check(
            devices[2].selections.load(ordering: .sequentiallyConsistent) == 1
                && devices[2].proved.load(ordering: .sequentiallyConsistent),
            "the lane selects and proves its device")
        check(
            devices[0].selections.load(ordering: .sequentiallyConsistent) == 0
                && devices[1].selections.load(ordering: .sequentiallyConsistent) == 1,
            "no other device")
        primary.invalidate()
    }
    reader = nil
    for served in [primaryServed, laneServed] {
        check(
            served.wait(timeout: .now() + 5) == .success, "each lane's server sees its channel end")
    }
    _ = Darwin.close(primaryPeer)
    _ = Darwin.close(lanePeer)
    offerDevices([])
}

// MARK: - The metadata file barriers

/// A reader whose prefetch a case holds in its DMA.
final class MetadataPrefetchReader: StripeReader, @unchecked Sendable {
    let gatePrefetch = Atomic<Bool>(false)
    let dmaActive = Atomic<Bool>(false)
    let requests = Counter()
    @Guarded var arrived: DispatchSemaphore? = nil
    @Guarded var released: DispatchSemaphore? = nil

    override func observeReadRequest(_ record: ReadRecord) { requests.add() }

    override func pollReceives(_ count: UInt32) -> Bool {
        guard gatePrefetch.exchange(false, ordering: .sequentiallyConsistent) else {
            return super.pollReceives(count)
        }
        dmaActive.store(true, ordering: .sequentiallyConsistent)
        arrived?.signal()
        awaitSignal(released!, "the case releases the prefetch")
        let polled = super.pollReceives(count)
        dmaActive.store(false, ordering: .sequentiallyConsistent)
        return polled
    }

    override func willRetireTransport() {
        check(
            !dmaActive.load(ordering: .sequentiallyConsistent),
            "no DMA is in flight when the transport retires")
    }
}

/// A volume over a TCP session whose metadata `serve` answers, with one
/// file, "fixture", looked up and opened.
private func prefetchVolume(_ reader: some ReaderOwner) -> (volume: FSVolume, file: RotorFSFileItem) {
    let volume = makeVolume(reader, root: directoryFacts(), name: "metadata-prefetch")
    guard let file = lookup(volume, root(volume), "fixture") else {
        fail("the fixture is found")
    }
    check(open(volume, file) == nil, "the fixture opens")
    return (volume, file)
}

/// The TCP session's metadata for a prefetch volume: every file is the
/// fixture, of `size` bytes, and `close` sees each Close.
private func servePrefetchMetadata(
    _ peer: Int32, size: UInt64, close: @escaping @Sendable (TLShareRequestWire) -> Void,
    done: DispatchSemaphore
) {
    DispatchQueue.global(qos: .userInitiated).async {
        while let request = nextRequest(peer) {
            check(host32(request.magic) == UInt32(TLShareRequestMagic), "a request's framing")
            let operation = host32(request.operation)
            discardBytes(peer, Int(host32(request.pathLength)))
            discardBytes(peer, Int(host32(request.secondPathLength)))
            var answer = response(for: request)
            answer.itemType = wire32(TLShareItemTypeFile)
            answer.itemID = wire64(2)
            answer.parentID = wire64(1)
            answer.size = size.bigEndian
            answer.mode = wire32(0o600)
            answer.linkCount = wire32(1)
            switch operation {
            case TLShareOperationClose.rawValue:
                close(request)
            case TLShareOperationStatFS.rawValue:
                answer.mode = wire32(TLShareCaseSensitive)
                answer.allocatedSize = wire64(4096)
                answer.totalBytes = wire64(UInt64(1) << 40)
                answer.freeBytes = wire64(UInt64(1) << 39)
            case TLShareOperationLookup.rawValue:
                answer.payloadLength = wire32(7)
            case TLShareOperationOpen.rawValue:
                answer.handle = wire64(123)
            default:
                check(
                    operation == TLShareOperationSynchronize.rawValue,
                    "only metadata on this control")
            }
            check(sendRecord(peer, answer), "the metadata reply")
            if operation == TLShareOperationLookup.rawValue {
                check(sendBytes(peer, Array("fixture".utf8)), "the lookup's name")
            }
        }
        done.signal()
    }
}

/// A close waits for the speculation of its own file, and keeps an
/// unrelated file's banks.
private func metadataCloseWaitsForSpeculation() {
    let (reader, peer) = tcpSession(MetadataPrefetchReader.self)
    let size = UInt64(66 * payloadBytes)
    openHandle(reader, peer, handle: 123, size: size, allocated: 0)
    openHandle(reader, peer, handle: 456, size: size, allocated: 0)
    cacheTransport(reader)
    let peerDone = DispatchSemaphore(value: 0)
    let closes = Counter()
    servePrefetchMetadata(
        peer, size: size,
        close: { request in
            check(
                host64(request.handle) == 123
                    && !reader.dmaActive.load(ordering: .sequentiallyConsistent),
                "the close of 123 waits for its speculation")
            closes.add()
        }, done: peerDone)
    let (volume, file) = prefetchVolume(reader)
    primeReadAhead(reader)
    let cached = UnsafeMutableRawBufferPointer.allocate(byteCount: 4096, alignment: 16)
    defer { cached.deallocate() }
    check(
        reader.read(handle: 456, offset: 0, length: 4096, into: cached.baseAddress!) == nil,
        "456 is read")
    let arrivedSignal = DispatchSemaphore(value: 0)
    let releasedSignal = DispatchSemaphore(value: 0)
    reader.arrived = arrivedSignal
    reader.released = releasedSignal
    reader.gatePrefetch.store(true, ordering: .sequentiallyConsistent)
    let hit = UnsafeMutableRawBufferPointer.allocate(byteCount: payloadBytes, alignment: 16)
    defer { hit.deallocate() }
    check(
        reader.read(
            handle: 123, offset: UInt64(64 * payloadBytes), length: payloadBytes,
            into: hit.baseAddress!)
            == nil, "the speculated range is a hit")
    awaitSignal(arrivedSignal, "the prefetch reaches its DMA")
    check(
        reader.dmaActive.load(ordering: .sequentiallyConsistent), "the prefetch's DMA is in flight")
    let joined = armJoin(reader.streamQueue)
    let closed = DispatchSemaphore(value: 0)
    handler(volume).close(file, context: testContext()) { closed.signal() }
    awaitSignal(joined, "the close joins the stream")
    check(closes.count == 0 && !arrived(closed), "the close waits for the speculation")
    releasedSignal.signal()
    awaitSignal(closed)
    check(closes.count == 1, "the close reaches the server once")
    let before = reader.requests.count
    cached.initializeMemory(as: UInt8.self, repeating: 0xa5)
    check(
        reader.read(handle: 456, offset: 0, length: 4096, into: cached.baseAddress!) == nil,
        "456 is read again")
    check(cached.allSatisfy { $0 == 0 }, "456's bytes")
    // Retiring 123 kept the unrelated 456.
    check(reader.requests.count == before, "456 stays cached")
    stop(volume)
    reader.invalidate()
    awaitSignal(peerDone)
    _ = Darwin.close(peer)
}

/// A close with no metadata sibling joins its file's producer itself, then
/// frees the bank that producer filled. The close's Synchronize joins the
/// producer too, so the close waits either way; what tells the two apart is
/// the bank the producer filled after the close's first look. Once the
/// close returned and the file reopened under the same handle, a read of
/// that range goes to the server, not to the retired bank.
private func metadataCloseRetiresItsSpeculation() {
    let (reader, peer) = tcpSession(MetadataPrefetchReader.self)
    let size = UInt64(66 * payloadBytes)
    openHandle(reader, peer, handle: 123, size: size, allocated: 0)
    cacheTransport(reader)
    let peerDone = DispatchSemaphore(value: 0)
    let closes = Counter()
    servePrefetchMetadata(peer, size: size, close: { _ in closes.add() }, done: peerDone)
    let (volume, file) = prefetchVolume(reader)
    primeReadAhead(reader)
    let arrivedSignal = DispatchSemaphore(value: 0)
    let releasedSignal = DispatchSemaphore(value: 0)
    reader.arrived = arrivedSignal
    reader.released = releasedSignal
    reader.gatePrefetch.store(true, ordering: .sequentiallyConsistent)
    let bytes = UnsafeMutableRawBufferPointer.allocate(byteCount: payloadBytes, alignment: 16)
    defer { bytes.deallocate() }
    // The hit at 64 MiB starts the producer of 65 MiB, the file's last.
    check(
        reader.read(
            handle: 123, offset: UInt64(64 * payloadBytes), length: payloadBytes,
            into: bytes.baseAddress!)
            == nil, "the speculated range is a hit")
    awaitSignal(arrivedSignal, "the producer reaches its DMA")
    let joined = armJoin(reader.streamQueue)
    let closed = DispatchSemaphore(value: 0)
    handler(volume).close(file, context: testContext()) { closed.signal() }
    awaitSignal(joined, "the close joins the producer")
    check(closes.count == 0 && !arrived(closed), "the close waits for the producer")
    releasedSignal.signal()
    awaitSignal(closed)
    check(closes.count == 1, "the close reached the server")
    check(open(volume, file) == nil, "the file reopens under the same handle")
    let before = reader.requests.count
    bytes.initializeMemory(as: UInt8.self, repeating: 0xa5)
    check(
        reader.read(
            handle: 123, offset: UInt64(65 * payloadBytes), length: payloadBytes,
            into: bytes.baseAddress!)
            == nil, "the reopened file's last megabyte")
    check(bytes.allSatisfy { $0 == 0 }, "the last megabyte's bytes")
    reader.streamQueue.sync {}
    check(reader.requests.count == before + 1, "the read after the close goes to the server")
    stop(volume)
    reader.invalidate()
    awaitSignal(peerDone)
    _ = Darwin.close(peer)
}

// These use the same volume, reader and worker path and the same exact CQ
// gates as the concurrent reads. Metadata excludes its target file, not every
// file.
private func metadataOtherFileProgress() {
    let f = ConcurrentFixture(secondFile: true)
    close(f.volume, f.secondFile)
    let held = output(4096)
    let finished = DispatchSemaphore(value: 0)
    concurrentRead(f, stripeBytes, held) { result, error in
        check(result != nil && error == nil, "the held read")
        held.verify(f.source, offset: stripeBytes)
        // Completion retires the first file's read before synchronous
        // same-file metadata reentry.
        let reentered = DispatchSemaphore(value: 0)
        requestAttributes(f.volume, f.file, reentered)
        awaitSignal(reentered)
        finished.signal()
    }
    f.gate.waitForArrivals(1, lane: 1)
    let before = f.gate.metadata.count
    check(open(f.volume, f.secondFile) == nil, "the second file opens while the first is read")
    f.gate.releaseLane(0)
    for iteration in 0..<2 {
        let cached = output(4096)
        let copied = DispatchSemaphore(value: 0)
        startRead(f.volume, f.secondFile, 0, cached) { result, error in
            check(result != nil && error == nil, "the second file's read")
            cached.verify(f.secondSource!, offset: 0)
            copied.signal()
        }
        awaitSignal(copied)
        if iteration == 0 {
            f.expire(f.secondFile)
            let stated = DispatchSemaphore(value: 0)
            requestAttributes(f.volume, f.secondFile, stated)
            awaitSignal(stated)
        }
    }
    check(f.gate.metadata.count >= before + 2, "the second file's metadata went")
    // The second file's stat kept its ready bank.
    check(f.gate.reads[0].count == 1, "the second file stays cached")
    check(!arrived(finished), "the first file's read is held")
    check(
        f.gate.resourceRetirements.count == 0 && f.gate.controlRetirements.count == 0,
        "nothing retired")
    f.gate.releaseLane(1)
    awaitSignal(finished)
    f.retire()
}

private func metadataCloseOnlyItsFile(reclaim: Bool, sibling: Bool) {
    let f = ConcurrentFixture(secondFile: true)
    let channel = sibling ? attachMetadata(f, fault: 0) : nil
    // The second file's read on lane one is held from the start, so the
    // volume's reads do not all end until the case releases it. The read
    // that ends them drops their shared demand state after its reply, on a
    // global queue, taking the primary's session monitor and then lane
    // one's. Lane one's is held while a read there waits for its gated DMA,
    // so such a drop mid-case could hold the primary's monitor and stall the
    // reads after it.
    let doneB = DispatchSemaphore(value: 0)
    let b = output(4096)
    startRead(f.volume, f.secondFile, stripeBytes, b) { result, error in
        check(result != nil && error == nil, "the second file's held read")
        b.verify(f.secondSource!, offset: stripeBytes)
        doneB.signal()
    }
    f.gate.waitForArrivals(1, lane: 1)
    let warm = output(4096)
    let warmed = DispatchSemaphore(value: 0)
    let warmRead: @Sendable (FSReadFileResult?, NSError?) -> Void = { result, error in
        check(result != nil && error == nil, "the second file's read")
        warm.verify(f.secondSource!, offset: 0)
        warmed.signal()
    }
    startRead(f.volume, f.secondFile, 0, warm, warmRead)
    f.gate.waitForArrivals(1, lane: 0)
    f.gate.releaseNext(0)
    awaitSignal(warmed)
    let doneA = DispatchSemaphore(value: 0)
    let a = output(4096)
    concurrentRead(f, payloadBytes, a) { result, error in
        check(result != nil && error == nil, "the first file's read")
        a.verify(f.source, offset: payloadBytes)
        doneA.signal()
    }
    f.gate.waitForArrivals(2, lane: 0)
    let closed = DispatchSemaphore(value: 0)
    let closes = f.gate.closes.count
    if reclaim {
        handler(f.volume).reclaimItem(f.file) { error in
            check(error == nil, "the reclaim succeeds")
            closed.signal()
        }
    } else {
        handler(f.volume).close(f.file, context: testContext()) { closed.signal() }
    }
    awaitSignal(f.volumeCondition.entered, "the close waits for the first file's read")
    check(f.gate.closes.count == closes && !arrived(closed), "the close waits for its file's read")
    f.gate.releaseNext(0)
    awaitSignal(doneA)
    awaitSignal(closed)
    check(f.gate.closes.count == closes + 1, "the close reaches the server")
    if let channel { check(channel.closes.count == 1, "the sibling carried the close") }
    check(f.file.file.handle == 0, "the closed file holds no handle")
    check(!arrived(doneB), "the second file's read is still held")
    check(
        f.gate.resourceRetirements.count == 0 && f.gate.controlRetirements.count == 0,
        "nothing retired")
    let reads = f.gate.reads[0].count
    startRead(f.volume, f.secondFile, 0, warm, warmRead)
    awaitSignal(warmed)
    // Closing the first file did not evict the second's banks.
    check(f.gate.reads[0].count == reads, "the second file stays cached")
    f.gate.releaseLane(1)
    awaitSignal(doneB)
    f.retire()
    channel?.finish()
}

private func metadataFailureKeepsSiblingDMA(payload: Bool) {
    let f = ConcurrentFixture(secondFile: true)
    let finished = DispatchSemaphore(value: 0)
    let retired = DispatchSemaphore(value: 0)
    let held = Weak<GuardedBuffer>(nil)
    autoreleasepool {
        let buffer = output(4096, retired: retired)
        held.object = buffer
        concurrentRead(f, stripeBytes, buffer) { result, error in
            check(result == nil && error != nil, "the held read fails with the session")
            finished.signal()
        }
        f.gate.waitForArrivals(1, lane: 1)
    }
    check(held.object != nil, "the held read keeps its buffer")
    f.expire(f.secondFile)
    corruptReadLength.store(
        payload ? 6 : MemoryLayout<TLShareResponseWire>.size, ordering: .sequentiallyConsistent)
    corruptReadDescriptor.arm(borrowedControls[0].armed)
    let failed = DispatchSemaphore(value: 0)
    if payload {
        handler(f.volume).lookupItem(
            named: fileName("second"), in: root(f.volume), context: testContext()
        ) {
            result, error in
            check(result == nil && error != nil, "a lookup whose name is damaged fails")
            failed.signal()
        }
    } else {
        requestAttributes(f.volume, f.secondFile, expectFailure: true, failed)
    }
    awaitSignal(failed)
    check(
        corruptReadDescriptor.armed == -1 && f.lanes[0].sessionFailed,
        "the damaged reply failed the session")
    check(
        held.object != nil && f.gate.resourceRetirements.count == 0
            && f.gate.controlRetirements.count == 0,
        "the held read keeps its buffer and lanes")
    let stopped = DispatchSemaphore(value: 0)
    handler(f.volume).deactivateVolume(options: []) { _ in stopped.signal() }
    awaitSignal(f.volumeCondition.entered, "the stop waits for the held read")
    check(!arrived(stopped), "the stop waits for the held read")
    f.gate.releaseLane(1)
    awaitSignal(finished)
    awaitSignal(retired)
    awaitSignal(stopped)
    check(held.object == nil, "the buffer goes with its read")
    f.retire()
}

private func metadataMutationStillDrains(_ operation: Int, sibling: Bool) {
    let f = ConcurrentFixture(secondFile: true)
    let channel = sibling ? attachMetadata(f, fault: 0) : nil
    let a = output(4096)
    let b = output(4096)
    let doneA = DispatchSemaphore(value: 0)
    let doneB = DispatchSemaphore(value: 0)
    concurrentRead(f, stripeBytes, a) { result, error in
        check(result != nil && error == nil, "the first file's read")
        a.verify(f.source, offset: stripeBytes)
        doneA.signal()
    }
    f.gate.waitForArrivals(1, lane: 1)
    startRead(f.volume, f.secondFile, 0, b) { result, error in
        check(result != nil && error == nil, "the second file's read")
        b.verify(f.secondSource!, offset: 0)
        doneB.signal()
    }
    f.gate.waitForArrivals(1, lane: 0)
    let mutated = DispatchSemaphore(value: 0)
    let metadata = f.gate.metadata.count
    // Each operation is called off the observing thread, since it may wait.
    DispatchQueue.global(qos: .userInitiated).async {
        switch operation {
        case 0:
            handler(f.volume).open(f.file, modes: .write, cacheMode: .none, context: testContext())
            {
                result, error in
                check(result != nil && error == nil, "the open for writing")
                mutated.signal()
            }
        case 1:
            handler(f.volume).write(contents: Data(), to: f.file, at: 0) { result, error in
                check(result != nil && error == nil, "the empty write")
                mutated.signal()
            }
        default:
            let request = FSItem.SetAttributesRequest()
            request.size = 4096
            handler(f.volume).setAttributes(request, on: f.file, context: testContext()) {
                result, error in
                check(result != nil && error == nil, "the resize")
                mutated.signal()
            }
        }
    }
    if operation == 1 {
        // A write waits only for a read it overlaps or a file it grows, and
        // for global operations; the flush that sends buffered data keeps
        // the global drain. An empty write does neither and buffers nothing,
        // so it returns while both reads are held.
        awaitSignal(mutated)
    } else {
        awaitSignal(f.volumeCondition.entered, "the mutation waits for the first file's read")
        check(!arrived(mutated), "the mutation waits")
    }
    check(f.gate.metadata.count == metadata, "no metadata went")
    f.gate.releaseLane(1)
    awaitSignal(doneA)
    if operation != 1 {
        // Opening for write and resizing keep their global drain, even after
        // the first file's read.
        check(!arrived(mutated), "the mutation drains every read")
    }
    check(f.gate.metadata.count == metadata, "no metadata went yet")
    f.gate.releaseLane(0)
    awaitSignal(doneB)
    if operation != 1 { awaitSignal(mutated) }
    f.retire()
    channel?.finish()
}

private func metadataCompletedFamilyCannotFailRebind(sibling: Bool) {
    let f = autoreleasepool { ConcurrentFixture(secondFile: sibling) }
    let reader = f.lanes[0]
    let oldChannel = sibling ? attachMetadata(f, fault: 0) : nil
    if sibling { close(f.volume, f.secondFile) }
    let staleRelease = DispatchSemaphore(value: 0)
    let staleFinished = DispatchSemaphore(value: 0)
    var oldSource: DispatchSource?
    var watched: Int32 = -1
    if sibling {
        guard let record = watchRecord(reader.queue(.metadataWatch)), let source = record.source
        else {
            fail("the sibling's watch source")
        }
        oldSource = source
        watched = record.descriptor
        check(watched >= 0, "the sibling's watched descriptor")
        let staleEntered = DispatchSemaphore(value: 0)
        // The case holds the old source, and with it its handler's context.
        reader.queue(.metadataWatch).async {
            staleEntered.signal()
            awaitSignal(staleRelease, "the case releases the stale event")
            record.deliverEvent()
            staleFinished.signal()
        }
        awaitSignal(staleEntered)
    }
    let retainedVolume = f.volume
    let entered = DispatchSemaphore(value: 0)
    let releaseReply = DispatchSemaphore(value: 0)
    let childRetired = DispatchSemaphore(value: 0)
    autoreleasepool {
        let child = f.lanes[1]
        watchLifetime(child, childRetired)
        child.failCompletion = true
    }
    let gate = f.gate
    // A read the old session completed on lane zero, whose reply holds its
    // family until the case lets it go.
    let completed = output(4096)
    let completedEntered = DispatchSemaphore(value: 0)
    concurrentRead(f, 0, completed) { result, error in
        check(result != nil && error == nil, "the old session completes a read")
        completedEntered.signal()
        // The completed request still holds its family.
        awaitSignal(releaseReply, "the case releases the old reply")
    }
    f.gate.waitForArrivals(1, lane: 0)
    f.gate.releaseNext(0)
    awaitSignal(completedEntered)
    // The read that fails the session waits out the hold a two-lane failure
    // starts, a second with no link gone, and then meets the failure.
    let old = output(4096)
    concurrentRead(f, stripeBytes, old) { result, error in
        check(
            result == nil && error != nil && reader.sessionFailed,
            "the old read fails with its session")
        check(gate.controlRetirements.count == 2, "both old controls retired")
        entered.signal()
    }
    f.gate.waitForArrivals(1, lane: 1)
    f.gate.releaseLane(1)
    awaitSignal(entered)
    if let oldChannel {
        oldChannel.finish()
        check(
            oldSource!.isCancelled && fcntl(watched, F_GETFD) >= 0,
            "the old watch is cancelled, its descriptor kept")
    }
    autoreleasepool {
        // Drain the idle callbacks already delivered, then leave the completed
        // request's family as the only owner of the failed auxiliary reader.
        f.lanes[1].queue(.controlWatch).sync {}
        f.lanes = [reader]
    }
    check(!arrived(childRetired), "the old family holds the auxiliary reader")
    let caseFormat = reader.fileSystemCaseFormat
    let (descriptor, peer, configured) = credentialChannel(
        expectedFlags: UInt32(TLShareFlagBulkTCP | TLShareFlagReadWrite), trust: f.trust,
        share: f.share,
        config: shareConfig(trust: f.trust, share: f.share))
    borrowedControls[0].arm(descriptor)
    let ready = DispatchSemaphore(value: 0)
    let peerDone = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        awaitSignal(configured)
        if caseFormat != 0 {
            let request = readRequest(peer, TLShareOperationStatFS)
            var answer = response(for: request)
            answer.mode = caseFormat.bigEndian
            check(sendRecord(peer, answer), "the StatFS reply")
        }
        ready.signal()
        // The replacement lane's read leaves on its uplink; only doorbells
        // reach this control before its end.
        check(nextRequest(peer) == nil, "no request on the new control")
        peerDone.signal()
    }
    check(
        reader.rebind(
            makeCredential(
                trust: f.trust, share: f.share, name: "Test", descriptor: descriptor,
                initialTCP: true))
            == nil, "the primary rebinds")
    awaitSignal(ready)
    f.expectedControlRetirements += 1
    cacheTransport(reader)
    reader.stripeCount = 1
    reader.stripeIndex = 0
    let newChannel = sibling ? attachMetadata(f, fault: 0) : nil
    if sibling {
        // This case rebinds the reader directly; the volume's own resume
        // resets every old handle first. Open the second file in the new
        // session through its metadata Open.
        check(open(f.volume, f.secondFile) == nil, "the second file opens in the new session")
    }
    check(!reader.sessionFailed && f.volume === retainedVolume, "the volume runs on")
    let next = output(4096)
    let copied = DispatchSemaphore(value: 0)
    concurrentRead(f, 0, next) { result, error in
        check(result != nil && error == nil, "the new session's read")
        next.verify(f.source, offset: 0)
        copied.signal()
    }
    // Lane zero's second arrival: the completed read was its first.
    f.gate.waitForArrivals(2, lane: 0)
    if let newChannel {
        guard let record = watchRecord(reader.queue(.metadataWatch)) else {
            fail("the new sibling's watch")
        }
        check(
            record.source != nil && record.descriptor != watched, "a new watch on a new descriptor")
        staleRelease.signal()
        awaitSignal(staleFinished)
        check(
            !reader.sessionFailed && newChannel.retiredControls.count == 0,
            "the stale event changes nothing")
        // A fresh metadata transaction still progresses while the new data
        // CQ is held, after the old handler crossed its real native entry.
        f.expire(f.secondFile)
        let stated = DispatchSemaphore(value: 0)
        requestAttributes(f.volume, f.secondFile, stated)
        awaitSignal(stated)
    }
    releaseReply.signal()
    // The late drop may briefly take the primary operation monitor, which
    // the new CQ owner holds. Let the new read retire before waiting for that
    // drop, then check that it cannot fail the new session.
    f.gate.releaseLane(0)
    awaitSignal(copied)
    // The child's destruction follows the old family's drop: a real lifetime
    // event, not a callback's return or a buffer's deallocation.
    awaitSignal(childRetired, "the old family's auxiliary reader retires")
    check(!reader.sessionFailed && f.gate.controlRetirements.count == 2, "the new session survives")
    let watch = DispatchSemaphore(value: 0)
    if let newChannel {
        reader.metadataFailedWatch = watch
        newChannel.disconnect()
        awaitSignal(watch)
        newChannel.finish()
        reader.metadataFailedWatch = nil
    } else {
        reader.failedWatch = watch
        check(shutdown(peer, SHUT_RDWR) == 0, "the new control ends")
        awaitSignal(watch)
        reader.failedWatch = nil
    }
    awaitSignal(peerDone)
    check(
        reader.sessionFailed && f.volume === retainedVolume,
        "the new session fails under the same volume")
    _ = Darwin.close(peer)
    f.retire()
}

private func metadataFileBarrierTests() {
    metadataOtherFileProgress()
    metadataCloseOnlyItsFile(reclaim: false, sibling: false)
    metadataCloseOnlyItsFile(reclaim: true, sibling: false)
    metadataCloseWaitsForSpeculation()
    metadataCloseRetiresItsSpeculation()
    metadataFailureKeepsSiblingDMA(payload: false)
    metadataFailureKeepsSiblingDMA(payload: true)
    metadataCompletedFamilyCannotFailRebind(sibling: false)
    metadataCompletedFamilyCannotFailRebind(sibling: true)
    metadataSiblingProgressesWithBothLanesHeld()
    metadataCloseOnlyItsFile(reclaim: false, sibling: true)
    metadataCloseOnlyItsFile(reclaim: true, sibling: true)
    metadataSiblingAttachFailure()
    metadataStopCancelsBlockedTransaction()
    for fault in 0...4 { autoreleasepool { metadataSiblingFailureRetainsBothLanes(fault) } }
    for operation in 0..<3 {
        autoreleasepool { metadataMutationStillDrains(operation, sibling: false) }
    }
    for operation in 0..<3 {
        autoreleasepool { metadataMutationStillDrains(operation, sibling: true) }
    }
}

// MARK: - Running the cases

/// -[FSItem tryReclaimWithBlock:] as the kernel accepts every reclaim.
nonisolated(unsafe) private let acceptReclaim:
    @convention(block) (FSItem, @convention(block) () -> Void) -> Bool = {
        _, block in
        block()
        return true
    }

@main
private enum RotorFSVolumeConcurrencyTests {
    static func main() {
        checkReplyGetters()
        checkGuardedBuffer()
        startBroker()
        guard
            let reclaimMethod = class_getInstanceMethod(
                FSItem.self, NSSelectorFromString("tryReclaimWithBlock:"))
        else { fail("FSKit's reclaim is there to replace") }
        let systemReclaim = method_setImplementation(
            reclaimMethod, imp_implementationWithBlock(acceptReclaim))
        // The default mode runs these in this order, and the concurrent-volume
        // mode the concurrent reads; naming cases runs those alone, as a
        // mutation run of one behavior does.
        let barrierCases: [(String, () -> Void)] = [
            ("readerShellTests", readerShellTests),
            ("metadataOtherFileProgress", metadataOtherFileProgress),
            (
                "metadataCloseOnlyItsFile",
                {
                    metadataCloseOnlyItsFile(reclaim: false, sibling: false)
                    metadataCloseOnlyItsFile(reclaim: true, sibling: false)
                    metadataCloseOnlyItsFile(reclaim: false, sibling: true)
                    metadataCloseOnlyItsFile(reclaim: true, sibling: true)
                }
            ),
            ("metadataCloseWaitsForSpeculation", metadataCloseWaitsForSpeculation),
            ("metadataCloseRetiresItsSpeculation", metadataCloseRetiresItsSpeculation),
            (
                "metadataFailureKeepsSiblingDMA",
                {
                    metadataFailureKeepsSiblingDMA(payload: false)
                    metadataFailureKeepsSiblingDMA(payload: true)
                }
            ),
            (
                "metadataCompletedFamilyCannotFailRebind",
                {
                    metadataCompletedFamilyCannotFailRebind(sibling: false)
                    metadataCompletedFamilyCannotFailRebind(sibling: true)
                }
            ),
            (
                "metadataSiblingProgressesWithBothLanesHeld",
                metadataSiblingProgressesWithBothLanesHeld
            ),
            ("metadataSiblingAttachFailure", metadataSiblingAttachFailure),
            ("metadataStopCancelsBlockedTransaction", metadataStopCancelsBlockedTransaction),
            (
                "metadataSiblingFailureRetainsBothLanes",
                {
                    for fault in 0...4 {
                        autoreleasepool { metadataSiblingFailureRetainsBothLanes(fault) }
                    }
                }
            ),
            (
                "metadataMutationStillDrains",
                {
                    for sibling in [false, true] {
                        for operation in 0..<3 {
                            autoreleasepool {
                                metadataMutationStillDrains(operation, sibling: sibling)
                            }
                        }
                    }
                }
            ),
        ]
        let arguments = Array(CommandLine.arguments.dropFirst())
        let concurrent = arguments == ["concurrent-volume"]
        let concurrentCases = concurrentReadCases()
        let cases = concurrent ? concurrentCases : barrierCases
        let named = concurrent ? [] : Set(arguments)
        let known = Set((barrierCases + concurrentCases).map(\.0))
        check(named.isSubset(of: known), "no case is named \(named.subtracting(known).sorted())")
        if named.isEmpty {
            if concurrent {
                for (_, run) in cases { autoreleasepool { run() } }
            } else {
                autoreleasepool { readerShellTests() }
                print("The extension's reader passed")
                autoreleasepool { metadataFileBarrierTests() }
            }
        } else {
            for (name, run) in barrierCases + concurrentCases where named.contains(name) {
                autoreleasepool { run() }
            }
        }
        method_setImplementation(reclaimMethod, systemReclaim)
        removeTemporaryPaths()
        if !named.isEmpty {
            print("RotorFSVolumeConcurrencyTests passed: \(named.sorted().joined(separator: ", "))")
        } else if concurrent {
            print(
                "RotorFSVolumeConcurrencyTests concurrent-volume passed: lane overlap, bytes, barriers, "
                    + "failure, lifetimes, reentry and verified replies")
        } else {
            print(
                "RotorFSVolumeConcurrencyTests passed: the extension's reader and the metadata file barriers"
            )
        }
    }
}
