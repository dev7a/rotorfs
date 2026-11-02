import Darwin
import Dispatch
import FSKit
import Foundation
import RotorFSCore
import Synchronization

// The volume's concurrent reads over the two-lane fixture
// (RotorFSVolumeConcurrencyFixture.swift): lane overlap and the bytes each
// read lands, the barriers metadata, closes and writes wait behind, a
// failure's reach over queued reads and the buffers it keeps, final owners
// and completion reentry, batching and burst dispatch, stripe-crossing
// spans, cohort and ACK ordering, a batch's successor, verified replies,
// and the exclusion of speculation by a batch or by metadata.

/// A read of `length` bytes of the first file at `offset`, which must land
/// the oracle's bytes; `done` signals once it replied.
private func burstRead(
    _ f: ConcurrentFixture, _ offset: Int, _ length: Int, _ done: DispatchSemaphore
) {
    let buffer = output(length)
    concurrentRead(f, offset, buffer) { result, error in
        check(result != nil && error == nil, "the read at \(offset)")
        buffer.verify(f.source, offset: offset)
        done.signal()
    }
}

/// A read of `item` that must land `source`'s bytes; `done` signals once
/// it replied.
private func verifiedRead(
    _ f: ConcurrentFixture, _ item: FSItem, _ source: Source, _ offset: Int, _ length: Int,
    _ done: DispatchSemaphore
) {
    let buffer = output(length)
    startRead(f.volume, item, offset, buffer) { result, error in
        check(result != nil && error == nil, "the read at \(offset)")
        buffer.verify(source, offset: offset)
        done.signal()
    }
}

private func overlapAndBarriers(closeFirst: Bool) {
    let f = ConcurrentFixture()
    // A typical FSKit read callback size for a large sequential read.
    let length = 1024 * 1024
    let doneA = DispatchSemaphore(value: 0)
    let doneB = DispatchSemaphore(value: 0)
    let doneC = DispatchSemaphore(value: 0)
    burstRead(f, 0, length, doneA)
    f.gate.waitForArrivals(1, lane: 0)
    burstRead(f, stripeBytes, length, doneB)
    burstRead(f, 2 * length, length, doneC)
    f.awaitPreparation()
    f.gate.waitForArrivals(1, lane: 0)
    f.gate.waitForArrivals(1, lane: 1)
    check(
        f.gate.locked { f.gate.maximumActive } == 2 && f.gate.reads[0].count == 1,
        "both lanes overlap")
    let metadataBefore = f.gate.metadata.count
    let metadata = DispatchSemaphore(value: 0)
    let closed = DispatchSemaphore(value: 0)
    let written = DispatchSemaphore(value: 0)
    let requestMetadata = { requestAttributes(f.volume, f.file, metadata) }
    let requestClose = {
        handler(f.volume).close(f.file, context: testContext()) { closed.signal() }
    }
    // Each operation goes first once, so neither can hide behind the other's
    // blocked executor job when proving its read barrier.
    (closeFirst ? requestClose : requestMetadata)()
    awaitSignal(f.volumeCondition.entered, "the first operation waits for the reads")
    (closeFirst ? requestMetadata : requestClose)()
    DispatchQueue.global(qos: .userInitiated).async {
        // A write waits only for a read it overlaps or a file it grows, which
        // an empty one does not, but also behind the operations that fence
        // its file: the close and the metadata call, which wait for the
        // reads. The TCP volume cases cover payload buffering and flushes.
        handler(f.volume).write(contents: Data(), to: f.file, at: 0) { result, error in
            check(result != nil && error == nil, "the empty write")
            written.signal()
        }
    }
    awaitSignal(f.volumeCondition.entered, "the write waits behind the fenced operations")
    check(!arrived(metadata) && !arrived(closed) && !arrived(written), "every operation waits")
    check(f.gate.metadata.count == metadataBefore, "no metadata went")
    f.gate.releaseLane(0)
    awaitSignal(doneA)
    awaitSignal(doneC)
    check(f.gate.reads[0].count == 2 && f.gate.reads[1].count == 1, "lane zero read twice")
    check(!arrived(doneB) && !arrived(metadata), "lane one is held")
    f.gate.releaseLane(1)
    awaitSignal(doneB)
    awaitSignal(metadata)
    awaitSignal(closed)
    awaitSignal(written)
    check(f.gate.closes.count == 1, "the close reached the server")
    // The primary's page counts each whole read once, across both lanes,
    // before its reply; the empty write counts nothing.
    guard let page = readTelemetry(f.telemetryPath) else { fail("the primary's performance page") }
    check(page.read == UInt64(3 * length) && page.written == 0, "the page counts the reads")
    f.retire()
}

private func failureCancelsQueuedAndRetainsOutput(failedLanes: Int, firstLane: Int) {
    let f = ConcurrentFixture()
    f.lanes[0].failCompletion = failedLanes & 1 != 0
    f.lanes[1].failCompletion = failedLanes & 2 != 0
    let retired = DispatchSemaphore(value: 0)
    let completed = DispatchSemaphore(value: 0)
    let cancelled = DispatchSemaphore(value: 0)
    let held = Weak<GuardedBuffer>(nil)
    let replies = Counter()
    autoreleasepool {
        let buffer = output(18 * 1024 * 1024, retired: retired)
        held.object = buffer
        concurrentRead(f, 0, buffer) { result, error in
            check(
                result == nil && error != nil && held.object != nil,
                "the failed read keeps its buffer")
            replies.add()
            completed.signal()
        }
    }
    let queued = output(4096)
    concurrentRead(f, laneOffset(firstLane, 12 * payloadBytes), queued) { result, error in
        check(result == nil && error != nil, "the queued read is cancelled")
        cancelled.signal()
    }
    f.awaitPreparation()
    f.gate.waitForArrivals(1, lane: 0)
    f.gate.waitForArrivals(1, lane: 1)
    check(held.object != nil, "the volume holds the buffer")
    f.gate.releaseLane(firstLane)
    awaitSignal(cancelled)
    check(f.gate.reads[firstLane].count == 1, "the queued read never reached its lane")
    check(
        f.gate.resourceRetirements.count == 0 && f.gate.controlRetirements.count == 0,
        "nothing retired")
    check(!arrived(completed) && held.object != nil, "the other lane still holds the read")
    f.gate.releaseLane(1 - firstLane)
    awaitSignal(completed)
    awaitSignal(retired)
    check(
        replies.count == 1 && held.object == nil && f.lanes[0].sessionFailed,
        "the read replied once and let its buffer go")
    f.retire()
}

private func interleavedFiles() {
    let f = ConcurrentFixture(secondFile: true)
    let length = 1024 * 1024
    var completed: [DispatchSemaphore] = []
    for index in 0..<4 {
        let done = DispatchSemaphore(value: 0)
        completed.append(done)
        let other = index == 1 || index == 2
        let offset = index % 2 == 1 ? stripeBytes : 0
        verifiedRead(
            f, other ? f.secondFile : f.file, other ? f.secondSource! : f.source, offset, length,
            done)
        if index < 2 { f.gate.waitForArrivals(1, lane: index) }
    }
    f.awaitPreparation()
    f.gate.waitForArrivals(1, lane: 0)
    f.gate.waitForArrivals(1, lane: 1)
    check(f.gate.locked { f.gate.maximumActive } == 2, "both lanes overlap")
    f.gate.releaseLane(0)
    awaitSignal(completed[0])
    awaitSignal(completed[2])
    check(f.gate.reads[0].count == 2 && f.gate.reads[1].count == 1, "lane zero served both files")
    check(!arrived(completed[1]), "lane one is held")
    f.gate.releaseLane(1)
    awaitSignal(completed[1])
    awaitSignal(completed[3])
    check(f.gate.reads[1].count == 2, "lane one served both files")
    f.retire()
}

private func finalOwnerAndCompletionReentry() {
    let buffer = Weak<GuardedBuffer>(nil)
    let volume = Weak<FSVolume>(nil)
    let file = Weak<RotorFSFileItem>(nil)
    let completed = DispatchSemaphore(value: 0)
    let retired = DispatchSemaphore(value: 0)
    // The setup's results are released before the final native owner is
    // watched, so only admitted production work can keep it alive.
    let f = autoreleasepool { () -> ConcurrentFixture in
        let f = ConcurrentFixture()
        let read = output(18 * 1024 * 1024)
        buffer.object = read
        volume.object = f.volume
        file.object = f.file
        let source = f.source
        watchLifetime(f.volume, retired)
        concurrentRead(f, 0, read) { result, error in
            check(
                result != nil && error == nil && volume.object != nil && file.object != nil
                    && buffer.object != nil, "the read's owners outlive it")
            buffer.object?.verify(source, offset: 0)
            // The last read's completion releases every fence before a
            // synchronous caller waits for metadata submitted back to the
            // volume's executor.
            let reentered = DispatchSemaphore(value: 0)
            requestAttributes(volume.object!, file.object!, reentered)
            awaitSignal(reentered)
            completed.signal()
        }
        f.gate.waitForArrivals(1, lane: 0)
        f.gate.waitForArrivals(1, lane: 1)
        f.file = nil
        f.volume = nil
        check(
            volume.object != nil && file.object != nil && buffer.object != nil,
            "the read holds its owners")
        return f
    }
    f.gate.releaseLane(0)
    check(
        volume.object != nil && file.object != nil && buffer.object != nil,
        "lane one holds the owners")
    f.gate.releaseLane(1)
    awaitSignal(completed)
    awaitSignal(retired, "the volume goes with its last read")
    check(volume.object == nil && file.object == nil && buffer.object == nil, "every owner went")
    f.retire()
}

