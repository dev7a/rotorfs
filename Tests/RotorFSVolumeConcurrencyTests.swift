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
// Agent's link under several mounted folders, then the metadata file
// barriers below, with the metadata sibling's peers
// (RotorFSVolumeMetadataChannel.swift). Each volume runs over production Rust
// readers whose control channels this executable serves on socket pairs,
// owned by fixtures (StripeReader), whose RDMA lanes attach to the Agent's
// link, hosted in this process over made-up verbs
// (RotorFSVolumeVerbs.swift), and a credential broker in this process
// (RotorFSVolumeBroker.swift). Naming cases on the command line runs those
// alone.
//
// One effect of the kernel's own is replaced for the whole run, through the
// Objective-C runtime, since no test can make the kernel take it:
// -[FSItem tryReclaimWithBlock:], which runs the block.

// MARK: - The extension's reader

/// The extension's reader as the mount runs it, which no other case here
/// runs unmodified. An RDMA primary connects through RotorFSShareReader over
/// the region its credential names: its lane attaches to the Agent's link,
/// which the Agent's part makes on the device the route names, the one
/// device of that name whose port carries the route's GID, and the reader
/// opens no device and makes no queue pair. The share's name it reports
/// keeps a leading byte-order mark, as the broker client's decoding of the
/// credential's name does, which the mount compares it with. A lane admitted
/// through RotorFSReaderAdmitLanes connects as the reader's lane, over the
/// lane credential's route: its hello sends that route's GIDs and the ID of
/// the link the broker attached it to, which is made on that route's
/// device.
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
    // The Agent's part attaches the primary's lane to the link to the peer
    // over the primary's route, which it makes on the device of that route
    // among the offered ones, and relays the lane's control channel.
    let agentPeer = AgentPeer()
    let queuePairs = queuePairsCreated.load(ordering: .sequentiallyConsistent)
    let primaryLane = agentLane(to: agentPeer, trust: trust, share: share)
    let (primaryEnd, primaryPeer) = (primaryLane.readerEnd, primaryLane.peer)
    let primaryServed = serveRDMALane(
        primaryPeer, trust: trust, share: share, name: name, count: 2, index: 0, client: clientGID,
        server: serverGID)
    var reader: RotorFSShareReader?
    let setup = RotorFSShareReader.Setup(
        trust: trust, share: share, connection: connection, brokerSocket: brokerSocketPath(),
        brokerPID: getpid(), brokerRoot: brokerRoot(), telemetryPath: "", device: "rdma_test",
        clientGID: clientGID, serverGID: serverGID, write: false, tcp: false, lanes: 2,
        region: primaryLane.folder.region)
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
            "the primary's link is made on its route's device, selected and proved once")
        check(
            devices[0].selections.load(ordering: .sequentiallyConsistent) == 0
                && devices[2].selections.load(ordering: .sequentiallyConsistent) == 0,
            "no other device")
        check(
            queuePairsCreated.load(ordering: .sequentiallyConsistent) == queuePairs + 1,
            "the primary's lane has one queue pair, its link's")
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
        credential.peer = agentPeer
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
            "the lane's link is made on its route's device, selected and proved once")
        check(
            devices[0].selections.load(ordering: .sequentiallyConsistent) == 0
                && devices[1].selections.load(ordering: .sequentiallyConsistent) == 1,
            "no other device")
        check(
            queuePairsCreated.load(ordering: .sequentiallyConsistent) == queuePairs + 2,
            "a link's queue pair for each route, and none of a reader's")
        primary.invalidate()
    }
    reader = nil
    for served in [primaryServed, laneServed] {
        awaitSignal(served, "each lane's server sees its channel end")
    }
    _ = Darwin.close(primaryPeer)
    _ = Darwin.close(lanePeer)
    // Each lane's relay ended with its channel, the Agent's part let the
    // lane go, and the link its last lane left retired.
    primaryLane.folder.awaitReleased()
    for device in devices {
        device.awaitNoQueuePair("each link retires once its last lane left it")
    }
    offerDevices([])
}

// MARK: - The metadata file barriers

