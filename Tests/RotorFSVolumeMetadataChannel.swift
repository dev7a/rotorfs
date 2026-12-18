import Darwin
import Dispatch
import FSKit
import Foundation
import RotorFSCore
import Synchronization

// The metadata sibling's peers. Each models the decrypted broker relay and
// the server's effects; the production client attaches the sibling and runs
// its transactions. The server's authorization and its shared filesystem
// ownership are tested in Rust.

private typealias PollFunction =
    @convention(c) (UnsafeMutablePointer<pollfd>?, nfds_t, Int32) -> Int32
private let systemPoll = systemFunction("poll", as: PollFunction.self)

/// While set, a wait in poll(2) on the armed metadata control
/// (`metadataControl`) has no deadline: only its descriptors end it.
let armedControlWaitsUnbounded = Atomic<Bool>(false)

/// The waits in poll(2) on the armed metadata control that ended with a
/// descriptor ready.
let armedControlWakes = Atomic<Int>(0)

/// poll(2), which the static linker binds this executable's own calls to,
/// the Rust core's included: a wait on the armed metadata control waits
/// without a deadline while a case asks it to, and each such wait that ends
/// with a descriptor ready is counted.
@_cdecl("poll")
func rotorFSMetadataPoll(
    _ descriptors: UnsafeMutablePointer<pollfd>?, _ count: nfds_t, _ timeout: Int32
) -> Int32 {
    let armed = metadataControl.armed
    let watched =
        armed >= 0 && timeout != 0
        && UnsafeBufferPointer(start: descriptors, count: Int(count)).contains { $0.fd == armed }
    let unbounded = watched && armedControlWaitsUnbounded.load(ordering: .sequentiallyConsistent)
    let ready = systemPoll(descriptors, count, unbounded ? -1 : timeout)
    if watched && ready > 0 { armedControlWakes.add(1, ordering: .sequentiallyConsistent) }
    return ready
}

/// A metadata sibling's server: the sibling's handshake with its primary's
/// session, then metadata on the fixture's files, each reply with the fault
/// a case sets for the next one (1 a damaged magic, 2 another request's ID,
/// 3 ESTALE then the channel's end, 4 a lookup's name led by a NUL, 5 no
/// reply until the reader ends the channel).
final class MetadataPeer: @unchecked Sendable {
    private(set) var peer: Int32
    let calls = Counter()
    let closes = Counter()
    let retiredControls = Counter()
    /// Signalled at each retirement of the sibling's control.
    let retired = DispatchSemaphore(value: 0)
    let nextFault = Atomic<Int>(0)
    let helloSeen = DispatchSemaphore(value: 0)
    let allowConfig = DispatchSemaphore(value: 0)
    let configured = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    let responseHeld = DispatchSemaphore(value: 0)
    let responseCancelled = DispatchSemaphore(value: 0)
    let credential: BrokerCredential
    let gate: Gate

    init(fixture: ConcurrentFixture, configFault fault: Int) {
        check(fault <= 3, "a configuration fault")
        let (readerEnd, peer) = socketPair()
        self.peer = peer
        gate = fixture.gate
        let primary = fixture.lanes[0]
        let writable = primary.shareWritable
        // The fixture is set up after the primary's handshake, while nothing
        // rebinds it, so its session ID and secret stay put through the copy.
        let parentID = bytes(of: primary.metadataState.pointee.sessionID)
        let parentSecret = bytes(of: primary.metadataState.pointee.sessionSecret)
        credential = makeCredential(
            trust: fixture.trust, share: fixture.share, name: "Test", descriptor: readerEnd,
            initialTCP: false)
        credential.readWrite = writable
        credential.metadataSocket = nil
        // A sibling carries no cells: its credential names no region.
        credential.dataLane = false
        check(credential.readLaneSockets.isEmpty, "a sibling's credential names no lanes")
        metadataControl.arm(readerEnd)
        metadataControlRetirement.install { [weak self] _ in
            guard let self else { fail("the sibling's peer outlives its control") }
            retiredControls.add()
            retired.signal()
        }
        let trust = fixture.trust
        let share = fixture.share
        let size = UInt64(fixture.source.count)
        // The peer holds itself until its descriptor reaches its end.
        DispatchQueue.global(qos: .userInitiated).async {
            autoreleasepool {
                serveMetadataHandshake(
                    peer, trust: trust, share: share, parentID: parentID,
                    parentSecret: parentSecret,
                    writable: writable, fault: fault, reached: self.helloSeen,
                    release: self.allowConfig)
                self.configured.signal()
                if fault != 0 {
                    var byte: UInt8 = 0
                    check(recv(peer, &byte, 1, 0) <= 0, "the reader ends a refused sibling")
                    self.finished.signal()
                    return
                }
                self.serve(size: size)
                self.finished.signal()
            }
        }
    }