private func cachedCohortObservesEOF() {
    let f = ConcurrentFixture()
    let length = 4096
    f.gate.releaseLane(0)
    let cached = output(length)
    let warmed = DispatchSemaphore(value: 0)
    let cachedRead: @Sendable (FSReadFileResult?, NSError?) -> Void = { result, error in
        check(result != nil && error == nil, "the cached read")
        cached.verify(f.source, offset: 0)
        warmed.signal()
    }
    concurrentRead(f, 0, cached, cachedRead)
    awaitSignal(warmed)
    check(f.gate.reads[0].count == 1, "the read warmed lane zero")
    // A real second-lane receive keeps the family lease and the borrowed
    // buffer alive while lane zero serves repeated hits without its CQ.
    let retired = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    let held = Weak<GuardedBuffer>(nil)
    let heldReplies = Counter()
    autoreleasepool {
        let buffer = output(length, retired: retired)
        held.object = buffer
        concurrentRead(f, stripeBytes, buffer) { result, error in
            // Once the family observes the channel's end, even an admitted
            // transfer reports failure after its outstanding DMA returns.
            check(result == nil && error != nil && held.object != nil, "the held read fails")
            heldReplies.add()
            finished.signal()
        }
        f.gate.waitForArrivals(1, lane: 1)
    }
    check(held.object != nil, "the volume holds the held read's buffer")
    concurrentRead(f, 0, cached, cachedRead)
    awaitSignal(warmed)
    check(
        f.gate.reads[0].count == 1 && f.gate.locked { f.gate.arrivals[0] } == 1,
        "the hit needed no DMA")
    let watch = DispatchSemaphore(value: 0)
    f.lanes[0].failedWatch = watch
    f.disconnectLane(0)
    // The real dispatch source observes the end while the cohort is active:
    // no manual watch call, delay or cache miss advances this.
    awaitSignal(watch, "lane zero's watch sees its channel end")
    check(f.lanes[0].sessionFailed && held.object != nil, "the session failed, the held read holds")
    check(
        f.gate.resourceRetirements.count == 0 && f.gate.controlRetirements.count == 0,
        "nothing retired")
    let reentered = DispatchSemaphore(value: 0)
    let completed = DispatchSemaphore(value: 0)
    let failedReplies = Counter()
    concurrentRead(f, 0, cached) { result, error in
        check(result == nil && error != nil, "a read on the failed family fails")
        failedReplies.add()
        requestAttributes(f.volume, f.file, expectFailure: true, reentered)
        awaitSignal(reentered)
        completed.signal()
    }
    awaitSignal(f.volumeCondition.entered, "the metadata waits for the held lane")
    check(
        f.gate.reads[0].count == 1 && f.gate.locked { f.gate.arrivals[0] } == 1, "no further DMA")
    check(!arrived(finished) && held.object != nil, "the held read is still held")
    check(!arrived(completed), "the failed read's metadata waits")
    check(
        f.gate.resourceRetirements.count == 0 && f.gate.controlRetirements.count == 0,
        "nothing retired")
    f.gate.releaseLane(1)
    awaitSignal(finished)
    awaitSignal(retired)
    awaitSignal(completed)
    check(
        heldReplies.count == 1 && failedReplies.count == 1 && held.object == nil,
        "each read replied once and the buffer went")
    f.lanes[0].failedWatch = nil
    f.retire()
}

/// One real singleton starts before a complete group is queued. The held CQ
/// makes the grouping deterministic without a fill delay or a production
/// hook. The sources and the guard bytes are independent of the frames.
private func queuedBatch(_ scenario: Int) {
    fputs("queued-read-batch scenario=\(scenario)\n", stderr)
    let f = ConcurrentFixture(secondFile: true)
    let count = 12
    let lengths = [1, 4096, 16384, 1_048_576, 17, 4096, 16384, 1, 1_048_576, 17, 4096, 16384]
    let failed = scenario == 2 || scenario == 3
    var cached = [Bool](repeating: false, count: count)
    func target(_ index: Int) -> (FSItem, Source, Int) {
        (
            index % 2 == 1 ? f.secondFile : f.file, index % 2 == 1 ? f.secondSource! : f.source,
            laneOffset(0, index * payloadBytes)
        )
    }
    if scenario >= 4 {
        f.gate.releaseLane(0)
        for index in 0..<count {
            cached[index] =
                scenario == 5
                || (scenario == 6 ? index != 11 : index == 0 || index == 4 || index == 7)
            if !cached[index] { continue }
            let warmed = DispatchSemaphore(value: 0)
            let (item, source, offset) = target(index)
            verifiedRead(f, item, source, offset, lengths[index], warmed)
            awaitSignal(warmed)
            // A read replies once its bytes verified, which can be before its
            // lane's transaction returns: the next one waits for that, or it
            // would go as the transaction's successor.
            awaitLanes(f.volume, item)
        }
        f.gate.locked {
            f.gate.released[0] = false
            f.gate.permits[0] = f.gate.arrivals[0]
        }
    }
    let before = f.gate.reads[0].count
    let arrivalsBefore = f.gate.locked { f.gate.arrivals[0] }
    // A warmed whole 1 MiB read was its own one-entry batch.
    let batchesBefore = f.gate.batches[0].count
    let entriesBefore = f.gate.batchEntries[0].count
    let led = DispatchSemaphore(value: 0)
    burstRead(f, laneOffset(0, 12 * payloadBytes), 4096, led)
    f.gate.waitForArrivals(arrivalsBefore + 1, lane: 0)
    check(
        f.gate.reads[0].count == before + 1 && f.gate.batches[0].count == batchesBefore,
        "the leader is a lone read")
    // Scenario 7 retries, with a successor queued behind the batch.
    let queuedRetry = scenario == 7
    f.lanes[0].corruptBatchSequence = 4
    f.lanes[0].corruptBatchRemaining = scenario == 1 || queuedRetry ? 1 : 0
    f.lanes[0].failBatchCompletion = scenario == 2
    let completed = DispatchSemaphore(value: 0)
    let retired = DispatchSemaphore(value: 0)
    let replies = Counter()
    autoreleasepool {
        for index in 0..<count {
            let buffer = output(lengths[index], retired: retired)
            let weak = Weak(buffer)
            let (item, source, offset) = target(index)
            startRead(f.volume, item, offset, buffer) { result, error in
                check(
                    weak.object != nil
                        && (failed
                            ? (result == nil && error != nil) : (result != nil && error == nil)),
                    "member \(index)'s reply")
                if !failed { weak.object?.verify(source, offset: offset) }
                if replies.add() == 0 {
                    // A callback can wait for metadata, which waits for the
                    // group's lane: this waits synchronously on the volume's
                    // executor while the lane runs on.
                    let reentered = DispatchSemaphore(value: 0)
                    requestAttributes(f.volume, f.file, expectFailure: failed, reentered)
                    awaitSignal(reentered)
                }
                completed.signal()
            }
        }
    }
    let tailed = DispatchSemaphore(value: 0)
    if queuedRetry {
        for index in 0..<2 {
            // Queued behind the batch of the nine misses, they go as its
            // successor once three of its frames are left: before entry 4's
            // failure is found. The client absorbs the successor's first
            // group and sends it again in the retry pass, before the success
            // ACK.
            burstRead(f, laneOffset(0, (13 + index) * payloadBytes), 4096, tailed)
        }
    }
    f.awaitPreparation()
    check(!arrived(retired), "the volume holds the group's buffers")
    f.gate.releaseNext(0)
    awaitSignal(led)
    let written = DispatchSemaphore(value: 0)
    let closed = DispatchSemaphore(value: 0)
    let stopped = DispatchSemaphore(value: 0)
    let hits = cached.filter { $0 }.count
    var awaited = 0
    if scenario != 5 {
        f.gate.waitForArrivals(arrivalsBefore + 2, lane: 0)
        check(f.gate.batches[0].count == batchesBefore + 1, "the misses went as one batch")
        let record = f.gate.lastRecord(0)
        check(record.operation == TLShareOperationReadBatch.rawValue, "the misses' batch")
        var misses = 0
        for index in 0..<count where !cached[index] {
            check(misses < record.entries.count, "the batch names miss \(index)")
            let entry = record.entries[misses]
            check(
                host64(entry.handle) == (index % 2 == 1 ? 124 : 123)
                    && host64(entry.offset) == UInt64(index * payloadBytes)
                    && Int(host32(entry.length)) == lengths[index], "miss \(index)'s entry")
            misses += 1
        }
        check(
            record.count == UInt64(misses)
                && f.gate.batchEntries[0].count == entriesBefore + misses,
            "the batch names every miss")
        check(f.gate.reads[0].count == before + 2, "one batch request")
        // Hits reply once they are copied, before the misses land, all but
        // the first: its metadata call waits for the lane.
        while awaited + 1 < hits {
            awaitSignal(completed)
            awaited += 1
        }
        check(!arrived(completed) && !arrived(retired), "the misses wait for their bytes")
        if scenario == 0 {
            DispatchQueue.global(qos: .userInitiated).async {
                handler(f.volume).write(contents: Data(), to: f.file, at: 0) { result, error in
                    check(result != nil && error == nil, "the empty write")
                    written.signal()
                }
            }
            // A write waits only for a read it overlaps or a file it grows;
            // an empty one does neither.
            awaitSignal(written, "the empty write does not wait for the batch")
            handler(f.volume).close(f.secondFile, context: testContext()) { closed.signal() }
            awaitSignal(f.volumeCondition.entered, "the close waits for the batch")
            check(!arrived(closed), "the close waits")
        } else if scenario == 3 {
            let watch = DispatchSemaphore(value: 0)
            f.lanes[1].failedWatch = watch
            f.disconnectLane(1)
            awaitSignal(watch)
            check(f.lanes[1].sessionFailed, "lane one failed")
            check(
                f.gate.resourceRetirements.count == 0 && f.gate.controlRetirements.count == 0,
                "nothing retired")
            handler(f.volume).deactivateVolume(options: []) { _ in stopped.signal() }
            awaitSignal(f.volumeCondition.entered, "the stop waits for the batch")
            check(!arrived(stopped), "the stop waits")
        }
    }
    f.gate.releaseLane(0)
    while awaited < count {
        awaitSignal(completed)
        awaited += 1
    }
    for _ in 0..<count { awaitSignal(retired) }
    check(replies.count == count, "every member replied once")
    check(f.gate.retryAcks.count == (scenario == 1 || queuedRetry ? 1 : 0), "retry ACKs")
    if queuedRetry {
        awaitSignal(tailed)
        awaitSignal(tailed)
        check(
            f.gate.successorAcks.count == 1 && f.gate.batches[0].count == batchesBefore + 3,
            "the successor went again after the retry")
    }
    if scenario == 0 { awaitSignal(closed) }
    if scenario == 3 { awaitSignal(stopped) }
    if scenario == 5 {
        check(
            f.gate.reads[0].count == before + 1 && f.gate.batches[0].count == batchesBefore,
            "an all-hit group sends nothing")
    }
    if scenario == 2 {
        // A direct batch's failure bypasses the ordinary stream completion.
        // Its pending-response suspension must not survive retirement and
        // a rebind.
        let reader = f.lanes[0]
        let retainedVolume = f.volume
        check(reader.sessionFailed && f.gate.controlRetirements.count == 2, "the family failed")
        let caseFormat = reader.fileSystemCaseFormat
        let (descriptor, resumedPeer, configured) = credentialChannel(
            expectedFlags: UInt32(TLShareFlagBulkTCP | TLShareFlagReadWrite), trust: f.trust,
            share: f.share, config: shareConfig(trust: f.trust, share: f.share))
        borrowedControls[0].arm(descriptor)
        let ready = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            awaitSignal(configured)
            if caseFormat != 0 {
                let request = readRequest(resumedPeer, TLShareOperationStatFS)
                var answer = response(for: request)
                answer.mode = caseFormat.bigEndian
                check(sendRecord(resumedPeer, answer), "the StatFS reply")
            }
            ready.signal()
        }
        check(
            reader.rebind(
                makeCredential(
                    trust: f.trust, share: f.share, name: "Test", descriptor: descriptor,
                    initialTCP: true))
                == nil, "the primary rebinds")
        awaitSignal(ready)
        check(f.volume === retainedVolume && !reader.sessionFailed, "the volume runs on")
        f.expectedControlRetirements += 1
        let watch = DispatchSemaphore(value: 0)
        reader.failedWatch = watch
        // No read in between may clear a stale pending bit. Only the new
        // dispatch source observing the idle channel's end can signal this.
        check(shutdown(resumedPeer, SHUT_RDWR) == 0, "the new control ends")
        awaitSignal(watch)
        check(reader.sessionFailed && f.volume === retainedVolume, "the new session failed")
        reader.failedWatch = nil
        _ = Darwin.close(resumedPeer)
    }
    f.lanes[1].failedWatch = nil
    f.retire()
}

