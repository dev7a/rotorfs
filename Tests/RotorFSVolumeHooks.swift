import Darwin
import Dispatch
import Synchronization

// This executable's close, dispatch_async_f, dispatch_after_f and
// dispatch_queue_create, which the static linker binds its own calls to, the
// extension's and the Rust core's included; every other image keeps the
// system's.

private typealias CloseFunction = @convention(c) (Int32) -> Int32
private let systemClose = systemFunction("close", as: CloseFunction.self)

/// close(2), which first releases a broker exchange the reader abandoned.
@_cdecl("close")
func rotorFSVolumeTestClose(_ descriptor: Int32) -> Int32 {
    brokerClosed(descriptor)
    return systemClose(descriptor)
}

typealias DispatchFunction = @convention(c) (UnsafeMutableRawPointer?) -> Void
private typealias DispatchAsyncFunction = @convention(c) (
    UnsafeMutableRawPointer, UnsafeMutableRawPointer?, DispatchFunction
) -> Void
private let systemDispatchAsync = systemFunction("dispatch_async_f", as: DispatchAsyncFunction.self)

/// The work queued onto one queue while a case watches it: the function of
/// each submission, oldest first, and a signal once each is queued.
final class QueuedWork: @unchecked Sendable {
    let queue: UnsafeMutableRawPointer
    let queued = DispatchSemaphore(value: 0)
    private let recorded = Mutex<[UInt]>([])

    fileprivate init(queue: UnsafeMutableRawPointer) { self.queue = queue }

    /// Each submission's function address, oldest first.
    var functions: [UInt] { recorded.withLock { $0 } }

    fileprivate func record(_ work: DispatchFunction) {
        recorded.withLock { $0.append(UInt(bitPattern: unsafeBitCast(work, to: UnsafeRawPointer.self))) }
        queued.signal()
    }
}

private let queueWatch = Mutex<QueuedWork?>(nil)

/// Watches the work queued onto `queue` with dispatch_async_f, as the Rust
/// core queues its executor's jobs, until `unwatchQueuedWork`.
func watchQueuedWork(_ queue: DispatchQueue) -> QueuedWork {
    let work = QueuedWork(queue: Unmanaged.passUnretained(queue).toOpaque())
    queueWatch.withLock { $0 = work }
    return work
}

func unwatchQueuedWork() {
    queueWatch.withLock { $0 = nil }
}

/// dispatch_async_f(3), which records work queued onto a watched queue
/// once the system queued it.
@_cdecl("dispatch_async_f")
func rotorFSVolumeTestDispatchAsync(
    _ queue: UnsafeMutableRawPointer, _ context: UnsafeMutableRawPointer?,
    _ work: DispatchFunction
) {
    systemDispatchAsync(queue, context, work)
    if let watch = queueWatch.withLock({ $0 }), watch.queue == queue { watch.record(work) }
}

private typealias DispatchAfterFunction = @convention(c) (
    UInt64, UnsafeMutableRawPointer, UnsafeMutableRawPointer?, DispatchFunction
) -> Void
private let systemDispatchAfter = systemFunction("dispatch_after_f", as: DispatchAfterFunction.self)

/// The delayed work queued onto one queue while a case watches it, as the
/// Rust core schedules a volume's folder-change ticks: how much was
/// scheduled, how much of it has yet to finish, and a signal as each
/// finishes. A watch that holds keeps each from the queue, whatever its
/// time, until the case releases it or ends the watch.
final class DelayedWork: @unchecked Sendable {
    let queue: UnsafeMutableRawPointer
    let finished = DispatchSemaphore(value: 0)
    /// The queue, which the work a holding watch keeps still runs on.
    private let target: DispatchQueue
    private let holds: Bool
    private let scheduled = Atomic<Int>(0)
    private let ran = Atomic<Int>(0)
    /// The runs a holding watch keeps, by address, oldest first, and
    /// whether the watch ended, after which a run scheduled by a thread that
    /// found the watch before it ended keeps its time.
    private let kept = Mutex<(ended: Bool, runs: [UInt])>((false, []))

    fileprivate init(queue: DispatchQueue, holds: Bool) {
        self.queue = Unmanaged.passUnretained(queue).toOpaque()
        target = queue
        self.holds = holds
    }

    /// The work scheduled while watched.
    var count: Int { scheduled.load(ordering: .sequentiallyConsistent) }

    /// The work scheduled while watched that has not finished.
    var pending: Int {
        let ran = ran.load(ordering: .sequentiallyConsistent)
        return count - ran
    }

    /// The work a holding watch keeps from the queue.
    var held: Int { kept.withLock { $0.runs.count } }

    /// Queues the work a holding watch kept onto its queue, oldest first, as
    /// if each one's time had come, and returns how many it queued.
    @discardableResult
    func release() -> Int { release(ending: false) }

    /// Ends the watch: the work it kept is queued as by `release`, and work
    /// scheduled after keeps its time.
    fileprivate func end() { release(ending: true) }

