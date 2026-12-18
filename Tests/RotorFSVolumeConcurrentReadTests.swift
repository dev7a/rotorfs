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
    f.volumeCondition.drainEntered()
    (closeFirst ? requestClose : requestMetadata)()
    awaitSignal(f.volumeCondition.executorEntered, "the first operation waits for the reads")
    (closeFirst ? requestMetadata : requestClose)()
    let writer = f.volumeCondition.call {
        // A write waits only for a read it overlaps or a file it grows, which
        // an empty one does not, but also behind the operations that fence
        // its file: the close and the metadata call, which wait for the
        // reads. The TCP volume cases cover payload buffering and flushes.
        handler(f.volume).write(contents: Data(), to: f.file, at: 0) { result, error in
            check(result != nil && error == nil, "the empty write")
            written.signal()
        }
    }
    writer.awaitWait("the write waits behind the fenced operations")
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
    // The failure of a family of two lanes holds the volume (laneLossHold),
    // and the queued read that meets it waits out the hold's settle: the raw
    // clock and the settle's job are held from before the failure.
    let clock = RawClock()
    let settle = holdingDelays(on: executor(f.volume))
    f.gate.releaseLane(firstLane)
    endLaneLossHold(clock, settle, cancelled, "the queued read")
    check(f.gate.reads[firstLane].count == 1, "the queued read never reached its lane")
    // A cleanup the failure runs before the queued read parks comes before
    // its reply. One elected as the queued read retires would wait for the
    // held lane's monitor, which that lane's read holds.
    check(f.gate.controlRetirements.count == 0, "nothing retired")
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

/// A session with write lanes sends a batch beside the reads of other
/// files. The executor chooses the batch and hands it to a flusher job, and
/// while the batch travels, its last answer kept back by the server, a read
/// of another file is prepared, asked and answered. A read of the batch's
/// own file waits for the batch to settle: a file's reads and its batches
/// take turns.
private func batchTravelsBesideAnotherFilesRead() {
    let f = ConcurrentFixture(secondFile: true, writeLanes: true)
    f.gate.releaseLane(0)
    f.gate.releaseLane(1)
    let length = 1024 * 1024
    let writer = f.writers[0]
    // The server commits the write and answers with the file's attributes.
    let size = UInt64(f.secondSource!.count)
    writer.endWrite = { write in secondFileEnd(write, size: size, generation: 2) }
    let (due, released) = holdFinal(f)
    check(
        write(f.volume, f.secondFile, 0, Data(repeating: 0x5a, count: length)) == nil,
        "the write is admitted")
    awaitSignal(due, "the batch's cells are with the server")
    check(
        writer.writesTaken == 1 && f.writers[1].writesTaken == 0,
        "a batch of one payload travels on write lane zero")
    let other = DispatchSemaphore(value: 0)
    verifiedRead(f, f.file, f.source, 0, length, other)
    awaitSignal(other, "a read of another file is answered beside the batch")
    let same = DispatchSemaphore(value: 0)
    f.volumeCondition.drainEntered()
    verifiedRead(f, f.secondFile, f.secondSource!, 4 * length, length, same)
    awaitSignal(f.volumeCondition.executorEntered, "a read of the batch's file waits for the batch")
    check(!arrived(same), "a read of the batch's file waits for the batch")
    released.signal()
    awaitSignal(same, "the file's read follows its batch")
    check(!f.lanes[0].sessionFailed, "the session goes on")
    f.retire()
}

/// A read of another file that the executor admitted just before a read of
/// the batch's file is asked while that read waits for its batch: the
/// executor dispatches the lanes it armed before it waits. A lookup keeps
/// the executor while both reads arrive, so one drain admits them, the
/// other file's first.
private func readAdmittedBeforeAFilesBatchWaitIsAsked() {
    let f = ConcurrentFixture(secondFile: true, writeLanes: true)
    let channel = attachMetadata(f, fault: 0)
    f.gate.releaseLane(0)
    f.gate.releaseLane(1)
    let length = 1024 * 1024
    let size = UInt64(f.secondSource!.count)
    f.writers[0].endWrite = { write in secondFileEnd(write, size: size, generation: 2) }
    let hold = holdFinal(f)
    check(
        write(f.volume, f.secondFile, 0, Data(repeating: 0x5a, count: length)) == nil,
        "the write is admitted")
    awaitSignal(hold.due, "the batch's cells are with the server")
    f.gate.holdLookup.store(true, ordering: .sequentiallyConsistent)
    let found = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        _ = lookup(f.volume, root(f.volume), "second")
        found.signal()
    }
    awaitSignal(f.gate.lookupArrived, "the lookup is with the server")
    // Each read joins the intake before its call returns, in the order of
    // the calls; the lookup's job holds the executor, which starts them and
    // counts each start.
    let started = RotorFSReadProfileReadSnapshot().queuedReads
    let other = DispatchSemaphore(value: 0)
    verifiedRead(f, f.file, f.source, 0, length, other)
    let same = DispatchSemaphore(value: 0)
    verifiedRead(f, f.secondFile, f.secondSource!, 4 * length, length, same)
    check(
        RotorFSReadProfileReadSnapshot().queuedReads == started,
        "the executor the lookup holds starts neither read")
    check(!arrived(other) && !arrived(same), "both reads wait behind the lookup")
    f.volumeCondition.drainEntered()
    f.gate.lookupReleased.signal()
    awaitSignal(found, "the lookup returns")
    awaitSignal(other, "the other file's read is asked while the file's read waits")
    awaitSignal(f.volumeCondition.executorEntered, "the read of the batch's file waits for the batch")
    check(!arrived(same), "the read of the batch's file waits for the batch")
    hold.released.signal()
    awaitSignal(same, "the file's read follows its batch")
    check(!f.lanes[0].sessionFailed, "the session goes on")
    f.retire()
    channel.finish()
}

/// The second file's attributes as a write lane's server answers a write
/// with them: the file is `size` bytes long.
private func secondFileEnd(_ write: WriteRecord, size: UInt64, generation: UInt64) -> WriteEnd {
    var end = WriteEnd.committed(write, size: size, generation: generation)
    end.response.itemID = wire64(3)
    end.response.parentID = wire64(1)
    end.response.mode = wire32(0o600)
    end.response.linkCount = wire32(1)
    return end
}

/// Keeps write lane zero's next FINAL back: the signal that a poll found it
/// due, and the one that lets it land.
private func holdFinal(_ f: ConcurrentFixture) -> (due: DispatchSemaphore, released: DispatchSemaphore)
{
    let due = DispatchSemaphore(value: 0)
    let released = DispatchSemaphore(value: 0)
    f.writers[0].finalDue = due
    f.writers[0].finalReleased = released
    f.writers[0].holdFinal.store(true, ordering: .sequentiallyConsistent)
    return (due, released)
}

/// While a batch travels beside the executor, an operation on another file
/// runs, and one on the batch's own file, or on the whole volume, waits for
/// the batch to settle. A batch the server ends with an error leaves that
/// error on its file, which the file's next write reports, and the volume
/// goes on.
private func operationsWaitForTheirFilesBatch() {
    let f = ConcurrentFixture(secondFile: true, writeLanes: true)
    f.gate.releaseLane(0)
    f.gate.releaseLane(1)
    let length = 1024 * 1024
    let size = UInt64(f.secondSource!.count)
    let failing = Atomic<Bool>(false)
    f.writers[0].endWrite = { write in
        var end = secondFileEnd(write, size: size, generation: 2)
        if failing.load(ordering: .sequentiallyConsistent) {
            end.response.status = wire32(ENOSPC)
            end.response.bytesTransferred = 0
        }
        return end
    }
    let data = Data(repeating: 0x5a, count: length)
    var hold = holdFinal(f)
    check(write(f.volume, f.secondFile, 0, data) == nil, "the write is admitted")
    awaitSignal(hold.due, "the batch's cells are with the server")
    // The other file's attributes are stale, so the operation asks the server.
    f.expire(f.file)
    let other = DispatchSemaphore(value: 0)
    requestAttributes(f.volume, f.file, other)
    awaitSignal(other, "an operation on another file runs beside the batch")
    let same = DispatchSemaphore(value: 0)
    f.volumeCondition.drainEntered()
    requestAttributes(f.volume, f.secondFile, same)
    // The volume's operation queues behind the file's on the serial executor.
    let whole = DispatchSemaphore(value: 0)
    handler(f.volume).synchronize(flags: .wait) { error in
        check(error == nil, "the volume synchronizes")
        whole.signal()
    }
    awaitSignal(f.volumeCondition.executorEntered, "the file's operation waits for its batch")
    check(!arrived(same) && !arrived(whole), "the file's operation and the volume's wait")
    hold.released.signal()
    awaitSignal(same, "the file's operation follows its batch")
    awaitSignal(whole, "the volume's operation follows the batch")
    check(f.writers[0].writesTaken == 1, "the synchronize found nothing left to send")

    // A batch the server fails.
    failing.store(true, ordering: .sequentiallyConsistent)
    hold = holdFinal(f)
    check(write(f.volume, f.secondFile, 0, data) == nil, "the second write is admitted")
    awaitSignal(hold.due, "the second batch's cells are with the server")
    hold.released.signal()
    check(
        eventually {
            f.volumeCondition.withLock { RotorFSFileRecordFailure(f.secondFile.file.record) }
                == ENOSPC
        }, "the failed batch leaves its error on the file")
    failing.store(false, ordering: .sequentiallyConsistent)
    check(
        code(write(f.volume, f.secondFile, 0, data)) == Int(ENOSPC),
        "the file's next write reports the batch's error")
    check(write(f.volume, f.secondFile, 0, data) == nil, "and the one after it is admitted")
    check(synchronize(f.volume) == nil, "the volume sends it")
    check(f.writers[0].writesTaken == 3 && !f.lanes[0].sessionFailed, "the session goes on")
    f.retire()
}

/// An answer that left before a batch settled does not undo the batch. A
/// batch makes the second file longer while a lookup of the file is with
/// the server, which answers it with the file's old size only after the
/// batch settled. The file keeps the size the batch's own answer gave it.
/// The session has a metadata sibling, as a mounted RDMA folder has:
/// without one a metadata request holds the primary's monitor, which the
/// batch's accounting waits for, so no answer arrives behind the batch's.
private func answerCrossedByABatchKeepsTheBatchsSize() {
    let f = ConcurrentFixture(secondFile: true, writeLanes: true)
    let channel = attachMetadata(f, fault: 0)
    f.gate.releaseLane(0)
    f.gate.releaseLane(1)
    let length = 1024 * 1024
    let old = UInt64(f.secondSource!.count)
    let grown = old + UInt64(length)
    f.writers[0].endWrite = { write in secondFileEnd(write, size: grown, generation: 2) }
    let hold = holdFinal(f)
    check(
        write(f.volume, f.secondFile, Int64(old), Data(repeating: 0x5a, count: length)) == nil,
        "the appending write is admitted")
    awaitSignal(hold.due, "the batch's cells are with the server")
    let size = { f.volume.attributes(forFile: f.secondFile.file, parent: nil).size }
    check(size() == grown, "the buffered write shows in the file's size")
    f.gate.holdLookup.store(true, ordering: .sequentiallyConsistent)
    let found = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        _ = lookup(f.volume, root(f.volume), "second")
        found.signal()
    }
    awaitSignal(f.gate.lookupArrived, "the lookup is with the server")
    hold.released.signal()
    check(
        eventually { f.volumeCondition.withLock { f.secondFile.file.facts.size } == grown },
        "the batch settles while the lookup is out, and its answer gives the file its size")
    f.gate.lookupReleased.signal()
    awaitSignal(found, "the lookup returns")
    check(size() == grown, "the older answer does not shorten the file")
    f.retire()
    channel.finish()
}