/// Published ordinary banks are readable before their producer's final
/// ACK. A cache-only cohort may progress at that boundary, but a single
/// real miss and a close of its file still join before taking the
/// producer's CQ or handle. The miss's eleven hits reply before it lands.
private func publishedCohortBeforeOrdinaryAck(hasMiss: Bool) {
    fputs("published-cohort-before-ack miss=\(hasMiss ? 1 : 0)\n", stderr)
    let f = ConcurrentFixture()
    let count = 12
    let length = 4096
    f.gate.releaseLane(0)
    for index in 0..<count {
        let warmed = DispatchSemaphore(value: 0)
        burstRead(f, laneOffset(0, index * payloadBytes), length, warmed)
        awaitSignal(warmed)
    }
    let stream = f.lanes[0].streamQueue
    // No warm-up ACK can consume the gate that follows.
    stream.sync {}
    let arrivalsBefore = f.gate.locked { () -> Int in
        f.gate.released[0] = false
        f.gate.permits[0] = f.gate.arrivals[0]
        return f.gate.arrivals[0]
    }
    let readsBefore = f.gate.reads[0].count
    let before = RotorFSReadProfileReadSnapshot()
    let ackEntered = DispatchSemaphore(value: 0)
    let ackReleased = DispatchSemaphore(value: 0)
    f.lanes[0].beforeOrdinaryAck = { ack in
        check(ack.ackStatus == 0 && host64(ack.ackNext) == 1, "the leader's success ACK")
        ackEntered.signal()
        awaitSignal(ackReleased, "the case releases the ACK")
    }
    let led = DispatchSemaphore(value: 0)
    let completed = DispatchSemaphore(value: 0)
    burstRead(f, laneOffset(0, 12 * payloadBytes), length, led)
    f.gate.waitForArrivals(arrivalsBefore + 1, lane: 0)
    for index in 0..<count {
        burstRead(
            f, laneOffset(0, (hasMiss && index == count - 1 ? 13 : index) * payloadBytes), length,
            completed)
    }
    // All twelve are one queued eligible cohort.
    f.awaitPreparation()
    var joined = hasMiss ? armJoin(stream) : nil
    f.gate.releaseNext(0)
    awaitSignal(ackEntered)
    awaitSignal(led)
    if let joined {
        awaitSignal(joined, "the miss joins the producer")
        check(!arrived(completed), "the miss's cohort waits")
    } else {
        // Waiting for the producer's final ACK cannot satisfy this while the
        // ACK is held. The deadline is shorter than the ACK gate's, so a
        // failure names this check rather than the gate's.
        for _ in 0..<count {
            check(
                completed.wait(timeout: .now() + 2) == .success,
                "published cache-only cohort waited for the producer final ACK")
        }
    }
    check(
        f.gate.reads[0].count == readsBefore + 1 && f.gate.batches[0].count == 0,
        "the cohort sent no batch")
    f.gate.locked {
        check(
            f.gate.arrivals[0] == arrivalsBefore + 1 && f.gate.active[0] == 0,
            "no DMA beyond the leader's")
    }
    let closed = DispatchSemaphore(value: 0)
    if !hasMiss {
        joined = armJoin(stream)
        handler(f.volume).close(f.file, context: testContext()) { closed.signal() }
        awaitSignal(joined!, "the close joins the producer")
        check(f.gate.closes.count == 0 && !arrived(closed), "the close waits for the producer")
        // The close passed its read barrier: the cohort's lane ended.
        let after = RotorFSReadProfileReadSnapshot()
        check(
            after.batchCohorts == before.batchCohorts + 1
                && after.batchEntries == before.batchEntries + UInt64(count)
                && after.batchRequests == before.batchRequests
                && after.batchMissEntries == before.batchMissEntries, "one all-hit cohort")
    }
    ackReleased.signal()
    if hasMiss {
        f.gate.waitForArrivals(arrivalsBefore + 2, lane: 0)
        check(f.gate.reads[0].count == readsBefore + 2, "the miss's batch")
        check(
            f.gate.batches[0].count == 1 && f.gate.batchEntries[0].count == 1, "a one-entry batch")
        for _ in 0..<(count - 1) { awaitSignal(completed) }
        check(!arrived(completed), "the miss waits for its bytes")
        f.gate.releaseLane(0)
        awaitSignal(completed)
        let ended = DispatchSemaphore(value: 0)
        requestAttributes(f.volume, f.file, ended)
        awaitSignal(ended)
        let after = RotorFSReadProfileReadSnapshot()
        check(
            after.batchCohorts == before.batchCohorts + 1
                && after.batchEntries == before.batchEntries + UInt64(count)
                && after.batchRequests == before.batchRequests + 1
                && after.batchMissEntries == before.batchMissEntries + 1, "one cohort with one miss"
        )
    } else {
        awaitSignal(closed)
        check(f.gate.closes.count == 1, "the close reached the server")
    }
    stream.sync {}
    f.lanes[0].beforeOrdinaryAck = nil
    check(joinDisarmed, "the armed join happened")
    f.retire()
}

private func batchHonorsIneligibleHead() {
    let f = ConcurrentFixture()
    let completed = DispatchSemaphore(value: 0)
    // Lane-zero megabytes.
    let offsets = [12, 0, 3, 4]
    let lengths = [4096, payloadBytes + 17, 4096, 17]
    for index in 0..<4 {
        burstRead(f, laneOffset(0, offsets[index] * payloadBytes), lengths[index], completed)
        if index == 0 { f.gate.waitForArrivals(1, lane: 0) }
    }
    f.awaitPreparation()
    f.gate.releaseNext(0)
    awaitSignal(completed)
    f.gate.waitForArrivals(2, lane: 0)
    check(f.gate.reads[0].count == 2 && f.gate.batches[0].count == 0, "the head is no batch entry")
    let head = f.gate.lastRecord(0)
    check(
        head.operation == TLShareOperationRead.rawValue
            && host64(head.request.length) == UInt64(lengths[1]),
        "the ineligible head goes as a lone read")
    f.gate.releaseNext(0)
    awaitSignal(completed)
    f.gate.waitForArrivals(3, lane: 0)
    check(
        f.gate.reads[0].count == 3 && f.gate.batches[0].count == 1
            && f.gate.batchEntries[0].count == 2,
        "the rest go as one batch")
    f.gate.releaseLane(0)
    awaitSignal(completed)
    awaitSignal(completed)
    f.retire()
}

