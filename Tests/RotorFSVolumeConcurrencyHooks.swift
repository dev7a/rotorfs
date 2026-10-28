import Darwin
import Dispatch
import Foundation
import ObjectiveC
import Synchronization

// This executable's close, recv, dispatch_sync_f, dispatch_queue_create,
// dispatch_source_create and dispatch_source_set_event_handler_f, which the
// static linker binds its own calls to, the extension's and the Rust core's
// included; every other image keeps the system's. Its dispatch_queue_create
// also records each volume's serial executor (RotorFSVolumeStateHooks.swift). Each fault matches its
// exact descriptor once, so a cancellation or a reused descriptor cannot
// meet a later socket, and the production reader, its control channel and
// its worker stay in the path.

/// A descriptor one hook matches exactly once, -1 for none.
final class DescriptorSlot: Sendable {
    private let value = Atomic<Int32>(-1)

    func arm(_ descriptor: Int32) { value.store(descriptor, ordering: .sequentiallyConsistent) }
    var armed: Int32 { value.load(ordering: .sequentiallyConsistent) }

    /// Whether `descriptor` was armed, which disarms it.
    func take(_ descriptor: Int32) -> Bool {
        descriptor >= 0
            && value.compareExchange(
                expected: descriptor, desired: -1, ordering: .sequentiallyConsistent
            ).exchanged
    }
}

/// An action a hook runs, installed by a test and cleared when it is done.
final class HookAction<Argument>: Sendable {
    private let action = Mutex<(@Sendable (Argument) -> Void)?>(nil)

    func install(_ body: (@Sendable (Argument) -> Void)?) { action.withLock { $0 = body } }

    func run(_ argument: Argument) {
        // Taken out of the lock, so the action may install another.
        let body = action.withLock { $0 }
        body?(argument)
    }
}

// MARK: - close and recv

/// The control channels of a fixture's two lanes, as their readers hold
/// them; each one's close is a control retirement.
let borrowedControls = [DescriptorSlot(), DescriptorSlot()]
let controlRetirement = HookAction<Void>()
/// The reader's end of a metadata sibling's channel; its close is the
/// sibling's retirement.
let metadataControl = DescriptorSlot()
let metadataControlRetirement = HookAction<Void>()

private typealias CloseFunction = @convention(c) (Int32) -> Int32
private let systemClose = systemFunction("close", as: CloseFunction.self)

/// close(2), which first releases a broker exchange the reader abandoned and
/// counts the retirements a fixture watches.
@_cdecl("close")
func rotorFSConcurrencyClose(_ descriptor: Int32) -> Int32 {
    brokerClosed(descriptor)
    for slot in borrowedControls where slot.take(descriptor) { controlRetirement.run(()) }
    if metadataControl.take(descriptor) { metadataControlRetirement.run(()) }
    return systemClose(descriptor)
}

/// The descriptor whose next read first runs `readGate` with its length.
/// The core reads a control channel with recv(2) and waits in poll(2), never
/// in read(2) (CoreRust/src/control.rs), so a read here is a recv.
let readGateDescriptor = DescriptorSlot()
let readGate = HookAction<Int>()
/// The descriptor whose next read of exactly `corruptReadLength` bytes has
/// its first byte zeroed after the real read.
let corruptReadDescriptor = DescriptorSlot()
let corruptReadLength = Atomic<Int>(0)

private typealias ReceiveFunction =
    @convention(c) (Int32, UnsafeMutableRawPointer?, Int, Int32) -> Int
private let systemReceive = systemFunction("recv", as: ReceiveFunction.self)

@_cdecl("recv")
func rotorFSConcurrencyReceive(
    _ descriptor: Int32, _ bytes: UnsafeMutableRawPointer?, _ length: Int, _ flags: Int32
) -> Int {
    if readGateDescriptor.take(descriptor) { readGate.run(length) }
    let result = systemReceive(descriptor, bytes, length, flags)
    if result > 0 && length == corruptReadLength.load(ordering: .sequentiallyConsistent)
        && corruptReadDescriptor.take(descriptor)
    {
        // The fixture's exact response or payload, after the real read.
        bytes!.storeBytes(of: 0, as: UInt8.self)
    }
    return result
}

// MARK: - dispatch_sync_f

typealias ConcurrencyDispatchFunction = @convention(c) (UnsafeMutableRawPointer?) -> Void

/// The reader's worker joins its executor with dispatch_sync_f: a join of
/// the armed queue signals `joinEntered` once, so a test sees a drain or a
/// cleanup reach it.
private let joinQueue = Atomic<UInt>(0)
private let joinSignal = Mutex<DispatchSemaphore?>(nil)

/// Arms the next join of `queue` and returns the signal it gives.
func armJoin(_ queue: DispatchQueue) -> DispatchSemaphore {
    let entered = DispatchSemaphore(value: 0)
    joinSignal.withLock { $0 = entered }
    joinQueue.store(
        UInt(bitPattern: Unmanaged.passUnretained(queue).toOpaque()),
        ordering: .sequentiallyConsistent)
    return entered
}