    private func serve(size: UInt64) {
        var previous: UInt64 = 0
        while let request = nextRequest(peer) {
            check(
                host32(request.magic) == UInt32(TLShareRequestMagic)
                    && host32(request.version) == UInt32(TLShareProtocolVersion),
                "a sibling request's framing")
            let requestID = host64(request.requestID)
            check(requestID == previous + 1, "the sibling's request IDs follow each other")
            previous = requestID
            let operation = host32(request.operation)
            let pathLength = Int(host32(request.pathLength))
            check(
                request.reserved == 0 && request.secondPathLength == 0
                    && pathLength <= TLShareMaximumPathBytes, "a sibling request's paths")
            guard let pathBytes = receiveBytes(peer, pathLength) else { fail("the request's path") }
            let path = String(decoding: pathBytes, as: UTF8.self)
            var handle = host64(request.handle)
            let other = handle == 124 || path.hasSuffix("second")
            var answer = response(for: request)
            if operation == TLShareOperationChanges.rawValue {
                // The suite reads the removals and folder-updates switches
                // off, so no volume polls the change journal; a poll would
                // find that this share keeps none, and counts as no call
                // and takes no fault.
                answer.status = wire32(ENOTSUP)
                if !sendRecord(peer, answer) { return }
                continue
            }
            answer.itemType = wire32(TLShareItemTypeFile)
            answer.itemID = wire64(other ? 3 : 2)
            answer.parentID = wire64(1)
            answer.size = size.bigEndian
            answer.allocatedSize = size.bigEndian
            answer.mode = wire32(0o600)
            answer.linkCount = wire32(1)
            gate.locked {
                switch operation {
                case TLShareOperationOpen.rawValue:
                    // A file a batch is about to be written to is opened
                    // for writing too.
                    let flags = host32(request.flags)
                    check(
                        handle == 0
                            && (flags == UInt32(TLShareRequestFlagOpenRead)
                                || flags
                                    == UInt32(TLShareRequestFlagOpenRead)
                                    | UInt32(TLShareRequestFlagOpenWrite)),
                        "a sibling opens for reading, or for writing too")
                    handle = other ? 124 : 123
                    gate.handles.insert(handle)
                    answer.handle = handle.bigEndian
                case TLShareOperationClose.rawValue:
                    check(gate.handles.contains(handle), "a sibling closes an open handle")
                    gate.handles.remove(handle)
                    gate.closes.add()
                    closes.add()
                case TLShareOperationStat.rawValue, TLShareOperationSynchronize.rawValue:
                    check(gate.handles.contains(handle), "a sibling names an open handle")
                case TLShareOperationLookup.rawValue:
                    answer.payloadLength = wire32(other ? 6 : 7)
                case TLShareOperationStatFS.rawValue:
                    gate.samples.add()
                    answer.mode = wire32(TLShareCaseSensitive)
                    answer.allocatedSize = wire64(4096)
                    answer.totalBytes = wire64(UInt64(1) << 40)
                    answer.freeBytes = wire64(UInt64(1) << 39)
                default:
                    fail("data or a mutation sent on the metadata-only control")
                }
                calls.add()
                gate.metadata.add()
                gate.condition.broadcast()
            }
            // A lookup's answer a case keeps back (Gate.holdLookup).
            if operation == TLShareOperationLookup.rawValue
                && gate.holdLookup.exchange(false, ordering: .sequentiallyConsistent)
            {
                gate.lookupArrived.signal()
                awaitSignal(gate.lookupReleased, "the case releases the lookup's answer")
            }
            let fault = nextFault.exchange(0, ordering: .sequentiallyConsistent)
            if fault == 5 {
                responseHeld.signal()
                var byte: UInt8 = 0
                check(
                    recv(peer, &byte, 1, 0) <= 0, "the reader ends the held transaction's channel")
                responseCancelled.signal()
                return
            }
            switch fault {
            case 1: answer.magic = 0
            case 2: answer.requestID = (requestID + 1).bigEndian
            case 3: answer.status = wire32(ESTALE)
            default: check(fault == 0 || fault == 4, "a known reply fault")
            }
            if !sendRecord(peer, answer) { return }
            if fault == 3 {
                check(shutdown(peer, SHUT_RDWR) == 0, "the sibling's server ends its channel")
                return
            }
            if operation == TLShareOperationLookup.rawValue {
                var payload = Array((other ? "second" : "fixture").utf8)
                if fault == 4 { payload[0] = 0 }
                if !sendBytes(peer, payload) { return }
            } else {
                check(fault != 4, "a name fault answers a lookup")
            }
        }
    }