private func batchLeavesBoundedSuccessor() {
    let f = ConcurrentFixture()
    let completed = DispatchSemaphore(value: 0)
    for index in 0..<14 {
        let offset = index == 0 ? laneOffset(0, 12 * payloadBytes) : (index - 1) * 32768
        let buffer = output(4096)
        concurrentRead(f, offset, buffer) { result, error in
            check(result != nil && error == nil, "read \(index)")
            buffer.verify(f.source, offset: offset)
            if index == 1 {
                // The thirteenth queued member stays an independent
                // successor; its progress cannot depend on this group's
                // callback returning.
                let metadata = DispatchSemaphore(value: 0)
                requestAttributes(f.volume, f.file, metadata)
                awaitSignal(metadata)
            }
            completed.signal()
        }
        if index == 0 { f.gate.waitForArrivals(1, lane: 0) }
    }
    f.awaitPreparation()
    f.gate.releaseNext(0)
    awaitSignal(completed)
    f.gate.waitForArrivals(2, lane: 0)
    check(f.gate.batches[0].count == 1 && f.gate.batchEntries[0].count == 12, "a full batch")
    f.gate.releaseLane(0)
    for _ in 0..<13 { awaitSignal(completed) }
    // The thirteenth, with no read-ahead, is requested behind the group as a
    // one-entry batch.
    check(f.gate.reads[0].count == 3 && f.gate.batches[0].count == 2, "the thirteenth went alone")
    let tail = f.gate.lastRecord(0)
    check(
        tail.operation == TLShareOperationReadBatch.rawValue && tail.count == 1
            && host64(tail.entries[0].offset) == 12 * 32768, "the successor's one entry")
    f.retire()
}

/// A partial FIFO behind a busy lane goes as its successor once the batch in
/// flight has at most three frames left to land, while callbacks may still
/// arrive: held neither for the batch's ACK nor for a quiet burst. Its BATCH
/// is seen while the batch's final group is still held. The callbacks of the
/// three groups that landed have replied by then, and metadata on their file
/// still waits for the lane.
private func partialSuccessorLeavesEarly() {
    fputs("partial-successor\n", stderr)
    let f = ConcurrentFixture()
    let completed = DispatchSemaphore(value: 0)
    for index in 0..<16 {
        burstRead(
            f, index == 0 ? laneOffset(0, 12 * payloadBytes) : (index - 1) * 32768, 4096, completed)
        if index == 0 { f.gate.waitForArrivals(1, lane: 0) }
    }
    f.awaitPreparation()
    f.gate.releaseNext(0)
    awaitSignal(completed)
    // The twelve's first three groups land; the final one is held.
    f.gate.waitForArrivals(2, lane: 0)
    for _ in 0..<3 { f.gate.releaseNext(0) }
    f.gate.locked {
        let deadline = Date(timeIntervalSinceNow: 5)
        while f.gate.batches[0].count < 2 {
            check(f.gate.condition.wait(until: deadline), "the successor's batch goes")
        }
    }
    check(f.gate.batchEntries[0].count == 15, "the successor names the other three")
    let early = 9
    for _ in 0..<early { awaitSignal(completed) }
    check(!arrived(completed), "the final group is held")
    let attributed = DispatchSemaphore(value: 0)
    f.volumeCondition.drainEntered()
    requestAttributes(f.volume, f.file, attributed)
    awaitSignal(f.volumeCondition.entered, "the metadata waits for the lane")
    check(!arrived(attributed), "the metadata waits")
    f.gate.releaseLane(0)
    for _ in early..<15 { awaitSignal(completed) }
    awaitSignal(attributed)
    check(
        f.gate.batches[0].count == 2 && f.gate.reads[0].count == 3, "two batches after the leader")
    check(f.gate.successorAcks.count == 1, "the successor was posted behind the batch's ACK")
    f.retire()
}

private func checkBurstBatch(
    _ gate: Gate, lane: Int, count: Int, file: StaticString = #fileID, line: UInt = #line
) {
    check(
        gate.reads[lane].count == 1 && gate.batches[lane].count == 1
            && gate.batchEntries[lane].count == count,
        "lane \(lane)'s burst is one batch", file: file, line: line)
    let record = gate.firstRecord(lane)
    check(
        record.operation == TLShareOperationReadBatch.rawValue,
        "burst head was sent as a lone Read",
        file: file, line: line)
    check(record.count == UInt64(count), "the burst's count", file: file, line: line)
    for (index, entry) in record.entries.enumerated() {
        check(
            host64(entry.handle) == 123 && host64(entry.offset) == UInt64(index * payloadBytes)
                && host32(entry.length) == UInt32(payloadBytes), "burst entry \(index)", file: file,
            line: line)
    }
}

/// One 16 MiB pread's adjacent 1 MiB callbacks leave each idle lane as one
/// ReadBatch (0): the stripes give each lane half. A lone read then goes at
/// once. Ten lane-zero callbacks, fewer than a group's worth of starts even
/// with the trailing read's, still dispatch when the last job leaves start
/// early (1) and when a later job waits on the burst's own reads (2). Eleven
/// dispatch before other executor work that never waits on reads (3). A lane
/// armed ahead of another lane's burst leaves once it has waited through a
/// group's worth of starts, while reads remain (4).
private func burstDispatch(_ scenario: Int) {
    fputs("burst-dispatch scenario=\(scenario)\n", stderr)
    let f = ConcurrentFixture()
    let mib = payloadBytes
    let lone = laneOffset(0, 12 * mib)
    let count = scenario == 0 ? 16 : scenario <= 2 ? 10 : 11
    var lanes = [scenario == 4 ? 12 : count, 0]
    if scenario == 0 {
        lanes = [0, 0]
        for index in 0..<count { lanes[index * mib / stripeBytes % 2] += 1 }
        check(lanes[0] == lanes[1], "the burst splits evenly")
    }
    let completed = DispatchSemaphore(value: 0)
    let trailed = DispatchSemaphore(value: 0)
    let linked = DispatchSemaphore(value: 0)
    let release = f.holdExecutor()
    if scenario == 4 { burstRead(f, stripeBytes, mib, completed) }
    for index in 0..<count {
        burstRead(f, scenario == 0 ? index * mib : laneOffset(0, index * mib), mib, completed)
    }
    if scenario == 3 {
        handler(f.volume).readSymbolicLink(f.file, context: testContext()) { result, error in
            // This reply holds the executor ahead of the trailing read, so
            // only a dispatch before this operation can reach the gate.
            check(result == nil && error != nil, "a file is no link")
            f.gate.waitForArrivals(1, lane: 0)
            linked.signal()
        }
    }
    if scenario == 4 {
        // Not a volume job, and the trailing read is still scheduled behind it.
        executor(f.volume).async {
            f.gate.waitForArrivals(1, lane: 1)
            linked.signal()
        }
    }
    if scenario == 1 || scenario == 2 {
        // Zero-length and end-of-file reads never reach a lane or the
        // caller's bytes.
        let trailing = output(scenario == 1 ? 0 : 4096)
        concurrentRead(f, scenario == 1 ? lone : f.source.count, trailing) { result, error in
            check(result?.actuallyRead == 0 && error == nil, "the trailing read reads nothing")
            check(trailing.untouched, "the trailing read leaves the buffer alone")
            trailed.signal()
        }
    }
    if scenario == 3 { burstRead(f, lone, 4096, trailed) }
    if scenario == 4 { burstRead(f, laneOffset(0, 11 * mib), mib, trailed) }
    release.signal()
    if scenario == 1 { awaitSignal(trailed) }
    if scenario == 2 {
        awaitSignal(f.volumeCondition.entered, "a later job waits on the burst's reads")
    }
    if scenario >= 3 { awaitSignal(linked) }
    if scenario != 2 { f.awaitPreparation() }
    f.gate.waitForArrivals(1, lane: 0)
    checkBurstBatch(f.gate, lane: 0, count: lanes[0])
    if scenario == 0 {
        f.gate.waitForArrivals(1, lane: 1)
        checkBurstBatch(f.gate, lane: 1, count: lanes[1])
    } else if scenario == 4 {
        let record = f.gate.firstRecord(1)
        // A lone whole 1 MiB read, sent at once as a one-entry batch.
        check(f.gate.reads[1].count == 1 && f.gate.batches[1].count == 1, "lane one's lone read")
        check(
            record.operation == TLShareOperationReadBatch.rawValue && record.count == 1
                && record.entries[0].offset == 0, "a one-entry batch")
    } else {
        check(f.gate.reads[1].count == 0, "lane one is idle")
    }
    check(!arrived(completed), "the burst is held")
    if scenario == 2 { check(!arrived(trailed), "the end-of-file read waits behind the burst") }
    f.gate.releaseLane(0)
    f.gate.releaseLane(1)
    for _ in 0..<(count + (scenario == 4 ? 1 : 0)) { awaitSignal(completed) }
    if scenario >= 2 { awaitSignal(trailed) }
    if scenario == 0 {
        // Nothing else is scheduled, so a lone whole 1 MiB read goes alone,
        // as a one-entry batch the rest of its pread could follow.
        burstRead(f, lone, mib, trailed)
        awaitSignal(trailed)
    }
    // A trailing read behind a busy lane follows alone. With no read-ahead
    // it is requested behind the busy group as a one-entry batch.
    let twice = scenario == 0 || scenario == 3
    check(f.gate.reads[0].count == (twice ? 2 : 1), "lane zero's requests")
    check(
        f.gate.batches[0].count == (twice ? 2 : 1)
            && f.gate.batches[1].count == (scenario == 0 || scenario == 4 ? 1 : 0), "the batches")
    check(f.gate.reads[1].count == (scenario == 0 || scenario == 4 ? 1 : 0), "lane one's requests")
    if twice {
        let record = f.gate.lastRecord(0)
        check(
            record.operation == TLShareOperationReadBatch.rawValue && record.count == 1
                && host64(record.entries[0].offset) == UInt64(12 * mib),
            "the trailing one-entry batch")
    }
    f.retire()
}