/// A sample of the share's space is never taken beside a batch: the
/// server's free space and the reader's count of what its writes allocated
/// are one pair only when no write allocates between them. A sample asked
/// for while a batch travels is taken once the batch settled, and before
/// the next batch leaves when a flush reaches the executor first: a lookup
/// keeps the executor while the second write's flush queues behind it and
/// the first batch settles.
private func spaceSampleWaitsForATravellingBatch() {
    let f = ConcurrentFixture(secondFile: true, writeLanes: true)
    let channel = attachMetadata(f, fault: 0)
    f.gate.releaseLane(0)
    f.gate.releaseLane(1)
    let length = 1024 * 1024
    let old = UInt64(f.secondSource!.count)
    let reported = Atomic<UInt64>(old)
    f.writers[0].endWrite = { write in
        secondFileEnd(
            write, size: reported.load(ordering: .sequentiallyConsistent), generation: 2)
    }
    let data = Data(repeating: 0x5a, count: length)
    let free = UInt64(1) << 39
    let sample = { execute(f.volume) { f.volume.remote.sampleSpace() } }
    let settled = { f.volumeCondition.withLock { f.secondFile.file.facts.size } }

    // No batch follows: the batch's settle has the sample taken.
    var hold = holdFinal(f)
    check(write(f.volume, f.secondFile, 0, data) == nil, "the write is admitted")
    awaitSignal(hold.due, "the batch's cells are with the server")
    var sampled = f.gate.samples.count
    sample()
    check(f.gate.samples.count == sampled, "no sample is taken beside the batch")
    hold.released.signal()
    check(eventually { f.gate.samples.count == sampled + 1 }, "the sample follows the batch")
    execute(f.volume) {}
    check(statistics(f.volume).freeBytes == free, "the sample counts the batch once")

    // A flush is on the executor's queue when the batch settles.
    reported.store(old + UInt64(length), ordering: .sequentiallyConsistent)
    hold = holdFinal(f)
    check(write(f.volume, f.secondFile, Int64(old), data) == nil, "the second write is admitted")
    awaitSignal(hold.due, "the second batch's cells are with the server")
    sampled = f.gate.samples.count
    sample()
    check(f.gate.samples.count == sampled, "no sample is taken beside the second batch")
    f.gate.holdLookup.store(true, ordering: .sequentiallyConsistent)
    let found = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        _ = lookup(f.volume, root(f.volume), "second")
        found.signal()
    }
    awaitSignal(f.gate.lookupArrived, "the lookup is with the server")
    let timer = holdingNextDelay {
        check(
            write(f.volume, f.secondFile, Int64(old) + Int64(length), data) == nil,
            "a write is admitted while the lookup keeps the executor")
    }
    // The write's flush timer ends, and its job queues behind the lookup.
    timer.end("the write arms its flush timer")
    hold.released.signal()
    check(
        eventually { settled() == old + UInt64(length) },
        "the second batch settles while the lookup keeps the executor")
    check(f.gate.samples.count == sampled, "the sample waits for the executor")
    reported.store(old + 2 * UInt64(length), ordering: .sequentiallyConsistent)
    hold = holdFinal(f)
    f.gate.lookupReleased.signal()
    awaitSignal(found, "the lookup returns")
    awaitSignal(hold.due, "the third batch's cells are with the server")
    check(f.gate.samples.count == sampled + 1, "the sample is taken before the next batch leaves")
    execute(f.volume) {}
    check(f.gate.samples.count == sampled + 1, "and the job the settle scheduled takes none")
    check(statistics(f.volume).freeBytes == free, "the sample counts the settled batch once")
    hold.released.signal()
    check(synchronize(f.volume) == nil, "the volume synchronizes")
    check(f.writers[0].writesTaken == 3 && !f.lanes[0].sessionFailed, "the session goes on")
    f.retire()
    channel.finish()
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
    // The session's failure holds the volume as a lost lane's does
    // (laneLossHold), and the next read waits out the hold's settle at
    // admission: the raw clock and the settle's job are held from before the
    // failure.
    let clock = RawClock()
    let settle = holdingDelays(on: executor(f.volume))
    let watch = DispatchSemaphore(value: 0)
    f.lanes[0].failedWatch = watch
    f.disconnectLane(0)
    // The real dispatch source observes the end while the cohort is active:
    // no manual watch call, delay or cache miss advances this.
    awaitSignal(watch, "lane zero's watch sees its channel end")
    check(f.lanes[0].sessionFailed && held.object != nil, "the session failed, the held read holds")
    // The watch event that would retire the controls ends before `watch`.
    check(f.gate.controlRetirements.count == 0, "nothing retired")
    let answered = DispatchSemaphore(value: 0)
    let reentered = DispatchSemaphore(value: 0)
    let completed = DispatchSemaphore(value: 0)
    let failedReplies = Counter()
    f.volumeCondition.drainEntered()
    // Admission holds its caller, as it holds FSKit's thread.
    let asking = f.volumeCondition.call {
        concurrentRead(f, 0, cached) { result, error in
            check(result == nil && error != nil, "a read on the failed family fails")
            failedReplies.add()
            answered.signal()
            requestAttributes(f.volume, f.file, expectFailure: true, reentered)
            awaitSignal(reentered)
            completed.signal()
        }
    }
    asking.awaitWait("the read on the failed family waits at admission")
    endLaneLossHold(clock, settle, answered, "the read on the failed family")
    awaitSignal(f.volumeCondition.executorEntered, "the metadata waits for the held lane")
    check(
        f.gate.reads[0].count == 1 && f.gate.locked { f.gate.arrivals[0] } == 1, "no further DMA")
    check(!arrived(finished) && held.object != nil, "the held read is still held")
    check(!arrived(completed), "the failed read's metadata waits")
    // The failed read's admission, the hold's end and its reply come before
    // its metadata waits.
    check(f.gate.controlRetirements.count == 0, "nothing retired")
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
/// hook. The sources and the guard bytes are independent of the cells.
private func queuedBatch(_ scenario: Int) {
    fputs("queued-read-batch scenario=\(scenario)\n", stderr)
    let f = ConcurrentFixture(secondFile: true)
    let count = 12
    let lengths = [1, 4096, 16384, 1_048_576, 17, 4096, 16384, 1, 1_048_576, 17, 4096, 16384]
    let failed = scenario == 2 || scenario == 3
    // The group's lane. Only a primary watches its control channel, so the
    // scenario that ends it while a batch is in flight (3) runs the batch on
    // lane one.
    let lane = scenario == 3 ? 1 : 0
    var cached = [Bool](repeating: false, count: count)
    func target(_ index: Int) -> (FSItem, Source, Int) {
        (
            index % 2 == 1 ? f.secondFile : f.file, index % 2 == 1 ? f.secondSource! : f.source,
            laneOffset(lane, index * payloadBytes)
        )
    }
    if scenario >= 4 {
        f.gate.releaseLane(lane)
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
            f.gate.released[lane] = false
            f.gate.permits[lane] = f.gate.arrivals[lane]
        }
    }
    let before = f.gate.reads[lane].count
    let arrivalsBefore = f.gate.locked { f.gate.arrivals[lane] }
    // A warmed whole 1 MiB read was its own one-entry batch.
    let batchesBefore = f.gate.batches[lane].count
    let entriesBefore = f.gate.batchEntries[lane].count
    let led = DispatchSemaphore(value: 0)
    burstRead(f, laneOffset(lane, 12 * payloadBytes), 4096, led)
    f.gate.waitForArrivals(arrivalsBefore + 1, lane: lane)
    check(
        f.gate.reads[lane].count == before + 1 && f.gate.batches[lane].count == batchesBefore,
        "the leader is a lone read")
    // Scenario 7 retries, with a successor queued behind the batch.
    let queuedRetry = scenario == 7
    f.lanes[lane].corruptBatchEntry = 4
    f.lanes[lane].corruptBatchRemaining = scenario == 1 || queuedRetry ? 1 : 0
    f.lanes[lane].failBatchCompletion = scenario == 2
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
            // successor once at most 3 MiB of it are left to land, which is
            // from its first cell. The gate holds the batch's second group,
            // which carries entry 4, until the successor's REQUEST went, so
            // the REQUEST goes before entry 4's failure is found. The retry
            // leaves the successor as it is, and the server sends the
            // batch's pass again behind the successor's cells.
            burstRead(f, laneOffset(lane, (13 + index) * payloadBytes), 4096, tailed)
        }
    }
    f.awaitPreparation()
    check(!arrived(retired), "the volume holds the group's buffers")
    f.gate.releaseNext(lane)
    awaitSignal(led)
    let written = DispatchSemaphore(value: 0)
    let closed = DispatchSemaphore(value: 0)
    let stopped = DispatchSemaphore(value: 0)
    let hits = cached.filter { $0 }.count
    var awaited = 0
    if scenario != 5 {
        f.gate.waitForArrivals(arrivalsBefore + 2, lane: lane)
        check(f.gate.batches[lane].count == batchesBefore + 1, "the misses went as one batch")
        let record = f.gate.lastRecord(lane)
        check(record.operation == TLShareCellOperationBatch.rawValue, "the misses' batch")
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
                && f.gate.batchEntries[lane].count == entriesBefore + misses,
            "the batch names every miss")
        check(f.gate.reads[lane].count == before + 2, "one batch request")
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
            f.volumeCondition.drainEntered()
            handler(f.volume).close(f.secondFile, context: testContext()) { closed.signal() }
            awaitSignal(f.volumeCondition.executorEntered, "the close waits for the batch")
            check(!arrived(closed), "the close waits")
        } else if scenario == 3 {
            let watch = DispatchSemaphore(value: 0)
            f.lanes[0].failedWatch = watch
            f.disconnectLane(0)
            awaitSignal(watch)
            check(f.lanes[0].sessionFailed, "the primary failed")
            // The watch event that would retire the controls ends before
            // `watch`.
            check(f.gate.controlRetirements.count == 0, "nothing retired")
            f.volumeCondition.drainEntered()
            handler(f.volume).deactivateVolume(options: []) { _ in stopped.signal() }
            awaitSignal(f.volumeCondition.executorEntered, "the stop waits for the batch")
            check(!arrived(stopped), "the stop waits")
        }
    }
    let closingAcks = DispatchSemaphore(value: 0)
    if queuedRetry {
        // The batch's REQUEST was taken, and the leader is a READ: every
        // batch ACK from here is the retry, the batch's closing ACK or the
        // successor's. The retry's carries EBADMSG.
        let requested = DispatchSemaphore(value: 0)
        f.lanes[lane].beforeRequest = { behind in
            if behind { requested.signal() }
            return true
        }
        f.lanes[lane].beforeBatchAck = { ack in
            if host32(ack.status) == 0 { closingAcks.signal() }
        }
        // Only the batch's first group lands, entries 0 to 2. The owner
        // offers the successor once it sees them ready, while the gate
        // holds the group with entry 4.
        f.gate.releaseNext(lane)
        awaitSignal(requested, "the successor's REQUEST")
        check(f.gate.retryAcks.count == 0, "the successor's REQUEST goes ahead of the retry")
    }
    // The batch's failure (2) fails a family of two lanes, which holds the
    // volume (laneLossHold): its members wait out the hold's settle, whose
    // raw clock and job are held from before the failure.
    let hold =
        scenario == 2 ? (clock: RawClock(), settle: holdingDelays(on: executor(f.volume))) : nil
    f.gate.releaseLane(lane)
    if let hold {
        endLaneLossHold(hold.clock, hold.settle, completed, "a member of the batch")
        awaited += 1
    }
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
        // A batch's read replies once its bytes are copied, which can be
        // before its lane publishes DONE, and DONE comes once the batch's
        // closing ACK is queued, ahead of its post. The hook runs before
        // the server counts an ACK, and the server answers the successor's
        // ACK only once it answered the batch's: the second closing ACK
        // shows the first one counted.
        for _ in 0..<2 { awaitSignal(closingAcks, "a batch's closing ACK") }
        check(!arrived(closingAcks), "two closing ACKs")
        let successorAcks = f.gate.successorAcks.count
        let batches = f.gate.batches[lane].count - batchesBefore
        check(
            successorAcks == 1 && batches == 2,
            "the successor went once, ahead of the batch's closing ACK: "
                + "\(successorAcks) successor ACKs, \(batches) batches")
        f.lanes[lane].beforeRequest = nil
        f.lanes[lane].beforeBatchAck = nil
    }
    if scenario == 0 { awaitSignal(closed) }
    if scenario == 3 { awaitSignal(stopped) }
    if scenario == 5 {
        check(
            f.gate.reads[lane].count == before + 1 && f.gate.batches[lane].count == batchesBefore,
            "an all-hit group sends nothing")
    }
    if scenario == 2 {
        // A direct batch's failure bypasses the ordinary stream completion.
        // Its pending-response suspension must not survive retirement and
        // a rebind.
        let reader = f.lanes[0]
        let retainedVolume = f.volume
        f.awaitConnectedControlsRetired("the failed family's controls")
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
    f.lanes[0].failedWatch = nil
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
    // The leader's READ is held at its end: its last cell landed, and the
    // Agent's part has not closed it, so the producer's stream still runs.
    holdFirstOrdinaryAck(f.lanes[0], ackEntered, ackReleased)
    let closingAcks = Counter()
    f.lanes[0].beforeOrdinaryAck = { ack in
        if closingAcks.add() == 0 {
            check(ack.status == 0 && host64(ack.sequence) == 1, "the leader's closing ACK")
        }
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
        // Waiting for the producer's end cannot satisfy this while the READ
        // is held there. The hold's guard outlasts this one, so a failure
        // names this check rather than the hold's.
        for _ in 0..<count {
            awaitSignal(completed, "published cache-only cohort waited for the producer final ACK")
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
    f.lanes[0].afterOrdinaryPass = nil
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
        head.operation == TLShareCellOperationRead.rawValue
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
        tail.operation == TLShareCellOperationBatch.rawValue && tail.count == 1
            && host64(tail.entries[0].offset) == 12 * 32768, "the successor's one entry")
    f.retire()
}

/// A partial FIFO behind a busy lane goes as its successor once the batch in
/// flight has at most 3 MiB left to land, while callbacks may still arrive:
/// held neither for the batch's ACK nor for a quiet burst. A batch of twelve
/// pages is that short from its first cell, so the successor's REQUEST is
/// seen while the batch's final group is still held. The callbacks of the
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
        let deadline = Date(timeIntervalSinceNow: TimeInterval(hangGuardSeconds))
        while f.gate.batches[0].count < 2 {
            check(
                f.gate.condition.wait(until: deadline),
                "the successor's batch goes (not in \(hangGuardSeconds) seconds)")
        }
    }
    check(f.gate.batchEntries[0].count == 15, "the successor names the other three")
    let early = 9
    for _ in 0..<early { awaitSignal(completed) }
    check(!arrived(completed), "the final group is held")
    let attributed = DispatchSemaphore(value: 0)
    f.volumeCondition.drainEntered()
    requestAttributes(f.volume, f.file, attributed)
    awaitSignal(f.volumeCondition.executorEntered, "the metadata waits for the lane")
    check(!arrived(attributed), "the metadata waits")
    f.gate.releaseLane(0)
    for _ in early..<15 { awaitSignal(completed) }
    awaitSignal(attributed)
    check(
        f.gate.batches[0].count == 2 && f.gate.reads[0].count == 3, "two batches after the leader")
    check(f.gate.successorAcks.count == 1, "the successor's REQUEST came ahead of the batch's ACK")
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
        record.operation == TLShareCellOperationBatch.rawValue,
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
    f.volumeCondition.drainEntered()
    release.signal()
    if scenario == 1 { awaitSignal(trailed) }
    if scenario == 2 {
        awaitSignal(f.volumeCondition.executorEntered, "a later job waits on the burst's reads")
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
            record.operation == TLShareCellOperationBatch.rawValue && record.count == 1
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
            record.operation == TLShareCellOperationBatch.rawValue && record.count == 1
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
            record.operation == TLShareCellOperationBatch.rawValue,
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
/// transaction then shows that lane's end: it is cancelled. Lane zero's
/// failure holds the volume as a lost lane's does (laneLossHold), so the
/// trailing read waits out the hold's settle first (1 to 3).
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
        f.lanes[0].afterBatchPass = {
            ackEntered.signal()
            awaitSignal(ackReleased, "the case releases lane zero's batch's end")
        }
        // Lane zero delivered its part, and its batch is held at its end,
        // before the Agent's part closes it: the straddle waits for lane
        // one's part.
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
        awaitSignal(f.volumeCondition.executorEntered, "the straddle's file waits for lane zero")
        check(!arrived(attributed), "the straddle's file waits")
        ackReleased.signal()
        awaitSignal(attributed)
        f.lanes[0].afterBatchPass = nil
    } else if scenario == 3 {
        let clock = RawClock()
        let settle = holdingDelays(on: executor(f.volume))
        f.lanes[0].failCompletion = true
        f.gate.releaseLane(0)
        endLaneLossHold(clock, settle, trailed, "the trailing read")
        check(!arrived(straddled), "the straddle waits for lane one")
        // Lane one delivers the straddle's last fragment while its batch is
        // held at its end: the straddle replies with the error lane zero
        // stored.
        let ackEntered = DispatchSemaphore(value: 0)
        let ackReleased = DispatchSemaphore(value: 0)
        f.lanes[1].afterBatchPass = {
            ackEntered.signal()
            awaitSignal(ackReleased, "the case releases lane one's batch's end")
        }
        f.gate.releaseLane(1)
        awaitSignal(ackEntered)
        awaitSignal(straddled)
        awaitSignal(other)
        ackReleased.signal()
        f.lanes[1].afterBatchPass = nil
    } else {
        if scenario == 2 {
            f.gate.releaseLane(1)
            awaitSignal(other)
            check(!arrived(straddled), "the straddle waits for lane zero")
        }
        let clock = RawClock()
        let settle = holdingDelays(on: executor(f.volume))
        f.lanes[0].failBatchCompletion = true
        f.gate.releaseLane(0)
        endLaneLossHold(clock, settle, trailed, "the trailing read")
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

/// The reader hands the successor to the Agent's part once the old cohort
/// has 3 MiB left to land, and the successor's REQUEST leaves while the
/// cohort's last group is still to land: the cohort copied each earlier
/// group as it was ready, and not one byte of its final one yet. The Agent's
/// part posts the REQUEST on its own thread, so the copy of the group that
/// landed before it may run beside the post. Every copy of the cohort
/// precedes the reply of its callbacks, and the cohort's closing ACK is the
/// Agent's part's, sent as the cohort's last cell lands. The old owner then
/// looks once at the successor, which never waits. This tells the order
/// apart from merely scheduling the successor before the old callbacks, an
/// order that still serialized every copy into the callers' buffers.
private func batchStartsSuccessorBeforeCopy(_ scenario: Int) {
    let failSuccessorPost = scenario == 1
    let revokeSuccessor = scenario == 2
    let failClosingAck = scenario == 3
    let failSuccessorStart = failSuccessorPost || failClosingAck
    let advanceEarly = scenario == 4 || scenario == 5
    // The cohorts' lane. Only a primary watches its control channel, so the
    // scenario that ends it while the successor is held (2) runs the cohorts
    // on lane one.
    let lane = revokeSuccessor ? 1 : 0
    fputs("queued-read-successor scenario=\(scenario)\n", stderr)
    let f = ConcurrentFixture(secondFile: true)
    let led = DispatchSemaphore(value: 0)
    let completed = DispatchSemaphore(value: 0)
    let observed = DispatchSemaphore(value: 0)
    let reentered = DispatchSemaphore(value: 0)
    let retired = DispatchSemaphore(value: 0)
    // Signalled as each of cohort one's callbacks has its reply, ahead of
    // any reentry: the reader delivered that entry.
    let delivered = DispatchSemaphore(value: 0)
    // Cohort one's lane ended, as its first callback sees it ahead of its
    // metadata call and then tells the case.
    let laneEnded = DispatchSemaphore(value: 0)
    let cohortRetired = DispatchSemaphore(value: 0)
    // Signalled as each read that fails has its reply.
    let failedReply = DispatchSemaphore(value: 0)
    burstRead(f, laneOffset(lane, 12 * payloadBytes), 4096, led)
    f.gate.waitForArrivals(1, lane: lane)
    let replies = Counter()
    // Cohort one's megabytes that have landed when its successor's REQUEST
    // leaves, and those of them it has copied by then: all but the group
    // that just landed.
    let landed = batchMaximum - successorLeadBytes / payloadBytes
    let copied = landed - groupParts
    let pendingCopy = Box<[GuardedBuffer]?>(nil)
    autoreleasepool {
        var first: [GuardedBuffer] = []
        for index in 0..<24 {
            let buffer = output(payloadBytes, retired: retired)
            if index < 12 { first.append(buffer) }
            let weak = Weak(buffer)
            let offset = laneOffset(lane, (index % 12) * payloadBytes)
            let source = index < 12 ? f.source : f.secondSource!
            startRead(f.volume, index < 12 ? f.file : f.secondFile, offset, buffer) {
                result, error in
                check(weak.object != nil, "the volume holds the buffer")
                // Cohort one's callbacks reply once their bytes verified: a
                // failure after that leaves them their data. The successor's
                // failed REQUEST (1) comes ahead of the check of the group
                // that landed before it; the cohort's failed ACK (3) once
                // every entry replied.
                // The group that landed before the failed REQUEST (1) is
                // the reader's to copy from the moment it handed the
                // successor over, while the Agent's part posts the REQUEST:
                // its callbacks reply either way.
                let either = failSuccessorPost && (copied..<landed).contains(index)
                let failed =
                    index >= 12
                    ? failSuccessorStart || revokeSuccessor
                    : failSuccessorPost && (either ? result == nil : index >= landed)
                check(
                    failed ? (result == nil && error != nil) : (result != nil && error == nil),
                    "successor scenario=\(scenario) index=\(index) result=\(result != nil) "
                        + "error=\(code(error)) expectedFailure=\(failed)")
                if !failed { weak.object?.verify(source, offset: offset) }
                if index < 12 { delivered.signal() }
                if failed { failedReply.signal() }
                replies.add()
                if index == 0 && !failSuccessorStart {
                    // Cohort one's lane ends behind a barrier queued ahead
                    // of the metadata call on the volume's serial executor,
                    // with this callback still running: the old owner
                    // copied every entry, looked once at the successor, and
                    // the cohort retired collectively.
                    signalLanesEnded(f.volume, f.file, laneEnded)
                    awaitSignal(laneEnded, "cohort one's lane ends")
                    f.volumeCondition.drainEntered()
                    cohortRetired.signal()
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
    let reader = f.lanes[lane]
    guard let verbs = reader.verbs else { fail("the cohorts' lane has its transfers") }
    if failClosingAck {
        // The Agent's part closes cohort one as the cohort's last cell
        // lands, on its own thread, whatever the reader has delivered by
        // then. Its closing ACK fails to post once the reader delivered the
        // rest of the cohort: a failure after that leaves every entry its
        // data.
        verbs.beforeFailedSend = {
            for _ in 0..<(batchMaximum - 2 * groupParts) {
                awaitSignal(delivered, "cohort one's last entries reply")
            }
        }
    }
    let gate = f.gate
    let source = f.source
    let before = RotorFSReadProfileReadSnapshot()
    reader.beforeRequest = { behind in
        // The successor's REQUEST, behind cohort one, which awaits its ACK.
        if !behind || checked.exchange(true, ordering: .sequentiallyConsistent) { return true }
        check(gate.batchAcks[lane].count == 0, "cohort one awaits its ACK")
        // The reader copied every group before the one that landed last,
        // and handed the successor to the Agent's part before it copies
        // that one, which it may be doing now. The cohort's last group is
        // held at the gate.
        for (index, buffer) in (pendingCopy.value ?? []).enumerated() {
            if index < copied {
                buffer.verify(source, offset: laneOffset(lane, index * payloadBytes))
            } else if index >= landed {
                check(buffer.untouched, "the group at the gate is not yet copied")
            }
        }
        // Cohort one's closing ACK, the next cell the lane sends, fails to
        // post.
        if failClosingAck { verbs.failSend = EPIPE }
        // The successor's cells land one at a poll.
        if scenario == 5 { verbs.receiveDeliveryLimit = 1 }
        observed.signal()
        return !failSuccessorPost
    }
    let batchAcked = DispatchSemaphore(value: 0)
    reader.beforeBatchAck = { _ in
        // The Agent's part closes cohort one as the cohort's last cell
        // lands, whatever the reader has copied by then: every copy is
        // checked where its callback replies.
        pendingCopy.value = nil
        batchAcked.signal()
    }
    f.gate.releaseNext(lane)
    awaitSignal(led)
    f.gate.waitForArrivals(2, lane: lane)
    check(f.gate.batches[lane].count == 1, "cohort one's batch")
    // The successor's failed start (1, 3) and the primary's end (2) each fail
    // a family of two lanes, which holds the volume (laneLossHold): the reads
    // that meet the failure wait out the hold's settle, whose raw clock and
    // job the case holds from before the failure.
    var hold =
        failSuccessorStart
        ? (clock: RawClock(), settle: holdingDelays(on: executor(f.volume))) : nil
    // Land cohort one's first three groups, each of the first two once the
    // reader delivered the one before it. The reader then hands the
    // successor to the Agent's part, which posts its REQUEST on its own
    // thread: the cohort's last group stays at the gate until the REQUEST
    // went, so the REQUEST is behind the cohort.
    for group in 0..<3 {
        f.gate.releaseNext(lane)
        if group < 2 {
            for _ in 0..<groupParts {
                awaitSignal(delivered, "cohort one's group \(group) replies")
            }
        }
    }
    awaitSignal(observed, "the successor's REQUEST")
    // Land the cohort's last group. Cohort two's first group meets the gate
    // at the turn that posts cohort one's closing ACK: it is held there, or
    // lands at that turn.
    f.gate.releaseNext(lane)
    // Two groups can become ready at once; later ones stay held.
    if advanceEarly { for _ in 0..<2 { f.gate.releaseNext(lane) } }
    if failSuccessorStart { pendingCopy.value = nil }
    if !failSuccessorStart {
        f.gate.waitForArrivals(advanceEarly ? 8 : 6, lane: lane)
        // The successor's REQUEST went before cohort one's closing ACK.
        check(
            f.gate.batches[lane].count == 2 && f.gate.batchEntries[lane].count == 24,
            "the successor's batch")
        check(
            f.gate.successorAcks.count == 1,
            "the successor's REQUEST came ahead of cohort one's closing ACK")
        // Cohort one retires while the gate holds the rest of the
        // successor: its owner's one early look came without waiting for
        // it.
        awaitSignal(cohortRetired, "cohort one retires")
        if revokeSuccessor {
            // The first cohort's callback reentered metadata, which waits on
            // the independently owned successor, whose cells are still held
            // at the gate.
            awaitSignal(
                f.volumeCondition.executorEntered,
                "the callback's metadata waits for the successor")
            hold = (clock: RawClock(), settle: holdingDelays(on: executor(f.volume)))
            let watch = DispatchSemaphore(value: 0)
            f.lanes[0].failedWatch = watch
            f.disconnectLane(0)
            awaitSignal(watch)
            check(f.lanes[0].sessionFailed, "the primary failed")
            // The watch event that would retire the controls ends before
            // `watch`.
            check(f.gate.controlRetirements.count == 0, "nothing retired")
        }
        f.gate.releaseLane(lane)
    }
    if let hold { endLaneLossHold(hold.clock, hold.settle, failedReply, "a failed read") }
    for _ in 0..<24 { awaitSignal(completed) }
    for _ in 0..<24 { awaitSignal(retired) }
    check(
        checked.load(ordering: .sequentiallyConsistent) && replies.count == 24, "every read replied"
    )
    if revokeSuccessor {
        check(
            f.gate.batchAcks[lane].count >= 1 && f.gate.batchAcks[lane].count <= 2,
            "the batch ACKs")
    } else if failSuccessorStart {
        check(f.gate.batchAcks[lane].count == 0, "the batch ACKs")
    } else {
        // Each cohort's closing ACK, which the Agent's part sends on its
        // own thread as the cohort's last cell lands: the successor's may
        // come after its callbacks replied.
        for _ in 0..<2 { awaitSignal(batchAcked, "a cohort's closing ACK") }
        check(!arrived(batchAcked), "the batch ACKs")
    }
    if failSuccessorStart {
        check(f.lanes[lane].sessionFailed, "the failed start failed the family")
        f.awaitConnectedControlsRetired("the failed family's controls")
        check(f.gate.controlRetirements.count == 2, "both controls retired")
    }
    reader.beforeRequest = nil
    reader.beforeBatchAck = nil
    verbs.beforeFailedSend = nil
    f.lanes[0].failedWatch = nil
    if !failSuccessorStart { check(pendingCopy.value == nil, "cohort one's closing ACK came") }
    if !failSuccessorStart && !revokeSuccessor {
        awaitLanes(f.volume, f.secondFile)
        // The old owner's one early look at the successor, once its own
        // cohort is whole, and before cohort one's lane ended. It never
        // waits: it finds the megabytes the Agent's part has landed of the
        // successor by then, nothing while the gate holds the successor's
        // first group, and at most the two groups the gate let through. The
        // Agent's part counts each entry ready as it lands, so the look may
        // come part way through a group.
        let after = RotorFSReadProfileReadSnapshot()
        let early = after.batchEarlyRetiredGroups - before.batchEarlyRetiredGroups
        check(
            after.batchEarlyPolls == before.batchEarlyPolls + 1
                && early <= UInt64(advanceEarly ? 2 * groupParts : 0),
            "the old owner's one early look")
    }
    if failClosingAck { check(verbs.failSend == 0, "the ACK's post failed") }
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
    return f
}

/// Observe the primary's hint as the Agent would, with the shared
/// memory mapped before the relay unlinks it. Read these words only
/// between settled callbacks, with no publisher active. Each fixture's
/// scan clock is pinned, so no gap between settled reads reaches an idle
/// limit and every run of 64 serial reads publishes at its last read.
private func kernelScanHint(readOnly: Bool) {
    let source = oracleSource().copy()
    source.grow(to: 256 * payloadBytes)
    let secondSource = oracleSource(second: true).copy()
    secondSource.grow(to: 256 * payloadBytes)
    let enableOffset = MemoryLayout<TLRegionHead>.offset(of: \.adviceEnable)!
    let fileOffset = MemoryLayout<TLRegionHead>.offset(of: \.adviceFile)!
    let sizeOffset = MemoryLayout<TLRegionHead>.offset(of: \.adviceSize)!
    let offsetOffset = MemoryLayout<TLRegionHead>.offset(of: \.adviceOffset)!
    let pathLenOffset = MemoryLayout<TLRegionHead>.offset(of: \.advicePathLength)!
    let pathOffset = MemoryLayout<TLRegionHead>.offset(of: \.advicePath)!

    let mappedRegions = Box<[UnsafeMutableRawPointer]>([])
    defer {
        for ptr in mappedRegions.value {
            munmap(ptr, Int(TLRegionHeadBytes))
        }
    }
    @Sendable func mapRegion(_ region: RotorFSReaderRegion) -> UnsafeMutableRawPointer {
        let fd = withUnsafeBytes(of: region.name) { bytes in
            RotorFSSharedMemoryOpen(bytes.baseAddress!.assumingMemoryBound(to: CChar.self), O_RDWR, 0)
        }
        check(fd >= 0, "the primary region can be opened")
        let mapped = mmap(nil, Int(TLRegionHeadBytes), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)!
        close(fd)
        check(mapped != MAP_FAILED, "the primary region can be mapped")
        mapped.storeBytes(of: UInt32(1), toByteOffset: enableOffset, as: UInt32.self)
        mappedRegions.value.append(mapped)
        return mapped
    }
    func adviceFile(_ regionHead: UnsafeMutableRawPointer) -> UInt64 {
        regionHead.load(fromByteOffset: fileOffset, as: UInt64.self)
    }
    func adviceSize(_ regionHead: UnsafeMutableRawPointer) -> UInt64 {
        regionHead.load(fromByteOffset: sizeOffset, as: UInt64.self)
    }
    func adviceOffset(_ regionHead: UnsafeMutableRawPointer) -> UInt64 {
        regionHead.load(fromByteOffset: offsetOffset, as: UInt64.self)
    }
    func pathLen(_ regionHead: UnsafeMutableRawPointer) -> UInt64 {
        regionHead.load(fromByteOffset: pathLenOffset, as: UInt64.self)
    }
    func hintName(_ regionHead: UnsafeMutableRawPointer) -> String {
        let len = Int(pathLen(regionHead))
        let bytes = UnsafeRawBufferPointer(start: regionHead.advanced(by: pathOffset), count: len)
        return String(decoding: bytes, as: UTF8.self)
    }

    func pinScanClock(_ fixture: ConcurrentFixture) {
        RotorFSVolumePinScanClock(volumeCore(fixture.volume))
    }

    /// Runs a 64 MiB sequential scan from `startMiB`, which publishes a hint
    /// that names `expectedName` and follows the scan's last read.
    func publishScan(
        _ fixture: ConcurrentFixture, _ item: FSItem, _ itemSource: Source,
        _ regionHead: UnsafeMutableRawPointer,
        startMiB: Int = 0, expectedLen: UInt64, expectedName: String,
        message: String, file: StaticString = #fileID, line: UInt = #line
    ) {
        let expectedOffset = UInt64((startMiB + 64) * payloadBytes)
        for mib in startMiB..<(startMiB + 64) {
            settledRead(fixture, item, itemSource, mib * payloadBytes, payloadBytes)
        }
        check(
            pathLen(regionHead) == expectedLen && hintName(regionHead) == expectedName
                && adviceOffset(regionHead) == expectedOffset,
            "\(message) (pathLen=\(pathLen(regionHead)), hintName=\(hintName(regionHead)), offset=\(adviceOffset(regionHead)))",
            file: file, line: line)
    }

    /// Runs a 64 MiB sequential scan that must NOT engage tracking or publish
    /// a hint. Because `advise_scan_locked` leaves tracking disengaged after
    /// any disqualified 1 MiB read regardless of wall-clock gaps (whereas an
    /// eligible 1 MiB read engages tracking immediately), asserting
    /// `!RotorFSVolumeScanEngaged` after every read is timing-free.
    func assertNoScanHint(
        _ fixture: ConcurrentFixture, _ item: FSItem, _ itemSource: Source,
        _ regionHead: UnsafeMutableRawPointer, startMiB: Int = 64,
        message: String, file: StaticString = #fileID, line: UInt = #line
    ) {
        let core = volumeCore(fixture.volume)
        for mib in startMiB..<(startMiB + 64) {
            settledRead(fixture, item, itemSource, mib * payloadBytes, payloadBytes)
            check(
                !RotorFSVolumeScanEngaged(core) && pathLen(regionHead) == 0,
                message, file: file, line: line)
        }
    }

    var head: UnsafeMutableRawPointer!
    let f = ConcurrentFixture(
        secondFile: true, source: source, secondSource: secondSource,
        writeLanes: !readOnly, readOnly: readOnly
    ) { region in
        head = mapRegion(region)
    }
    pinScanClock(f)
    f.gate.releaseLane(0)
    f.gate.releaseLane(1)

    let fCore = volumeCore(f.volume)
    for mib in 0..<64 {
        check(pathLen(head) == 0, "no kernel hint before the full scan")
        settledRead(f, f.file, source, mib * payloadBytes, payloadBytes)
        if mib == 0 {
            check(
                RotorFSVolumeScanEngaged(fCore),
                "first eligible 1 MiB read engages scan tracking")
        }
    }
    check(pathLen(head) == 7, "initial 64 MiB scan publishes a kernel hint")
    check(adviceFile(head) == f.file.file.identifier, "hint names the mounted inode")
    check(adviceSize(head) == UInt64(256 * payloadBytes), "hint carries the file size")
    check(adviceOffset(head) == UInt64(64 * payloadBytes), "hint follows demand")
    check(pathLen(head) == 7 && hintName(head) == "fixture", "relative name")
    // Out-of-order clusters inside the active forward window keep the hint
    // live without withdrawing or re-issuing.
    for mib in [65, 64, 67, 66] {
        settledRead(f, f.file, source, mib * payloadBytes, payloadBytes)
        check(
            adviceOffset(head) == UInt64(64 * payloadBytes) && pathLen(head) == 7,
            "active window stays live")
    }
    // Jumping far ahead (as to a second extent) withdraws immediately and
    // starts tracking the new run, re-issuing after 64 consecutive clusters.
    settledRead(f, f.file, source, 160 * payloadBytes, payloadBytes)
    check(pathLen(head) == 0, "a far jump withdraws the prior scan")
    for mib in 161..<224 {
        settledRead(f, f.file, source, mib * payloadBytes, payloadBytes)
    }
    check(
        adviceOffset(head) == UInt64(224 * payloadBytes) && pathLen(head) == 7,
        "new extent re-triggers after 64 MiB")
    // A competing read on another file withdraws immediately.
    settledRead(f, f.secondFile, f.secondSource!, 0, 16 * 1024)
    check(pathLen(head) == 0, "a competing file withdraws advice")
    check(!RotorFSVolumeScanEngaged(fCore), "competing file disengages scan tracking")

    if readOnly {
        // Clearing adviceEnable mid-ramp-up prevents hint publication and
        // disengages the tracker when the 64 MiB threshold is reached; with
        // adviceEnable still clear, a subsequent serial 1 MiB read never
        // re-engages tracking.
        settledRead(f, f.file, source, 0, payloadBytes)
        check(
            RotorFSVolumeScanEngaged(fCore),
            "first serial 1 MiB read engages tracking while adviceEnable is set")
        head.storeBytes(of: UInt32(0), toByteOffset: enableOffset, as: UInt32.self)
        for mib in 1..<64 {
            check(
                RotorFSVolumeScanEngaged(fCore),
                "tracking stays engaged until the 64 MiB threshold")
            settledRead(f, f.file, source, mib * payloadBytes, payloadBytes)
            check(
                pathLen(head) == 0,
                "no hint publishes after adviceEnable is cleared mid-scan")
        }
        check(
            !RotorFSVolumeScanEngaged(fCore),
            "reaching 64 MiB with adviceEnable cleared disengages scan tracking")
        settledRead(f, f.file, source, 64 * payloadBytes, payloadBytes)
        check(
            !RotorFSVolumeScanEngaged(fCore) && pathLen(head) == 0,
            "serial 1 MiB read while adviceEnable is clear stays unengaged")
        head.storeBytes(of: UInt32(1), toByteOffset: enableOffset, as: UInt32.self)

        // Closing the scanned file withdraws immediately.
        publishScan(
            f, f.file, source, head, expectedLen: 7, expectedName: "fixture",
            message: "re-trigger before close")
        close(f.volume, f.file)
        check(pathLen(head) == 0, "close withdraws advice")
        check(open(f.volume, f.file, write: false) == nil, "reopen after close")

        // On a Read Only volume, `.read` + `.readWriteWithCache` grants
        // `.readCache` without opening a writable server handle or setting
        // `write_open` (`!core.read_only` guard), so scans still publish.
        let roWriteCache = DispatchSemaphore(value: 0)
        handler(f.volume).open(
            f.file, modes: .read, cacheMode: .readWriteWithCache, context: testContext()
        ) { result, error in
            check(
                error == nil && result?.grantedCoherency == .readCache,
                "read-only volume grants .readCache for .read + .readWriteWithCache")
            roWriteCache.signal()
        }
        awaitSignal(roWriteCache)
        check(
            f.volumeCondition.withLock { !f.file.file.writableHandle },
            "read-only .read + .readWriteWithCache keeps a read-only server handle")
        publishScan(
            f, f.file, source, head, expectedLen: 7, expectedName: "fixture",
            message: "read-only .read + .readWriteWithCache still publishes scan hints")

        // A handover notice withdraws immediately.
        if let notice = takeHandoverNotice() {
            let reply = handOver(notice)
            check(reply == UInt32(TLConnectionBrokerHandoverDrained), "handover drained")
            check(pathLen(head) == 0, "handover withdraws advice")
        } else {
            fail("the volume registered a handover notice")
        }
        f.retire()

        // Stopping a volume withdraws an active scan hint, and lane loss holds
        // and withdraws immediately.
        for stopCase in [true, false] {
            var h2: UnsafeMutableRawPointer!
            let f2 = ConcurrentFixture(secondFile: false, source: source, readOnly: true) {
                region in
                h2 = mapRegion(region)
            }
            pinScanClock(f2)
            f2.gate.releaseLane(0)
            f2.gate.releaseLane(1)
            publishScan(
                f2, f2.file, source, h2, expectedLen: 7, expectedName: "fixture",
                message: "hint active before stop or lane loss")
            if stopCase {
                stop(f2.volume)
                check(pathLen(h2) == 0, "stop withdraws active advice")
                f2.volume = nil
            } else {
                // Read past the cached scan + read-ahead window on lane 1 so the
                // request hits the failing transport and triggers hold_for_lane_loss.
                // The raw clock holds from before the failure, so the hold
                // lasts until the case moves the clock past its settle, and
                // the settle's job waits for the case to queue it.
                let clock = RawClock()
                let settle = holdingDelays(on: executor(f2.volume))
                f2.lanes[1].failCompletion = true
                let failed = DispatchSemaphore(value: 0)
                let buf = output(4096)
                let missOnLaneOne = 180 * payloadBytes  // 45 * 4 MiB -> lane 1
                concurrentRead(f2, missOnLaneOne, buf) { _, error in
                    check(error != nil, "lane-loss read fails once settle expires")
                    failed.signal()
                }
                awaitSignal(settle.kept, "lane loss holds the volume and schedules its settle")
                check(pathLen(h2) == 0, "lane loss withdraws active advice")
                check(!arrived(failed), "the lane-loss read waits out the hold")
                clock.advance(by: laneLossSettle)
                settle.end()
                awaitSignal(failed)
                clock.release()
            }
            f2.retire()
        }
    } else {
        let size = UInt64(source.count)
        let gate = f.gate
        for writer in f.writers {
            writer.endWrite = { write in
                let itemID = gate.itemID(forHandle: write.handle) ?? (write.handle == 124 ? 3 : 2)
                let committedSize =
                    itemID == 2 ? gate.locked { gate.firstSize ?? size } : size
                var end = WriteEnd.committed(write, size: committedSize, generation: 2)
                end.response.itemID = wire64(itemID)
                end.response.parentID = wire64(itemID == 5 ? 4 : 1)
                end.response.mode = wire32(0o600)
                end.response.linkCount = wire32(1)
                return end
            }
        }

        // 0. Read-only open and read-cache upgrade on an actively scanned file
        // keep the live hint intact without churning the server handle.
        publishScan(
            f, f.file, source, head, expectedLen: 7, expectedName: "fixture",
            message: "fresh scan on writable mount")
        let initialHandle = f.volumeCondition.withLock { f.file.file.handle }
        check(open(f.volume, f.file, write: false) == nil, "live-hint read-only open succeeds")
        check(
            pathLen(head) == 7 && hintName(head) == "fixture",
            "live-hint read-only open preserves active hint")
        let upgradedRead = DispatchSemaphore(value: 0)
        handler(f.volume).upgrade(f.file, cacheMode: .readWithCache, context: testContext()) {
            result, error in
            check(result != nil && error == nil, "live-hint read-cache upgrade succeeds")
            upgradedRead.signal()
        }
        awaitSignal(upgradedRead)
        check(
            pathLen(head) == 7 && hintName(head) == "fixture"
                && f.volumeCondition.withLock { f.file.file.handle } == initialHandle,
            "live-hint read-cache upgrade preserves active hint and existing handle")

        // 1. Writing another file over duplex write lanes preserves an active
        // scan on a read-only file.
        check(
            write(f.volume, f.secondFile, 0, Data(repeating: 0x5a, count: payloadBytes)) == nil,
            "write to another file succeeds")
        check(synchronize(f.volume) == nil, "flush other file")
        check(
            pathLen(head) == 7 && hintName(head) == "fixture",
            "writing another file preserves scan hint")

        // 2. A rejected write-open withdraws any live hint on attempt without
        // poisoning `write_open`; successful write-open and upgrade to
        // `.readWriteWithCache` adopt fresh writable handles, while
        // `open(..., modes: .read, cacheMode: .readWriteWithCache)` keeps a
        // read-only server handle while setting `write_open`; all three
        // withdraw immediately and suppress hints until closed and reopened
        // read-only.
        f.gate.failNextWriteOpen.store(true, ordering: .sequentiallyConsistent)
        check(
            open(f.volume, f.file, write: true)?.code == Int(EACCES),
            "rejected write-open reports EACCES")
        check(pathLen(head) == 0, "write-open attempt withdraws active hint")
        publishScan(
            f, f.file, source, head, expectedLen: 7, expectedName: "fixture",
            message: "failed write-open does not poison write_open")

        let beforeWriteHandle = f.volumeCondition.withLock { f.file.file.handle }
        let closesBeforeWriteOpen = f.gate.closes.count
        check(open(f.volume, f.file, write: true) == nil, "open scanned file for write")
        let writeHandle = f.volumeCondition.withLock { f.file.file.handle }
        check(
            writeHandle != beforeWriteHandle && f.gate.closes.count == closesBeforeWriteOpen + 1,
            "write-open adopts a fresh handle and closes the replaced one")
        check(pathLen(head) == 0, "write-open withdraws active hint")
        assertNoScanHint(
            f, f.file, source, head, message: "writable handle never publishes a hint")
        close(f.volume, f.file)
        check(open(f.volume, f.file, write: false) == nil, "reopen read-only after close")
        check(
            f.volumeCondition.withLock { f.file.file.handle } != writeHandle,
            "reopen after close allocates a fresh handle")
        publishScan(
            f, f.file, source, head, expectedLen: 7, expectedName: "fixture",
            message: "reopening read-only restores scan hints")

        let beforeUpgradeHandle = f.volumeCondition.withLock { f.file.file.handle }
        let upgraded = DispatchSemaphore(value: 0)
        handler(f.volume).upgrade(f.file, cacheMode: .readWriteWithCache, context: testContext()) {
            result, error in
            check(result != nil && error == nil, "upgrade to read-write succeeds")
            upgraded.signal()
        }
        awaitSignal(upgraded)
        check(
            f.volumeCondition.withLock { f.file.file.handle } != beforeUpgradeHandle,
            "upgrade to read-write adopts a fresh handle")
        check(pathLen(head) == 0, "upgrade to read-write withdraws active hint")
        assertNoScanHint(
            f, f.file, source, head, message: "upgraded writable handle never publishes a hint")
        close(f.volume, f.file)
        check(open(f.volume, f.file, write: false) == nil, "reopen read-only after upgrade close")
        publishScan(
            f, f.file, source, head, expectedLen: 7, expectedName: "fixture",
            message: "reopening read-only after upgrade restores scan hints")

        let openedWriteCache = DispatchSemaphore(value: 0)
        handler(f.volume).open(
            f.file, modes: .read, cacheMode: .readWriteWithCache, context: testContext()
        ) { result, error in
            check(
                error == nil && result?.grantedCoherency == .writeBack,
                "open with readWriteWithCache grants writeBack coherency")
            openedWriteCache.signal()
        }
        awaitSignal(openedWriteCache)
        check(
            f.volumeCondition.withLock { !f.file.file.writableHandle },
            "open with .read + .readWriteWithCache keeps a read-only server handle")
        check(pathLen(head) == 0, "open with readWriteWithCache withdraws active hint")
        assertNoScanHint(
            f, f.file, source, head,
            message: "open with readWriteWithCache never publishes a hint")
        close(f.volume, f.file)
        check(
            open(f.volume, f.file, write: false) == nil,
            "reopen read-only after readWriteWithCache close")
        publishScan(
            f, f.file, source, head, expectedLen: 7, expectedName: "fixture",
            message: "reopening read-only after readWriteWithCache restores scan hints")

        // 3. A buffered write on the scanned file withdraws immediately and
        // suppresses hints BEFORE flush (`writes.has_file` alone while
        // `record.writable == false`, `write_open == false`, and
        // `unsynchronized == false`) as well as AFTER flush until close.
        let hold = holdFinal(f)
        check(
            write(f.volume, f.secondFile, 0, Data(repeating: 0x5a, count: payloadBytes)) == nil,
            "in-flight write on second file holds duplex write lane")
        awaitSignal(hold.due, "second file's write batch is in flight")
        check(
            pathLen(head) == 7 && hintName(head) == "fixture",
            "in-flight write on another file preserves active hint")
        check(
            write(f.volume, f.file, 0, Data(repeating: 0x5a, count: 4096)) == nil,
            "buffered write on scanned file")
        check(pathLen(head) == 0, "buffered write withdraws active hint")
        check(
            f.volumeCondition.withLock { !f.file.file.writableHandle },
            "buffered write has not opened scanned file writable yet")
        assertNoScanHint(
            f, f.file, source, head, startMiB: 64,
            message: "pre-flush buffered write suppresses hints via writes.has_file")
        check(
            f.volumeCondition.withLock { !f.file.file.writableHandle },
            "non-overlapping scan did not flush or open scanned file writable")
        hold.released.signal()
        check(synchronize(f.volume) == nil, "flush scanned file write")
        assertNoScanHint(
            f, f.file, source, head, startMiB: 64,
            message: "written file stays ineligible after flush until closed")
        close(f.volume, f.file)
        check(open(f.volume, f.file, write: false) == nil, "reopen read-only after write close")
        publishScan(
            f, f.file, source, head, expectedLen: 7, expectedName: "fixture",
            message: "closing synchronized write restores scan hints")

        // 4. Real size-changing truncation (`setAttributes` shrinking the file)
        // opens the file writable (`open_file(true)` withdraws immediately),
        // records the new size, and suppresses hints until closed.
        let truncatedSize = size - UInt64(4 * payloadBytes)
        let truncated = DispatchSemaphore(value: 0)
        let setSize = FSItem.SetAttributesRequest()
        setSize.size = truncatedSize
        handler(f.volume).setAttributes(setSize, on: f.file, context: testContext()) {
            attrs, error in
            check(attrs != nil && error == nil, "real size-changing truncate succeeds")
            truncated.signal()
        }
        awaitSignal(truncated)
        check(
            f.volumeCondition.withLock { f.file.file.facts.size } == truncatedSize,
            "truncation changed the recorded file size")
        check(pathLen(head) == 0, "real truncation withdraws active hint")
        assertNoScanHint(
            f, f.file, source, head, startMiB: 64,
            message: "truncated file stays ineligible until closed")
        close(f.volume, f.file)
        check(open(f.volume, f.file, write: false) == nil, "reopen read-only after truncate close")
        publishScan(
            f, f.file, source, head, expectedLen: 7, expectedName: "fixture",
            message: "closing after real truncate restores scan hints")
        check(
            adviceSize(head) == truncatedSize,
            "restored hint carries the truncated file size")

        // 4b. A remote size change on another Mac discovered during metadata
        // refresh (`retire_changed_content`) withdraws a live read-only hint
        // without opening the file for writing.
        let remoteSize = truncatedSize - UInt64(payloadBytes)
        f.gate.locked { f.gate.firstSize = remoteSize }
        f.expire(f.file)
        let refreshed = DispatchSemaphore(value: 0)
        requestAttributes(f.volume, f.file, refreshed)
        awaitSignal(refreshed)
        check(
            f.volumeCondition.withLock { f.file.file.facts.size } == remoteSize,
            "metadata refresh records remote size change")
        check(
            pathLen(head) == 0,
            "remote size change withdraws active hint via retire_changed_content")
        publishScan(
            f, f.file, source, head, expectedLen: 7, expectedName: "fixture",
            message: "fresh scan after remote size change publishes updated size")
        check(
            adviceSize(head) == remoteSize,
            "re-triggered hint carries refreshed remote size")
        f.gate.locked { f.gate.firstSize = truncatedSize }
        f.expire(f.file)
        let restoredSize = DispatchSemaphore(value: 0)
        requestAttributes(f.volume, f.file, restoredSize)
        awaitSignal(restoredSize)
        check(pathLen(head) == 0, "restoring size withdraws active hint")
        publishScan(
            f, f.file, source, head, expectedLen: 7, expectedName: "fixture",
            message: "re-establish hint at truncatedSize before step 5")

        // 5. Renaming a directory withdraws an active hint on a nested file
        // inside it; a fresh scan publishes the updated relative path.
        guard let subDir = lookup(f.volume, root(f.volume), "sub"),
            let nested = lookup(f.volume, subDir, "nested")
        else {
            fail("fixture looks up sub/nested")
        }
        check(open(f.volume, nested, write: false) == nil, "open sub/nested read-only")
        publishScan(
            f, nested, source, head, expectedLen: 10, expectedName: "sub/nested",
            message: "nested file scan publishes sub/nested")
        let renamedDir = DispatchSemaphore(value: 0)
        handler(f.volume).renameItem(
            subDir, inDirectory: root(f.volume), named: FSFileName(string: "sub"),
            to: FSFileName(string: "sub2"), inDirectory: root(f.volume), overItem: nil,
            context: testContext()
        ) { name, error in
            check(name != nil && error == nil, "directory rename succeeds")
            renamedDir.signal()
        }
        awaitSignal(renamedDir)
        check(pathLen(head) == 0, "directory rename withdraws active hint on nested file")
        publishScan(
            f, nested, source, head, expectedLen: 11, expectedName: "sub2/nested",
            message: "nested file scan after directory rename publishes sub2/nested")
        close(f.volume, nested)
        check(pathLen(head) == 0, "closing nested file withdraws active hint")

        // 6. Renaming the scanned file withdraws the stale path; renaming over
        // an existing scanned target (`overItem`) withdraws the replaced
        // target's hint; removing the scanned file withdraws immediately.
        publishScan(
            f, f.file, source, head, expectedLen: 7, expectedName: "fixture",
            message: "re-trigger scan before file rename")
        let renamed = DispatchSemaphore(value: 0)
        handler(f.volume).renameItem(
            f.file, inDirectory: root(f.volume), named: FSFileName(string: "fixture"),
            to: FSFileName(string: "renamed"), inDirectory: root(f.volume), overItem: nil,
            context: testContext()
        ) { name, error in
            check(name != nil && error == nil, "rename succeeds")
            renamed.signal()
        }
        awaitSignal(renamed)
        check(pathLen(head) == 0, "rename withdraws hint with old path")
        publishScan(
            f, f.file, source, head, expectedLen: 7, expectedName: "renamed",
            message: "scan after rename publishes new name")

        close(f.volume, f.secondFile)
        check(
            open(f.volume, f.secondFile, write: false) == nil,
            "reopen second file read-only after earlier writes")
        publishScan(
            f, f.secondFile, secondSource, head, expectedLen: 6, expectedName: "second",
            message: "scan target file before rename-over")
        check(
            adviceFile(head) == f.secondFile.file.identifier,
            "active hint belongs to the target file to be replaced")
        let renamedOver = DispatchSemaphore(value: 0)
        handler(f.volume).renameItem(
            f.file, inDirectory: root(f.volume), named: FSFileName(string: "renamed"),
            to: FSFileName(string: "second"), inDirectory: root(f.volume), overItem: f.secondFile,
            context: testContext()
        ) { name, error in
            check(name != nil && error == nil, "rename-over succeeds")
            renamedOver.signal()
        }
        awaitSignal(renamedOver)
        check(pathLen(head) == 0, "rename-over withdraws active hint on replaced target")
        publishScan(
            f, f.file, source, head, expectedLen: 6, expectedName: "second",
            message: "scan after rename-over publishes surviving file's new name")

        let removed = DispatchSemaphore(value: 0)
        handler(f.volume).removeItem(
            f.file, named: FSFileName(string: "second"), from: root(f.volume),
            context: testContext()
        ) { result, error in
            check(result != nil && error == nil, "remove succeeds")
            removed.signal()
        }
        awaitSignal(removed)
        check(pathLen(head) == 0, "remove withdraws active hint")
        f.retire()

        // 7. Resume / handover persistence & withdrawal tests on a writable mount:
        //    - Handover with an active hint withdraws immediately.
        //    - Local `write_open` survives `reset_file` across handover/resume
        //      and suppresses hints even after `prepare_read` reopens a
        //      read-only server handle; closing and reopening read-only
        //      restores hints.
        //    - Closing a resumed `write_open` file before any read hits the
        //      `handle == 0 && !unsynchronized` early return and still clears
        //      `write_open`.
        //    - `unsynchronized` (from truncation without `write_open`) survives
        //      handover/resume and suppresses hints until close.
        //    - Unsolicited link loss followed by `Kind::Resume` with a live
        //      scan withdraws the hint on the pre-drop region and resets scan
        //      state cleanly.
        var rHead: UnsafeMutableRawPointer!
        let fResume = ConcurrentFixture(secondFile: false, source: source, readOnly: false) {
            region in
            rHead = mapRegion(region)
        }
        pinScanClock(fResume)
        fResume.gate.releaseLane(0)
        fResume.gate.releaseLane(1)

        func resumeAndMap() -> UnsafeMutableRawPointer {
            let nextHead = Box<UnsafeMutableRawPointer?>(nil)
            fResume.resumePrimaryThroughBroker { region in
                nextHead.value = mapRegion(region)
            }
            guard let mapped = nextHead.value else {
                fail("resume mapped the new primary region")
            }
            return mapped
        }

        func handoverAndResume() -> UnsafeMutableRawPointer {
            guard let notice = takeHandoverNotice() else {
                fail("writable volume registered a handover notice")
            }
            let reply = handOver(notice)
            check(reply == UInt32(TLConnectionBrokerHandoverDrained), "handover drained")
            return resumeAndMap()
        }

        // 7a. Handover with active hint withdraws immediately.
        publishScan(
            fResume, fResume.file, source, rHead, expectedLen: 7, expectedName: "fixture",
            message: "active hint before writable handover")
        guard let initialNotice = takeHandoverNotice() else {
            fail("writable volume registered initial handover notice")
        }
        check(
            handOver(initialNotice) == UInt32(TLConnectionBrokerHandoverDrained),
            "initial writable handover drained")
        check(pathLen(rHead) == 0, "handover withdraws active hint on writable mount")
        rHead = resumeAndMap()
        check(pathLen(rHead) == 0, "fresh region after resume starts with no hint")
        publishScan(
            fResume, fResume.file, source, rHead, expectedLen: 7, expectedName: "fixture",
            message: "resumed writable volume publishes scan hint")

        // 7b. Write-open survives handover/resume after `reset_file` wipes
        // `record.handle` and `record.writable`.
        check(open(fResume.volume, fResume.file, write: true) == nil, "open write before resume")
        check(pathLen(rHead) == 0, "write-open withdraws hint before resume")
        rHead = handoverAndResume()
        check(
            fResume.volumeCondition.withLock {
                fResume.file.file.handle == 0 && !fResume.file.file.writableHandle
            },
            "resume reset_file wiped handle and record.writable")
        assertNoScanHint(
            fResume, fResume.file, source, rHead, startMiB: 64,
            message: "write_open survives resume and suppresses hints after read-only reopen")
        check(
            fResume.volumeCondition.withLock {
                fResume.file.file.handle != 0 && !fResume.file.file.writableHandle
            },
            "reads after resume reopened a non-writable server handle while write_open stayed set")
        close(fResume.volume, fResume.file)
        check(open(fResume.volume, fResume.file, write: false) == nil, "reopen RO after resume")
        publishScan(
            fResume, fResume.file, source, rHead, expectedLen: 7, expectedName: "fixture",
            message: "closing write-open file after resume restores hints")

        // 7c. Closing a resumed write-open file BEFORE any read (`handle == 0
        // && !unsynchronized`) still clears `write_open` before early return.
        check(
            open(fResume.volume, fResume.file, write: true) == nil,
            "open write before early-return close test")
        rHead = handoverAndResume()
        check(
            fResume.volumeCondition.withLock {
                fResume.file.file.handle == 0 && !fResume.file.file.writableHandle
            },
            "resume left handle == 0 before close")
        close(fResume.volume, fResume.file)
        check(
            open(fResume.volume, fResume.file, write: false) == nil,
            "reopen RO after handle-0 close")
        publishScan(
            fResume, fResume.file, source, rHead, expectedLen: 7, expectedName: "fixture",
            message: "handle-0 close cleared write_open so RO scan hints are restored")

        // 7d. `unsynchronized` alone (truncation without `write_open`) survives
        // handover/resume after `reset_file` clears `record.writable`.
        let resumeTruncated = DispatchSemaphore(value: 0)
        let resumeSetSize = FSItem.SetAttributesRequest()
        resumeSetSize.size = truncatedSize
        handler(fResume.volume).setAttributes(
            resumeSetSize, on: fResume.file, context: testContext()
        ) { attrs, error in
            check(attrs != nil && error == nil, "truncate before resume succeeds")
            resumeTruncated.signal()
        }
        awaitSignal(resumeTruncated)
        rHead = handoverAndResume()
        check(
            fResume.volumeCondition.withLock {
                fResume.file.file.handle == 0 && !fResume.file.file.writableHandle
            },
            "resume wiped handle and writable after truncation")
        assertNoScanHint(
            fResume, fResume.file, source, rHead, startMiB: 64,
            message: "unsynchronized alone suppresses hints across resume")
        check(
            fResume.volumeCondition.withLock {
                fResume.file.file.handle != 0 && !fResume.file.file.writableHandle
            },
            "reads after truncation resume used non-writable handle while unsynchronized blocked")
        close(fResume.volume, fResume.file)
        check(
            open(fResume.volume, fResume.file, write: false) == nil,
            "reopen RO after synchronized truncation close")
        publishScan(
            fResume, fResume.file, source, rHead, expectedLen: 7, expectedName: "fixture",
            message: "closing unsynchronized file restores hints")
        check(adviceSize(rHead) == truncatedSize, "hint reflects truncated size after resume")

        // 7e. Unsolicited link drop with an active scan live withdraws the
        // hint on the pre-drop region at port teardown (`Reader::end_port`),
        // and the subsequent `Kind::Resume` resets volume scan state
        // (`core.cancel_advice(None)`) so the resumed region requires a full
        // fresh 64 MiB run before publishing. (`dropped` is already tracked in
        // `mappedRegions` and unmapped by `defer`.)
        let rCore = volumeCore(fResume.volume)
        let dropped = rHead!
        check(
            pathLen(dropped) == 7 && RotorFSVolumeScanEngaged(rCore),
            "hint is live and scan tracker is engaged on pre-drop region before disconnect")
        fResume.disconnectCurrentPrimary()
        check(
            eventually { fResume.lanes[0].sessionFailed },
            "unsolicited primary disconnect fails session without handover")
        check(
            eventually { pathLen(dropped) == 0 },
            "unsolicited disconnect withdraws active hint on pre-drop region")
        check(
            RotorFSVolumeScanEngaged(rCore),
            "volume scan tracker stays engaged across unsolicited disconnect until Kind::Resume")
        rHead = resumeAndMap()
        check(
            pathLen(dropped) == 0,
            "pre-drop region remains withdrawn after Kind::Resume")
        check(
            !RotorFSVolumeScanEngaged(rCore),
            "Kind::Resume disengages scan tracker via core.cancel_advice(None)")
        check(pathLen(rHead) == 0, "Kind::Resume clears scan state before binding new region")
        for mib in 0..<64 {
            check(pathLen(rHead) == 0, "no stale scan hint before fresh 64 MiB run")
            settledRead(fResume, fResume.file, source, mib * payloadBytes, payloadBytes)
        }
        check(pathLen(rHead) == 7, "fresh 64 MiB run after Kind::Resume publishes hint")
        fResume.retire()
    }
}

/// Scan through EOF, then use the other file to evict the data while
/// retaining the first file's demand history. One page per MiB should
/// eventually hit on both lanes, even across stripe boundaries.
private func revisitingClusterHeads() {
    let f = denseRun(secondFile: true, split: false)
    let page = 16 * 1024
    for mib in 72..<128 {
        settledRead(f, f.file, f.source, mib * payloadBytes, payloadBytes)
    }
    for slot in 0..<48 {
        for lane in 0..<2 {
            settledRead(f, f.secondFile, f.secondSource!, lane * stripeBytes + slot * page, page)
        }
    }
    let before = RotorFSReadProfileReadSnapshot()
    let first = f.gate.locked { f.gate.readRequests.map { $0.count } }
    for mib in 8..<128 {
        settledRead(f, f.file, f.source, mib * payloadBytes, page)
    }
    let after = RotorFSReadProfileReadSnapshot()
    // The first 32 pages establish the stride. The next page on each
    // lane starts prediction, leaving 86 of the 120 pages to hit.
    check(after.cacheHits - before.cacheHits == 86, "each predicted page hit")
    check(after.prefetchBytes - before.prefetchBytes == UInt64(86 * page), "only useful pages")
    for lane in 0..<2 {
        let reads = f.gate.locked { f.gate.readRequests[lane].dropFirst(first[lane]) }
        check(reads.count == 60, "one transfer per requested page")
        for (i, read) in reads.enumerated() {
            check(
                !read.batch && host64(read.request.length) == UInt64(page)
                    && host64(read.request.offset) == UInt64((4 + i) * payloadBytes),
                "the exact page in lane order")
        }
    }
    // Random (non-strided) aligned 16 KiB reads inside the scanned extent must
    // not predict or add any prefetch bytes.
    for slot in 0..<48 {
        for lane in 0..<2 {
            settledRead(
                f, f.secondFile, f.secondSource!, lane * stripeBytes + (48 + slot) * page, page)
        }
    }
    let beforeRandom = RotorFSReadProfileReadSnapshot()
    let randomMiB = [
        41, 13, 97, 22, 118, 63, 9, 84, 52, 105, 19, 77, 31, 111, 15, 92,
        44, 68, 25, 121, 11, 79, 36, 103, 58, 17, 95, 29, 114, 49, 71, 21,
        88, 12, 66, 39, 109, 27, 82, 55,
    ]
    for mib in randomMiB {
        settledRead(f, f.file, f.source, mib * payloadBytes, page)
    }
    let afterRandom = RotorFSReadProfileReadSnapshot()
    check(
        afterRandom.prefetchBytes == beforeRandom.prefetchBytes,
        "random aligned 16 KiB pages after a scan trigger zero prefetch bytes")
    f.retire()
}

/// Whether a direct batch or metadata owns lane zero now.
private let laneOwned = Atomic<Bool>(false)

/// Holds `lane`'s first ordinary READ at its end until `released`: the
/// Agent's part has landed the READ's last cell, whose bytes the reader may
/// publish and copy, and has not closed the READ yet, so the reader's stream
/// still waits for its end and its closing ACK has not gone.
private func holdFirstOrdinaryAck(
    _ lane: ConcurrentReader, _ entered: DispatchSemaphore, _ released: DispatchSemaphore
) {
    let held = Atomic<Bool>(false)
    lane.afterOrdinaryPass = {
        if held.exchange(true, ordering: .sequentiallyConsistent) { return }
        entered.signal()
        // Twice the hang guard: a case's own wait behind the hold fails
        // first, and names what it waited for.
        check(
            released.wait(timeout: .now() + .seconds(2 * hangGuardSeconds)) == .success,
            "the case releases the first READ's end (not in \(2 * hangGuardSeconds) seconds)")
    }
}

/// A mixed same-file group is a direct batch: it owns lane zero from its
/// join through its end. The leader's demand fill is held at its end while
/// the group joins, so that fill's completion (and the group's own cache
/// hit) would chain a 1 MiB read-ahead into the batch without the exclusive
/// owner. The lane's server sees the reader's requests in the order the
/// reader handed them to the Agent's part: while the batch owns the lane,
/// its REQUEST is the only one.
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
    let owned = Counter()
    f.lanes[0].beforeRequest = { _ in
        if laneOwned.load(ordering: .sequentiallyConsistent) && gate.batchAcks[0].count == acks {
            check(
                owned.add() == 0,
                "speculative READ sent while a direct batch owned lane zero")
        }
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
    // the lane.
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
        record.operation == TLShareCellOperationBatch.rawValue && record.count == 1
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
        record.operation == TLShareCellOperationRead.rawValue
            && host64(record.request.offset) == UInt64(36 * mib + length)
            && host64(record.request.length) == UInt64(mib - length),
        "the resumed read-ahead's range")
    f.lanes[0].beforeRequest = nil
    f.lanes[0].afterOrdinaryPass = nil
    check(joinDisarmed && owned.count == 1, "the armed join happened, and the batch's REQUEST")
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
    f.lanes[0].beforeRequest = { _ in
        check(
            !laneOwned.load(ordering: .sequentiallyConsistent),
            "speculative READ sent while metadata owned lane zero")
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
    f.lanes[0].beforeRequest = nil
    f.lanes[0].afterOrdinaryPass = nil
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
    f.lanes[0].afterOrdinaryPass = nil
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
            record.operation == TLShareCellOperationRead.rawValue
                && host64(record.request.offset) == UInt64(offset)
                && host64(record.request.length) == UInt64(length), "read at \(offset)")
    }
    f.retire()
}

/// A cache-only group whose entries follow one another inside one bank
/// copies them together, from that pinned bank. Four quarter-megabyte reads
/// of one of lane zero's demand banks queue behind the parked first: each
/// lands its own bytes, and the group needs no batch and no failure.
private func cachedCohortCopiesABankRun() {
    fputs("cache-only-bank-run\n", stderr)
    let f = denseRun(secondFile: false, split: false)
    let quarter = payloadBytes / 4
    let base = laneOffset(0, 20 * payloadBytes)
    let gate = f.gate
    let batches = gate.batches[0].count
    let before = RotorFSReadProfileReadSnapshot()
    let completed = DispatchSemaphore(value: 0)
    f.volumeCondition.parkNextLock()
    for index in 0..<4 {
        let offset = base + index * quarter
        let buffer = output(quarter)
        concurrentRead(f, offset, buffer) { result, error in
            check(result != nil && error == nil, "the run's read at \(offset)")
            buffer.verify(f.source, offset: offset)
            completed.signal()
        }
        // The first entry's lane job parks before collecting its FIFO
        // successors.
        if index == 0 { awaitSignal(f.volumeCondition.parked, "the first entry parks") }
    }
    f.awaitPreparation()
    f.volumeCondition.resume.signal()
    for _ in 0..<4 { awaitSignal(completed) }
    awaitLanes(f.volume, f.file)
    f.settle()
    let after = RotorFSReadProfileReadSnapshot()
    check(!f.lanes[0].sessionFailed && gate.batches[0].count == batches, "no batch, no failure")
    check(
        after.batchCohorts == before.batchCohorts + 1
            && after.batchEntries == before.batchEntries + 4
            && after.batchFailures == before.batchFailures
            && after.batchRequests == before.batchRequests,
        "one cache-only cohort of four")
    f.retire()
}

/// A lane's read-ahead that fails between reads publishes its failure on the
/// lane's worker and nothing else. The next read's admission finds it with
/// every lane's monitor held, lets the auxiliary lane's go, and fails the
/// whole family, whose cleanup invalidates that lane under its own monitor.
/// The failure of a family of two lanes holds the volume (laneLossHold), so
/// the next read waits out the hold's settle and then meets the failure.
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
    // The raw clock holds from before the failure, so the hold lasts until
    // the case moves the clock past its settle, and the settle's job waits
    // for the case to queue it.
    let clock = RawClock()
    let settle = holdingDelays(on: executor(f.volume))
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
    endLaneLossHold(clock, settle, failed, "the next read")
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
    // The raw clock holds from before the failure, so the hold lasts until
    // the case moves the clock past its settle, and the settle's job waits
    // for the case to queue it.
    let clock = RawClock()
    let settle = holdingDelays(on: executor(f.volume))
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
    // The session fails as the family's last read retires, and its cleanup
    // stops the control watch, so no watch event is sure to report it: the
    // case reads the session's state.
    check(eventually { reader.sessionFailed }, "the family failed")
    awaitSignal(settle.kept, "the failure holds the volume and schedules its settle")
    // The read that met the failure joined the hold's reads before its
    // retirement failed the session. Without a resume, a read answered EIO
    // at once ends the same way; the resumed case, which answers the kept
    // read from the new session, tells the two apart.
    check(!arrived(firstAnswered), "the read that met the failure waits")
    let second = output(4096)
    let secondAnswered = DispatchSemaphore(value: 0)
    // Admission holds its caller, as it holds FSKit's thread.
    let asking = f.volumeCondition.call {
        concurrentRead(f, 0, second) { result, error in
            outcomes.withLock { $0[1] = result == nil ? code(error) : 0 }
            secondAnswered.signal()
        }
    }
    asking.awaitWait("a read asked for during the hold waits at admission")
    check(!arrived(secondAnswered), "a read asked for during the hold waits")
    clock.advance(by: laneLossSettle)
    guard resume else {
        settle.end()
        executor.signal()
        awaitSignal(firstAnswered, "the settle ends the hold")
        awaitSignal(secondAnswered, "the settle ends the hold")
        check(
            outcomes.withLock { $0 == [0: Int(EIO), 1: Int(EIO)] },
            "with the session still failed both reads meet it")
        clock.release()
        f.retire()
        return
    }
    // The resumed reads leave on lane zero's queue pair.
    let (peer, peerDone, channel) = rebindOverRDMA(f)
    settle.end()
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
    clock.release()
    f.retire()
    channel.finish()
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
        ("batchTravelsBesideAnotherFilesRead", batchTravelsBesideAnotherFilesRead),
        ("readAdmittedBeforeAFilesBatchWaitIsAsked", readAdmittedBeforeAFilesBatchWaitIsAsked),
        ("operationsWaitForTheirFilesBatch", operationsWaitForTheirFilesBatch),
        ("answerCrossedByABatchKeepsTheBatchsSize", answerCrossedByABatchKeepsTheBatchsSize),
        ("spaceSampleWaitsForATravellingBatch", spaceSampleWaitsForATravellingBatch),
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
        ("kernelScanHint", { kernelScanHint(readOnly: true) }),
        ("writableKernelScan", { kernelScanHint(readOnly: false) }),
        ("revisitingClusterHeads", revisitingClusterHeads),
        ("batchExcludesSpeculation", batchExcludesSpeculation),
        ("metadataExcludesSpeculation", metadataExcludesSpeculation),
        ("cachedCohortRefetchesRecycledEntry", cachedCohortRefetchesRecycledEntry),
        ("cachedCohortCopiesABankRun", cachedCohortCopiesABankRun),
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