    func disconnect() {
        check(shutdown(peer, SHUT_RDWR) == 0, "the sibling's server ends its channel")
    }

    /// Waits for the sibling's server to end and its control to retire: the
    /// server can see its channel end before the reader closes its control,
    /// as when the case ends the channel from the server's side.
    func finish() {
        awaitSignal(finished, "the sibling's server ends")
        awaitSignal(retired, "the sibling's control retires")
        check(retiredControls.count == 1, "the sibling's control retires once")
        _ = Darwin.close(peer)
        peer = -1
        metadataControlRetirement.install(nil)
    }
}

/// Attaches a metadata sibling to the fixture's primary through the
/// production attachment, its configuration carrying `fault`.
func attachMetadata(_ fixture: ConcurrentFixture, fault: Int) -> MetadataPeer {
    let primary = fixture.lanes[0]
    let channel = MetadataPeer(fixture: fixture, configFault: fault)
    let socket = brokerSocket(named: "METADA")
    let requests = Counter()
    let connection = primary.identity[2]
    let writable = primary.shareWritable
    let credential = channel.credential
    let outer = swapBrokerSpy(
        BrokerSpy { path, access, requested, readerDescriptor in
            check(path == socket && requested == connection, "the sibling's broker request")
            check(
                access == (writable ? .readWrite : .readOnly),
                "the sibling asks for the share's access")
            check(requests.add() == 0, "the sibling asks once")
            // The reader's end of the exchange is its metadata control from
            // here on.
            metadataControl.arm(readerDescriptor)
            return credential
        })
    check(!fixture.lanes.isEmpty && fixture.lanes.count <= 2, "one or two lanes")
    // No reader holds a queue pair, and a reader that opened a device would
    // fail the case: an attachment makes neither.
    let queuePairs = queuePairsCreated.load(ordering: .sequentiallyConsistent)
    let completed = DispatchSemaphore(value: 0)
    let failure = Box<(any Error)?>(nil)
    let attached = Box(false)
    DispatchQueue.global(qos: .userInitiated).async {
        do {
            try primary.connectMetadataSocket(socket)
            attached.value = true
        } catch {
            failure.value = error
        }
        completed.signal()
    }
    awaitSignal(channel.helloSeen, "the sibling's hello")
    check(!arrived(completed), "the attachment waits for its configuration")
    channel.allowConfig.signal()
    awaitSignal(channel.configured, "the sibling's configuration")
    awaitSignal(completed, "the attachment returns")
    swapBrokerSpy(outer)
    check(
        attached.value == (fault == 0) && (fault != 0) == (failure.value != nil)
            && requests.count == 1,
        "the attachment's outcome for fault \(fault)")
    check(
        queuePairsCreated.load(ordering: .sequentiallyConsistent) == queuePairs,
        "a sibling makes no queue pair")
    check(
        primary.metadataState.pointee.laneCount == UInt32(fixture.lanes.count)
            && !primary.metadataState.pointee.tcp, "the family's lanes stay as they were")
    return channel
}