/// Whether the armed join has happened (or none is armed).
var joinDisarmed: Bool { joinQueue.load(ordering: .sequentiallyConsistent) == 0 }

private typealias SyncFunction =
    @convention(c) (
        UnsafeMutableRawPointer, UnsafeMutableRawPointer?, ConcurrencyDispatchFunction
    ) -> Void
private let systemSync = systemFunction("dispatch_sync_f", as: SyncFunction.self)

@_cdecl("dispatch_sync_f")
func rotorFSConcurrencyDispatchSync(
    _ queue: UnsafeMutableRawPointer, _ context: UnsafeMutableRawPointer?,
    _ work: ConcurrencyDispatchFunction
) {
    if joinQueue.compareExchange(
        expected: UInt(bitPattern: queue), desired: 0, ordering: .sequentiallyConsistent
    ).exchanged {
        joinSignal.withLock { $0 }?.signal()
    }
    systemSync(queue, context, work)
}

// MARK: - The reader core's queues

/// The queues a reader's core creates, by the label each one carries.
enum ReaderQueue: Int, CaseIterable {
    case stream, controlWatch, metadataWatch, resume

    var label: String {
        switch self {
        case .stream: "com.dev7a.RotorFS.share-stream"
        case .controlWatch: "com.dev7a.RotorFS.share-control-watch"
        case .metadataWatch: "com.dev7a.RotorFS.metadata-control-watch"
        case .resume: "com.dev7a.RotorFS.share-resume"
        }
    }

    init?(label: String) {
        guard let role = Self.allCases.first(where: { $0.label == label }) else { return nil }
        self = role
    }
}

/// What a reader's queues need to know of the reader whose initializer
/// creates them. Each queue a reader's initializer creates is captured by
/// its label and kept with the reader, and each queue keeps a weak
/// reference to its reader.
protocol QueueCapturing: AnyObject {
    func capture(_ queue: DispatchQueue, as role: ReaderQueue)
    /// After each event a reader's watch handled.
    func watchEventDelivered(metadata: Bool)
}

/// The queue's reader and the role it plays there.
private final class QueueOwner: NSObject {
    weak var reader: (any QueueCapturing)?
    let role: ReaderQueue

    init(reader: any QueueCapturing, role: ReaderQueue) {
        self.reader = reader
        self.role = role
    }
}

nonisolated(unsafe) private var queueOwnerKey: UInt8 = 0
nonisolated(unsafe) private var watchSourceKey: UInt8 = 0
nonisolated(unsafe) private var sourceEndKey: UInt8 = 0

/// The reader whose initializer runs on this thread, unretained.
private let initializingKey: pthread_key_t = {
    var key = pthread_key_t()
    precondition(pthread_key_create(&key, nil) == 0)
    return key
}()

/// Runs `body`, a reader's initializer, with the queues it creates
/// captured for `reader`.
func capturingQueues<Result>(of reader: some QueueCapturing, _ body: () -> Result) -> Result {
    let outer = pthread_getspecific(initializingKey)
    pthread_setspecific(initializingKey, Unmanaged.passUnretained(reader as AnyObject).toOpaque())
    defer { pthread_setspecific(initializingKey, outer) }
    return body()
}

private typealias QueueCreateFunction =
    @convention(c) (
        UnsafePointer<CChar>?, UnsafeMutableRawPointer?
    ) -> UnsafeMutableRawPointer?
private let systemQueueCreate = systemFunction(
    "dispatch_queue_create", as: QueueCreateFunction.self)