    @discardableResult
    private func release(ending: Bool) -> Int {
        let runs = kept.withLock { kept in
            kept.ended = kept.ended || ending
            defer { kept.runs.removeAll() }
            return kept.runs
        }
        for run in runs {
            systemDispatchAsync(queue, UnsafeMutableRawPointer(bitPattern: run), runWatched)
        }
        return runs.count
    }

    fileprivate func schedule(_ run: UnsafeMutablePointer<WatchedRun>, when: UInt64) {
        scheduled.add(1, ordering: .sequentiallyConsistent)
        let keeps =
            holds
            && kept.withLock { kept in
                if !kept.ended { kept.runs.append(UInt(bitPattern: run)) }
                return !kept.ended
            }
        if !keeps { systemDispatchAfter(when, queue, run, runWatched) }
    }

    fileprivate func finish() {
        ran.add(1, ordering: .sequentiallyConsistent)
        finished.signal()
    }
}

private let delayedWatch = Mutex<DelayedWork?>(nil)

/// Watches the work queued onto `queue` with dispatch_after_f, as the Rust
/// core schedules its executor's delayed jobs, until `unwatchDelayedWork`.
/// With `holding`, the watch keeps that work from the queue until the case
/// releases it or ends the watch.
func watchDelayedWork(_ queue: DispatchQueue, holding: Bool = false) -> DelayedWork {
    let work = DelayedWork(queue: queue, holds: holding)
    delayedWatch.withLock { $0 = work }
    return work
}

/// Ends the watch: the work it kept is queued at once, and later work keeps
/// its time.
func unwatchDelayedWork() {
    let watch = delayedWatch.withLock { watch in
        defer { watch = nil }
        return watch
    }
    watch?.end()
}

private struct WatchedRun {
    let watch: DelayedWork
    let context: UnsafeMutableRawPointer?
    let work: DispatchFunction
}

private let runWatched: DispatchFunction = { box in
    let run = box!.assumingMemoryBound(to: WatchedRun.self)
    let watched = run.move()
    run.deallocate()
    watched.work(watched.context)
    watched.watch.finish()
}

private struct ResumePoll {
    let context: UnsafeMutableRawPointer?
    let work: DispatchFunction
}

private let runResumePoll: DispatchFunction = { box in
    let poll = box!.assumingMemoryBound(to: ResumePoll.self)
    let work = poll.pointee
    poll.deinitialize(count: 1)
    poll.deallocate()
    resumePollsStarted.add(1, ordering: .sequentiallyConsistent)
    work.work(work.context)
    resumePollsFinished.add(1, ordering: .sequentiallyConsistent)
    resumePollFinished.signal()
}

/// dispatch_after_f(3). A failed session's resume poll is two seconds in
/// production, the user's timescale; these suites watch the same loop at
/// twenty milliseconds, and count the polls that have started and finished,
/// signalling as each one finishes.
/// Work delayed onto a watched queue keeps its time, or waits for the case
/// to release it while the watch holds, and is counted as it is scheduled
/// and as it finishes.
@_cdecl("dispatch_after_f")
func rotorFSVolumeTestDispatchAfter(
    _ when: UInt64, _ queue: UnsafeMutableRawPointer, _ context: UnsafeMutableRawPointer?,
    _ work: DispatchFunction
) {
    if let watch = delayedWatch.withLock({ $0 }), watch.queue == queue {
        let run = UnsafeMutablePointer<WatchedRun>.allocate(capacity: 1)
        run.initialize(to: WatchedRun(watch: watch, context: context, work: work))
        watch.schedule(run, when: when)
        return
    }
    let label = Unmanaged<DispatchQueue>.fromOpaque(queue).takeUnretainedValue().label
    guard label == "com.dev7a.RotorFS.share-resume" else {
        systemDispatchAfter(when, queue, context, work)
        return
    }
    let poll = UnsafeMutablePointer<ResumePoll>.allocate(capacity: 1)
    poll.initialize(to: ResumePoll(context: context, work: work))
    systemDispatchAfter(
        (DispatchTime.now() + .milliseconds(20)).rawValue, queue, poll, runResumePoll)
}

private typealias QueueCreateFunction =
    @convention(c) (
        UnsafePointer<CChar>?, UnsafeMutableRawPointer?
    ) -> UnsafeMutableRawPointer?
private let systemQueueCreate = systemFunction(
    "dispatch_queue_create", as: QueueCreateFunction.self)

/// dispatch_queue_create(3), which records each volume's serial executor
/// (RotorFSVolumeStateHooks.swift).
@_cdecl("dispatch_queue_create")
func rotorFSVolumeTestQueueCreate(
    _ label: UnsafePointer<CChar>?, _ attributes: UnsafeMutableRawPointer?
) -> UnsafeMutableRawPointer? {
    let created = systemQueueCreate(label, attributes)
    if let created, let label { noteQueueCreated(created, label: String(cString: label)) }
    return created
}