/// A reader whose prefetch a case holds in its DMA: the first group of cells
/// its lane's server sends once the case armed the gate.
final class MetadataPrefetchReader: StripeReader, @unchecked Sendable {
    let gatePrefetch = Atomic<Bool>(false)
    let dmaActive = Atomic<Bool>(false)
    let requests = Counter()
    @Guarded var arrived: DispatchSemaphore? = nil
    @Guarded var released: DispatchSemaphore? = nil

    override func observeReadRequest(_ record: ReadRecord) { requests.add() }

    override func groupArrives(wait: Bool) -> Bool {
        guard gatePrefetch.load(ordering: .sequentiallyConsistent) else { return true }
        // The prefetch's DMA is in flight once its client polls with nothing
        // posted since its last poll: a client that may have a cell to send
        // first sends it.
        guard wait else { return false }
        gatePrefetch.store(false, ordering: .sequentiallyConsistent)
        dmaActive.store(true, ordering: .sequentiallyConsistent)
        arrived?.signal()
        return true
    }

    /// The held prefetch lands once the case released it.
    override func groupMayLand() -> Bool {
        guard dmaActive.load(ordering: .sequentiallyConsistent) else { return true }
        return released!.wait(timeout: .now()) == .success
    }

    override func groupAbandonment() -> @Sendable () -> Void {
        { [weak self] in self?.dmaActive.store(false, ordering: .sequentiallyConsistent) }
    }

    override func completeGroup(batch: Bool) -> Bool {
        dmaActive.store(false, ordering: .sequentiallyConsistent)
        return true
    }
}

/// A volume over a session whose metadata its control's server answers, with
/// one file, "fixture", looked up and opened.
private func prefetchVolume(_ reader: some ReaderOwner) -> (volume: FSVolume, file: RotorFSFileItem) {
    let volume = makeVolume(reader, root: directoryFacts(), name: "metadata-prefetch")
    guard let file = lookup(volume, root(volume), "fixture") else {
        fail("the fixture is found")
    }
    check(open(volume, file) == nil, "the fixture opens")
    return (volume, file)
}