/// Rebinds the fixture's failed primary as a granted RDMA resume does: onto
/// a credential whose control channel a lane's server answers with the
/// handshake of a session of one lane, attached to the Agent's link, and
/// whose
/// metadata socket the broker answers with a sibling's credential, which the
/// rebind attaches. The resumed lane holds every stripe, and its control
/// carries the resume's check of the share's case format, then nothing but
/// doorbells. Returns the peer's end of the new control, the signal of its
/// server's end, and the sibling's peer.
func rebindOverRDMA(_ fixture: ConcurrentFixture) -> (
    peer: Int32, served: DispatchSemaphore, channel: MetadataPeer
) {
    let primary = fixture.lanes[0]
    let channel = MetadataPeer(fixture: fixture, configFault: 0)
    // Nothing holds this sibling's configuration back.
    channel.allowConfig.signal()
    let socket = brokerSocket(named: "METADA")
    let requests = Counter()
    let connection = primary.identity[2]
    let sibling = channel.credential
    let outer = swapBrokerSpy(
        BrokerSpy { path, access, requested, readerDescriptor in
            // The failed primary polls its own socket for a resume until
            // the rebind takes, ten times a second while its family's
            // failure settles: the broker has no credential for it there.
            if path == brokerSocketPath() {
                check(requested == connection, "the primary's own resume poll")
                return nil
            }
            check(
                path == socket && requested == connection && access == .readWrite,
                "the sibling's broker request")
            check(requests.add() == 0, "the sibling asks once")
            // The reader's end of the exchange is its metadata control from
            // here on.
            metadataControl.arm(readerDescriptor)
            return sibling
        })
    // The resume's credential comes with the lane's place on the Agent's
    // link and the reader's end of the Agent's relay.
    let lane = fixture.resumeLane()
    let (descriptor, peer) = (lane.readerEnd, lane.peer)
    borrowedControls[0].arm(descriptor)
    let caseFormat = primary.fileSystemCaseFormat
    let served = serveRDMALane(
        peer, trust: fixture.trust, share: fixture.share, name: Data("Test".utf8), count: 1,
        index: 0, client: clientGID, server: serverGID, readWrite: true
    ) { peer in
        // The resume checks the share's case format on its primary's control.
        if caseFormat != 0 {
            let request = readRequest(peer, TLShareOperationStatFS)
            var answer = response(for: request)
            answer.mode = caseFormat.bigEndian
            check(sendRecord(peer, answer), "the StatFS reply")
        }
        check(nextRequest(peer) == nil, "no request on the new control")
    }
    let credential = makeCredential(
        trust: fixture.trust, share: fixture.share, name: "Test", descriptor: descriptor,
        initialTCP: false)
    credential.metadataSocket = socket
    credential.folder = lane.folder
    check(primary.rebind(credential) == nil, "the primary rebinds")
    primary.bindLane(takeServedLane(peer))
    swapBrokerSpy(outer)
    awaitSignal(channel.configured, "the sibling's configuration")
    check(requests.count == 1 && !primary.sessionFailed, "the resume attached its sibling")
    fixture.expectedControlRetirements += 1
    primary.stripeCount = 1
    primary.stripeIndex = 0
    return (peer, served, channel)
}

/// A second attachment is refused before the broker is asked, which would
/// replace the relay; the attached sibling keeps serving.
private func duplicateAttachment(_ f: ConcurrentFixture, _ channel: MetadataPeer) {
    let (descriptor, peer) = socketPair()
    let duplicate = makeCredential(
        trust: f.trust, share: f.share, name: "Test", descriptor: descriptor, initialTCP: false)
    let reader = f.lanes[0]
    duplicate.readWrite = reader.shareWritable
    let exchanges = Counter()
    let outer = swapBrokerSpy(
        BrokerSpy { _, _, _, _ in
            exchanges.add()
            return duplicate
        })
    do {
        try reader.connectMetadataSocket(brokerSocket(named: "METADA"))
        fail("a second sibling attaches")
    } catch {
        check(code(error) == Int(EBUSY), "a second sibling is refused with EBUSY")
    }
    swapBrokerSpy(outer)
    // The broker replaces an existing relay before returning its credential:
    // the refusal precedes that exchange and leaves this unused channel owned.
    check(exchanges.count == 0 && duplicate.takeControlDescriptor() == descriptor, "no exchange")
    _ = Darwin.close(descriptor)
    checkPeerClosed(peer)
    _ = Darwin.close(peer)
    check(!reader.sessionFailed && channel.retiredControls.count == 0, "the attached sibling stays")
    guard let record = watchRecord(reader.queue(.metadataWatch)), let source = record.source else {
        fail("the sibling's watch source")
    }
    check(!source.isCancelled, "the sibling's watch stays armed")
    let before = channel.calls.count
    f.expire(f.secondFile)
    let stated = DispatchSemaphore(value: 0)
    requestAttributes(f.volume, f.secondFile, stated)
    awaitSignal(stated)
    check(channel.calls.count == before + 1 && !reader.sessionFailed, "the sibling serves metadata")
}