/// A pread at a 16 KiB offset: its 1 MiB callbacks that cross a stripe split
/// into one span per lane. Each span, wherever it lies in its callback, is a
/// batch entry, so each lane sends its whole share as one ReadBatch and every
/// span lands at its own place in its callback's buffer.
private func stripeCrossingBurst() {
    fputs("stripe-crossing-burst\n", stderr)
    let f = ConcurrentFixture()
    let mib = payloadBytes
    let base = stripeBytes - 4 * mib + 16384
    let count = 8
    var offsets: [[Int]] = [[], []]
    var lengths: [[Int]] = [[], []]
    for index in 0..<count {
        var at = base + index * mib
        let end = at + mib
        while at < end {
            let lane = at / stripeBytes % 2
            let length = min(end - at, stripeBytes - at % stripeBytes)
            offsets[lane].append(at / (2 * stripeBytes) * stripeBytes + at % stripeBytes)
            lengths[lane].append(length)
            at += length
        }
    }
    check(
        offsets[0].count + offsets[1].count > count && offsets[0].count > 1 && offsets[1].count > 1
            && offsets[0].count <= batchMaximum && offsets[1].count <= batchMaximum, "the spans")
    let completed = DispatchSemaphore(value: 0)
    let release = f.holdExecutor()
    for index in 0..<count { burstRead(f, base + index * mib, mib, completed) }
    release.signal()
    f.awaitPreparation()
    for lane in 0..<2 {
        f.gate.waitForArrivals(1, lane: lane)
        let record = f.gate.firstRecord(lane)
        check(
            record.operation == TLShareOperationReadBatch.rawValue,
            "a stripe-crossing span left the batch")
        check(record.count == UInt64(offsets[lane].count), "lane \(lane)'s spans")
        for (index, entry) in record.entries.enumerated() {
            check(
                host64(entry.handle) == 123 && host64(entry.offset) == UInt64(offsets[lane][index])
                    && Int(host32(entry.length)) == lengths[lane][index],
                "lane \(lane) span \(index)")
        }
    }
    check(!arrived(completed), "the burst is held")
    f.gate.releaseLane(0)
    f.gate.releaseLane(1)
    for _ in 0..<count { awaitSignal(completed) }
    for lane in 0..<2 {
        check(
            f.gate.reads[lane].count == 1 && f.gate.batches[lane].count == 1
                && f.gate.batchEntries[lane].count == offsets[lane].count,
            "lane \(lane) sent one batch")
    }
    f.retire()
}

/// A callback straddling the lanes: lane zero's last 1 MiB of the first
/// stripe, a one-entry batch, and lane one's first 16 KiB, batched with a
/// second-file read. It replies once both lanes delivered its bytes, from the
/// lane that delivered last, and leaves the active reads only when both lanes
/// ended (0). When lane zero's batch fails before lane one delivers, the
/// family has failed: both of lane one's callbacks fail too (1). A callback
/// lane one delivered before lane zero failed keeps its data, and the
/// straddle fails (2). With a 512 KiB part, lane zero serves an ordinary
/// read, whose failure leaves the family whole: lane one delivers both
/// callbacks before its ACK, the straddle replying with lane zero's error,
/// and the reads still retire (3). A trailing read behind lane zero's
/// transaction then shows that lane's end: it is cancelled.
private func verifiedStraddle(_ scenario: Int) {
    fputs("verified-straddle scenario=\(scenario)\n", stderr)
    let f = ConcurrentFixture(secondFile: true)
    let mib = payloadBytes
    let head = scenario == 3 ? mib / 2 : mib
    let straddleOffset = stripeBytes - head
    let otherOffset = stripeBytes + mib
    let before = RotorFSReadProfileReadSnapshot()
    let straddled = DispatchSemaphore(value: 0)
    let other = DispatchSemaphore(value: 0)
    let trailed = DispatchSemaphore(value: 0)
    let release = f.holdExecutor()
    let straddle = output(head + 16384)
    concurrentRead(f, straddleOffset, straddle) { result, error in
        check(
            scenario != 0 ? (result == nil && error != nil) : (result != nil && error == nil),
            "the straddle")
        if scenario == 0 { straddle.verify(f.source, offset: straddleOffset) }
        straddled.signal()
    }
    let second = output(mib)
    startRead(f.volume, f.secondFile, otherOffset, second) { result, error in
        check(
            scenario == 1 ? (result == nil && error != nil) : (result != nil && error == nil),
            "the second file's read")
        if scenario != 1 { second.verify(f.secondSource!, offset: otherOffset) }
        other.signal()
    }
    if scenario != 0 {
        // No batch entry: it stays queued until lane zero's transaction ends.
        let trailing = output(mib + 17)
        concurrentRead(f, 2 * stripeBytes, trailing) { result, error in
            check(result == nil && error != nil, "the trailing read is cancelled")
            trailed.signal()
        }
    }
    release.signal()
    f.awaitPreparation()
    f.gate.waitForArrivals(1, lane: 0)
    f.gate.waitForArrivals(1, lane: 1)
    check(
        f.gate.batches[0].count == (scenario == 3 ? 0 : 1)
            && f.gate.batchEntries[0].count == (scenario == 3 ? 0 : 1), "lane zero's part")
    check(f.gate.batches[1].count == 1 && f.gate.batchEntries[1].count == 2, "lane one's batch")
    if scenario == 0 {
        let ackEntered = DispatchSemaphore(value: 0)
        let ackReleased = DispatchSemaphore(value: 0)
        f.lanes[0].beforeBatchAck = { _ in
            ackEntered.signal()
            awaitSignal(ackReleased, "the case releases lane zero's ACK")
        }
        // Lane zero delivered its part and holds its ACK: the straddle waits
        // for lane one's part.
        f.gate.releaseLane(0)
        awaitSignal(ackEntered)
        check(!arrived(straddled), "the straddle waits for lane one")
        f.gate.releaseLane(1)
        awaitSignal(straddled)
        awaitSignal(other)
        // Metadata on the second file returns once lane one ended. Lane zero
        // still runs, so metadata on the straddle's file waits for it.
        let probed = DispatchSemaphore(value: 0)
        let attributed = DispatchSemaphore(value: 0)
        requestAttributes(f.volume, f.secondFile, probed)
        awaitSignal(probed)
        f.volumeCondition.drainEntered()
        requestAttributes(f.volume, f.file, attributed)
        awaitSignal(f.volumeCondition.entered, "the straddle's file waits for lane zero")
        check(!arrived(attributed), "the straddle's file waits")
        ackReleased.signal()
        awaitSignal(attributed)
        f.lanes[0].beforeBatchAck = nil
    } else if scenario == 3 {
        f.lanes[0].failCompletion = true
        f.gate.releaseLane(0)
        awaitSignal(trailed)
        check(!arrived(straddled), "the straddle waits for lane one")
        // Lane one delivers the straddle's last fragment while it holds its
        // ACK: the straddle replies with the error lane zero stored.
        let ackEntered = DispatchSemaphore(value: 0)
        let ackReleased = DispatchSemaphore(value: 0)
        f.lanes[1].beforeBatchAck = { _ in
            ackEntered.signal()
            awaitSignal(ackReleased, "the case releases lane one's ACK")
        }
        f.gate.releaseLane(1)
        awaitSignal(ackEntered)
        awaitSignal(straddled)
        awaitSignal(other)
        ackReleased.signal()
        f.lanes[1].beforeBatchAck = nil
    } else {
        if scenario == 2 {
            f.gate.releaseLane(1)
            awaitSignal(other)
            check(!arrived(straddled), "the straddle waits for lane zero")
        }
        f.lanes[0].failBatchCompletion = true
        f.gate.releaseLane(0)
        awaitSignal(trailed)
        if scenario == 1 {
            check(!arrived(straddled), "the straddle waits for lane one")
            f.gate.releaseLane(1)
            awaitSignal(other)
        }
        awaitSignal(straddled)
        check(f.lanes[0].sessionFailed, "lane zero's batch failed the family")
    }
    f.retire()
    // Replies made before their lane's transaction returned: the straddle
    // and the second file's read (0, 3), none (1), the second file's (2).
    let after = RotorFSReadProfileReadSnapshot()
    let early: UInt64 = scenario == 0 || scenario == 3 ? 2 : scenario == 2 ? 1 : 0
    check(after.verifiedReplies - before.verifiedReplies == early, "verified replies")
    check(
        (after.verifiedReplyLeadNS > before.verifiedReplyLeadNS) == (early != 0),
        "verified replies' lead")
}

