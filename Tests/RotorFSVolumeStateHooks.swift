import Darwin
import Dispatch
import FSKit
import Foundation
import ObjectiveC
import RotorFSCore
import Synchronization

// This executable's pthread_mutex_lock and pthread_cond_timedwait_relative_np,
// which the static linker binds the Rust core's own calls to, its std Mutex
// and Condvar among them; every other image keeps the system's. The volume's
// core keeps its state under one std Mutex and waits on one std Condvar
// (CoreRust/src/volume.rs), so a case watches the volume's condition here: it
// finds the volume's mutex as the first one a root lookup locks, sees each
// wait on it begin, holds a foreground thread's next lock of it, and takes it
// itself to change a file's record as the core would. The core creates its
// serial executor as com.dev7a.RotorFS.filesystem; the executable's
// dispatch_queue_create hands each one it sees to `noteQueueCreated`, which
// keeps it for the volume being made on that thread.

/// Marks a fixture volume's executor.
let executorKey = DispatchSpecificKey<Bool>()

private typealias MutexFunction = @convention(c) (UnsafeMutablePointer<pthread_mutex_t>?) -> Int32
private let systemMutexLock = systemFunction("pthread_mutex_lock", as: MutexFunction.self)
private typealias RelativeWaitFunction =
    @convention(c) (
        UnsafeMutablePointer<pthread_cond_t>?, UnsafeMutablePointer<pthread_mutex_t>?,
        UnsafePointer<timespec>?
    ) -> Int32
private let systemRelativeWait = systemFunction(
    "pthread_cond_timedwait_relative_np", as: RelativeWaitFunction.self)

/// A volume's condition as a case sees it: the mutex its core locks, each
/// wait that begins on it, and a lock a case holds a foreground thread at.
final class VolumeCondition: @unchecked Sendable {
    let mutex: UnsafeMutablePointer<pthread_mutex_t>
    /// Signalled as each wait on the condition begins, while this condition
    /// is watched.
    let entered = DispatchSemaphore(value: 0)
    private let park = Atomic<Bool>(false)
    private let parkLock = NSLock()
    private var parkedSignal = DispatchSemaphore(value: 0)
    private var resumeSignal = DispatchSemaphore(value: 0)
    private var parkExempt: pthread_t?

    fileprivate init(mutex: UnsafeMutablePointer<pthread_mutex_t>) { self.mutex = mutex }

    var parked: DispatchSemaphore { parkLock.withLock { parkedSignal } }
    var resume: DispatchSemaphore { parkLock.withLock { resumeSignal } }

    /// Holds the next foreground thread that locks the condition before it
    /// takes the lock: `parked` signals, and `resume` lets it go. The arming
    /// thread and the volume's executor are never held.
    func parkNextLock() {
        parkLock.withLock {
            parkedSignal = DispatchSemaphore(value: 0)
            resumeSignal = DispatchSemaphore(value: 0)
            parkExempt = pthread_self()
        }
        park.store(true, ordering: .sequentiallyConsistent)
    }

    /// Drains the waits reported so far.
    func drainEntered() {
        while entered.wait(timeout: .now()) == .success {}
    }

    /// Runs `body` holding the volume's condition, as the core does when it
    /// changes a record.
    func withLock<Result>(_ body: () -> Result) -> Result {
        check(systemMutexLock(mutex) == 0, "the volume's mutex locks")
        defer { pthread_mutex_unlock(mutex) }
        return body()
    }

    /// Watches this condition's waits and parked locks until `unwatch`.
    func watch() {
        watched.withLock { $0 = self }
        watchedMutex.store(UInt(bitPattern: mutex), ordering: .sequentiallyConsistent)
    }

    func unwatch() {
        watchedMutex.store(0, ordering: .sequentiallyConsistent)
        watched.withLock { $0 = nil }
    }

    fileprivate func holdIfParked() {
        guard park.load(ordering: .sequentiallyConsistent),
            !(parkLock.withLock { parkExempt }.map { pthread_equal(pthread_self(), $0) != 0 }
                ?? false),
            DispatchQueue.getSpecific(key: executorKey) == nil,
            park.compareExchange(expected: true, desired: false, ordering: .sequentiallyConsistent)
                .exchanged
        else { return }
        parked.signal()
        awaitSignal(resume, "the case resumes the parked lock")
    }
}