func metadataSiblingProgressesWithBothLanesHeld() {
    let f = ConcurrentFixture(secondFile: true)
    let channel = attachMetadata(f, fault: 0)
    duplicateAttachment(f, channel)
    close(f.volume, f.secondFile)
    check(channel.closes.count == 1, "the sibling closes the second file")
    var completed: [DispatchSemaphore] = []
    for lane in 0..<2 {
        let buffer = output(4096)
        let done = DispatchSemaphore(value: 0)
        completed.append(done)
        let offset = lane * stripeBytes
        concurrentRead(f, offset, buffer) { result, error in
            check(result != nil && error == nil, "lane \(lane)'s read")
            buffer.verify(f.source, offset: offset)
            if lane == 0 {
                let reentered = DispatchSemaphore(value: 0)
                requestAttributes(f.volume, f.secondFile, reentered)
                awaitSignal(reentered)
            }
            done.signal()
        }
        f.gate.waitForArrivals(1, lane: lane)
    }
    let before = channel.calls.count
    check(open(f.volume, f.secondFile) == nil, "the second file opens while both lanes are held")
    f.expire(f.secondFile)
    let stated = DispatchSemaphore(value: 0)
    requestAttributes(f.volume, f.secondFile, stated)
    awaitSignal(stated)
    check(channel.calls.count == before + 2, "the sibling opened and stated the second file")
    for lane in 0..<2 {
        check(f.gate.reads[lane].count == 1 && !arrived(completed[lane]), "lane \(lane) is held")
    }
    // Nothing here fails, and each call above replied after its own work.
    check(f.gate.controlRetirements.count == 0, "nothing retired")
    f.expire(f.secondFile)
    f.gate.releaseLane(0)
    awaitSignal(completed[0])
    let other = output(4096)
    let copied = DispatchSemaphore(value: 0)
    startRead(f.volume, f.secondFile, 0, other) { result, error in
        check(result != nil && error == nil, "the second file's read")
        other.verify(f.secondSource!, offset: 0)
        copied.signal()
    }
    awaitSignal(copied)
    // The data used a handle the metadata control created.
    check(f.gate.reads[0].count == 2, "the second file reads on lane zero")
    f.gate.releaseLane(1)
    awaitSignal(completed[1])
    f.retire()
    channel.finish()
}

func metadataSiblingAttachFailure() {
    for fault in 1...3 {
        autoreleasepool {
            let f = ConcurrentFixture()
            let channel = attachMetadata(f, fault: fault)
            channel.finish()
            // A refused, wrong-parent or truncated attachment owns no DMA bank
            // and leaves no third descriptor or watch alive after the family's
            // shutdown.
            f.retire()
        }
    }
}

func metadataStopCancelsBlockedTransaction() {
    let f = ConcurrentFixture(secondFile: true)
    let channel = attachMetadata(f, fault: 0)
    channel.nextFault.store(5, ordering: .sequentiallyConsistent)
    f.expire(f.secondFile)
    let requested = DispatchSemaphore(value: 0)
    let stopped = DispatchSemaphore(value: 0)
    // The transaction's wait for its reply has no deadline, so only the
    // cancellation can end it.
    armedControlWaitsUnbounded.store(true, ordering: .sequentiallyConsistent)
    let wakes = armedControlWakes.load(ordering: .sequentiallyConsistent)
    requestAttributes(f.volume, f.secondFile, expectFailure: true, requested)
    awaitSignal(channel.responseHeld, "the sibling holds its reply")
    check(!arrived(requested), "the transaction waits for its reply")
    // The held reply shows the transaction went out on the open control.
    check(channel.retiredControls.count == 0, "nothing retired")
    let primary = f.lanes[0]
    DispatchQueue.global(qos: .userInitiated).async {
        primary.invalidate()
        stopped.signal()
    }
    // The real metadata transaction owns its monitor and has no reply.
    // Cancellation shuts its leased descriptor down before the lifecycle
    // waits for that monitor: the transaction's wait in poll(2) ends on
    // the shutdown, the only thing that can end it here.
    awaitSignal(channel.responseCancelled, "the channel ends")
    awaitSignal(requested, "the transaction fails")
    awaitSignal(stopped, "the invalidation returns")
    armedControlWaitsUnbounded.store(false, ordering: .sequentiallyConsistent)
    check(
        armedControlWakes.load(ordering: .sequentiallyConsistent) > wakes,
        "the shutdown of its descriptor ends the transaction's wait")
    check(
        f.lanes[0].sessionFailed && channel.retiredControls.count == 1,
        "the session and sibling end")
    f.retire()
    channel.finish()
}