/// The real SDK post. The successor's BATCH went once the old cohort had
/// three frames left to land; its first receives are posted when the
/// cohort's final group retired, before that group is verified: the cohort
/// copied each earlier group as it verified, but not one byte of its final
/// group yet. Those copies follow this post and precede the success ACK,
/// then the old owner makes one early poll. This tells the order apart from
/// merely scheduling the successor before the old callbacks, an order that
/// still serialized every copy into the callers' buffers.
private func batchStartsSuccessorBeforeCopy(_ scenario: Int) {
    let failSuccessorPost = scenario == 1
    let revokeSuccessor = scenario == 2
    let failSuccessAck = scenario == 3
    let failSuccessorStart = failSuccessorPost || failSuccessAck
    let advanceEarly = scenario == 4 || scenario == 5
    fputs("queued-read-successor scenario=\(scenario)\n", stderr)
    let f = ConcurrentFixture(secondFile: true)
    let led = DispatchSemaphore(value: 0)
    let completed = DispatchSemaphore(value: 0)
    let observed = DispatchSemaphore(value: 0)
    let reentered = DispatchSemaphore(value: 0)
    let retired = DispatchSemaphore(value: 0)
    burstRead(f, laneOffset(0, 12 * payloadBytes), 4096, led)
    f.gate.waitForArrivals(1, lane: 0)
    let replies = Counter()
    let tail = (batchMaximum - 1) / rangeDepth * rangeDepth
    let pendingCopy = Box<[GuardedBuffer]?>(nil)
    autoreleasepool {
        var first: [GuardedBuffer] = []
        for index in 0..<24 {
            let buffer = output(payloadBytes, retired: retired)
            if index < 12 { first.append(buffer) }
            let weak = Weak(buffer)
            let offset = laneOffset(0, (index % 12) * payloadBytes)
            let source = index < 12 ? f.source : f.secondSource!
            startRead(f.volume, index < 12 ? f.file : f.secondFile, offset, buffer) {
                result, error in
                check(weak.object != nil, "the volume holds the buffer")
                // Cohort one's callbacks reply once their bytes verified: a
                // failure after that leaves them their data. The successor's
                // failed post (1) comes at cohort one's final retire, before
                // that group verified; its failed ACK (3) after all did.
                let failed =
                    index >= 12
                    ? failSuccessorStart || revokeSuccessor : failSuccessorPost && index >= tail
                check(
                    failed ? (result == nil && error != nil) : (result != nil && error == nil),
                    "successor scenario=\(scenario) index=\(index) result=\(result != nil) "
                        + "error=\(code(error)) expectedFailure=\(failed)")
                if !failed { weak.object?.verify(source, offset: offset) }
                replies.add()
                if index == 0 && !failSuccessorStart {
                    // This metadata call fences the successor's file. Its
                    // completion must not need this callback to return.
                    requestAttributes(
                        f.volume, f.secondFile, expectFailure: revokeSuccessor, reentered)
                    awaitSignal(reentered)
                }
                completed.signal()
            }
        }
        f.awaitPreparation()
        pendingCopy.value = first
    }
    let checked = Atomic<Bool>(false)
    let earlyPolls = Counter()
    let lane = f.lanes[0]
    guard let verbs = lane.verbs else { fail("lane zero's transfers") }
    let gate = f.gate
    let source = f.source
    lane.beforeReadPost = {
        // The successor's first receives are posted after cohort one's final
        // receive retired and before its ACK: the next group posted once that
        // final group (at `tail`) was, while cohort one awaits its ACK.
        if checked.load(ordering: .sequentiallyConsistent) || !verbs.awaitingAck
            || verbs.ackEntryCount != UInt32(batchMaximum) || verbs.requestID != verbs.ackRequestID
            || verbs.sequence != UInt64(tail)
        {
            return true
        }
        check(gate.batchAcks[0].count == 0, "cohort one awaits its ACK")
        checked.store(true, ordering: .sequentiallyConsistent)
        for (index, buffer) in (pendingCopy.value ?? []).enumerated() {
            if index < tail {
                buffer.verify(source, offset: laneOffset(0, index * payloadBytes))
            } else {
                check(buffer.untouched, "the final group is not yet copied")
            }
        }
        lane.beforeReadPost = nil
        // Cohort one's success ACK, the next uplink frame, fails to send.
        if failSuccessAck { verbs.failUplink = EPIPE }
        if !failSuccessorStart {
            verbs.receiveReady = {
                if earlyPolls.add() != 0 { return true }
                // The old owner's one early poll follows every copy of its
                // final group; the successor's owner starts only after it.
                for (index, buffer) in (pendingCopy.value ?? []).enumerated() {
                    buffer.verify(source, offset: laneOffset(0, index * payloadBytes))
                }
                pendingCopy.value = nil
                return advanceEarly
            }
            if scenario == 5 {
                verbs.receiveDeliveryLimit = 1
                verbs.reverseReceiveOrder = true
            }
        }
        observed.signal()
        return !failSuccessorPost
    }
    f.gate.releaseNext(0)
    awaitSignal(led)
    f.gate.waitForArrivals(2, lane: 0)
    check(f.gate.batches[0].count == 1, "cohort one's batch")
    // Retire cohort one's four groups. Cohort two either yields an empty
    // early poll or retires its first group there, then holds its receives.
    for _ in 0..<4 { f.gate.releaseNext(0) }
    // Two groups can become ready at once; later receives stay pending.
    if advanceEarly { for _ in 0..<2 { f.gate.releaseNext(0) } }
    awaitSignal(observed, "the successor's first post")
    if failSuccessorStart { pendingCopy.value = nil }
    if !failSuccessorStart {
        f.gate.waitForArrivals(advanceEarly ? 8 : 6, lane: 0)
        // The successor's request went before cohort one's success ACK.
        check(
            f.gate.batches[0].count == 2 && f.gate.batchEntries[0].count == 24,
            "the successor's batch")
        check(f.gate.successorAcks.count == 1, "the successor was posted behind the ACK")
        if revokeSuccessor {
            // The first cohort copied, retired collectively and reentered
            // metadata. Its callback waits on the independently owned
            // successor, whose receives are still held in the made-up SDK.
            awaitSignal(
                f.volumeCondition.entered, "the callback's metadata waits for the successor")
            let watch = DispatchSemaphore(value: 0)
            f.lanes[1].failedWatch = watch
            f.disconnectLane(1)
            awaitSignal(watch)
            check(f.lanes[1].sessionFailed, "lane one failed")
            check(
                f.gate.resourceRetirements.count == 0 && f.gate.controlRetirements.count == 0,
                "nothing retired")
        }
        f.gate.releaseLane(0)
    }
    for _ in 0..<24 { awaitSignal(completed) }
    for _ in 0..<24 { awaitSignal(retired) }
    check(
        checked.load(ordering: .sequentiallyConsistent) && replies.count == 24, "every read replied"
    )
    if revokeSuccessor {
        check(f.gate.batchAcks[0].count >= 1 && f.gate.batchAcks[0].count <= 2, "the batch ACKs")
    } else {
        check(f.gate.batchAcks[0].count == (failSuccessorStart ? 0 : 2), "the batch ACKs")
    }
    if failSuccessorStart {
        check(f.lanes[0].sessionFailed, "the failed start failed the family")
        check(f.gate.controlRetirements.count == 2, "both controls retired")
    }
    lane.beforeReadPost = nil
    f.lanes[1].failedWatch = nil
    verbs.receiveReady = nil
    if !failSuccessorStart {
        check(earlyPolls.count > 1 && pendingCopy.value == nil, "the early poll checked the copies")
    }
    if failSuccessAck { check(verbs.failUplink == 0, "the ACK's post failed") }
    f.retire()
}

// MARK: - Dense runs

/// A read whose lanes ended and whose streams settled.
private func settledRead(
    _ f: ConcurrentFixture, _ item: FSItem, _ source: Source, _ offset: Int, _ length: Int
) {
    let done = DispatchSemaphore(value: 0)
    verifiedRead(f, item, source, offset, length, done)
    awaitSignal(done)
    awaitLanes(f.volume, item)
    f.settle()
}

/// Grows the idle oracle both control peers read (the run's own copy) to
/// 128 MiB and refreshes its size through a real Stat. Then one settled
/// 1 MiB read at a time covers physical [8, 72) MiB. Only the final
/// (lane-one) read spans 64 MiB, so lane zero never speculated: it holds
/// lane-local [4, 36) MiB as 32 demand banks, and later lane-zero reads of
/// this run select a 1 MiB read-ahead window. With `split`, lane-local
/// 35 MiB is two demand banks: its first 4 KiB and the rest. Each settled
/// read waits for its lanes to end, so it has published its bank and
/// admitted its streams before the next starts.
private func denseRun(secondFile: Bool, split: Bool) -> ConcurrentFixture {
    let source = oracleSource().copy()
    let f = ConcurrentFixture(secondFile: secondFile, source: source)
    source.grow(to: 128 * payloadBytes)
    f.expire(f.file)
    let refreshed = DispatchSemaphore(value: 0)
    requestAttributes(f.volume, f.file, refreshed)
    awaitSignal(refreshed)
    f.gate.releaseLane(0)
    f.gate.releaseLane(1)
    for mib in 8..<72 {
        let offset = mib * payloadBytes
        if split && offset == laneOffset(0, 35 * payloadBytes) {
            settledRead(f, f.file, f.source, offset, 4096)
            settledRead(f, f.file, f.source, offset + 4096, payloadBytes - 4096)
        } else {
            settledRead(f, f.file, f.source, offset, payloadBytes)
        }
    }
    f.lanes[0].streamQueue.setSpecific(key: streamKey, value: true)
    return f
}

/// Whether a direct batch or metadata owns lane zero now.
private let laneOwned = Atomic<Bool>(false)

/// Holds `lane`'s first ordinary ACK until `released`.
private func holdFirstOrdinaryAck(
    _ lane: ConcurrentReader, _ entered: DispatchSemaphore, _ released: DispatchSemaphore
) {
    let held = Atomic<Bool>(false)
    lane.beforeOrdinaryAck = { _ in
        if held.exchange(true, ordering: .sequentiallyConsistent) { return }
        entered.signal()
        awaitSignal(released, "the case releases the first ACK")
    }
}