private let watchedMutex = Atomic<UInt>(0)
private let watched = Mutex<VolumeCondition?>(nil)

/// The thread whose next mutex lock names its volume's mutex, and where it goes.
private let captureKey: pthread_key_t = {
    var key = pthread_key_t()
    precondition(pthread_key_create(&key, nil) == 0)
    return key
}()

@_cdecl("pthread_mutex_lock")
func rotorFSVolumeMutexLock(_ mutex: UnsafeMutablePointer<pthread_mutex_t>?) -> Int32 {
    if let slot = pthread_getspecific(captureKey) {
        pthread_setspecific(captureKey, nil)
        slot.assumingMemoryBound(to: UnsafeMutablePointer<pthread_mutex_t>?.self).pointee = mutex
    }
    if let mutex, UInt(bitPattern: mutex) == watchedMutex.load(ordering: .sequentiallyConsistent) {
        watched.withLock { $0 }?.holdIfParked()
    }
    return systemMutexLock(mutex)
}

@_cdecl("pthread_cond_timedwait_relative_np")
func rotorFSVolumeRelativeWait(
    _ condition: UnsafeMutablePointer<pthread_cond_t>?,
    _ mutex: UnsafeMutablePointer<pthread_mutex_t>?, _ interval: UnsafePointer<timespec>?
) -> Int32 {
    if let mutex, UInt(bitPattern: mutex) == watchedMutex.load(ordering: .sequentiallyConsistent) {
        watched.withLock { $0 }?.entered.signal()
    }
    return systemRelativeWait(condition, mutex, interval)
}

nonisolated(unsafe) private var volumeConditionKey: UInt8 = 0
nonisolated(unsafe) private var volumeExecutorKey: UInt8 = 0

extension VolumeCondition {
    /// `volume`'s condition: its mutex is the first one a root lookup locks.
    static func of(_ volume: FSVolume) -> VolumeCondition {
        if let condition = objc_getAssociatedObject(volume, &volumeConditionKey) as? VolumeCondition
        {
            return condition
        }
        var mutex: UnsafeMutablePointer<pthread_mutex_t>?
        withUnsafeMutablePointer(to: &mutex) { slot in
            pthread_setspecific(captureKey, slot)
            _ = RotorFSVolumeRoot(volumeCore(volume))
            pthread_setspecific(captureKey, nil)
        }
        guard let mutex else { fail("a root lookup locks the volume's mutex") }
        let condition = VolumeCondition(mutex: mutex)
        objc_setAssociatedObject(
            volume, &volumeConditionKey, condition, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return condition
    }
}

/// The serial queue the volume runs its operations on.
func executor(_ volume: FSVolume) -> DispatchQueue {
    guard let queue = objc_getAssociatedObject(volume, &volumeExecutorKey) as? DispatchQueue else {
        fail("the volume's executor was recorded as it was made")
    }
    return queue
}

/// The executor the volume being made on this thread creates.
private let creatingKey: pthread_key_t = {
    var key = pthread_key_t()
    precondition(pthread_key_create(&key, nil) == 0)
    return key
}()

/// Makes a volume with `make`, recording the serial executor its core
/// creates on this thread.
func recordingExecutor(_ make: () -> FSVolume?) -> FSVolume? {
    var queue: DispatchQueue?
    let volume = withUnsafeMutablePointer(to: &queue) { slot in
        pthread_setspecific(creatingKey, slot)
        defer { pthread_setspecific(creatingKey, nil) }
        return make()
    }
    if let volume, let queue {
        objc_setAssociatedObject(volume, &volumeExecutorKey, queue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
    return volume
}

/// Called by this executable's dispatch_queue_create with each queue it made.
func noteQueueCreated(_ created: UnsafeMutableRawPointer, label: String) {
    guard label == "com.dev7a.RotorFS.filesystem", let slot = pthread_getspecific(creatingKey) else {
        return
    }
    slot.assumingMemoryBound(to: DispatchQueue?.self).pointee =
        Unmanaged<DispatchQueue>.fromOpaque(created).takeUnretainedValue()
}