/// The session's metadata for a prefetch volume: every file is the fixture,
/// of `size` bytes, and `close` sees each Close.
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
    let (reader, peer) = rdmaSession(MetadataPrefetchReader.self)
    let size = UInt64(66 * payloadBytes)
    openHandle(reader, peer, handle: 123, size: size, allocated: 0)
    openHandle(reader, peer, handle: 456, size: size, allocated: 0)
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
    let (reader, peer) = rdmaSession(MetadataPrefetchReader.self)
    let size = UInt64(66 * payloadBytes)
    openHandle(reader, peer, handle: 123, size: size, allocated: 0)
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
    // Nothing here fails, and each call above replied after its own work.
    check(f.gate.controlRetirements.count == 0, "nothing retired")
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
    f.volumeCondition.drainEntered()
    if reclaim {
        handler(f.volume).reclaimItem(f.file) { error in
            check(error == nil, "the reclaim succeeds")
            closed.signal()
        }
    } else {
        handler(f.volume).close(f.file, context: testContext()) { closed.signal() }
    }
    awaitSignal(f.volumeCondition.executorEntered, "the close waits for the first file's read")
    check(f.gate.closes.count == closes && !arrived(closed), "the close waits for its file's read")
    f.gate.releaseNext(0)
    awaitSignal(doneA)
    awaitSignal(closed)
    check(f.gate.closes.count == closes + 1, "the close reaches the server")
    if let channel { check(channel.closes.count == 1, "the sibling carried the close") }
    check(f.file.file.handle == 0, "the closed file holds no handle")
    check(!arrived(doneB), "the second file's read is still held")
    // Nothing here fails, and each call above replied after its own work.
    check(f.gate.controlRetirements.count == 0, "nothing retired")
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
    // The failure that would retire the controls ends before the reply.
    check(
        held.object != nil && f.gate.controlRetirements.count == 0,
        "the held read keeps its buffer and lanes")
    let stopped = DispatchSemaphore(value: 0)
    f.volumeCondition.drainEntered()
    handler(f.volume).deactivateVolume(options: []) { _ in stopped.signal() }
    awaitSignal(f.volumeCondition.executorEntered, "the stop waits for the held read")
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
    f.volumeCondition.drainEntered()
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
        awaitSignal(
            f.volumeCondition.executorEntered, "the mutation waits for the first file's read")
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
    // starts, a second with no link gone, and then meets the failure. The
    // raw clock holds from before the failure, so the hold lasts until the
    // case moves the clock past its settle, and the settle's job waits for
    // the case to queue it once both old controls retired.
    let clock = RawClock()
    let settle = holdingDelays(on: executor(f.volume))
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
    awaitSignal(settle.kept, "the failure holds the volume and schedules its settle")
    f.awaitConnectedControlsRetired("both old controls retire during the hold")
    check(gate.controlRetirements.count == 2, "both old controls retired during the hold")
    check(!arrived(entered), "the old read waits out the hold")
    clock.advance(by: laneLossSettle)
    settle.end()
    awaitSignal(entered)
    clock.release()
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
    // The replacement lane's reads leave on its link's queue pair: after the
    // resume's check of the share's case format, only doorbells reach its
    // control before its end. An RDMA resume attaches the metadata sibling
    // its credential names, whichever served the old session.
    let (peer, peerDone, newChannel) = rebindOverRDMA(f)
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
    if sibling {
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
    if sibling {
        reader.metadataFailedWatch = watch
        newChannel.disconnect()
        awaitSignal(watch)
        newChannel.finish()
        reader.metadataFailedWatch = nil
    } else {
        reader.failedWatch = watch
        check(shutdown(peer, SHUT_RDWR) == 0, "the new control ends")
        awaitSignal(watch)
        newChannel.finish()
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

// MARK: - The Agent's link

/// A reader whose lane's server fills its cells from the whole file oracle,
/// and whose next group of cells a case can hold at its gate.
final class LinkReader: StripeReader, @unchecked Sendable {
    let holdNext = Atomic<Bool>(false)
    private let held = Atomic<Bool>(false)
    @Guarded var arrived: DispatchSemaphore? = nil
    @Guarded var released: DispatchSemaphore? = nil

    override func groupArrives(wait: Bool) -> Bool {
        guard holdNext.load(ordering: .sequentiallyConsistent) else { return true }
        guard wait else { return false }
        holdNext.store(false, ordering: .sequentiallyConsistent)
        held.store(true, ordering: .sequentiallyConsistent)
        arrived?.signal()
        return true
    }

    override func groupMayLand() -> Bool {
        guard held.load(ordering: .sequentiallyConsistent) else { return true }
        guard released!.wait(timeout: .now()) == .success else { return false }
        held.store(false, ordering: .sequentiallyConsistent)
        return true
    }

    override func groupAbandonment() -> @Sendable () -> Void {
        { [weak self] in self?.held.store(false, ordering: .sequentiallyConsistent) }
    }
}

/// One mounted folder of a peer: a volume over a session of one RDMA lane,
/// which the Agent's part attached to its link to the peer, with one file,
/// "fixture", the whole file oracle, looked up and opened.
private final class LinkedVolume: @unchecked Sendable {
    let trust = UUID()
    let share = UUID()
    let source = oracleSource()
    private(set) var reader: LinkReader?
    private(set) var folder: AgentFolder
    private(set) var volume: FSVolume?
    private(set) var file: RotorFSFileItem?
    private var peer: Int32
    private var served = DispatchSemaphore(value: 0)
    /// The metadata sibling a resume attached: its broker socket, the
    /// server's end of its channel and the signal of that server's end.
    private var sibling: (socket: String, peer: Int32, served: DispatchSemaphore)?

    private static let siblings = Atomic<Int>(0)

    init(from agentPeer: AgentPeer) {
        let session = linkSession(LinkReader.self, to: agentPeer, trust: trust, share: share)
        session.reader.source = source
        session.reader.stripeCount = 1
        session.reader.stripeIndex = 0
        reader = session.reader
        folder = session.folder
        peer = session.peer
        servePrefetchMetadata(peer, size: UInt64(source.count), close: { _ in }, done: served)
        let made = prefetchVolume(session.reader)
        volume = made.volume
        file = made.file
    }

    /// The lane's channel on its link, as the server drew it.
    var channel: UInt32 { reader!.verbs!.channel }

    /// The ID of the link the folder is attached to.
    var link: [UInt8] { bytes(of: folder.region.link) }

    /// Starts a read of `length` bytes at `offset`, and signals `done` once
    /// it replied: with the oracle's bytes, or with an error when `fails`.
    func read(_ offset: Int, _ length: Int, fails: Bool = false, _ done: DispatchSemaphore) {
        let buffer = output(length)
        let source = source
        startRead(volume!, file!, offset, buffer) { result, error in
            check(
                fails ? (result == nil && error != nil) : (result != nil && error == nil),
                "the read at \(offset) \(fails ? "fails" : "succeeds"): \(code(error))")
            if !fails { buffer.verify(source, offset: offset) }
            done.signal()
        }
    }

    /// A read of `length` bytes at `offset` that has replied.
    func settledRead(_ offset: Int, _ length: Int, fails: Bool = false) {
        let done = DispatchSemaphore(value: 0)
        read(offset, length, fails: fails, done)
        awaitSignal(done, "the read at \(offset) replies")
    }

    /// The metadata sibling a resume of the folder attaches, which an RDMA
    /// resume requires: its broker socket and the credential the broker
    /// answers there, whose channel a server of its own answers with the
    /// sibling's handshake and then the folder's metadata. A sibling's
    /// credential names no region.
    func resumedSibling() -> (socket: String, credential: BrokerCredential) {
        let number = Self.siblings.add(1, ordering: .sequentiallyConsistent).oldValue
        let socket = brokerSocket(named: String(format: "LM%04d", number))
        let (siblingEnd, siblingPeer) = socketPair()
        let credential = makeCredential(
            trust: trust, share: share, name: "Test", descriptor: siblingEnd, initialTCP: false)
        credential.dataLane = false
        let done = DispatchSemaphore(value: 0)
        let (trust, share, size) = (trust, share, UInt64(source.count))
        DispatchQueue.global(qos: .userInitiated).async {
            serveMetadataHandshake(
                siblingPeer, trust: trust, share: share,
                parentID: [UInt8](repeating: 0x41, count: Int(TLShareSessionIDBytes)),
                parentSecret: [UInt8](repeating: 0x42, count: Int(TLShareSessionSecretBytes)),
                writable: true, fault: 0, reached: nil, release: nil)
            servePrefetchMetadata(siblingPeer, size: size, close: { _ in }, done: done)
        }
        sibling = (socket, siblingPeer, done)
        return (socket, credential)
    }

    /// Resumes the folder's failed session as a granted resume does: the
    /// Agent's part attaches its lane to the link to `agentPeer`, which it
    /// makes when none is up, and the primary rebinds onto the credential,
    /// which names the sibling the case prepared (resumedSibling). Returns
    /// whether this resume's attach made the link.
    func resume(to agentPeer: AgentPeer) -> Bool {
        guard let reader, let sibling else { fail("the folder is mounted, its sibling ready") }
        check(reader.sessionFailed, "a resume follows a failed session")
        // The lane the resume replaces leaves the lost link first, as the
        // Agent's broker stops a relay before it attaches again.
        folder.detach()
        let lane = agentLane(to: agentPeer, trust: trust, share: share)
        let caseFormat = reader.fileSystemCaseFormat
        let size = UInt64(source.count)
        let resumed = serveRDMALane(
            lane.peer, trust: trust, share: share, name: Data("Test".utf8), count: 1, index: 0,
            client: clientGID, server: serverGID, readWrite: true
        ) { peer in
            // The resume checks the share's case format on its primary's
            // control. The folder's metadata then goes over its sibling,
            // and what a close synchronizes over the primary's.
            if caseFormat != 0 {
                let request = readRequest(peer, TLShareOperationStatFS)
                var answer = response(for: request)
                answer.mode = caseFormat.bigEndian
                check(sendRecord(peer, answer), "the StatFS reply")
            }
            let done = DispatchSemaphore(value: 0)
            servePrefetchMetadata(peer, size: size, close: { _ in }, done: done)
            done.wait()
        }
        let credential = makeCredential(
            trust: trust, share: share, name: "Test", descriptor: lane.readerEnd, initialTCP: false)
        credential.metadataSocket = sibling.socket
        credential.folder = lane.folder
        let refusal = reader.rebind(credential)
        check(
            refusal == nil,
            "the folder's primary rebinds: \(refusal?.code ?? 0) "
                + "\(refusal?.message.map { String(cString: $0) } ?? "")")
        reader.bindLane(takeServedLane(lane.peer))
        // The session's first control ended with the rebind, and its relay
        // and its place on the lost link with it.
        awaitSignal(served, "the first control's server ends")
        _ = Darwin.close(peer)
        folder.awaitReleased()
        check(folder.nameIsGone, "a released folder's region has no name")
        let made = lane.folder.madeLink
        folder = lane.folder
        peer = lane.peer
        served = resumed
        return made
    }

    /// Ejects the folder: its volume stops and its reader goes, its control
    /// channel and the Agent's relay end, and the Agent's part lets its
    /// place on the link go.
    func eject() {
        guard let volume, let reader else { fail("the folder is mounted") }
        stop(volume)
        reader.invalidate()
        self.volume = nil
        file = nil
        self.reader = nil
        awaitSignal(served, "the folder's server sees its control end")
        _ = Darwin.close(peer)
        if let sibling {
            awaitSignal(sibling.served, "the sibling's server sees its channel end")
            _ = Darwin.close(sibling.peer)
        }
        folder.awaitReleased()
        check(folder.nameIsGone, "a released folder's region has no name")
    }
}

/// Two folders mounted from one peer over one route share one link: the
/// second folder's attach makes no queue pair, both lanes are channels of
/// the first's, and both read at once.
private func linkSharedByVolumes() {
    let agentPeer = AgentPeer()
    let created = queuePairsCreated.load(ordering: .sequentiallyConsistent)
    let first = LinkedVolume(from: agentPeer)
    let second = LinkedVolume(from: agentPeer)
    check(
        queuePairsCreated.load(ordering: .sequentiallyConsistent) == created + 1
            && first.folder.madeLink && !second.folder.madeLink,
        "two folders of one peer share one queue pair, which the first's attach made")
    let device = linkDevice(first.link)
    check(
        first.link == second.link && first.channel != second.channel
            && device.transfers.channels == 2 && device.carriesQueuePair,
        "each folder's lane is a channel of its own on the one link")
    check(
        first.reader!.deviceName == "rdma_test" && second.reader!.deviceName == "rdma_test",
        "a reader names its route's device")
    let done = DispatchSemaphore(value: 0)
    for index in 0..<4 {
        first.read(index * 3 * payloadBytes, 2 * payloadBytes, done)
        second.read((index * 3 + 1) * payloadBytes, 2 * payloadBytes, done)
    }
    for _ in 0..<8 { awaitSignal(done, "both folders read over the one link") }
    check(
        !first.reader!.sessionFailed && !second.reader!.sessionFailed
            && queuePairsCreated.load(ordering: .sequentiallyConsistent) == created + 1,
        "the reads made no queue pair")
    first.eject()
    second.eject()
    device.awaitNoQueuePair("the link retires with its last folder")
}

/// A folder ejected while another of the same peer reads leaves the link up
/// and the other folder working: the read in flight completes, and more
/// follow. The last folder's leaving retires the link and destroys its
/// queue pair.
private func linkOutlivesAnEjectedVolume() {
    let agentPeer = AgentPeer()
    let created = queuePairsCreated.load(ordering: .sequentiallyConsistent)
    let leaving = LinkedVolume(from: agentPeer)
    let staying = LinkedVolume(from: agentPeer)
    let device = linkDevice(staying.link)
    leaving.settledRead(0, payloadBytes)
    // The staying folder's read is in flight, its cells held at its gate.
    let arrivedSignal = DispatchSemaphore(value: 0)
    let releasedSignal = DispatchSemaphore(value: 0)
    staying.reader!.arrived = arrivedSignal
    staying.reader!.released = releasedSignal
    staying.reader!.holdNext.store(true, ordering: .sequentiallyConsistent)
    let read = DispatchSemaphore(value: 0)
    staying.read(8 * payloadBytes, payloadBytes, read)
    awaitSignal(arrivedSignal, "the staying folder's read is in flight")
    let destroyed = queuePairsDestroyed.load(ordering: .sequentiallyConsistent)
    leaving.eject()
    check(
        device.carriesQueuePair
            && queuePairsDestroyed.load(ordering: .sequentiallyConsistent) == destroyed
            && !staying.reader!.sessionFailed && !arrived(read),
        "the link stays up for the folder still on it, whose read is still in flight")
    releasedSignal.signal()
    awaitSignal(read, "the read in flight completes")
    staying.settledRead(20 * payloadBytes, 2 * payloadBytes)
    check(
        queuePairsCreated.load(ordering: .sequentiallyConsistent) == created + 1,
        "the staying folder reads on over the same queue pair")
    staying.eject()
    device.awaitNoQueuePair("the last folder's leaving retires the link")
    check(
        queuePairsDestroyed.load(ordering: .sequentiallyConsistent) == destroyed + 1,
        "the last folder's leaving destroys the link's queue pair")
}

/// A link that is lost fails every folder on it, each as a lost transport,
/// and each resumes onto a new link, which the resumes make once however
/// they race: the queue pair of the lost link is destroyed once its folders
/// let it go, and both folders read again.
private func lostLinkResumesOnce() {
    let agentPeer = AgentPeer()
    let folders = [LinkedVolume(from: agentPeer), LinkedVolume(from: agentPeer)]
    let lost = linkDevice(folders[0].link)
    let lostLink = folders[0].link
    for folder in folders { folder.settledRead(0, payloadBytes) }
    let created = queuePairsCreated.load(ordering: .sequentiallyConsistent)
    let destroyed = queuePairsDestroyed.load(ordering: .sequentiallyConsistent)
    // The queue pair fails, as one whose cable was pulled does.
    lost.transfers.failPolls()
    for folder in folders {
        // A range no read-ahead holds.
        folder.settledRead(30 * payloadBytes, payloadBytes, fails: true)
        check(folder.reader!.sessionFailed, "the lost link failed the folder's session")
    }
    check(
        queuePairsCreated.load(ordering: .sequentiallyConsistent) == created,
        "a failed folder makes no queue pair")
    // Both folders resume at once, each with the metadata sibling an RDMA
    // resume attaches.
    var siblings: [String: BrokerCredential] = [:]
    for folder in folders {
        let sibling = folder.resumedSibling()
        siblings[sibling.socket] = sibling.credential
    }
    let table = siblings
    let outer = swapBrokerSpy(BrokerSpy { socket, _, _, _ in table[socket] })
    let made = [Box(false), Box(false)]
    let resumed = DispatchSemaphore(value: 0)
    for (folder, made) in zip(folders, made) {
        Thread.detachNewThread {
            made.value = folder.resume(to: agentPeer)
            resumed.signal()
        }
    }
    for _ in folders { awaitSignal(resumed, "each folder resumes") }
    swapBrokerSpy(outer)
    check(
        queuePairsCreated.load(ordering: .sequentiallyConsistent) == created + 1
            && made.filter(\.value).count == 1,
        "the resumes made one new link between them")
    check(
        folders[0].link == folders[1].link && folders[0].link != lostLink
            && folders[0].channel != folders[1].channel,
        "both folders are channels of the new link")
    lost.awaitNoQueuePair("the lost link's queue pair is destroyed once its folders let it go")
    check(
        queuePairsDestroyed.load(ordering: .sequentiallyConsistent) == destroyed + 1,
        "the lost link's queue pair is the one destroyed")
    for folder in folders {
        check(!folder.reader!.sessionFailed, "the folder's session runs again")
        folder.settledRead(30 * payloadBytes, 2 * payloadBytes)
    }
    let device = linkDevice(folders[0].link)
    for folder in folders { folder.eject() }
    device.awaitNoQueuePair("the new link retires with its last folder")
}

private func agentLinkTests() {
    linkSharedByVolumes()
    linkOutlivesAnEjectedVolume()
    lostLinkResumesOnce()
    linkCarriesMoreFoldersThanAPortHasQueuePairs()
    linkRefusedWhileThePortHasNoQueuePair()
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
        keepReadWarmthOff()
        checkGuardedBuffer()
        startBroker()
        installAgentLinks()
        guard
            let reclaimMethod = class_getInstanceMethod(
                FSItem.self, NSSelectorFromString("tryReclaimWithBlock:"))
        else { fail("FSKit's reclaim is there to replace") }
        let systemReclaim = method_setImplementation(
            reclaimMethod, imp_implementationWithBlock(acceptReclaim))
        // Folder updates and removals read off, so no volume of the run
        // ticks: a tick's poll of the change journal runs on the executor,
        // and would wait there behind a stream a case holds.
        nameRunAppGroup()
        let switches = UserDefaults(suiteName: folderUpdatesSuite)!
        switches.set(false, forKey: RotorFSVolumeFolderUpdatesKey)
        switches.set(false, forKey: RotorFSVolumeRemovalsKey)
        // A link waits far longer for a quiet peer, and a lane's port for
        // its link, than any case holds a lane's cells at a gate of its own.
        RotorFSSetPeerWait(600)
        // The default mode runs these in this order, and the concurrent-volume
        // mode the concurrent reads; naming cases runs those alone, as a
        // mutation run of one behavior does.
        let barrierCases: [(String, () -> Void)] = [
            ("readerShellTests", readerShellTests),
            ("linkSharedByVolumes", linkSharedByVolumes),
            ("linkOutlivesAnEjectedVolume", linkOutlivesAnEjectedVolume),
            ("lostLinkResumesOnce", lostLinkResumesOnce),
            (
                "linkCarriesMoreFoldersThanAPortHasQueuePairs",
                linkCarriesMoreFoldersThanAPortHasQueuePairs
            ),
            ("linkRefusedWhileThePortHasNoQueuePair", linkRefusedWhileThePortHasNoQueuePair),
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
                autoreleasepool { agentLinkTests() }
                print("The Agent's link passed")
                autoreleasepool { metadataFileBarrierTests() }
            }
        } else {
            for (name, run) in barrierCases + concurrentCases where named.contains(name) {
                autoreleasepool { run() }
            }
        }
        method_setImplementation(reclaimMethod, systemReclaim)
        forgetRunAppGroup()
        checkReadWarmthStayedOff()
        removeTemporaryPaths()
        if !named.isEmpty {
            print("RotorFSVolumeConcurrencyTests passed: \(named.sorted().joined(separator: ", "))")
        } else if concurrent {
            print(
                "RotorFSVolumeConcurrencyTests concurrent-volume passed: lane overlap, bytes, barriers, "
                    + "failure, lifetimes, reentry and verified replies")
        } else {
            print(
                "RotorFSVolumeConcurrencyTests passed: the extension's reader, the Agent's link and "
                    + "the metadata file barriers")
        }
    }
}