/// A mixed same-file group is a direct batch: it owns lane zero's CQ from
/// its join through its final ACK. The leader's demand fill is held at its
/// ACK while the group joins, so that fill's completion (and the group's
/// own cache hit) would chain a 1 MiB read-ahead into the batch without the
/// exclusive owner.
private func batchExcludesSpeculation() {
    fputs("exclusive-batch-guard\n", stderr)
    let f = denseRun(secondFile: false, split: false)
    let length = 4096
    let mib = payloadBytes
    // Lane-local 37 MiB, the end of lane zero's published 36 MiB, and 36 MiB.
    let leaderOffset = laneOffset(0, 37 * mib)
    let hitOffset = laneOffset(0, 36 * mib - length)
    let missOffset = laneOffset(0, 36 * mib)
    let gate = f.gate
    let stream = f.lanes[0].streamQueue
    let arrivals = gate.holdLaneZero()
    let reads = gate.reads[0].count
    let batches = gate.batches[0].count
    let acks = gate.batchAcks[0].count
    let before = RotorFSReadProfileReadSnapshot()
    let ackEntered = DispatchSemaphore(value: 0)
    let ackReleased = DispatchSemaphore(value: 0)
    holdFirstOrdinaryAck(f.lanes[0], ackEntered, ackReleased)
    f.lanes[0].beforeReadPost = {
        check(
            !(DispatchQueue.getSpecific(key: streamKey) == true
                && laneOwned.load(ordering: .sequentiallyConsistent)
                && gate.batchAcks[0].count == acks),
            "speculative Read posted while a direct batch owned lane zero")
        return true
    }
    let led = DispatchSemaphore(value: 0)
    let completed = DispatchSemaphore(value: 0)
    burstRead(f, leaderOffset, length, led)
    gate.waitForArrivals(arrivals + 1, lane: 0)
    check(gate.reads[0].count == reads + 1, "the leader's demand fill")
    for index in 0..<2 { burstRead(f, index == 1 ? missOffset : hitOffset, length, completed) }
    f.awaitPreparation()
    let joined = armJoin(stream)
    gate.releaseNext(0)
    // The leader retired while its fill was in flight; the group now owns
    // the CQ.
    awaitSignal(ackEntered)
    awaitSignal(led)
    awaitSignal(joined, "the group joins the producer")
    laneOwned.store(true, ordering: .sequentiallyConsistent)
    ackReleased.signal()
    gate.waitForArrivals(arrivals + 2, lane: 0)
    check(
        gate.reads[0].count == reads + 2 && gate.batches[0].count == batches + 1,
        "the group's batch")
    var record = gate.lastRecord(0)
    check(
        record.operation == TLShareOperationReadBatch.rawValue && record.count == 1
            && host64(record.entries[0].handle) == 123
            && host32(record.entries[0].length) == UInt32(length)
            && host64(record.entries[0].offset) == UInt64(36 * mib), "the miss's one entry")
    // The hit replied once it was copied; the miss waits for its bytes.
    awaitSignal(completed)
    check(!arrived(completed), "the miss waits")
    gate.releaseLane(0)
    awaitSignal(completed)
    awaitLanes(f.volume, f.file)
    f.settle()
    laneOwned.store(false, ordering: .sequentiallyConsistent)
    let after = RotorFSReadProfileReadSnapshot()
    check(
        gate.batches[0].count == batches + 1 && gate.batchAcks[0].count == acks + 1,
        "one batch, one ACK")
    check(
        after.batchCohorts == before.batchCohorts + 1
            && after.batchEntries == before.batchEntries + 2
            && after.batchRequests == before.batchRequests + 1
            && after.batchMissEntries == before.batchMissEntries + 1, "one cohort with one miss")
    // Retiring the group resumes the read-ahead it paused, after its final ACK.
    check(gate.reads[0].count == reads + 3, "the read-ahead resumed")
    record = gate.lastRecord(0)
    check(
        record.operation == TLShareOperationRead.rawValue
            && host64(record.request.offset) == UInt64(36 * mib + length)
            && host64(record.request.length) == UInt64(mib - length),
        "the resumed read-ahead's range")
    f.lanes[0].beforeReadPost = nil
    f.lanes[0].beforeOrdinaryAck = nil
    check(joinDisarmed, "the armed join happened")
    f.retire()
}

/// A scoped Lookup owns lane zero's control channel from its join through
/// its response. The read whose retirement would resume read-ahead is parked
/// after releasing its lane monitor and retires while the Lookup's response
/// is held.
private func metadataExcludesSpeculation() {
    fputs("metadata-exclusive-scope\n", stderr)
    let f = denseRun(secondFile: false, split: false)
    let length = 4096
    let offset = laneOffset(0, 37 * payloadBytes)
    let gate = f.gate
    let stream = f.lanes[0].streamQueue
    let arrivals = gate.holdLaneZero()
    let reads = gate.reads[0].count
    let ackEntered = DispatchSemaphore(value: 0)
    let ackReleased = DispatchSemaphore(value: 0)
    holdFirstOrdinaryAck(f.lanes[0], ackEntered, ackReleased)
    f.lanes[0].beforeReadPost = {
        check(
            !(DispatchQueue.getSpecific(key: streamKey) == true
                && laneOwned.load(ordering: .sequentiallyConsistent)),
            "speculative Read posted while metadata owned lane zero")
        return true
    }
    let demanded = DispatchSemaphore(value: 0)
    let looked = DispatchSemaphore(value: 0)
    burstRead(f, offset, length, demanded)
    gate.waitForArrivals(arrivals + 1, lane: 0)
    f.volumeCondition.parkNextLock()
    gate.releaseNext(0)
    // The read copied and left its lane monitor; it parks before retiring.
    awaitSignal(ackEntered)
    awaitSignal(f.volumeCondition.parked, "the read parks before retiring")
    let responding = DispatchSemaphore(value: 0)
    let responded = DispatchSemaphore(value: 0)
    readGate.install { size in
        check(
            size == MemoryLayout<TLShareResponseWire>.size, "the gate holds the Lookup's response")
        responding.signal()
        awaitSignal(responded, "the case releases the response")
    }
    readGateDescriptor.arm(borrowedControls[0].armed)
    let joined = armJoin(stream)
    handler(f.volume).lookupItem(
        named: fileName("fixture"), in: root(f.volume), context: testContext()
    ) {
        result, error in
        check(result != nil && error == nil, "the lookup")
        looked.signal()
    }
    awaitSignal(joined, "the lookup joins the producer")
    laneOwned.store(true, ordering: .sequentiallyConsistent)
    // The fill completes under the metadata owner, then the Lookup transmits.
    ackReleased.signal()
    awaitSignal(responding)
    f.volumeCondition.resume.signal()
    awaitSignal(demanded)
    stream.sync {}
    check(
        gate.reads[0].count == reads + 1 && gate.locked { gate.arrivals[0] } == arrivals + 1,
        "no speculation under the lookup")
    check(!arrived(looked), "the lookup's response is held")
    responded.signal()
    awaitSignal(looked)
    laneOwned.store(false, ordering: .sequentiallyConsistent)
    f.settle()
    check(gate.reads[0].count == reads + 1 && !f.lanes[0].sessionFailed, "nothing more was read")
    check(readGateDescriptor.armed == -1 && joinDisarmed, "the gate and join were met")
    readGate.install(nil)
    f.lanes[0].beforeReadPost = nil
    f.lanes[0].beforeOrdinaryAck = nil
    f.retire()
}

/// A cache-only group copies in ascending order without owning the CQ. Lane
/// zero is full: this file's split lane-local 35 MiB and older
/// quarter-megabyte banks of another file in every other bank. The near
/// entry is that whole megabyte; its first 4 KiB leave the 1 MiB window
/// nearly covered, so read-ahead waits. Copying the rest leaves the first
/// bank behind the frontier, and the read-ahead it resumes takes that history
/// of its own file before the other file's banks: the bank holding the far
/// entry, already checked but not yet copied. That entry is then demanded
/// through the producer.
private func cachedCohortRefetchesRecycledEntry() {
    fputs("cache-only-recycled-entry\n", stderr)
    let f = denseRun(secondFile: true, split: true)
    let mib = payloadBytes
    let quarter = mib / 4
    for index in 0..<(cacheBankCount - 2) {
        settledRead(f, f.secondFile, f.secondSource!, laneOffset(0, index * quarter), quarter)
    }
    let gate = f.gate
    let nearOffset = laneOffset(0, 35 * mib)
    let nearLength = mib
    let farOffset = nearOffset + 2048
    let farLength = 2048
    let reads = gate.reads[0].count
    let batches = gate.batches[0].count
    let before = RotorFSReadProfileReadSnapshot()
    let completed = DispatchSemaphore(value: 0)
    let ackEntered = DispatchSemaphore(value: 0)
    let ackReleased = DispatchSemaphore(value: 0)
    holdFirstOrdinaryAck(f.lanes[0], ackEntered, ackReleased)
    f.volumeCondition.parkNextLock()
    for index in 0..<2 {
        let offset = index == 1 ? nearOffset : farOffset
        let buffer = output(index == 1 ? nearLength : farLength)
        concurrentRead(f, offset, buffer) { result, error in
            check(
                result != nil && error == nil,
                "cache-only group failed instead of refetching its recycled entry")
            buffer.verify(f.source, offset: offset)
            completed.signal()
        }
        // The far entry's lane job parks before collecting its FIFO
        // successors.
        if index == 0 { awaitSignal(f.volumeCondition.parked, "the far entry parks") }
    }
    f.awaitPreparation()
    f.volumeCondition.resume.signal()
    // The resumed read-ahead published over the far entry's bank. The far
    // entry waits for that producer instead of failing the whole group; the
    // near entry replied once it was copied.
    awaitSignal(ackEntered)
    awaitSignal(completed)
    check(
        gate.reads[0].count == reads + 1 && !arrived(completed),
        "the far entry waits for its producer")
    ackReleased.signal()
    awaitSignal(completed)
    awaitLanes(f.volume, f.file)
    f.settle()
    f.lanes[0].beforeOrdinaryAck = nil
    let after = RotorFSReadProfileReadSnapshot()
    check(!f.lanes[0].sessionFailed && gate.batches[0].count == batches, "no batch, no failure")
    check(
        after.batchCohorts == before.batchCohorts + 1
            && after.batchEntries == before.batchEntries + 2
            && after.batchFailures == before.batchFailures
            && after.batchRequests == before.batchRequests,
        "one cache-only cohort")
    // The resumed read-ahead, then the far entry's own ordinary demand fill.
    check(
        after.prefetchRanges == before.prefetchRanges + 1
            && after.prefetchBytes == before.prefetchBytes + UInt64(mib)
            && after.demandRanges == before.demandRanges + 1
            && after.demandBytes == before.demandBytes + UInt64(farLength),
        "one prefetch, one demand fill")
    check(gate.reads[0].count == reads + 2, "two reads")
    let records = gate.locked { Array(gate.readRequests[0][reads..<reads + 2]) }
    let expected = [(35 * mib + nearLength, mib), (35 * mib + 2048, farLength)]
    for (record, (offset, length)) in zip(records, expected) {
        check(
            record.operation == TLShareOperationRead.rawValue
                && host64(record.request.offset) == UInt64(offset)
                && host64(record.request.length) == UInt64(length), "read at \(offset)")
    }
    f.retire()
}