func metadataSiblingFailureRetainsBothLanes(_ fault: Int) {
    check(fault <= 4, "a sibling fault")
    let f = ConcurrentFixture(secondFile: true)
    let channel = attachMetadata(f, fault: 0)
    let done = [DispatchSemaphore(value: 0), DispatchSemaphore(value: 0)]
    let retired = [DispatchSemaphore(value: 0), DispatchSemaphore(value: 0)]
    let outputs = [Weak<GuardedBuffer>(nil), Weak<GuardedBuffer>(nil)]
    for lane in 0..<2 {
        autoreleasepool {
            let buffer = output(4096, retired: retired[lane])
            outputs[lane].object = buffer
            let finished = done[lane]
            concurrentRead(f, lane * stripeBytes, buffer) { result, error in
                check(result == nil && error != nil, "lane \(lane)'s read fails with the session")
                let reentered = DispatchSemaphore(value: 0)
                requestAttributes(f.volume, f.secondFile, expectFailure: true, reentered)
                awaitSignal(reentered)
                finished.signal()
            }
            f.gate.waitForArrivals(1, lane: lane)
        }
    }
    check(outputs[0].object != nil && outputs[1].object != nil, "both reads hold their buffers")
    // The session's failure holds the volume as a lost lane's does
    // (laneLossHold), and lane zero's read, which meets it, waits out the
    // hold's settle: the raw clock and the settle's job are held from
    // before the failure.
    let clock = RawClock()
    let settle = holdingDelays(on: executor(f.volume))
    let watch = DispatchSemaphore(value: 0)
    f.lanes[0].metadataFailedWatch = watch
    if fault == 0 {
        channel.disconnect()
        awaitSignal(watch, "the sibling's watch fails the session")
    } else {
        channel.nextFault.store(fault, ordering: .sequentiallyConsistent)
        f.expire(f.secondFile)
        let failed = DispatchSemaphore(value: 0)
        if fault == 4 {
            handler(f.volume).lookupItem(
                named: fileName("second"), in: root(f.volume), context: testContext()
            ) {
                result, error in
                check(result == nil && error != nil, "a lookup answered a NUL-led name fails")
                failed.signal()
            }
        } else {
            requestAttributes(f.volume, f.secondFile, expectFailure: true, failed)
        }
        awaitSignal(failed)
        if fault == 3 { awaitSignal(watch, "the sibling's watch fails the session") }
    }
    check(
        f.lanes[0].sessionFailed && outputs[0].object != nil && outputs[1].object != nil,
        "the failed session keeps both lanes' buffers")
    // The watch event or the failed reply that would retire the controls
    // ends before the case's signal.
    check(f.gate.controlRetirements.count == 0, "nothing retired")
    f.gate.releaseLane(0)
    endLaneLossHold(clock, settle, done[0], "lane zero's read")
    awaitSignal(retired[0])
    check(
        outputs[0].object == nil && outputs[1].object != nil,
        "lane zero's buffer goes with its read")
    // Lane zero's lane job retires its read from the volume before it lets
    // the buffer go (`retired[0]`), which is where a family that did not
    // wait for lane one would retire.
    check(f.gate.controlRetirements.count == 0, "nothing retired")
    let stopped = DispatchSemaphore(value: 0)
    f.volumeCondition.drainEntered()
    handler(f.volume).deactivateVolume(options: []) { _ in stopped.signal() }
    awaitSignal(f.volumeCondition.executorEntered, "the stop waits for lane one")
    check(outputs[1].object != nil && !arrived(stopped), "the stop waits for lane one")
    // A stop that retired the session before it waited would have done so
    // before its wait.
    check(f.gate.controlRetirements.count == 0, "nothing retired")
    f.gate.releaseLane(1)
    awaitSignal(done[1])
    awaitSignal(retired[1])
    awaitSignal(stopped)
    check(outputs[1].object == nil, "lane one's buffer goes with its read")
    f.lanes[0].metadataFailedWatch = nil
    f.retire()
    channel.finish()
}