@_cdecl("dispatch_queue_create")
func rotorFSConcurrencyQueueCreate(
    _ label: UnsafePointer<CChar>?, _ attributes: UnsafeMutableRawPointer?
) -> UnsafeMutableRawPointer? {
    let created = systemQueueCreate(label, attributes)
    if let created, let label { noteQueueCreated(created, label: String(cString: label)) }
    guard let created, let label, let role = ReaderQueue(label: String(cString: label)),
        let pointer = pthread_getspecific(initializingKey),
        let reader = Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()
            as? any QueueCapturing
    else { return created }
    let queue = Unmanaged<DispatchQueue>.fromOpaque(created).takeUnretainedValue()
    reader.capture(queue, as: role)
    objc_setAssociatedObject(
        queue, &queueOwnerKey, QueueOwner(reader: reader, role: role),
        .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    return created
}

private func owner(of queue: DispatchQueue?) -> QueueOwner? {
    queue.flatMap { objc_getAssociatedObject($0, &queueOwnerKey) as? QueueOwner }
}

// MARK: - The reader core's watch sources

/// A watch's read source, as its queue created it: the descriptor it
/// watches and the handler its events run, which a test may run itself on
/// a source it holds.
final class WatchSource: NSObject, @unchecked Sendable {
    private let lock = NSLock()
    weak var source: DispatchSource?
    weak var queue: DispatchQueue?
    let descriptor: Int32
    let role: ReaderQueue
    private var context: UnsafeMutableRawPointer?
    private var handler: ConcurrencyDispatchFunction?

    init(source: DispatchSource, descriptor: Int32, role: ReaderQueue, queue: DispatchQueue) {
        self.source = source
        self.descriptor = descriptor
        self.role = role
        self.queue = queue
    }

    fileprivate func install(
        context: UnsafeMutableRawPointer?, handler: @escaping ConcurrencyDispatchFunction
    ) {
        lock.withLock {
            self.context = context
            self.handler = handler
        }
    }

    fileprivate var installed: (UnsafeMutableRawPointer?, ConcurrencyDispatchFunction)? {
        lock.withLock { handler.map { (context, $0) } }
    }

    /// Runs the source's handler as an event would, for an event the source
    /// never delivers. The caller holds the source, which keeps the
    /// handler's context.
    func deliverEvent() {
        guard let (context, handler) = installed, context != nil else {
            fail("a recorded watch source has its handler and context")
        }
        handler(context)
    }

    /// The reader the source's queue belongs to.
    var reader: (any QueueCapturing)? { owner(of: queue)?.reader }
}

/// Removes a source's records once the source is freed, when no event of
/// its can arrive, so a later source at the same address or with the same
/// context starts clean. (A source its owner released can still deliver the
/// events libdispatch holds; only its end is final.)
private final class SourceEnd: NSObject {
    let address: UInt
    let record: WatchSource

    init(address: UInt, record: WatchSource) {
        self.address = address
        self.record = record
    }

    deinit {
        let address = address
        let record = record
        let context = record.installed.map { UInt(bitPattern: $0.0) }
        watchRecords.withLock { records in
            if records.sources[address] === record { records.sources[address] = nil }
            if let context, records.contexts[context] === record { records.contexts[context] = nil }
        }
    }
}

private struct WatchRecords {
    var sources: [UInt: WatchSource] = [:]
    var contexts: [UInt: WatchSource] = [:]
}
private let watchRecords = Mutex(WatchRecords())

/// The watch source `queue` last created, or nil.
func watchRecord(_ queue: DispatchQueue) -> WatchSource? {
    objc_getAssociatedObject(queue, &watchSourceKey) as? WatchSource
}

/// DISPATCH_SOURCE_TYPE_READ, as an address.
private let readSourceType = UInt(
    bitPattern: dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_dispatch_source_type_read"))

private typealias SourceCreateFunction =
    @convention(c) (
        UnsafeRawPointer?, UInt, UInt, UnsafeMutableRawPointer?
    ) -> UnsafeMutableRawPointer?
private let systemSourceCreate = systemFunction(
    "dispatch_source_create", as: SourceCreateFunction.self)

@_cdecl("dispatch_source_create")
func rotorFSConcurrencySourceCreate(
    _ type: UnsafeRawPointer?, _ handle: UInt, _ mask: UInt, _ queue: UnsafeMutableRawPointer?
) -> UnsafeMutableRawPointer? {
    let created = systemSourceCreate(type, handle, mask, queue)
    guard let created, let queue, UInt(bitPattern: type) == readSourceType, readSourceType != 0
    else {
        return created
    }
    let target = Unmanaged<DispatchQueue>.fromOpaque(queue).takeUnretainedValue()
    guard let role = ReaderQueue(label: target.label),
        role == .controlWatch || role == .metadataWatch
    else { return created }
    let source = Unmanaged<DispatchSource>.fromOpaque(created).takeUnretainedValue()
    let record = WatchSource(source: source, descriptor: Int32(handle), role: role, queue: target)
    objc_setAssociatedObject(target, &watchSourceKey, record, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    let address = UInt(bitPattern: created)
    watchRecords.withLock { $0.sources[address] = record }
    objc_setAssociatedObject(
        source, &sourceEndKey, SourceEnd(address: address, record: record),
        .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    return created
}

private typealias GetContextFunction =
    @convention(c) (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer?
private let dispatchContext = systemFunction("dispatch_get_context", as: GetContextFunction.self)

private typealias SetHandlerFunction =
    @convention(c) (
        UnsafeMutableRawPointer, ConcurrencyDispatchFunction?
    ) -> Void
private let systemSetHandler = systemFunction(
    "dispatch_source_set_event_handler_f", as: SetHandlerFunction.self)

/// A recorded watch source's events: the handler the core installed, then
/// the reader hears that its watch handled one.
private let watchEvent: ConcurrencyDispatchFunction = { context in
    let record = watchRecords.withLock { $0.contexts[UInt(bitPattern: context)] }
    guard let record, let (_, handler) = record.installed else {
        fail("a watch event finds its recorded source")
    }
    handler(context)
    record.reader?.watchEventDelivered(metadata: record.role == .metadataWatch)
}

@_cdecl("dispatch_source_set_event_handler_f")
func rotorFSConcurrencySetEventHandler(
    _ source: UnsafeMutableRawPointer, _ handler: ConcurrencyDispatchFunction?
) {
    let record = watchRecords.withLock { $0.sources[UInt(bitPattern: source)] }
    guard let record, let handler else {
        systemSetHandler(source, handler)
        return
    }
    let context = dispatchContext(source)
    record.install(context: context, handler: handler)
    watchRecords.withLock { $0.contexts[UInt(bitPattern: context)] = record }
    systemSetHandler(source, watchEvent)
}