// MARK: - More folders than a port has queue pairs

// A Thunderbolt port gives all the processes of a Mac three queue pairs
// between them. The two cases below are the Agent's side of that budget:
// however many folders a Mac mounts from a peer, they are channels of one
// link, on one queue pair; and a port that has no queue pair to give refuses
// the link with an error of its own, which the Agent tells from every other.

/// Five folders mounted from one peer over one route, more than the port has
/// queue pairs, are five channels of one link. The first folder's attach
/// makes the link's queue pair and no other attach makes one. Every folder
/// reads at once, several reads each, and each read's bytes are the file's.
/// The folders are then ejected one by one: the link stays up, with its
/// queue pair, while a folder is on it, and the folders still mounted read
/// on. The last folder's leaving retires the link and destroys the one
/// queue pair.
private func linkCarriesMoreFoldersThanAPortHasQueuePairs() {
    let agentPeer = AgentPeer()
    let created = queuePairsCreated.load(ordering: .sequentiallyConsistent)
    let destroyed = queuePairsDestroyed.load(ordering: .sequentiallyConsistent)
    let folders = (0..<5).map { _ in LinkedVolume(from: agentPeer) }
    check(
        queuePairsCreated.load(ordering: .sequentiallyConsistent) == created + 1
            && folders.map(\.folder.madeLink) == [true, false, false, false, false],
        "five folders of one peer share one queue pair, which the first's attach made")
    let device = linkDevice(folders[0].link)
    check(
        Set(folders.map(\.link)).count == 1 && Set(folders.map(\.channel)).count == folders.count
            && device.transfers.channels == folders.count && device.carriesQueuePair,
        "each folder's lane is a channel of its own on the one link")
    let done = DispatchSemaphore(value: 0)
    var reads = 0
    for round in 0..<4 {
        for (index, folder) in folders.enumerated() {
            folder.read((round * 7 + index) * payloadBytes, 2 * payloadBytes, done)
            reads += 1
        }
    }
    for _ in 0..<reads { awaitSignal(done, "every folder reads over the one link") }
    check(
        folders.allSatisfy { !$0.reader!.sessionFailed }
            && queuePairsCreated.load(ordering: .sequentiallyConsistent) == created + 1
            && queuePairsDestroyed.load(ordering: .sequentiallyConsistent) == destroyed,
        "the reads made no queue pair, and ended none")
    for (index, folder) in folders.enumerated() {
        check(
            device.carriesQueuePair
                && queuePairsDestroyed.load(ordering: .sequentiallyConsistent) == destroyed,
            "the link is up while a folder is on it")
        folder.eject()
        for staying in folders[(index + 1)...] {
            check(!staying.reader!.sessionFailed, "an eject fails no other folder")
            staying.settledRead((20 + index) * payloadBytes, 2 * payloadBytes)
        }
    }
    device.awaitNoQueuePair("the last folder's leaving retires the link")
    check(
        queuePairsDestroyed.load(ordering: .sequentiallyConsistent) == destroyed + 1,
        "the last folder's leaving destroys the link's queue pair")
    check(
        queuePairsCreated.load(ordering: .sequentiallyConsistent) == created + 1,
        "the folders made one queue pair between them")
}