/// A lane's read-ahead that fails between reads publishes its failure on the
/// lane's worker and nothing else. The next read's admission finds it with
/// every lane's monitor held, lets the auxiliary lane's go, and fails the
/// whole family, whose cleanup invalidates that lane under its own monitor.
private func failedReadAheadFailsTheNextRead() {
    fputs("failed-read-ahead-admission\n", stderr)
    let f = denseRun(secondFile: false, split: false)
    let length = 4096
    let offset = laneOffset(0, 37 * payloadBytes)
    let gate = f.gate
    let arrivals = gate.holdLaneZero()
    let reads = gate.reads[0].count
    let led = DispatchSemaphore(value: 0)
    burstRead(f, offset, length, led)
    gate.waitForArrivals(arrivals + 1, lane: 0)
    gate.releaseNext(0)
    awaitSignal(led)
    // The leader's fill chained lane zero's read-ahead; its transfer fails.
    gate.waitForArrivals(arrivals + 2, lane: 0)
    check(gate.reads[0].count == reads + 2, "the chained read-ahead")
    f.lanes[0].failCompletion = true
    gate.releaseNext(0)
    f.settle()
    f.lanes[0].failCompletion = false
    check(
        !f.lanes[0].sessionFailed && !f.lanes[1].sessionFailed,
        "the failure waits for the next read")
    gate.releaseLane(0)
    gate.releaseLane(1)
    let failed = DispatchSemaphore(value: 0)
    let next = output(length)
    concurrentRead(f, laneOffset(1, 0), next) { result, error in
        check(result == nil && error != nil, "the next read fails")
        failed.signal()
    }
    awaitSignal(failed)
    check(f.lanes[0].sessionFailed, "the family failed")
    f.retire()
}

/// A two-lane session that fails holds the volume while the link watcher
/// may still say one of its links went down (lane_loss in
/// CoreRust/src/session.rs): the read that met the failure, and a read asked
/// for meanwhile, wait rather than failing. Here no link went down, so the
/// hold ends with its settle, whose job the case keeps behind the held
/// executor until it has looked: with the session still failed both reads
/// meet it, and with a session the primary rebound to by then both are
/// answered from it, the one that met the failure read again.
private func laneLossHold(resume: Bool) {
    let f = ConcurrentFixture()
    let reader = f.lanes[0]
    f.lanes[1].failCompletion = true
    let outcomes = Mutex<[Int: Int]>([:])
    let first = output(4096)
    let firstAnswered = DispatchSemaphore(value: 0)
    concurrentRead(f, stripeBytes, first) { result, error in
        outcomes.withLock { $0[0] = result == nil ? code(error) : 0 }
        firstAnswered.signal()
    }
    f.gate.waitForArrivals(1, lane: 1)
    let executor = f.holdExecutor()
    f.gate.releaseLane(1)
    for _ in 0..<200 where !reader.sessionFailed { usleep(5000) }
    check(reader.sessionFailed, "the family failed")
    check(
        firstAnswered.wait(timeout: .now() + 0.3) == .timedOut,
        "the read that met the failure waits")
    let second = output(4096)
    let secondAnswered = DispatchSemaphore(value: 0)
    // Admission holds its caller, as it holds FSKit's thread.
    DispatchQueue.global().async {
        concurrentRead(f, 0, second) { result, error in
            outcomes.withLock { $0[1] = result == nil ? code(error) : 0 }
            secondAnswered.signal()
        }
    }
    check(
        secondAnswered.wait(timeout: .now() + 0.3) == .timedOut,
        "a read asked for during the hold waits")
    guard resume else {
        executor.signal()
        awaitSignal(firstAnswered, "the settle ends the hold")
        awaitSignal(secondAnswered, "the settle ends the hold")
        check(
            outcomes.withLock { $0 == [0: Int(EIO), 1: Int(EIO)] },
            "with the session still failed both reads meet it")
        f.retire()
        return
    }
    let caseFormat = reader.fileSystemCaseFormat
    let (descriptor, peer, configured) = credentialChannel(
        expectedFlags: UInt32(TLShareFlagBulkTCP | TLShareFlagReadWrite), trust: f.trust,
        share: f.share, config: shareConfig(trust: f.trust, share: f.share))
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
        // The resumed reads leave on lane zero's uplink.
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
    executor.signal()
    f.gate.waitForArrivals(1, lane: 0)
    f.gate.releaseLane(0)
    awaitSignal(firstAnswered, "the hold's end runs the kept read again")
    awaitSignal(secondAnswered, "the hold's end admits the waiting read")
    check(
        outcomes.withLock { $0 == [0: 0, 1: 0] },
        "both reads are answered from the session that resumed the volume")
    first.verify(f.source, offset: stripeBytes)
    second.verify(f.source, offset: 0)
    let watch = DispatchSemaphore(value: 0)
    reader.failedWatch = watch
    check(shutdown(peer, SHUT_RDWR) == 0, "the new control ends")
    awaitSignal(watch)
    reader.failedWatch = nil
    awaitSignal(peerDone)
    _ = Darwin.close(peer)
    f.retire()
}

/// The concurrent-volume mode's cases, in the order it runs them.
func concurrentReadCases() -> [(String, () -> Void)] {
    [
        (
            "overlapAndBarriers",
            {
                overlapAndBarriers(closeFirst: false)
                overlapAndBarriers(closeFirst: true)
            }
        ),
        ("interleavedFiles", interleavedFiles),
        (
            "failureCancelsQueuedAndRetainsOutput",
            {
                failureCancelsQueuedAndRetainsOutput(failedLanes: 1, firstLane: 0)
                failureCancelsQueuedAndRetainsOutput(failedLanes: 2, firstLane: 1)
                failureCancelsQueuedAndRetainsOutput(failedLanes: 3, firstLane: 0)
            }
        ),
        ("finalOwnerAndCompletionReentry", finalOwnerAndCompletionReentry),
        ("cachedCohortObservesEOF", cachedCohortObservesEOF),
        ("queuedBatch", { for scenario in 0..<8 { autoreleasepool { queuedBatch(scenario) } } }),
        (
            "publishedCohortBeforeOrdinaryAck",
            {
                publishedCohortBeforeOrdinaryAck(hasMiss: false)
                publishedCohortBeforeOrdinaryAck(hasMiss: true)
            }
        ),
        ("batchHonorsIneligibleHead", batchHonorsIneligibleHead),
        ("batchLeavesBoundedSuccessor", batchLeavesBoundedSuccessor),
        ("partialSuccessorLeavesEarly", partialSuccessorLeavesEarly),
        (
            "burstDispatch",
            {
                // A lone head can still win its regroup race, so the plain burst
                // runs three times.
                for _ in 0..<3 { autoreleasepool { burstDispatch(0) } }
                for scenario in 1..<5 { autoreleasepool { burstDispatch(scenario) } }
            }
        ),
        ("stripeCrossingBurst", stripeCrossingBurst),
        (
            "batchStartsSuccessorBeforeCopy",
            {
                for scenario in 0..<6 {
                    autoreleasepool { batchStartsSuccessorBeforeCopy(scenario) }
                }
            }
        ),
        (
            "verifiedStraddle",
            { for scenario in 0..<4 { autoreleasepool { verifiedStraddle(scenario) } } }
        ),
        ("batchExcludesSpeculation", batchExcludesSpeculation),
        ("metadataExcludesSpeculation", metadataExcludesSpeculation),
        ("cachedCohortRefetchesRecycledEntry", cachedCohortRefetchesRecycledEntry),
        ("failedReadAheadFailsTheNextRead", failedReadAheadFailsTheNextRead),
        (
            "laneLossHold",
            {
                laneLossHold(resume: false)
                laneLossHold(resume: true)
            }
        ),
    ]
}