/// A port whose queue pairs are all taken refuses the link's: the made-up
/// device answers the queue pair's creation as librdma does there, with
/// ENOMEM. The attach fails with ENOMEM, which the Agent tells from every
/// other failure and answers by keeping the folder on a slower connection.
/// It hands out no folder and leaves no region and no queue pair. Once the
/// port has a queue pair to give, the next folder's attach makes the link,
/// and the folder mounts and reads.
private func linkRefusedWhileThePortHasNoQueuePair() {
    let agentPeer = AgentPeer()
    let created = queuePairsCreated.load(ordering: .sequentiallyConsistent)
    let destroyed = queuePairsDestroyed.load(ordering: .sequentiallyConsistent)
    queuePairRefusals.store(1, ordering: .sequentiallyConsistent)
    switch AgentFolder.attach(peer: agentPeer, route: fixtureRoute, trust: UUID(), share: UUID()) {
    case .success:
        fail("an attach whose queue pair the port refuses fails")
    case .failure(let error):
        check(
            error.code == .ENOMEM,
            "a refused queue pair is the attach's ENOMEM: \(error.code.rawValue)")
    }
    check(
        queuePairRefusals.load(ordering: .sequentiallyConsistent) == 0
            && queuePairsCreated.load(ordering: .sequentiallyConsistent) == created
            && queuePairsDestroyed.load(ordering: .sequentiallyConsistent) == destroyed,
        "the port refused the link's queue pair, and none was made")
    let folder = LinkedVolume(from: agentPeer)
    check(
        folder.folder.madeLink
            && queuePairsCreated.load(ordering: .sequentiallyConsistent) == created + 1,
        "the next attach makes the link, once the port has a queue pair to give")
    folder.settledRead(0, 2 * payloadBytes)
    let device = linkDevice(folder.link)
    folder.eject()
    device.awaitNoQueuePair("the link retires with its folder")
}
