import Darwin
import Foundation
import RotorFSCore
import Security
import Synchronization
import UserNotifications

/// How long a test waits for an event it is sure to see. It only guards
/// against a hang: the event ends the wait as soon as it happens, so a
/// loaded host never reaches it, and a wait that does reach it fails with
/// the name of the event.
private let testEventGuardSeconds = 60
private let testEventGuard = DispatchTimeInterval.seconds(testEventGuardSeconds)

/// The holds in the tests' fakes and hooks that ended at their guard and
/// not at the event that releases them. A hold runs on a thread that
/// cannot fail the test, so it records its name here, and the suite fails
/// at its end if any did.
private final class RotorFSTestExpiredHolds: @unchecked Sendable {
    static let shared = RotorFSTestExpiredHolds()
    private let lock = NSLock()
    private var names: [String] = []

    func record(_ name: String) { lock.withLock { names.append(name) } }
    var all: [String] { lock.withLock { names } }
}

/// Holds a hook until the test signals `release`, and records the hold if
/// the guard ends it instead.
private func holdForTestRelease(_ release: DispatchSemaphore, _ name: String) {
    if release.wait(timeout: .now() + testEventGuard) == .timedOut {
        RotorFSTestExpiredHolds.shared.record(name)
    }
}

/// Opening both ends and immediately closing can lose a release before the
/// announced reader enters open(). A write-only open pairs with that reader.
/// `refused` runs each time the open finds no reader yet.
@discardableResult
private func releaseTestFIFO(
    _ fifo: URL, timeout: DispatchTimeInterval = testEventGuard,
    refused: () -> Void = {}
) -> Bool {
    let deadline = DispatchTime.now() + timeout
    while true {
        let descriptor = Darwin.open(
            fifo.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
        if descriptor >= 0 {
            Darwin.close(descriptor)
            return true
        }
        guard errno == ENXIO || errno == EINTR else { return false }
        if errno == ENXIO { refused() }
        guard DispatchTime.now() < deadline else { return false }
        usleep(1_000)
    }
}

/// Appends one line to a test log the test created, with O_APPEND and one
/// write(2): launches on concurrent queues log at once, and a line written
/// at an offset read earlier would overwrite another thread's line.
private func appendTestLogLine(_ line: String, toFile path: String) {
    let descriptor = Darwin.open(path, O_WRONLY | O_APPEND | O_CLOEXEC)
    guard descriptor >= 0 else { return }
    defer { Darwin.close(descriptor) }
    let bytes = Array((line + "\n").utf8)
    _ = bytes.withUnsafeBytes {
        Darwin.write(descriptor, $0.baseAddress, $0.count)
    }
}

private final class RotorFSServiceReplyCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [RotorFSServiceReply] = []

    func append(_ reply: RotorFSServiceReply) {
        lock.lock()
        replies.append(reply)
        lock.unlock()
    }

    var snapshot: [RotorFSServiceReply] {
        lock.lock()
        defer { lock.unlock() }
        return replies
    }
}

private final class RotorFSTestOneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    /// Returns true for the first caller only.
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

private final class RotorFSTestMonotonicClock: @unchecked Sendable {
    private let lock = NSLock()
    private var nanoseconds: UInt64
    private var reads = 0

    init(_ nanoseconds: UInt64) {
        self.nanoseconds = nanoseconds
    }

    func read() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        reads += 1
        return nanoseconds
    }

    var readCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return reads
    }

    func set(_ nanoseconds: UInt64) {
        lock.lock()
        self.nanoseconds = nanoseconds
        lock.unlock()
    }
}

private final class RotorFSTestInterruptionCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [RotorFSConnectionInterruption] = []
    /// What the banner for each of them was told about the trust, in the
    /// same order: the Agent reads it where the event lands, so it is
    /// part of the publication rather than of the event.
    private var trusts: [RotorFSConnectionInterruptionTrust] = []
    /// The folder and the Mac each banner names, in the same order: the
    /// event carries only identifiers, so these too are the Agent's
    /// reading of the saved connection rather than part of the event.
    private var subjects: [RotorFSConnectionInterruptionSubject] = []
    private var accessValues: [RotorFSWireAccess] = []

    func append(
        _ value: RotorFSConnectionInterruption,
        trust: RotorFSConnectionInterruptionTrust,
        subject: RotorFSConnectionInterruptionSubject,
        access: RotorFSWireAccess? = nil
    ) {
        lock.lock()
        values.append(value)
        trusts.append(trust)
        subjects.append(subject)
        if let access { accessValues.append(access) }
        lock.unlock()
    }

    var accesses: [RotorFSWireAccess] {
        lock.lock()
        defer { lock.unlock() }
        return accessValues
    }

    var snapshot: [RotorFSConnectionInterruption] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }

    var trustSnapshot: [RotorFSConnectionInterruptionTrust] {
        lock.lock()
        defer { lock.unlock() }
        return trusts
    }

    var subjectSnapshot: [RotorFSConnectionInterruptionSubject] {
        lock.lock()
        defer { lock.unlock() }
        return subjects
    }
}

private struct RotorFSTestHostedShareLaunchFailure: Error,
    CustomStringConvertible, LocalizedError
{
    let description: String
    var errorDescription: String? { description }
}

/// A hosted share for tests: the hosted mock's share session runs as
/// a child on a socket pair, so the supervisor's hosted-share paths see the
/// same event and control protocol; a stop request is a SIGTERM, which the
/// mock's stop choreography can hold to model a server that does not exit.
private final class RotorFSTestHostedShareHandle: RotorFSHostedShareHandle,
    @unchecked Sendable
{
    let eventHandle: FileHandle
    let controlHandle: FileHandle
    private let process: Process
    private let condition = NSCondition()
    private var exited = false
    private var finished = false

    init(process: Process, eventHandle: FileHandle, controlHandle: FileHandle) {
        self.process = process
        self.eventHandle = eventHandle
        self.controlHandle = controlHandle
    }

    func markExited() {
        condition.lock()
        exited = true
        condition.broadcast()
        condition.unlock()
    }

    var hasExited: Bool {
        condition.lock()
        defer { condition.unlock() }
        return exited
    }

    func requestStop() {
        if process.isRunning {
            _ = Darwin.kill(process.processIdentifier, SIGTERM)
        }
    }

    func waitForExit(until deadline: DispatchTime) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while !exited {
            let now = DispatchTime.now().uptimeNanoseconds
            guard deadline.uptimeNanoseconds > now else { break }
            let seconds = Double(deadline.uptimeNanoseconds - now) / 1e9
            _ = condition.wait(until: Date(timeIntervalSinceNow: seconds))
        }
        return exited
    }

    func finish() -> Bool {
        condition.lock()
        guard exited else {
            condition.unlock()
            return false
        }
        let alreadyFinished = finished
        finished = true
        condition.unlock()
        if !alreadyFinished {
            try? eventHandle.close()
            try? controlHandle.close()
        }
        return true
    }
}

/// Holds the next launch a test launcher makes, before it starts its
/// child, until the test releases it: the launch is then certainly still
/// in flight.
private final class RotorFSTestLaunchHold: @unchecked Sendable {
    private let condition = NSCondition()
    private var armed = false
    private var holding = false

    /// Holds the next launch.
    func arm() { condition.withLock { armed = true } }

    /// Whether the armed launch reached the hold.
    func waitForEntry() -> Bool {
        let deadline = Date(
            timeIntervalSinceNow: TimeInterval(testEventGuardSeconds))
        condition.lock()
        defer { condition.unlock() }
        while armed, condition.wait(until: deadline) {}
        return !armed
    }

    /// Releases the held launch, or disarms a hold no launch reached.
    func release() {
        condition.withLock {
            armed = false
            holding = false
            condition.broadcast()
        }
    }

    /// The launcher's side: the armed launch waits here for its release.
    func pass() {
        let deadline = Date(
            timeIntervalSinceNow: TimeInterval(testEventGuardSeconds))
        condition.lock()
        defer { condition.unlock() }
        guard armed else { return }
        armed = false
        holding = true
        condition.broadcast()
        while holding, condition.wait(until: deadline) {}
        if holding {
            RotorFSTestExpiredHolds.shared.record("the held share launch")
        }
        holding = false
    }
}

private struct RotorFSTestHostedShareLauncher: RotorFSHostedShareLaunching {
    let mockURL: URL
    /// The mock replays the fixture files of the bundle it was copied
    /// into, rather than reading the `ROTORFS_TEST_SERVICE_*` environment.
    var fromResources = false
    var launchHold: RotorFSTestLaunchHold?

    func launch(
        _ request: RotorFSHostedShareRequest,
        onExit: @escaping RotorFSHostedShareExitHandler
    ) throws -> RotorFSHostedShareHandle {
        launchHold?.pass()
        let environment = ProcessInfo.processInfo.environment
        let itemID = request.shareID.uuidString.lowercased()
        // Each share start, including a refused one, is logged at the
        // launch boundary.
        if let logPath = environment["ROTORFS_TEST_SERVICE_LOG"],
           !logPath.isEmpty {
            appendTestLogLine("share|\(itemID)", toFile: logPath)
        }
        if environment["ROTORFS_TEST_SERVICE_SHARE_START_FAIL"] == itemID {
            throw RotorFSTestHostedShareLaunchFailure(
                description: "the test launcher could not start the hosted share server.")
        }
        // The live launcher loads the identity before it starts the
        // server, so a missing identity is a launch failure.
        if environment["ROTORFS_TEST_SERVICE_SHARE_IDENTITY_FAIL"] == itemID {
            throw RotorFSTestHostedShareLaunchFailure(
                description: "The per-user RotorFS identity is not configured.")
        }
        var control = [Int32](repeating: -1, count: 2)
        var events = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &control) == 0,
              socketpair(AF_UNIX, SOCK_STREAM, 0, &events) == 0 else {
            control.forEach { if $0 >= 0 { Darwin.close($0) } }
            throw RotorFSTestHostedShareLaunchFailure(
                description: "the test launcher could not create the share channels.")
        }
        let process = Process()
        process.executableURL = mockURL
        process.arguments = [
            "--hosted-share", itemID, "--telemetry-path",
            request.telemetryPath,
        ] + (fromResources ? ["--resources"] : [])
        process.environment = environment
        let childControl = FileHandle(
            fileDescriptor: control[1], closeOnDealloc: true)
        let childEvents = FileHandle(
            fileDescriptor: events[1], closeOnDealloc: true)
        process.standardInput = childControl
        process.standardOutput = childEvents
        process.standardError = FileHandle.standardError
        let handle = RotorFSTestHostedShareHandle(
            process: process,
            eventHandle: FileHandle(
                fileDescriptor: events[0], closeOnDealloc: false),
            controlHandle: FileHandle(
                fileDescriptor: control[0], closeOnDealloc: false))
        process.terminationHandler = { process in
            process.terminationHandler = nil
            handle.markExited()
            onExit(handle, process.terminationStatus)
        }
        do {
            try process.run()
        } catch {
            Darwin.close(events[0])
            Darwin.close(control[0])
            throw error
        }
        // The child owns its ends now; keeping them open here would hide
        // the child's end of stream from the supervisor.
        try? childControl.close()
        try? childEvents.close()
        return handle
    }
}

/// A number a test and the closures it hands out share.
private final class RotorFSTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var held = 0
    var value: Int { lock.withLock { held } }
    func set(_ value: Int) { lock.withLock { held = value } }
    func add(_ amount: Int) { lock.withLock { held += amount } }
}

/// A hosted connection for tests: the hosted mock's connection session
/// runs as a child on one socket pair, so the supervisor's hosted-connection
/// paths see the same event and control protocol; a stop request is a
/// SIGTERM, which the mock answers with an administrative stop.
private final class RotorFSTestHostedConnectionHandle:
    RotorFSHostedConnectionHandle, @unchecked Sendable
{
    let channelHandle: FileHandle
    private let process: Process
    private let condition = NSCondition()
    private var exited = false
    private var finished = false
    private var holdStop = false
    private var devices: [String] = []
    private var stopTimes: [UInt64] = []
    private var waitDeadlines: [UInt64] = []
    let stopObserved = DispatchSemaphore(value: 0)
    // A marked shutdown caller repeats the stop outside the supervisor queue.
    // Keep that administrative repeat out of the observed retry sequence.
    let administrativeStopQueueKey = DispatchSpecificKey<Bool>()

    /// The RDMA devices the test says the session's lanes run over.
    var linkDevices: [String] {
        get { condition.withLock { devices } }
        set { condition.withLock { devices = newValue } }
    }

    var holdsStopRequests: Bool {
        get { condition.withLock { holdStop } }
        set { condition.withLock { holdStop = newValue } }
    }

    var lifecycleSnapshot: (stops: [UInt64], deadlines: [UInt64], finished: Bool) {
        condition.withLock { (stopTimes, waitDeadlines, finished) }
    }

    init(process: Process, channelHandle: FileHandle) {
        self.process = process
        self.channelHandle = channelHandle
    }

    func markExited() {
        condition.lock()
        exited = true
        condition.broadcast()
        condition.unlock()
    }

    var hasExited: Bool {
        condition.lock()
        defer { condition.unlock() }
        return exited
    }

    func requestStop() {
        let administrative = DispatchQueue.getSpecific(key: administrativeStopQueueKey) == true
        let held = condition.withLock {
            if !administrative { stopTimes.append(DispatchTime.now().uptimeNanoseconds) }
            return holdStop
        }
        if !administrative { stopObserved.signal() }
        if !held && process.isRunning {
            _ = Darwin.kill(process.processIdentifier, SIGTERM)
        }
    }

    /// A handover request is a SIGUSR2, which the mock answers as the
    /// test's environment says.
    func requestHandover() {
        if process.isRunning {
            _ = Darwin.kill(process.processIdentifier, SIGUSR2)
        }
    }

    func waitForExit(until deadline: DispatchTime) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        waitDeadlines.append(deadline.uptimeNanoseconds)
        // A held fixture can report the timed-out wait immediately. The
        // supervisor still receives the real deadline and must keep it owned.
        if holdStop { return false }
        while !exited {
            let now = DispatchTime.now().uptimeNanoseconds
            guard deadline.uptimeNanoseconds > now else { break }
            let seconds = Double(deadline.uptimeNanoseconds - now) / 1e9
            _ = condition.wait(until: Date(timeIntervalSinceNow: seconds))
        }
        return exited
    }

    func finish() -> Bool {
        condition.lock()
        guard exited else {
            condition.unlock()
            return false
        }
        let alreadyFinished = finished
        finished = true
        condition.unlock()
        if !alreadyFinished {
            try? channelHandle.close()
        }
        return true
    }
}

/// Collects a child's stderr to its end so the exit report carries the
/// session's own error text.
private final class RotorFSTestErrorTextCapture: @unchecked Sendable {
    private let handle: FileHandle
    private let finished = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var captured = Data()

    init(handle: FileHandle) {
        self.handle = handle
    }

    func start() {
        DispatchQueue.global().async { [self] in
            let data = handle.readDataToEndOfFile()
            lock.lock()
            captured = data
            lock.unlock()
            finished.signal()
        }
    }

    /// The child's error text once its stderr has ended. The exit report
    /// reads it after the child exited, so the end is sure to come.
    var text: String? {
        guard finished.wait(timeout: .now() + testEventGuard) == .success
        else {
            RotorFSTestExpiredHolds.shared.record("a session's stderr capture")
            return "The test did not see the session's stderr end within \(testEventGuardSeconds) seconds."
        }
        lock.lock()
        defer { lock.unlock() }
        let text = String(decoding: captured, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

/// The hosted peer-control server the tests use in place of the live
/// one: it logs its start at the launch boundary, fails once when asked,
/// reports a Local Network denial when asked, and ends when stopped.
private final class RotorFSTestHostedPeerControlHandle:
    RotorFSHostedPeerControlHandle, @unchecked Sendable
{
    private let condition = NSCondition()
    private var stopRequested = false
    private var exited = false
    private var finished = false
    private var holdStop = false
    private var waitDeadlines: [UInt64] = []

    var holdsStopRequests: Bool {
        get { condition.withLock { holdStop } }
        set { condition.withLock { holdStop = newValue } }
    }

    var lifecycleSnapshot: (deadlines: [UInt64], finished: Bool) {
        condition.withLock { (waitDeadlines, finished) }
    }

    func run(
        exitImmediately detail: String?,
        onExit: @escaping RotorFSHostedPeerControlExitHandler
    ) {
        DispatchQueue.global(qos: .utility).async { [self] in
            if detail == nil {
                condition.lock()
                while !stopRequested { condition.wait() }
                condition.unlock()
            }
            condition.lock()
            exited = true
            condition.broadcast()
            condition.unlock()
            onExit(self, RotorFSHostedPeerControlExit(detail: detail))
        }
    }

    var hasExited: Bool {
        condition.lock()
        defer { condition.unlock() }
        return exited
    }

    func requestStop() {
        condition.lock()
        if !holdStop { stopRequested = true }
        condition.broadcast()
        condition.unlock()
    }

    func waitForExit(until deadline: DispatchTime) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        waitDeadlines.append(deadline.uptimeNanoseconds)
        if holdStop { return false }
        while !exited {
            let now = DispatchTime.now().uptimeNanoseconds
            guard deadline.uptimeNanoseconds > now else { break }
            let seconds = Double(deadline.uptimeNanoseconds - now) / 1e9
            _ = condition.wait(until: Date(timeIntervalSinceNow: seconds))
        }
        return exited
    }

    func finish() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard exited else { return false }
        finished = true
        return true
    }
}

private final class RotorFSTestHostedPeerControlLauncher:
    RotorFSHostedPeerControlLaunching, @unchecked Sendable
{
    /// The listener the launcher's own denial names.
    static let firstDeniedListener = UUID()
    private let lock = NSLock()
    private var contexts: [RotorFSHostedPeerControlContext] = []
    private var latestHandleValue: RotorFSTestHostedPeerControlHandle?

    var latestHandle: RotorFSTestHostedPeerControlHandle? {
        lock.withLock { latestHandleValue }
    }

    /// The context of the latest launch: the callbacks the hosted server
    /// would make into the supervisor.
    var latestContext: RotorFSHostedPeerControlContext? {
        lock.lock()
        defer { lock.unlock() }
        return contexts.last
    }

    func launch(
        _ context: RotorFSHostedPeerControlContext,
        onExit: @escaping RotorFSHostedPeerControlExitHandler
    ) throws -> RotorFSHostedPeerControlHandle {
        lock.lock()
        contexts.append(context)
        lock.unlock()
        let environment = ProcessInfo.processInfo.environment
        if let logPath = environment["ROTORFS_TEST_SERVICE_LOG"],
           !logPath.isEmpty {
            appendTestLogLine("peer-control|serve", toFile: logPath)
        }
        let handle = RotorFSTestHostedPeerControlHandle()
        lock.withLock { latestHandleValue = handle }
        var exitDetail: String?
        if let marker = environment["ROTORFS_TEST_SERVICE_PEER_CONTROL_FAIL_ONCE"],
           !marker.isEmpty, !FileManager.default.fileExists(atPath: marker) {
            FileManager.default.createFile(atPath: marker, contents: nil)
            exitDetail =
                "The test peer-control listener exited before it was healthy."
        }
        // The listener reports its denial as the server starts. The report
        // reaches the supervisor queue after the start that is running
        // there now, so it lands on the server this launch makes.
        if exitDetail == nil,
           let interfaceName = environment[
               "ROTORFS_TEST_SERVICE_PEER_CONTROL_DENY_LOCAL_NETWORK"],
           !interfaceName.isEmpty {
            context.localNetworkPermissionRequired(
                interfaceName, Self.firstDeniedListener)
        }
        handle.run(exitImmediately: exitDetail, onExit: onExit)
        return handle
    }
}

/// The configuration as the reset checks set it: a problem the inventory
/// meets, or a failure the file does not explain, the error a reset is to
/// meet, and how many resets were asked for.
private final class RotorFSTestConfigurationState: @unchecked Sendable {
    private let lock = NSLock()
    private var storedProblem: RotorFSConfigurationProblem?
    private var storedAnswer: RotorFSConfigurationProblem?
    private var storedTransientError: Error?
    private var storedResetError: Error?
    private var storedResets = 0
    private var storedQueries = 0
    private var storedResetHold: (@Sendable () -> Void)?

    var problem: RotorFSConfigurationProblem? {
        get { lock.withLock { storedProblem } }
        set { lock.withLock { storedProblem = newValue } }
    }
    /// What the file would be said to be if anyone asked, apart from what
    /// the inventory meets: a supervisor that asks after a failure the
    /// file does not explain would report this, and offer a reset for it.
    var answer: RotorFSConfigurationProblem? {
        get { lock.withLock { storedAnswer } }
        set { lock.withLock { storedAnswer = newValue } }
    }
    /// A failure of the inventory read that is not the file's.
    var transientError: Error? {
        get { lock.withLock { storedTransientError } }
        set { lock.withLock { storedTransientError = newValue } }
    }
    /// How many times the configuration was asked about.
    var queries: Int { lock.withLock { storedQueries } }

    func configurationProblem() -> RotorFSConfigurationProblem? {
        lock.withLock {
            storedQueries += 1
            return storedProblem ?? storedAnswer
        }
    }
    var resetError: Error? {
        get { lock.withLock { storedResetError } }
        set { lock.withLock { storedResetError = newValue } }
    }
    var resets: Int { lock.withLock { storedResets } }
    /// Runs as a reset begins, outside the lock, so a test can hold one in
    /// flight.
    var resetHold: (@Sendable () -> Void)? {
        get { lock.withLock { storedResetHold } }
        set { lock.withLock { storedResetHold = newValue } }
    }

    /// A reset the store would have made: the problem goes with it.
    func reset() throws -> [String] {
        resetHold?()
        return try lock.withLock {
            storedResets += 1
            if let storedResetError { throw storedResetError }
            storedProblem = nil
            return []
        }
    }
}

/// The Agent's inventory provider as the tests drive it: the fixture files
/// and `ROTORFS_TEST_SERVICE_*` toggles, or the JSON resources of a hosted
/// mock bundle, with hold and hang hooks so a supervisor can be caught
/// mid-inventory.
private final class RotorFSTestInventoryProvider:
    RotorFSAgentInventoryProviding, @unchecked Sendable
{
    private let resources: URL?
    private let configuration: RotorFSTestConfigurationState?

    init(
        resources: URL? = nil,
        configuration: RotorFSTestConfigurationState? = nil
    ) {
        self.resources = resources
        self.configuration = configuration
    }

    private var environment: [String: String] {
        ProcessInfo.processInfo.environment
    }

    /// Returns true when the hang hook held this call: the test released
    /// it by clearing the hang command, and the call then completes
    /// without logging, as a killed child never logged. A hold the guard
    /// ends instead is recorded.
    @discardableResult
    private func hooks(_ command: String) throws -> Bool {
        let environment = self.environment
        if environment["ROTORFS_TEST_HOSTED_BLOCK_COMMAND"] == command,
           let startedPath = environment["ROTORFS_TEST_HOSTED_BLOCK_STARTED"],
           let releasePath = environment["ROTORFS_TEST_HOSTED_BLOCK_RELEASE"] {
            try Data("started\n".utf8).write(
                to: URL(fileURLWithPath: startedPath))
            // The writer's open is the release: it wakes this open(2)
            // under the FIFO's vnode lock. Nothing waits for the end of
            // file of the writer's close, which on macOS is a socket end of
            // file that a reader entering read(2) can sleep through.
            let descriptor = Darwin.open(releasePath, O_RDONLY | O_CLOEXEC)
            guard descriptor >= 0 else { throw POSIXError(.EIO) }
            Darwin.close(descriptor)
        }
        if resources == nil,
           environment["ROTORFS_TEST_SERVICE_HANG_COMMAND"] == command {
            if let logPath = environment["ROTORFS_TEST_SERVICE_HANG_LOG"],
               !logPath.isEmpty {
                appendTestLogLine(command, toFile: logPath)
            }
            let deadline = Date(
                timeIntervalSinceNow: TimeInterval(testEventGuardSeconds))
            while ProcessInfo.processInfo.environment[
                "ROTORFS_TEST_SERVICE_HANG_COMMAND"] == command {
                guard Date() < deadline else {
                    RotorFSTestExpiredHolds.shared.record(
                        "the held inventory command \(command)")
                    break
                }
                usleep(20_000)
            }
            return true
        }
        return false
    }

    private func log(_ token: String) {
        guard resources == nil,
              let path = environment["ROTORFS_TEST_SERVICE_LOG"],
              !path.isEmpty else { return }
        appendTestLogLine(token, toFile: path)
    }

    private func fixtureURL(_ name: String, _ file: String) throws -> URL {
        if let resources { return resources.appendingPathComponent(file) }
        guard let path = environment[name], !path.isEmpty else {
            throw RotorFSServiceSupervisorError.unavailable(
                "The test fixture \(name) is not configured.")
        }
        return URL(fileURLWithPath: path)
    }

    private func load<T: Decodable>(
        _ name: String, _ file: String
    ) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(
            T.self, from: Data(contentsOf: try fixtureURL(name, file)))
    }

    private func failure(_ message: String, _ recovery: String) -> Error {
        RotorFSServiceSupervisorError.unavailable("\(message) \(recovery)")
    }

    func listShares() throws -> [RotorFSShareRecord] {
        try hooks("share list")
        if let configuration {
            if configuration.problem != nil {
                throw TLProductError.invalidConfiguration(
                    "the test configuration cannot be read")
            }
            if let transientError = configuration.transientError {
                throw transientError
            }
        }
        if resources == nil,
           environment["ROTORFS_TEST_SERVICE_JSON_INVENTORY_ERROR"] == "true" {
            throw failure(
                "The identity is inaccessible.",
                "Unlock the login Keychain and retry.")
        }
        return try load("ROTORFS_TEST_SERVICE_SHARES", "shares.json")
    }

    func listConnections() throws -> [RotorFSConnectionRecord] {
        try hooks("connection list")
        return try load(
            "ROTORFS_TEST_SERVICE_CONNECTIONS", "connections.json")
    }

    func listTrustedPeers() throws -> [RotorFSTrustedPeer] {
        try hooks("peer list")
        return try load("ROTORFS_TEST_SERVICE_PEERS", "peers.json")
    }

    func identityStatus() throws -> RotorFSIdentityStatus {
        try hooks("identity status")
        return try load("ROTORFS_TEST_SERVICE_IDENTITY", "identity.json")
    }

    func readiness() throws -> RotorFSReadiness {
        try hooks("check")
        return try load("ROTORFS_TEST_SERVICE_CHECK", "check.json")
    }

    func setShareDesiredState(
        id: UUID, desiredState: RotorFSShareDesiredState
    ) throws -> RotorFSShareRecord {
        try hooks("share set-desired")
        if resources != nil {
            throw RotorFSServiceSupervisorError.unavailable(
                "The resource-driven test inventory does not persist desired state.")
        }
        if environment["ROTORFS_TEST_SERVICE_PERSISTENCE_FAIL"] == "true" {
            throw failure(
                "The test configuration write failed.", "Retry the operation.")
        }
        var shares: [RotorFSShareRecord] = try load(
            "ROTORFS_TEST_SERVICE_SHARES", "shares.json")
        guard let index = shares.firstIndex(where: { $0.id == id }) else {
            throw failure(
                "No definition named '\(id.uuidString.lowercased())' exists.",
                "Wait a few seconds for RotorFS to update, then try again.")
        }
        let current = shares[index]
        let updated = RotorFSShareRecord(
            id: current.id, name: current.name, path: current.path,
            port: current.port, access: current.access,
            desiredState: desiredState)
        shares[index] = updated
        try JSONEncoder().encode(shares).write(
            to: try fixtureURL("ROTORFS_TEST_SERVICE_SHARES", "shares.json"),
            options: .atomic)
        if environment["ROTORFS_TEST_SERVICE_REPLY_FAIL_AFTER_PERSIST"]
            == "true" {
            throw failure(
                "The mutation reply was lost after persistence.",
                "Wait a few seconds for RotorFS to update, then try again.")
        }
        return updated
    }

    private func notFound(_ id: UUID, step: String) -> Error {
        RotorFSCommandError(
            code: "not_found", step: step,
            message: "No definition named '\(id.uuidString.lowercased())' exists.",
            recovery: "Wait a few seconds for RotorFS to update, then try again.")
    }

    private func resourcesUnsupported(_ verb: String) -> Error {
        RotorFSServiceSupervisorError.unavailable(
            "The resource-driven test inventory does not support \(verb).")
    }

    func createIdentity() throws -> RotorFSIdentityStatus {
        try hooks("identity create")
        if resources != nil { throw resourcesUnsupported("identity create") }
        let current: RotorFSIdentityStatus = try load(
            "ROTORFS_TEST_SERVICE_IDENTITY", "identity.json")
        let created = RotorFSIdentityStatus(
            status: "configured",
            fingerprint: current.fingerprint ?? String(repeating: "c", count: 64),
            detail: nil)
        try JSONEncoder().encode(created).write(
            to: try fixtureURL("ROTORFS_TEST_SERVICE_IDENTITY", "identity.json"),
            options: .atomic)
        return created
    }

    func addShare(
        name: String, path: String, readOnly: Bool
    ) throws -> RotorFSShareRecord {
        try addShare(
            id: UUID(), name: name, path: path, readOnly: readOnly)
    }

    private func addShare(
        id: UUID, name: String, path: String, readOnly: Bool
    ) throws -> RotorFSShareRecord {
        try hooks("share add")
        if resources != nil { throw resourcesUnsupported("share add") }
        var shares: [RotorFSShareRecord] = try load(
            "ROTORFS_TEST_SERVICE_SHARES", "shares.json")
        // The proposed ID makes the request replayable, as the store makes
        // it: the same folder and access answer with the share already
        // saved under it, anything else is a conflicting request.
        if let existing = shares.first(where: { $0.id == id }) {
            let existingReadOnly = existing.access == .readOnly
            guard existing.path == path, existingReadOnly == readOnly else {
                throw RotorFSCommandError(
                    code: "conflicting_request", step: "share_creation",
                    message: "This request already created the shared folder '\(existing.name)'.",
                    recovery: "The folder is already shared.")
            }
            return existing
        }
        // Case-insensitive, as the store compares an explicit name.
        guard !shares.contains(where: {
            $0.name.caseInsensitiveCompare(name) == .orderedSame
        }) else {
            throw RotorFSCommandError(
                code: "duplicate_name", step: "share_creation",
                message: "A share named '\(name)' already exists.",
                recovery: "Choose a different name and retry.")
        }
        let port = (shares.map(\.port).max() ?? 19_819) + 1
        let share = RotorFSShareRecord(
            id: id, name: name, path: path, port: port,
            access: readOnly ? .readOnly : .readWrite,
            desiredState: .stopped)
        shares.append(share)
        try JSONEncoder().encode(shares).write(
            to: try fixtureURL("ROTORFS_TEST_SERVICE_SHARES", "shares.json"),
            options: .atomic)
        return share
    }

    func addShare(
        id: UUID, name: String?, bookmark: Data, readOnly: Bool
    ) throws -> RotorFSShareRecord {
        // The grant the Agent minted resolves in this process as it does
        // in the Agent; the share itself is the path fake's, named by the
        // store's own rule when the App named none.
        if resources != nil { throw resourcesUnsupported("share add") }
        return try RotorFSShareFolderGrant.withAdoptedGrant(bookmark) {
            path, _ in
            let shares: [RotorFSShareRecord] = try load(
                "ROTORFS_TEST_SERVICE_SHARES", "shares.json")
            let resolvedName = name ?? TLProductStore.uniqueShareName(
                preferred: URL(fileURLWithPath: path).lastPathComponent,
                existing: shares.map(\.name))
            return try addShare(
                id: id, name: resolvedName, path: path, readOnly: readOnly)
        }
    }

    func removeShare(id: UUID) throws {
        try hooks("share remove")
        if resources != nil { throw resourcesUnsupported("share remove") }
        var shares: [RotorFSShareRecord] = try load(
            "ROTORFS_TEST_SERVICE_SHARES", "shares.json")
        guard let index = shares.firstIndex(where: { $0.id == id }) else {
            throw notFound(id, step: "share_removal")
        }
        shares.remove(at: index)
        try JSONEncoder().encode(shares).write(
            to: try fixtureURL("ROTORFS_TEST_SERVICE_SHARES", "shares.json"),
            options: .atomic)
    }

    func removeConnection(id: UUID) throws {
        try hooks("connection remove")
        if resources != nil { throw resourcesUnsupported("connection remove") }
        var connections: [RotorFSConnectionRecord] = try load(
            "ROTORFS_TEST_SERVICE_CONNECTIONS", "connections.json")
        guard let index = connections.firstIndex(where: { $0.id == id }) else {
            throw notFound(id, step: "connection_removal")
        }
        connections.remove(at: index)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(connections).write(
            to: try fixtureURL(
                "ROTORFS_TEST_SERVICE_CONNECTIONS", "connections.json"),
            options: .atomic)
    }

    private final class Lease: RotorFSShareLeaseHolding {
        func release() {}
    }

    func holdShareLifecycleFence(id: UUID) throws -> RotorFSShareLeaseHolding {
        Lease()
    }

    func holdShareRuntimeLease(id: UUID) throws -> RotorFSShareLeaseHolding {
        if let unmanaged = environment[
            "ROTORFS_TEST_SERVICE_UNMANAGED_SHARE_ID"],
           unmanaged.lowercased() == id.uuidString.lowercased() {
            throw TLProductError.busy(
                "This share is already running or changing.")
        }
        return Lease()
    }

    func setShareAccess(
        id: UUID, access: RotorFSWireAccess
    ) throws -> RotorFSShareRecord {
        try hooks("share access")
        if resources != nil { throw resourcesUnsupported("share access") }
        switch environment["ROTORFS_TEST_SERVICE_ACCESS_COMMIT"] {
        case "uncommitted":
            throw TLConfigurationCommitError.uncommitted(
                stage: .rename, detail: "The test commit did not happen.")
        case "ambiguous":
            throw TLConfigurationCommitError.ambiguous(
                stage: .rename, observation: .unreadable,
                detail: "The test commit may have happened.")
        default:
            break
        }
        var shares: [RotorFSShareRecord] = try load(
            "ROTORFS_TEST_SERVICE_SHARES", "shares.json")
        guard let index = shares.firstIndex(where: { $0.id == id }) else {
            throw TLProductError.notFound(id.uuidString.lowercased())
        }
        let current = shares[index]
        let updated = RotorFSShareRecord(
            id: current.id, name: current.name, path: current.path,
            port: current.port, access: access,
            desiredState: current.desiredState)
        shares[index] = updated
        try JSONEncoder().encode(shares).write(
            to: try fixtureURL("ROTORFS_TEST_SERVICE_SHARES", "shares.json"),
            options: .atomic)
        return updated
    }

    func configurationProblem() -> RotorFSConfigurationProblem? {
        configuration?.configurationProblem()
    }

    func resetUnreadableConfiguration() throws -> [String] {
        guard let configuration else {
            throw RotorFSServiceSupervisorError.unavailable(
                "No test configuration is set up for a reset.")
        }
        return try configuration.reset()
    }

    func probeShareStopped(id: UUID) throws {
        try hooks("share probe-stopped")
        if let unmanaged = environment[
            "ROTORFS_TEST_SERVICE_UNMANAGED_SHARE_ID"],
           unmanaged.lowercased() == id.uuidString.lowercased() {
            throw failure(
                "The test share still has an unmanaged runtime owner.",
                "Stop it and retry.")
        }
    }
}

/// A hold a test arms on a verb of its fakes: while armed, the verb says
/// it entered and runs until its stop is requested, as an operation that
/// walks its routes does, and each held verb that saw its stop is counted.
private final class RotorFSTestVerbHold: @unchecked Sendable {
    private let condition = NSCondition()
    private var armed = false
    private var entered = false
    private var stopped = 0

    /// Holds the verbs that arrive from now until `disarm`.
    func arm() {
        condition.withLock {
            armed = true
            entered = false
        }
    }

    func disarm() { condition.withLock { armed = false } }

    /// How many held verbs saw their stop request.
    var stops: Int { condition.withLock { stopped } }

    /// Whether a verb entered the hold since it was armed.
    func waitForEntry() -> Bool {
        let deadline = Date(
            timeIntervalSinceNow: TimeInterval(testEventGuardSeconds))
        condition.lock()
        defer { condition.unlock() }
        while !entered, condition.wait(until: deadline) {}
        return entered
    }

    /// Holds the verb while armed, until its stop is requested. Returns
    /// whether it held it.
    func hold(until stopRequested: () -> Bool) -> Bool {
        let held = condition.withLock { () -> Bool in
            guard armed else { return false }
            entered = true
            condition.broadcast()
            return true
        }
        guard held else { return false }
        // The stop request is a flag the operation reads, as the
        // product's operations read it between their steps.
        while !stopRequested() { usleep(20_000) }
        condition.withLock { stopped += 1 }
        return true
    }
}

/// The App's peer verbs as the tests drive them: canned discovery and a
/// canned catalog, and a trusted browse that answers for one trust and
/// finds no other.
private struct RotorFSTestPeerCatalogProvider: RotorFSAgentPeerCatalogProviding {
    static let physicalPeerID = UUID(
        uuidString: "77777777-7777-4777-8777-777777777777")!
    static let remoteShareID = UUID(
        uuidString: "88888888-8888-4888-8888-888888888888")!
    static let browsedTrustID = UUID(
        uuidString: "66666666-6666-4666-8666-666666666666")!
    /// Holds a catalog until it is stopped.
    let hold = RotorFSTestVerbHold()

    func discover(
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSPeerDiscoveryResult {
        RotorFSPeerDiscoveryResult(
            status: .available,
            peers: [RotorFSPhysicalPeer(
                discoveryID: Self.physicalPeerID, displayName: "Test Peer",
                hostName: "test-peer.local", address: "169.254.20.2",
                identityFingerprint: String(repeating: "e", count: 64),
                controlPort: 19_819, protocolVersion: 2,
                linkLayerAddress: "00:11:22:33:44:55", bridgeMember: "en5",
                rdmaDevice: "rdma0", mappingState: .ready,
                disabledReason: nil)],
            detail: nil)
    }

    func catalog(
        discoveryID: UUID, stopRequested: @escaping @Sendable () -> Bool
    ) throws -> [RotorFSRemoteShare] {
        // A held catalog walks its routes until the host gives up on it.
        if hold.hold(until: stopRequested) {
            throw TLProductError.system("the catalog was stopped")
        }
        guard discoveryID == Self.physicalPeerID else {
            throw TLProductError.notFound(
                "No single current DNS-SD peer matches discovery ID " +
                    discoveryID.uuidString.lowercased() + ".")
        }
        return [RotorFSRemoteShare(
            id: Self.remoteShareID, name: "Remote Files", port: 19_820,
            access: .readOnly, desiredState: .running, available: true,
            unavailableReason: nil)]
    }

    func browse(
        trustID: UUID, stopRequested: @escaping @Sendable () -> Bool
    ) throws -> [RotorFSRemoteShare] {
        guard trustID == Self.browsedTrustID else {
            throw TLProductError.notFound(trustID.uuidString.lowercased())
        }
        return [RotorFSRemoteShare(
            id: Self.remoteShareID, name: "Remote Files", port: 19_820,
            access: .readOnly, desiredState: .running, available: true,
            unavailableReason: nil)]
    }
}

/// The App's trust verbs as the tests drive them: canned results that prove
/// the verb reaches the supervisor, not a service client, and a hold so
/// the cancel path is exercised without any network or proof helper.
private final class RotorFSTestPeerTrustProvider:
    RotorFSAgentPeerTrustProviding, @unchecked Sendable
{
    static let remoteShareID = UUID(
        uuidString: "99999999-9999-4999-8999-999999999999")!
    private let lock = NSLock()
    private var expectations = [RotorFSTrustLinkExpectation]()
    /// Holds a trust verb until it is stopped.
    let hold = RotorFSTestVerbHold()

    var observedStops: Int { hold.stops }

    /// What the trust-only verb was asked for, in order: the sheet says
    /// which link its request pairs over — by naming it, or by having one
    /// link to name — and a caller with no sheet expects none; the
    /// provider is where that arrives.
    var observedExpectations: [RotorFSTrustLinkExpectation] {
        lock.lock()
        defer { lock.unlock() }
        return expectations
    }

    private func result(
        trustID: UUID, shareID: UUID, connectionID: UUID
    ) -> RotorFSTrustAndConnectResult {
        RotorFSTrustAndConnectResult(
            peer: RotorFSTrustedPeer(
                id: trustID, displayName: "Test Peer",
                fingerprint: String(repeating: "e", count: 64),
                state: .active, createdAt: Date(), activatedAt: Date(),
                revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
                routeHints: []),
            share: RotorFSRemoteShare(
                id: shareID, name: "Remote Files", port: 19_820,
                access: .readOnly, desiredState: .running, available: true,
                unavailableReason: nil),
            connection: RotorFSConnectionRecord(
                id: connectionID, peerTrustID: trustID,
                remoteShareID: shareID, cachedPeerName: "Test Peer",
                cachedShareName: "Remote Files", cachedPort: 19_820,
                mountPath: "", mounted: false, cachedAccess: .readOnly,
                catalogObservedAt: Date(), trustState: "active",
                runtimeTransport: nil, routeClass: nil),
            transaction: nil, outcome: .trustActiveMountStarted,
            mountError: nil)
    }

    /// Both trust verbs share one head in the product: the same hold and
    /// the same absent-peer refusal here.
    private func establishTrust(
        discoveryID: UUID, stopRequested: @escaping @Sendable () -> Bool
    ) throws -> Never {
        if hold.hold(until: stopRequested) {
            throw TLProductError.system("the trust transaction was stopped")
        }
        throw TLProductError.notFound(
            "No single current DNS-SD peer matches discovery ID " +
                discoveryID.uuidString.lowercased() + ".")
    }

    func trustPeer(
        discoveryID: UUID, expectation: RotorFSTrustLinkExpectation,
        control: any RotorFSPeerTrustControlling,
        lifecycle: RotorFSPeerControlRuntimeLifecycle,
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSTrustResult {
        lock.lock(); expectations.append(expectation); lock.unlock()
        try establishTrust(
            discoveryID: discoveryID, stopRequested: stopRequested)
    }

    func trustAndConnect(
        discoveryID: UUID, shareID: UUID,
        control: any RotorFSPeerTrustControlling,
        lifecycle: RotorFSPeerControlRuntimeLifecycle,
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSTrustAndConnectResult {
        try establishTrust(
            discoveryID: discoveryID, stopRequested: stopRequested)
    }

    func connectShare(
        trustID: UUID, shareID: UUID,
        control: any RotorFSPeerTrustControlling,
        lifecycle: RotorFSPeerControlRuntimeLifecycle,
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSTrustAndConnectResult {
        // The connection is saved by the store the tests fake, so the
        // supervisor is asked to reconcile the trust and told which saved
        // connection to reload and start; both reach the supervisor.
        let reconciled = try control.reconcilePeerTrust(trustID: trustID)
        guard reconciled.success else {
            throw TLProductError.system(
                reconciled.message ?? "trust reconciliation failed")
        }
        guard let connection = reconciled.status.connections.first(where: {
            $0.connection.peerTrustID == trustID
        }) else {
            throw TLProductError.notFound(
                "no saved connection for trust " + trustID.uuidString.lowercased())
        }
        _ = try control.reloadConnection(id: connection.connection.id)
        let started = try control.startConnection(id: connection.connection.id)
        var result = self.result(
            trustID: trustID, shareID: shareID,
            connectionID: connection.connection.id)
        if !started.success {
            result = RotorFSTrustAndConnectResult(
                peer: result.peer, share: result.share,
                connection: result.connection, transaction: nil,
                outcome: .trustActiveMountFailed,
                mountError: RotorFSCommandError(
                    code: "service_action_failed", step: "peer_connect_share",
                    message: started.message ?? "the connection did not start",
                    recovery: "Retry."))
        }
        return result
    }

    func revokePeer(
        trustID: UUID,
        control: any RotorFSPeerTrustControlling,
        lifecycle: RotorFSPeerControlRuntimeLifecycle,
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSPeerRevocationResult {
        // The durable revocation is the store's; the runtime removal must
        // reach the supervisor through the lifecycle it handed us.
        try lifecycle.revoke(trustID)
        return RotorFSPeerRevocationResult(
            peer: RotorFSTrustedPeer(
                id: trustID, displayName: "Test Peer",
                fingerprint: String(repeating: "e", count: 64),
                state: .revoked, createdAt: Date(), activatedAt: Date(),
                revokedAt: Date(), remoteRevocationAcknowledgedAt: Date(),
                routeHints: []),
            transaction: RotorFSPeerControlTransactionState(
                transactionID: UUID(), trustID: trustID, phase: .resolved,
                requesterPreparationReceipt: nil,
                responderPreparationReceipt: nil,
                requesterActivationCommitment: nil,
                responderActivationCommitment: nil,
                updatedAt: Date(), expiresAt: nil, detail: nil))
    }
}

/// The inventory deadline of a supervisor whose test holds an inventory
/// call open on purpose: the test releases the hold, never the clock.
private let heldInventoryDeadline: DispatchTimeInterval = .seconds(60)

/// Fixtures model a mounted volume that the host's real mount table knows
/// nothing about, so supervisors under test report what the fixture means
/// rather than what the machine happens to have mounted.
private let testExactMountIsPresent:
    @Sendable (UUID) -> RotorFSExactMountInspection = { _ in
        .present("/Volumes/Test")
    }

/// A clock the retirement tests move by hand, in whole seconds, as the
/// marker's ISO 8601 time keeps them.
private final class RotorFSRetirementClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)

    var now: Date { lock.withLock { current } }

    func advance(_ seconds: TimeInterval) {
        lock.withLock { current += seconds }
    }
}

private final class RotorFSRetirementCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int { lock.withLock { value } }

    func increment() { lock.withLock { value += 1 } }
}

private final class RotorFSTestHostedConnectionLauncher:
    RotorFSHostedConnectionLaunching, @unchecked Sendable
{
    let mockURL: URL
    /// The mock replays the fixture files of the bundle it was copied
    /// into, rather than reading the `ROTORFS_TEST_SERVICE_*` environment.
    let fromResources: Bool
    private let lock = NSLock()
    private var launches = 0
    private var exits: [Int32] = []
    private var sessions: [UUID: Process] = [:]
    private var requestedResumes: [RotorFSConnectionShardingPolicy] = []
    private var latestHandleValue: RotorFSTestHostedConnectionHandle?

    var latestHandle: RotorFSTestHostedConnectionHandle? {
        lock.withLock { latestHandleValue }
    }

    var resumedShardingPolicies: [RotorFSConnectionShardingPolicy] {
        lock.withLock { requestedResumes }
    }

    init(mockURL: URL, fromResources: Bool = false) {
        self.mockURL = mockURL
        self.fromResources = fromResources
    }

    var launchCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return launches
    }

    /// Every session's exit status, in the order the sessions ended, so a
    /// test can prove which way a session ended and not only what the
    /// supervisor made of it.
    var exitStatuses: [Int32] {
        lock.withLock { exits }
    }

    /// Ends the connection's live session the way a crash would: the
    /// hosted runtime cannot be killed from outside, so tests that need a
    /// session to vanish kill the mock child that plays it.
    func killSession(for connectionID: UUID) -> Bool {
        lock.lock()
        let process = sessions[connectionID]
        lock.unlock()
        guard let process, process.isRunning else { return false }
        return Darwin.kill(process.processIdentifier, SIGKILL) == 0
    }

    /// Models Finder eject. The mock answers SIGUSR1 with the neutral
    /// disappearance event: the real session observes absence, which does
    /// not distinguish Finder eject from OS termination of its extension.
    func ejectSession(for connectionID: UUID) -> Bool {
        lock.lock()
        let process = sessions[connectionID]
        lock.unlock()
        guard let process, process.isRunning else { return false }
        return Darwin.kill(process.processIdentifier, SIGUSR1) == 0
    }

    func launch(
        _ request: RotorFSHostedConnectionRequest,
        onExit: @escaping RotorFSHostedConnectionExitHandler
    ) throws -> RotorFSHostedConnectionHandle {
        let environment = ProcessInfo.processInfo.environment
        let itemID = request.connectionID.uuidString.lowercased()
        lock.lock()
        if let policy = request.resumingShardingPolicy { requestedResumes.append(policy) }
        launches += 1
        lock.unlock()
        // Each connection start, including a refused one, is logged at
        // the launch boundary. A resume is logged under its own word: a
        // connect session is the only thing that mounts, so counting
        // `connection|` entries is how a test proves no second mount.
        let logWord = request.resumingSessionDirectory == nil
            ? "connection" : "reconnect"
        if let logPath = environment["ROTORFS_TEST_SERVICE_LOG"],
           !logPath.isEmpty {
            appendTestLogLine("\(logWord)|\(itemID)", toFile: logPath)
        }
        if environment["ROTORFS_TEST_SERVICE_CONNECTION_LAUNCH_FAIL"] ==
            itemID {
            throw RotorFSTestHostedShareLaunchFailure(
                description: "the test launcher could not start the hosted connection session.")
        }
        var channel = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &channel) == 0 else {
            throw RotorFSTestHostedShareLaunchFailure(
                description: "the test launcher could not create the connection channel.")
        }
        let process = Process()
        process.executableURL = mockURL
        var mockArguments = ["--hosted-connection", itemID]
        if let sessionDirectory = request.resumingSessionDirectory {
            mockArguments += ["--resume-session", sessionDirectory]
        }
        if fromResources { mockArguments.append("--resources") }
        process.arguments = mockArguments
        process.environment = environment
        let childChannel = FileHandle(
            fileDescriptor: channel[1], closeOnDealloc: true)
        process.standardInput = childChannel
        process.standardOutput = childChannel
        let errorPipe = Pipe()
        process.standardError = errorPipe
        let errorText = RotorFSTestErrorTextCapture(
            handle: errorPipe.fileHandleForReading)
        let handle = RotorFSTestHostedConnectionHandle(
            process: process,
            channelHandle: FileHandle(
                fileDescriptor: channel[0], closeOnDealloc: false))
        lock.withLock { latestHandleValue = handle }
        process.terminationHandler = { [self] process in
            process.terminationHandler = nil
            lock.withLock { exits.append(process.terminationStatus) }
            handle.markExited()
            onExit(
                handle,
                RotorFSHostedConnectionExit(
                    status: process.terminationStatus,
                    detail: errorText.text))
        }
        do {
            try process.run()
        } catch {
            Darwin.close(channel[0])
            throw error
        }
        lock.lock()
        sessions[request.connectionID] = process
        lock.unlock()
        try? childChannel.close()
        try? errorPipe.fileHandleForWriting.close()
        errorText.start()
        // A held launch models a supervisor that admits the runtime after
        // the session already ran: the exit report waits on the owner
        // object until the hold is released.
        if let holdPath = environment[
                "ROTORFS_TEST_SERVICE_CONNECTION_LAUNCH_HOLD"],
           !holdPath.isEmpty {
            if let startedPath = environment[
                    "ROTORFS_TEST_SERVICE_CONNECTION_LAUNCH_HOLD_STARTED"],
               !startedPath.isEmpty {
                FileManager.default.createFile(
                    atPath: startedPath, contents: Data())
            }
            let holdDescriptor = Darwin.open(holdPath, O_RDONLY | O_CLOEXEC)
            if holdDescriptor >= 0 { Darwin.close(holdDescriptor) }
        }
        return handle
    }
}

/// What one Agent start handed its restart publisher: every batch, in
/// order. A restart is one event, so a correct Agent makes one call.
private final class RotorFSTestRestartCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var batches: [[RotorFSConnectionRestartAdoption]] = []

    func append(_ adoptions: [RotorFSConnectionRestartAdoption]) {
        lock.lock()
        batches.append(adoptions)
        lock.unlock()
    }

    var snapshot: [[RotorFSConnectionRestartAdoption]] {
        lock.lock()
        defer { lock.unlock() }
        return batches
    }
}

/// A reply a verb returned on another thread.
private final class RotorFSTestReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: RotorFSServiceReply?

    var value: RotorFSServiceReply? { lock.withLock { stored } }

    func set(_ reply: RotorFSServiceReply) { lock.withLock { stored = reply } }
}

/// The supervisor's timers a test takes through its timer seam: each one
/// `picks` chooses is recorded as it is scheduled and comes due only when
/// the test fires it. The others run on the supervisor's clock.
private final class RotorFSTestSupervisorTimers: @unchecked Sendable {
    typealias Kind = RotorFSShareSupervisor.TimerKind

    private struct Taken {
        let kind: Kind
        let delay: TimeInterval
        let fire: @Sendable () -> Void
        var fired = false
    }

    private let condition = NSCondition()
    private let picks: @Sendable (Kind, UUID) -> Bool
    private var taken: [Taken] = []

    init(picking picks: @escaping @Sendable (Kind, UUID) -> Bool) {
        self.picks = picks
    }

    /// The supervisor's `timerTestScheduler`.
    var scheduler: @Sendable (
        Kind, UUID, TimeInterval, @escaping @Sendable () -> Void
    ) -> Bool {
        { [self] kind, itemID, delay, fire in
            guard picks(kind, itemID) else { return false }
            condition.withLock {
                taken.append(Taken(kind: kind, delay: delay, fire: fire))
                condition.broadcast()
            }
            return true
        }
    }

    /// The delays of the timers of `kind` taken so far, in order.
    func delays(_ kind: Kind) -> [TimeInterval] {
        condition.withLock { taken.filter { $0.kind == kind }.map(\.delay) }
    }

    /// The delays of the timers of `kind` once `count` of them were
    /// taken; nil if fewer were within the test's guard.
    func delays(_ kind: Kind, count: Int) -> [TimeInterval]? {
        let deadline = Date(
            timeIntervalSinceNow: TimeInterval(testEventGuardSeconds))
        condition.lock()
        defer { condition.unlock() }
        while taken.filter({ $0.kind == kind }).count < count,
              condition.wait(until: deadline) {}
        let delays = taken.filter { $0.kind == kind }.map(\.delay)
        return delays.count >= count ? delays : nil
    }

    /// Waits for a timer of `kind` set `delay` seconds out that the test
    /// has not fired, and fires the first one taken. False if none came
    /// within the test's guard. A timer the test never fires models one
    /// that is not due before the test ends.
    func fire(_ kind: Kind, after delay: TimeInterval) -> Bool {
        let deadline = Date(
            timeIntervalSinceNow: TimeInterval(testEventGuardSeconds))
        condition.lock()
        func next() -> Int? {
            taken.firstIndex {
                $0.kind == kind && $0.delay == delay && !$0.fired
            }
        }
        while next() == nil, condition.wait(until: deadline) {}
        guard let index = next() else {
            condition.unlock()
            return false
        }
        taken[index].fired = true
        let fire = taken[index].fire
        condition.unlock()
        fire()
        return true
    }

    /// Fires every timer taken and not fired yet, in the order they were
    /// taken, and returns how many.
    @discardableResult
    func fireAll() -> Int {
        let fires = condition.withLock { () -> [@Sendable () -> Void] in
            var fires: [@Sendable () -> Void] = []
            for index in taken.indices where !taken[index].fired {
                taken[index].fired = true
                fires.append(taken[index].fire)
            }
            return fires
        }
        fires.forEach { $0() }
        return fires.count
    }
}

/// "Reconnect folders automatically" and the interface watcher, as a test
/// drives them: the switch it flips, which counts its reads so a test
/// knows a rung has come due even where it started nothing, and the link
/// it brings up. The Agent reads the switch as each rung's attempt comes
/// due, as an interruption begins its ladder, and for each status or
/// banner while a ladder's window is open.
private final class RotorFSTestAutomaticReconnectFixture:
    @unchecked Sendable
{
    private final class Watcher: RotorFSInterfaceChangeWatching {
        func cancel() {}
    }

    private let lock = NSLock()
    private var enabled = true
    private var reads = 0
    private var changed: (@Sendable () -> Void)?

    var isEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        reads += 1
        return enabled
    }

    var switchReads: Int {
        lock.lock()
        defer { lock.unlock() }
        return reads
    }

    func setEnabled(_ value: Bool) {
        lock.lock()
        enabled = value
        lock.unlock()
    }

    /// What the supervisor starts its watcher through.
    var factory: RotorFSInterfaceChangeWatcherFactory {
        { [self] callback in
            lock.lock()
            changed = callback
            lock.unlock()
            return Watcher()
        }
    }

    /// Reports an interface change, as a link coming up does. False while
    /// the supervisor has started no watcher to hear it.
    func interfaceChanged() -> Bool {
        lock.lock()
        let changed = changed
        lock.unlock()
        guard let changed else { return false }
        changed()
        return true
    }
}

/// "Upgrade connections automatically" and what the Agent looks
/// through, as a test drives them: the switch, which counts its reads so a
/// test knows a look has run even where it found nothing to do; the
/// Thunderbolt scan's answer; and the link a browse of the trust records
/// as its newest route hint, written where the inventory reads the trust.
private final class RotorFSTestFasterLinkFixture:
    RotorFSAgentPeerCatalogProviding, @unchecked Sendable
{
    private let lock = NSLock()
    private let trust: RotorFSTrustedPeer
    private let peersURL: URL
    private var enabled = true
    private var reads = 0
    private var standaloneLinks: Int?
    private var scans = 0
    private var scansHeld = false
    private var browses = 0
    private var browsedLink: RotorFSLinkClass?

    init(trust: RotorFSTrustedPeer, peersURL: URL) {
        self.trust = trust
        self.peersURL = peersURL
    }

    var isEnabled: Bool {
        lock.withLock {
            reads += 1
            return enabled
        }
    }
    var switchReads: Int { lock.withLock { reads } }
    var scanCount: Int { lock.withLock { scans } }
    var browseCount: Int { lock.withLock { browses } }

    func setEnabled(_ value: Bool) { lock.withLock { enabled = value } }

    /// The trust's Mac on the cable with this many standalone links, or
    /// nil for a scan that finds no Mac.
    func setStandaloneLinks(_ value: Int?) {
        lock.withLock { standaloneLinks = value }
    }

    func setBrowsedLink(_ value: RotorFSLinkClass?) {
        lock.withLock { browsedLink = value }
    }

    /// Holds every scan, once counted, until released: a look is then
    /// certainly still to finish.
    func holdScans(_ value: Bool) { lock.withLock { scansHeld = value } }

    func discover(
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSPeerDiscoveryResult {
        let links = lock.withLock { () -> Int? in
            scans += 1
            return standaloneLinks
        }
        while lock.withLock({ scansHeld }) { usleep(10_000) }
        return RotorFSPeerDiscoveryResult(
            status: .available,
            peers: links.map {
                [RotorFSPhysicalPeer(
                    discoveryID: UUID(), displayName: trust.displayName,
                    hostName: "macbook.local", address: "169.254.20.2",
                    identityFingerprint: trust.fingerprint,
                    controlPort: 19_819, protocolVersion: 2,
                    bridgeMember: nil, rdmaDevice: "rdma_en3",
                    mappingState: .ready, disabledReason: nil,
                    linkCount: $0, standaloneLinkCount: $0)]
            } ?? [],
            detail: nil)
    }

    func catalog(
        discoveryID: UUID, stopRequested: @escaping @Sendable () -> Bool
    ) throws -> [RotorFSRemoteShare] {
        throw TLProductError.notFound(discoveryID.uuidString.lowercased())
    }

    func browse(
        trustID: UUID, stopRequested: @escaping @Sendable () -> Bool
    ) throws -> [RotorFSRemoteShare] {
        let link = lock.withLock { () -> RotorFSLinkClass? in
            browses += 1
            return browsedLink
        }
        guard trustID == trust.id, let link else {
            throw TLProductError.notFound(trustID.uuidString.lowercased())
        }
        let browsed = RotorFSTrustedPeer(
            id: trust.id, displayName: trust.displayName,
            fingerprint: trust.fingerprint, state: trust.state,
            createdAt: trust.createdAt, activatedAt: trust.activatedAt,
            revokedAt: trust.revokedAt,
            remoteRevocationAcknowledgedAt:
                trust.remoteRevocationAcknowledgedAt,
            routeHints: trust.routeHints + [RotorFSPeerRouteHint(
                host: "macbook.local", controlPort: 19_819,
                directAddress: nil, rdmaDevice: nil,
                authenticatedAt: Date(), linkClass: link)],
            hardwareModel: trust.hardwareModel, catalog: trust.catalog)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([browsed]).write(to: peersURL, options: .atomic)
        return []
    }
}

/// A mutable mount table for absence caused by an eject or extension loss.
/// The supervisor captures its inspector before the test changes the table.
private final class RotorFSTestExactMountInspectionFixture:
    @unchecked Sendable
{
    private let lock = NSLock()
    private var inspection: RotorFSExactMountInspection
    private var reads = 0

    init(_ inspection: RotorFSExactMountInspection) {
        self.inspection = inspection
    }

    var current: RotorFSExactMountInspection {
        lock.lock()
        defer { lock.unlock() }
        return inspection
    }

    /// The supervisor's own reading, counted, for the tests that prove a
    /// path never looks at the mount table.
    func read() -> RotorFSExactMountInspection {
        lock.lock()
        defer { lock.unlock() }
        reads += 1
        return inspection
    }

    var readCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return reads
    }

    func set(_ value: RotorFSExactMountInspection) {
        lock.lock()
        inspection = value
        lock.unlock()
    }
}

/// One end of a socket pair as a share server's channel (RotorFSChannelIO):
/// the table reaches it through its unmanaged pointer, a retain is a retain
/// of this object, and the descriptor closes with the last one.
private final class RotorFSTestServerChannel {
    let descriptor: Int32
    let fingerprint: [CChar]
    let link: UnsafeMutablePointer<CChar>

    init(descriptor: Int32, fingerprint: String, link: String) {
        self.descriptor = descriptor
        self.fingerprint = Array(fingerprint.utf8CString)
        self.link = strdup(link)
    }

    deinit {
        Darwin.close(descriptor)
        free(link)
    }

    static func from(_ channel: UnsafeMutableRawPointer?) -> RotorFSTestServerChannel {
        Unmanaged<RotorFSTestServerChannel>.fromOpaque(channel!).takeUnretainedValue()
    }

    static func descriptor(_ channel: UnsafeMutableRawPointer?) -> Int32 {
        from(channel).descriptor
    }

    /// Polls the channel's descriptor: the poll's result and the events.
    static func poll(_ channel: UnsafeMutableRawPointer?, _ timeout: Int32) -> (Int32, Int16) {
        var ready = pollfd(fd: descriptor(channel), events: Int16(POLLIN), revents: 0)
        return (Darwin.poll(&ready, 1, timeout), ready.revents)
    }

    /// The table the server calls; its contract is the header's.
    static let table = RotorFSChannelIO(
        read: { channel, bytes, length, timeout in
            let (ready, _) = RotorFSTestServerChannel.poll(channel, timeout)
            if ready == 0 || (ready < 0 && errno == EINTR) { return 0 }
            if ready < 0 { return -Int(errno) }
            let count = recv(
                RotorFSTestServerChannel.descriptor(channel), bytes, length,
                MSG_DONTWAIT)
            if count > 0 { return count }
            if count == 0 { return -Int(ECONNRESET) }
            return errno == EAGAIN || errno == EINTR ? 0 : -Int(errno)
        },
        write: { channel, bytes, length, _ in
            guard let bytes, length > 0 else { return EINVAL }
            var done = 0
            while done < length {
                let count = send(
                    RotorFSTestServerChannel.descriptor(channel), bytes + done,
                    length - done, 0)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return errno == 0 ? EIO : errno }
                done += count
            }
            return 0
        },
        finish: { channel, _ in
            shutdown(RotorFSTestServerChannel.descriptor(channel), SHUT_WR) == 0 ? 0 : errno
        },
        waitReadable: { channel, timeout in
            let (ready, events) = RotorFSTestServerChannel.poll(channel, timeout)
            if ready == 0 || (ready < 0 && errno == EINTR) { return 0 }
            if ready < 0 { return -errno }
            return events & Int16(POLLIN) != 0 ? 1 : -ECONNRESET
        },
        peerClosed: { channel in
            let (ready, events) = RotorFSTestServerChannel.poll(channel, 0)
            return ready > 0 && events & Int16(POLLHUP | POLLERR | POLLNVAL) != 0
                ? ECONNRESET : 0
        },
        cancel: { channel in
            _ = shutdown(RotorFSTestServerChannel.descriptor(channel), SHUT_RDWR)
        },
        retain: { channel in
            Unmanaged<RotorFSTestServerChannel>.fromOpaque(channel!).retain().toOpaque()
        },
        release: { channel in
            Unmanaged<RotorFSTestServerChannel>.fromOpaque(channel!).release()
        },
        linkClass: { channel in UnsafePointer(RotorFSTestServerChannel.from(channel).link) },
        peerFingerprint: { channel, fingerprint in
            RotorFSTestServerChannel.from(channel).fingerprint.withUnsafeBufferPointer {
                fingerprint!.update(from: $0.baseAddress!, count: $0.count)
            }
            return 0
        },
        peerCertificate: { _, _, _ in ENOTSUP },
        arrivalInterface: { _, _ in ENOENT })
}

@main
private enum RotorFSServiceTests {
    private struct TestFailure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() throws {
        guard CommandLine.arguments.count == 2 else {
            fatalError(
                "usage: RotorFSServiceTests /path/to/hosted-session-mock")
        }
        let hostedMockURL = URL(fileURLWithPath: CommandLine.arguments[1])
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("rotorfs-service-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // A session's hello, requests and replies are sure to come, so the
        // share servers this process runs give each control phase the
        // guard in place of the product's ten seconds.
        RotorFSSetServerControlPhase(Double(testEventGuardSeconds))

        try verifyFIFOGateRelease(root: root)
        try verifyInventoryHookReleasesOnOpen(root: root)
        try verifyHostedHelper()
        try verifyHostedLinkAttachDeadline()
        try verifyHostsStopAtTheIdentity(root: root)
        try verifyControlClientRequirementAdmitsOnlyTheApp()
        try verifyCommandClientRequirementAdmitsOnlyTheCommand()
        try verifyCommandInterfaceCarriesOnlyItsVerbs()
        try verifyCommandServiceIsNotTheApp()
        try verifySelectedShareFolderGrant()
        try verifyShareFolderChooser()
        try verifyConnectionConfigurationIdentity()
        try verifyShareControlRequestLayout()
        try verifyHostedShareServerLines(root: root)
        try verifyHostedShareSessionLines(root: root)
        try verifyHostedShareWatch(root: root)
        try verifyHostedShareSessionOverTLS(root: root)
        try verifyHostedShareRuntimeChannels(root: root)
        try verifyAgentRetirementMonitor(root: root)
        try verifyServiceUpdateMarker(root: root)
        try verifyServiceStrayAgentMarker(root: root)
        try verifyRetirementCodeSigning(root: root)
        try verifyRetirementFileWatch(root: root)
        try verifyRetirementValidatedFiles(root: root)
        try verifyRetirementUninstall(root: root)
        try verifyRetirementUninstallProbe(root: root)
        try verifyRetirementUninstallWatch(root: root)

        let sharesURL = root.appendingPathComponent("shares.json")
        let connectionsURL = root.appendingPathComponent("connections.json")
        let identityURL = root.appendingPathComponent("identity.json")
        let peersURL = root.appendingPathComponent("peers.json")
        let checkURL = root.appendingPathComponent("check.json")
        let logURL = root.appendingPathComponent("commands.log")
        let controlLogURL = root.appendingPathComponent("control.log")
        let controlModeURL = root.appendingPathComponent("control-mode.txt")
        FileManager.default.createFile(atPath: logURL.path, contents: Data())
        FileManager.default.createFile(
            atPath: controlLogURL.path, contents: Data())
        setenv("ROTORFS_TEST_SERVICE_SHARES", sharesURL.path, 1)
        setenv("ROTORFS_TEST_SERVICE_CONNECTIONS", connectionsURL.path, 1)
        setenv("ROTORFS_TEST_SERVICE_IDENTITY", identityURL.path, 1)
        setenv("ROTORFS_TEST_SERVICE_PEERS", peersURL.path, 1)
        setenv("ROTORFS_TEST_SERVICE_CHECK", checkURL.path, 1)
        setenv("ROTORFS_TEST_SERVICE_LOG", logURL.path, 1)
        setenv("ROTORFS_TEST_SERVICE_CONTROL_LOG", controlLogURL.path, 1)
        setenv("ROTORFS_TEST_SERVICE_CONTROL_MODE", controlModeURL.path, 1)

        let finalEventPipe = Pipe()
        let finalEvent = Data("{\"event\":\"connection_stopped\"}".utf8)
        try finalEventPipe.fileHandleForWriting.write(contentsOf: finalEvent)
        try finalEventPipe.fileHandleForWriting.close()
        let finalEventCoordinator = RotorFSConnectionEventCoordinator(
            limit: 1_024)
        try check(
            finalEventCoordinator.consumeAvailableData(
                from: finalEventPipe.fileHandleForReading,
                observationClock: { 10 }),
            "connection event coordinator consumes final pipe bytes")
        finalEventCoordinator.finish(
            from: finalEventPipe.fileHandleForReading,
            observedAtNanoseconds: 11)
        try check(
            finalEventCoordinator.takeDocuments() == [
                RotorFSObservedDocument(
                    data: finalEvent, observedAtNanoseconds: 10),
            ],
            "termination drains a final event consumed before queued processing")

        // The coordinator's consume must never block while its lock is
        // held: a readable-with-no-data wakeup is "alive, nothing to
        // consume", data is consumed, and a closed writer is EOF.
        var consumeDescriptors = [Int32](repeating: -1, count: 2)
        try check(
            socketpair(AF_UNIX, SOCK_STREAM, 0, &consumeDescriptors) == 0,
            "create consume-semantics socket pair")
        let consumeReader = FileHandle(
            fileDescriptor: consumeDescriptors[0], closeOnDealloc: true)
        let consumeWriter = FileHandle(
            fileDescriptor: consumeDescriptors[1], closeOnDealloc: true)
        let consumeCoordinator = RotorFSConnectionEventCoordinator(
            limit: 1_024)
        try check(
            consumeCoordinator.consumeAvailableData(
                from: consumeReader, observationClock: { 20 }) &&
                consumeCoordinator.takeDocuments().isEmpty,
            "a spurious wakeup with no data was treated as end of stream")
        let consumeEvent = Data("{\"event\":\"share_ready\"}\n".utf8)
        try consumeWriter.write(contentsOf: consumeEvent)
        try check(
            consumeCoordinator.consumeAvailableData(
                from: consumeReader, observationClock: { 21 }) &&
                consumeCoordinator.takeDocuments().count == 1,
            "buffered event bytes were not consumed nonblockingly")
        try consumeWriter.close()
        try check(
            !consumeCoordinator.consumeAvailableData(
                from: consumeReader, observationClock: { 22 }),
            "a closed writer was not reported as end of stream")

        var lifecycleDescriptors = [Int32](repeating: -1, count: 2)
        try check(
            socketpair(AF_UNIX, SOCK_STREAM, 0, &lifecycleDescriptors) == 0,
            "create coordinator descriptor-lifecycle channel")
        weak var releasedCoordinator: RotorFSConnectionEventCoordinator?
        weak var releasedAcknowledgementHandle: FileHandle?
        do {
            var coordinator: RotorFSConnectionEventCoordinator? =
                RotorFSConnectionEventCoordinator(limit: 1_024)
            let acknowledgementHandle = FileHandle(
                fileDescriptor: lifecycleDescriptors[0],
                closeOnDealloc: true)
            releasedCoordinator = coordinator
            releasedAcknowledgementHandle = acknowledgementHandle
            coordinator?.configureTelemetryAcquisition(
                for: UUID(), acknowledgementHandle: acknowledgementHandle)
            coordinator?.setDocumentNotificationHandler { _ in }
            coordinator = nil
        }
        try check(
            releasedCoordinator == nil &&
                releasedAcknowledgementHandle == nil,
            "coordinator notification handler does not retain itself or its descriptor")
        var lifecycleByte: UInt8 = 0
        let lifecycleRead = withUnsafeMutableBytes(of: &lifecycleByte) {
            Darwin.read(lifecycleDescriptors[1], $0.baseAddress, 1)
        }
        try check(
            lifecycleRead == 0,
            "coordinator deallocation closes the acknowledgement descriptor")
        Darwin.close(lifecycleDescriptors[1])
        let buildIdentifier = "current-build"
        let handshake = RotorFSServiceHandshake(
            protocolVersion: rotorFSServiceProtocolVersion,
            buildIdentifier: buildIdentifier)
        let handshakeData = RotorFSServiceCoding.encode(handshake)
        let decodedHandshake = try RotorFSServiceCoding.decodeHandshake(
            handshakeData)
        try check(
            // The Agent's service is named below the shared App Group, not
            // after its launchd job.
            rotorFSAgentMachServiceName(teamIdentifier: "TEAMID1234") ==
                "TEAMID1234.com.dev7a.RotorFS.ipc.agent" &&
                rotorFSAgentLabel == "com.dev7a.RotorFS.agent" &&
                decodedHandshake == handshake &&
                RotorFSServiceCompatibility.accepts(
                    handshake,
                    expectedBuildIdentifier: buildIdentifier) &&
                // Another protocol version is another contract, even under
                // a matching build identifier.
                [rotorFSServiceProtocolVersion - 1,
                 rotorFSServiceProtocolVersion + 1].allSatisfy {
                    !RotorFSServiceCompatibility.accepts(
                        RotorFSServiceHandshake(
                            protocolVersion: $0,
                            buildIdentifier: buildIdentifier),
                        expectedBuildIdentifier: buildIdentifier)
                } &&
                !RotorFSServiceCompatibility.accepts(RotorFSServiceHandshake(
                    protocolVersion: rotorFSServiceProtocolVersion,
                    buildIdentifier: "older-build"),
                    expectedBuildIdentifier: buildIdentifier),
            "service handshake accepts only the current build")

        let legacyHandshake = Data(
            #"{"protocolVersion":5}"#.utf8)
        try check(
            (try? RotorFSServiceCoding.decodeHandshake(
                legacyHandshake)) == nil,
            "a handshake without an exact build identity is incompatible")
        try check(
            RotorFSServiceBuildIdentity.value(
                from: "  current-build\n") == buildIdentifier &&
                RotorFSServiceBuildIdentity.value(from: nil) ==
                    "development" &&
                RotorFSServiceBuildIdentity.value(from: "  ") ==
                    "development",
            "service build identity trims metadata and has a deterministic development fallback")

        var gatedOperationCount = 0
        let unnegotiatedGate = RotorFSServiceProtocolGate(
            buildIdentifier: buildIdentifier)
        try check(
            !unnegotiatedGate.perform { gatedOperationCount += 1 } &&
                gatedOperationCount == 0,
            "an unnegotiated client cannot invoke a service operation")
        let lateHandshake = unnegotiatedGate.negotiate(
            clientProtocolVersion: rotorFSServiceProtocolVersion)
        try check(
            lateHandshake.protocolVersion == rotorFSServiceProtocolVersion &&
                !unnegotiatedGate.perform { gatedOperationCount += 1 } &&
                gatedOperationCount == 0,
            "a pre-handshake operation permanently rejects its connection gate")
        let staleGate = RotorFSServiceProtocolGate(
            buildIdentifier: buildIdentifier)
        let staleHandshake = staleGate.negotiate(clientProtocolVersion: 5)
        try check(
            staleHandshake.protocolVersion == rotorFSServiceProtocolVersion &&
                !staleGate.perform { gatedOperationCount += 1 } &&
                staleGate.negotiate(
                    clientProtocolVersion: rotorFSServiceProtocolVersion
                ).protocolVersion == rotorFSServiceProtocolVersion &&
                !staleGate.perform { gatedOperationCount += 1 } &&
                gatedOperationCount == 0,
            "a stale client cannot invoke operations or retry into a current connection")
        let currentGate = RotorFSServiceProtocolGate(
            buildIdentifier: buildIdentifier)
        let currentHandshake = currentGate.negotiate(
            clientProtocolVersion: rotorFSServiceProtocolVersion)
        try check(
            currentHandshake.protocolVersion == rotorFSServiceProtocolVersion &&
                currentGate.perform { gatedOperationCount += 1 } &&
                gatedOperationCount == 1 &&
                !unnegotiatedGate.perform { gatedOperationCount += 1 } &&
                gatedOperationCount == 1,
            "a client on the current protocol can invoke operations only on its negotiated connection")

        // The Agent's process file is only typechecked, so the wiring it
        // carries is proved by text, read with its whitespace folded so a
        // reflow does not fail a pin.
        let agentMainSource = try flattenedSource("Agent/RotorFSAgentMain.swift")
        try check(
            agentMainSource.contains(
                "withExtendedLifetime(delegate) { application.run() }"),
            "the agent retains its weak XPC listener delegate across the run loop")
        // A replaced Agent retires through the same orderly stop launchd
        // asks for, after the supervisor's census closes it, and the stop
        // takes the App's update marker with it; a starting Agent clears
        // any marker an earlier one left before anything else can run. The
        // wiring is only typechecked, so it is proved by text.
        try check(
            agentMainSource.contains(
                "closeIfIdle: { [supervisor] ignoringOther in supervisor.closeForRetirementIfIdle( ignoringOther: ignoringOther) }") &&
                agentMainSource.contains(
                    "retire: { _ = Darwin.kill(getpid(), SIGTERM) }") &&
                agentMainSource.contains(
                    "supervisor.shutdown() if let updateMarkerURL { RotorFSServiceUpdateMarker.removeIfOwned( at: updateMarkerURL, by: getpid()) } exit(0)") &&
                agentMainSource.contains(
                    "supervisor.retirementInputsChanged = { [retirement] in retirement?.inputsChanged() }") &&
                agentMainSource.contains("NSWorkspace.didUnmountNotification") &&
                agentMainSource.contains("retirement?.start()"),
            "a replaced Agent retires through the SIGTERM path, and its marker lives and dies with it")
        let markerRemoval = agentMainSource.range(
            of: "if let updateMarkerURL { RotorFSServiceUpdateMarker.remove(at: updateMarkerURL) }")
        let applicationGroupCheck = agentMainSource.range(
            of: "throw RotorFSAgentStartupError.invalidIPCApplicationGroup }")
        let firstStartupWork = agentMainSource.range(
            of: "let application = NSApplication.shared")
        try check(
            markerRemoval != nil && applicationGroupCheck != nil &&
                firstStartupWork != nil &&
                applicationGroupCheck!.upperBound < markerRemoval!.lowerBound &&
                markerRemoval!.upperBound < firstStartupWork!.lowerBound,
            "a starting Agent removes the update marker first, whoever's it is")
        try check(
            try flattenedSource("Agent/RotorFSAgentRetirement.swift").contains(
                "retiring so launchd relaunches the installed build"),
            "retirement says why in the log")
        // Only the Agent can ask macOS about its own notifications, so
        // every status reply carries the answer the App's Settings footer
        // reads. Without this line the field is nil forever and the footer
        // never appears.
        let statusVerb = sourceSlice(
            agentMainSource, from: "func status(reply:",
            through: "func performance(historySeconds:")
        let reloadVerb = sourceSlice(
            agentMainSource, from: "func reload(reply:",
            through: "func reloadShare(")
        try check(
            statusVerb.contains("carryingNotificationState(supervisor.status())") &&
                reloadVerb.contains("carryingNotificationState(supervisor.reload())") &&
                agentMainSource.contains(
                    "status.notificationAuthorization = notificationPublisher.notificationAuthorization"),
            "the status and reload verbs both carry the Agent's notification authorization to the App")
        // Nothing asks macOS at launch: the App's Settings switch
        // and This Mac's offer ask, through this verb, and the alert
        // answers when the user does. The answer the user has just given
        // has to be in the cache before the reply is sent, or the reply
        // carries the previous one and the App's offer stands for another
        // poll over a permission that now exists.
        let authorizationVerb = sourceSlice(
            agentMainSource,
            from: "func requestTrustNotificationAuthorization(",
            through: "func readiness(reply:")
        let publisherSource = try flattenedSource(
            "Agent/RotorFSTrustNotificationPublisher.swift")
        let publisherRequest = sourceSlice(
            publisherSource, from: "func requestAuthorization(",
            through: "func publish(")
        try check(
            authorizationVerb.contains("Self.carryingNotificationState(") &&
                publisherRequest.contains(
                    "center.getNotificationSettings { settings in authorizationCache.record(settings.authorizationStatus) completion(result) }") &&
                !publisherRequest.contains("completion(RotorFSTrustNotificationResult("),
            "the answer the user just gave is in the cache before the reply is sent, so the reply the App applies carries it")
        // A banner announces a question, so it leaves when the question
        // does. Notification Center keeps a delivered banner until it is
        // taken back, and the identifier it was posted under is the
        // trust's own, so both lists are cleared by that identifier.
        let publisherRemoval = sourceSlice(
            publisherSource, from: "func removeTrustRequestNotification(",
            through: "func publish(")
        try check(
            publisherRemoval.contains(
                "center.removeDeliveredNotifications(withIdentifiers: [identifier])") &&
                publisherRemoval.contains(
                    "center.removePendingNotificationRequests(") &&
                agentMainSource.contains(
                    "supervisor.trustRequestEndedHandler = { [notificationPublisher] trustID in notificationPublisher.removeTrustRequestNotification( trustID: trustID) }"),
            "a trust request that ended leaves its banner standing in Notification Center")
        // The ending is written down before the removal runs, because a
        // publication still between its proof and the center accepting it
        // is the one thing that removal cannot reach: it reads the record
        // when its own `add` lands and takes the delivered banner back
        // there. Neither half can be driven without a notification center,
        // which a test outside a bundle cannot have, so the order is
        // proved by text and the record's own rules by the checks below.
        try check(
            publisherRemoval.contains(
                "let identifier = trustID.uuidString.lowercased() announcedTrustRequests.recordEnded(identifier: identifier) removeTrustRequestNotification("),
            "an ending is written down before the removal that cannot reach a publication in flight")
        let publisherTrustPublication = sourceSlice(
            publisherSource, from: "func publish( peer: RotorFSTrustedPeer,",
            through: "/// The banner for a request that has ended")
        try check(
            publisherTrustPublication.contains(
                "announcedTrustRequests.recordPublicationBegan( identifier: descriptor.identifier, now: publicationBegan)") &&
                publisherTrustPublication.contains(
                    "if result.success, !result.suppressed, let self, self.announcedTrustRequests.bannerBelongsToEndedRequest( identifier: descriptor.identifier, publicationBegan: publicationBegan) { self.removeTrustRequestNotification(") &&
                !publisherTrustPublication.contains(
                    "operation: \"trust\", completion: completion)"),
            "a trust banner the center accepted for a request that ended in the meantime is taken back when the publication lands")
        // The moment a publication speaks for is its caller's, taken
        // before the request is proved rather than after: an ending that
        // lands while the peer file is being read is one the banner about
        // to be posted cannot know about, and a moment taken after the
        // proof would read that ending as the older of the two and leave
        // the banner standing. Both callers stamp it the same way.
        try check(
            agentMainSource.contains(
                "let publicationBegan = DispatchTime.now().uptimeNanoseconds let subject: ( peer: RotorFSTrustedPeer, localFingerprint: String?) do { subject = try supervisor .validatedPendingTrustRequestForNotification(") &&
                agentMainSource.contains(
                    "let publicationBegan = DispatchTime.now().uptimeNanoseconds do { let subject = try supervisor .validatedPendingTrustRequestForNotification(") &&
                agentMainSource.components(
                    separatedBy: "localFingerprint: subject.localFingerprint, publicationBegan: publicationBegan").count == 3,
            "a trust publication is stamped before the request is proved, at both callers")
        let trustOnlyVerb = sourceSlice(
            agentMainSource, from: "func trustPeer(",
            through: "func trustAndConnect(")
        try check(
            trustOnlyVerb.contains("let cancellation = self.cancellation") &&
                trustOnlyVerb.contains("perform(reply: reply)") &&
                trustOnlyVerb.contains(
                    "DispatchQueue.global(qos: .userInitiated).async {") &&
                trustOnlyVerb.contains(
                    ".decode(RotorFSTrustLinkExpectation.self, from: expectation)") &&
                trustOnlyVerb.contains(
                    "code: \"invalid_configuration\", step: \"peer_trust\",") &&
                trustOnlyVerb.contains("RotorFSAgentDataReply(reply)") &&
                trustOnlyVerb.contains("supervisor.trustPeer(") &&
                trustOnlyVerb.contains(
                    "discoveryID: discoveryID, expectation: linkExpectation,") &&
                trustOnlyVerb.contains("cancellation: cancellation"),
            "the trust-only XPC verb takes the protocol gate, the sheet's expectation, and the client's cancellation like the other long verbs")
        // What the sheet showed is the request's, so it is carried the
        // whole way down; the supervisor's half is driven below, and the
        // runtime provider, which needs the live store, hands it to the
        // product verb.
        let runtimeTrustOnly = sourceSlice(
            try flattenedSource("Agent/RotorFSAgentInventoryRuntime.swift"),
            from: "func trustPeer(", through: "func trustAndConnect(")
        try check(
            runtimeTrustOnly.contains(
                "discoveryID: UUID, expectation: RotorFSTrustLinkExpectation,") &&
                runtimeTrustOnly.contains(
                    "trustPeer(discoveryID: discoveryID, expectation: expectation)"),
            "the trust verb drops what its request expected between the Agent and the product")
        let longVerbs = sourceSlice(
            try flattenedSource("Service/RotorFSServiceProtocol.swift"),
            from: "// Long verbs:", through: "func revokePeerTrust(")
        try check(
            longVerbs.contains(
                "func trustPeer( discoveryID: UUID, expectation: Data, reply: @escaping (Data) -> Void)") &&
                longVerbs.contains("func trustAndConnect("),
            "the trust-only verb is declared among the long XPC verbs")

        let historyHorizon =
            rotorFSPerformanceHistorySeconds * 1_000_000_000
        let boundarySource = UUID()
        let boundarySession = UUID()
        let boundaryCompletedAt: UInt64 = 1_000
        let boundaryBaseline = RotorFSServicePerformanceCounter(
            sourceID: boundarySource, sessionID: boundarySession,
            kind: .connection, readBytes: 1_000, writtenBytes: 2_000,
            completedAtNanoseconds: boundaryCompletedAt, isFinal: false)
        let boundaryFinal = RotorFSServicePerformanceCounter(
            sourceID: boundarySource, sessionID: boundarySession,
            kind: .connection, readBytes: 1_050, writtenBytes: 2_075,
            completedAtNanoseconds: boundaryCompletedAt, isFinal: true)
        var boundaryCounters =
            RotorFSShareSupervisor.PendingPerformanceCounters()
        boundaryCounters.record(boundaryBaseline)
        boundaryCounters.record(boundaryFinal)
        try check(
            boundaryCounters.prepareForSnapshot(
                at: boundaryCompletedAt + historyHorizon) == nil &&
                boundaryCounters.counters == [
                    boundaryBaseline, boundaryFinal,
                ],
            "a connection baseline and final remain ordered at the closed history boundary")
        try check(
            boundaryCounters.prepareForSnapshot(
                at: boundaryCompletedAt + historyHorizon + 1) == nil &&
                boundaryCounters.counters.isEmpty,
            "connection checkpoints expire one nanosecond beyond the history boundary")

        var admission = RotorFSShareSupervisor.PendingPerformanceCounters()
        for _ in 0..<256 {
            admission.record(RotorFSServicePerformanceCounter(
                sourceID: UUID(), sessionID: UUID(), kind: .connection,
                readBytes: 1, writtenBytes: 2,
                completedAtNanoseconds: 1, isFinal: true))
        }
        let currentAfterExpiredQueue = RotorFSServicePerformanceCounter(
            sourceID: UUID(), sessionID: UUID(), kind: .connection,
            readBytes: 3, writtenBytes: 4,
            completedAtNanoseconds: historyHorizon + 2,
            isFinal: true)
        admission.record(currentAfterExpiredQueue)
        try check(
            admission.prepareForSnapshot(at: historyHorizon + 2) == nil &&
                admission.counters == [currentAfterExpiredQueue],
            "capture admission prunes 256 expired finals before applying its limit")

        var checkpoints = RotorFSShareSupervisor.PendingPerformanceCounters()
        let checkpointSource = UUID()
        let checkpointSession = UUID()
        let oldCheckpoint = RotorFSServicePerformanceCounter(
            sourceID: checkpointSource, sessionID: checkpointSession,
            kind: .share, readBytes: 100, writtenBytes: 200,
            completedAtNanoseconds: 1, isFinal: true)
        let recentCheckpoint = RotorFSServicePerformanceCounter(
            sourceID: checkpointSource, sessionID: checkpointSession,
            kind: .share, readBytes: 200, writtenBytes: 350,
            completedAtNanoseconds: historyHorizon - 1,
            isFinal: true)
        checkpoints.record(oldCheckpoint)
        checkpoints.record(recentCheckpoint)
        checkpoints.record(RotorFSServicePerformanceCounter(
            sourceID: checkpointSource, sessionID: checkpointSession,
            kind: .share, readBytes: 200, writtenBytes: 350,
            completedAtNanoseconds: historyHorizon,
            isFinal: true))
        try check(
            checkpoints.prepareForSnapshot(at: historyHorizon + 1) == nil &&
                checkpoints.counters == [oldCheckpoint, recentCheckpoint],
            "changed share checkpoints retain a stale baseline while byte-identical cleanup recapture deduplicates")

        var identicalEpochBaselines =
            RotorFSShareSupervisor.PendingPerformanceCounters()
        let firstEpochBaseline = RotorFSServicePerformanceCounter(
            sourceID: checkpointSource, sessionID: checkpointSession,
            kind: .share, readBytes: 200, writtenBytes: 350,
            completedAtNanoseconds: 10, isFinal: false)
        let nextEpochBaseline = RotorFSServicePerformanceCounter(
            sourceID: checkpointSource, sessionID: checkpointSession,
            kind: .share, readBytes: 200, writtenBytes: 350,
            completedAtNanoseconds: 20, isFinal: false)
        identicalEpochBaselines.record(firstEpochBaseline)
        identicalEpochBaselines.record(nextEpochBaseline)
        try check(
            identicalEpochBaselines.counters == [
                firstEpochBaseline, nextEpochBaseline,
            ],
            "byte-identical epoch baselines retain their distinct start times")

        var postHorizon =
            RotorFSShareSupervisor.PendingPerformanceCounters()
        let postHorizonOld = RotorFSServicePerformanceCounter(
            sourceID: checkpointSource, sessionID: checkpointSession,
            kind: .share, readBytes: 500, writtenBytes: 700,
            completedAtNanoseconds: 1, isFinal: true)
        let postHorizonChanged = RotorFSServicePerformanceCounter(
            sourceID: checkpointSource, sessionID: checkpointSession,
            kind: .share, readBytes: 560, writtenBytes: 780,
            completedAtNanoseconds: historyHorizon * 2 + 1,
            isFinal: true)
        postHorizon.record(postHorizonOld)
        postHorizon.record(postHorizonChanged)
        try check(
            postHorizon.prepareForSnapshot(
                at: historyHorizon * 2 + 1) == nil &&
                postHorizon.counters == [
                    postHorizonOld, postHorizonChanged,
                ],
            "post-horizon changed share traffic keeps the baseline needed for its recent delta")

        var boundedCheckpoints =
            RotorFSShareSupervisor.PendingPerformanceCounters()
        let boundedSource = UUID()
        let boundedSession = UUID()
        for second in 1...1_000 {
            boundedCheckpoints.record(RotorFSServicePerformanceCounter(
                sourceID: boundedSource, sessionID: boundedSession,
                kind: .share,
                readBytes: UInt64(second),
                writtenBytes: UInt64(second * 2),
                completedAtNanoseconds:
                    UInt64(second) * 1_000_000_000,
                isFinal: true))
        }
        try check(
            boundedCheckpoints.prepareForSnapshot(
                at: 1_000_000_000_000) == nil &&
                boundedCheckpoints.count == 62,
            "long-lived share checkpoints retain one stale baseline plus the closed 60-second window")

        var captureFailureAtBoundary =
            RotorFSShareSupervisor.PendingPerformanceCounters()
        captureFailureAtBoundary.markCaptureFailure(at: boundaryCompletedAt)
        try check(
            captureFailureAtBoundary.prepareForSnapshot(
                at: boundaryCompletedAt + historyHorizon) == .captureFailed,
            "a capture failure remains visible at the history boundary")
        var captureFailureBeyondBoundary =
            RotorFSShareSupervisor.PendingPerformanceCounters()
        captureFailureBeyondBoundary.markCaptureFailure(
            at: boundaryCompletedAt)
        try check(
            captureFailureBeyondBoundary.prepareForSnapshot(
                at: boundaryCompletedAt + historyHorizon + 1) == nil,
            "a capture failure expires one nanosecond beyond the history boundary")

        var overflowAtBoundary =
            RotorFSShareSupervisor.PendingPerformanceCounters()
        var overflowBeyondBoundary =
            RotorFSShareSupervisor.PendingPerformanceCounters()
        for _ in 0..<257 {
            let overflowCounter = RotorFSServicePerformanceCounter(
                sourceID: UUID(), sessionID: UUID(), kind: .connection,
                readBytes: 1, writtenBytes: 1,
                completedAtNanoseconds: boundaryCompletedAt, isFinal: true)
            overflowAtBoundary.record(overflowCounter)
            overflowBeyondBoundary.record(overflowCounter)
        }
        try check(
            overflowAtBoundary.prepareForSnapshot(
                at: boundaryCompletedAt + historyHorizon) == .overflowed,
            "an overflow remains visible at the history boundary")
        try check(
            overflowBeyondBoundary.prepareForSnapshot(
                at: boundaryCompletedAt + historyHorizon + 1) == nil &&
                overflowBeyondBoundary.counters.isEmpty,
            "an overflow expires one nanosecond beyond the history boundary")

        var oldLosses = RotorFSShareSupervisor.PendingPerformanceCounters()
        oldLosses.markCaptureFailure(at: 1)
        for _ in 0..<257 {
            oldLosses.record(RotorFSServicePerformanceCounter(
                sourceID: UUID(), sessionID: UUID(), kind: .connection,
                readBytes: 1, writtenBytes: 1,
                completedAtNanoseconds: 1, isFinal: true))
        }
        let freshAfterOldLosses = RotorFSServicePerformanceCounter(
            sourceID: UUID(), sessionID: UUID(), kind: .connection,
            readBytes: 70, writtenBytes: 80,
            completedAtNanoseconds: historyHorizon + 2,
            isFinal: true)
        oldLosses.record(freshAfterOldLosses)
        try check(
            oldLosses.prepareForSnapshot(at: historyHorizon + 2) == nil &&
                oldLosses.counters == [freshAfterOldLosses],
            "expired capture-failure and overflow markers preserve a fresh final")

        var refreshedLoss =
            RotorFSShareSupervisor.PendingPerformanceCounters()
        refreshedLoss.markCaptureFailure(at: 1)
        refreshedLoss.markCaptureFailure(at: historyHorizon - 1)
        try check(
            refreshedLoss.prepareForSnapshot(at: historyHorizon + 1) ==
                .captureFailed,
            "a newer loss event refreshes the marker's expiry")

        var coexistingLosses =
            RotorFSShareSupervisor.PendingPerformanceCounters()
        coexistingLosses.markCaptureFailure(at: 50)
        for _ in 0..<257 {
            coexistingLosses.record(RotorFSServicePerformanceCounter(
                sourceID: UUID(), sessionID: UUID(), kind: .connection,
                readBytes: 1, writtenBytes: 1,
                completedAtNanoseconds: 50, isFinal: true))
        }
        let healthyAfterLoss = RotorFSServicePerformanceCounter(
            sourceID: UUID(), sessionID: UUID(), kind: .connection,
            readBytes: 5, writtenBytes: 6,
            completedAtNanoseconds: 51, isFinal: true)
        try check(
            coexistingLosses.prepareForSnapshot(at: 50) ==
                .captureFailed,
            "coexisting capture failure and overflow report one unavailable batch")
        coexistingLosses.record(healthyAfterLoss)
        try check(
            coexistingLosses.prepareForSnapshot(at: 51) == nil &&
                coexistingLosses.counters == [healthyAfterLoss],
            "reported loss markers cannot clear a later healthy final")

        var futurePending =
            RotorFSShareSupervisor.PendingPerformanceCounters()
        futurePending.record(RotorFSServicePerformanceCounter(
            sourceID: UUID(), sessionID: UUID(), kind: .connection,
            readBytes: 90, writtenBytes: 100,
            completedAtNanoseconds: historyHorizon + 2,
            isFinal: true))
        try check(
            futurePending.prepareForSnapshot(at: historyHorizon + 1) ==
                .invalidTimestamp &&
                futurePending.prepareForSnapshot(at: historyHorizon + 2) == nil &&
                futurePending.counters.isEmpty,
            "a future queued completion is rejected and cannot later become current")

        let sharedID = UUID()
        let firstTrustID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000001")!
        let secondTrustID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000002")!
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_ID", sharedID.uuidString, 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_TRUST_ID",
            firstTrustID.uuidString, 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_REMOTE_SHARE_ID",
            sharedID.uuidString, 1)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_PEER", "Studio", 1)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_SHARE", "Studio Files", 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_MOUNT_PATH",
            "/Volumes/Remote Studio", 1)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_ACCESS", "read_write", 1)
        let queuedConnectionID = UUID()
        let queuedSessionID = UUID(
            uuidString: "fedcba98-7654-3210-fedc-ba9876543210")!
        let queuedTelemetryURL = root.appendingPathComponent(
            "queued-connection-telemetry")
        try telemetryPage(
            sessionID: queuedSessionID, read: 111, written: 222
        ).write(to: queuedTelemetryURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: queuedTelemetryURL.path)
        var channelDescriptors = [Int32](repeating: -1, count: 2)
        try check(
            socketpair(AF_UNIX, SOCK_STREAM, 0, &channelDescriptors) == 0,
            "create deterministic telemetry acquisition channel")
        let agentChannel = FileHandle(
            fileDescriptor: channelDescriptors[0], closeOnDealloc: true)
        let sessionChannel = FileHandle(
            fileDescriptor: channelDescriptors[1], closeOnDealloc: true)
        let queuedEventCoordinator = RotorFSConnectionEventCoordinator(
            limit: 65_536)
        queuedEventCoordinator.configureTelemetryAcquisition(
            for: queuedConnectionID, acknowledgementHandle: agentChannel)
        let queuedReady = Data("""
            {"cachedAccess":"read_write","cachedPeerName":"Studio","cachedShareName":"Queued Files","connectionID":"\(queuedConnectionID.uuidString)","event":"connection_ready","mountDirectoryCreatedForSession":true,"mountDirectoryDevice":1,"mountDirectoryInode":2,"mountPath":"/Volumes/Queued","mounted":true,"peerTrustID":"\(queuedConnectionID.uuidString)","remoteShareID":"\(queuedConnectionID.uuidString)","runtimeTransport":"rdma","telemetryPath":"\(queuedTelemetryURL.path)","trustState":"active"}
            """.utf8)
        let queuedStopped = Data("""
            {"cachedAccess":"read_write","cachedPeerName":"Studio","cachedShareName":"Queued Files","connectionID":"\(queuedConnectionID.uuidString)","event":"connection_stopped","mountDirectoryCreatedForSession":true,"mountDirectoryDevice":1,"mountDirectoryInode":2,"mountPath":"/Volumes/Queued","mounted":false,"peerTrustID":"\(queuedConnectionID.uuidString)","remoteShareID":"\(queuedConnectionID.uuidString)","runtimeTransport":null,"stopReason":"administrative","telemetryPath":"\(queuedTelemetryURL.path)","trustState":"active"}
            """.utf8)
        try sessionChannel.write(contentsOf: queuedReady + queuedStopped)
        try check(
            queuedEventCoordinator.consumeAvailableData(
                from: agentChannel, observationClock: { 20 }),
            "ingest queued ready and stopped events before serial-queue handoff")
        let delayedHandoffNotification = DispatchSemaphore(value: 0)
        try check(
            delayedHandoffNotification.wait(timeout: .now()) == .timedOut,
            "semantic connection routing remains inactive before handoff")
        try check(
            try sessionChannel.read(upToCount: 1) == Data([
                RotorFSConnectionTelemetryAcquisitionWire.acknowledged,
            ]),
            "Agent acknowledges telemetry mapping before delayed semantic handoff")
        try FileManager.default.removeItem(at: queuedTelemetryURL)
        queuedEventCoordinator.setDocumentNotificationHandler { _ in
            delayedHandoffNotification.signal()
        }
        try check(
            delayedHandoffNotification.wait(timeout: .now()) == .success,
            "serial-queue handoff activates routing for already-ingested events")
        let queuedDocuments = queuedEventCoordinator.takeDocuments()
        let queuedSource = queuedEventCoordinator.takePerformanceSource()
        let queuedCounter = RotorFSPerformanceCounterReader.Counter(
            sessionID: queuedSessionID,
            readBytes: 111, writtenBytes: 222)
        try check(
            queuedDocuments == [
                RotorFSObservedDocument(
                    data: queuedReady, observedAtNanoseconds: 20,
                    performanceCounter: queuedCounter),
                RotorFSObservedDocument(
                    data: queuedStopped, observedAtNanoseconds: 20,
                    performanceCounter: queuedCounter),
            ] &&
                queuedSource?.read() == queuedCounter,
            "Agent-held mapping retains shortest-session counters after the pathname is removed")
        try sessionChannel.close()
        try agentChannel.close()

        let queuedShareID = UUID()
        let queuedShareSessionID = UUID()
        let queuedShareTelemetryURL = root.appendingPathComponent(
            "queued-share-telemetry")
        try telemetryPage(
            sessionID: queuedShareSessionID, read: 1_100, written: 2_200
        ).write(to: queuedShareTelemetryURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: queuedShareTelemetryURL.path)
        let queuedShareCoordinator = RotorFSConnectionEventCoordinator(
            limit: 65_536)
        queuedShareCoordinator.configureShareTelemetry(
            for: queuedShareID, path: queuedShareTelemetryURL.path)
        let queuedSharePipe = Pipe()
        let queuedShareReady = Data("""
            {"event":"share_ready","shareID":"\(queuedShareID.uuidString)"}
            """.utf8)
        let queuedShareConnected = Data("""
            {"access":"read_write","clientFingerprint":"\(String(repeating: "a", count: 64))","event":"session_connected","runtimeTransport":"rdma","shareID":"\(queuedShareID.uuidString)","trustID":"\(queuedShareID.uuidString)","telemetryObservedAtNanoseconds":30,"telemetryReadBytes":1000,"telemetrySessionID":"\(queuedShareSessionID.uuidString)","telemetryWrittenBytes":2000}
            """.utf8)
        let queuedShareDisconnected = Data("""
            {"access":"read_write","clientFingerprint":"\(String(repeating: "a", count: 64))","event":"session_disconnected","runtimeTransport":"rdma","shareID":"\(queuedShareID.uuidString)","trustID":"\(queuedShareID.uuidString)","telemetryObservedAtNanoseconds":40,"telemetryReadBytes":1100,"telemetrySessionID":"\(queuedShareSessionID.uuidString)","telemetryWrittenBytes":2200}
            """.utf8)
        try queuedSharePipe.fileHandleForWriting.write(
            contentsOf: queuedShareReady + queuedShareConnected +
                queuedShareDisconnected)
        try check(
            queuedShareCoordinator.consumeAvailableData(
                from: queuedSharePipe.fileHandleForReading,
                observationClock: { 50 }),
            "ingest coalesced share boundaries after the short transfer")
        let queuedShareDocuments = queuedShareCoordinator.takeDocuments()
        let queuedSharePage = try queuedShareCoordinator
            .performanceSourceReference()?.read()
        let queuedShareBaseline = RotorFSPerformanceCounterReader.Counter(
            sessionID: queuedShareSessionID,
            readBytes: 1_000, writtenBytes: 2_000)
        let queuedShareFinal = RotorFSPerformanceCounterReader.Counter(
            sessionID: queuedShareSessionID,
            readBytes: 1_100, writtenBytes: 2_200)
        try check(
            queuedShareDocuments == [
                RotorFSObservedDocument(
                    data: queuedShareReady,
                    observedAtNanoseconds: 50),
                RotorFSObservedDocument(
                    data: queuedShareConnected,
                    observedAtNanoseconds: 30,
                    performanceCounter: queuedShareBaseline),
                RotorFSObservedDocument(
                    data: queuedShareDisconnected,
                    observedAtNanoseconds: 40,
                    performanceCounter: queuedShareFinal),
            ] &&
                queuedSharePage == queuedShareFinal &&
                queuedShareFinal.readBytes -
                    queuedShareBaseline.readBytes == 100 &&
                queuedShareFinal.writtenBytes -
                    queuedShareBaseline.writtenBytes == 200,
            "coalesced boundary snapshots preserve producer timing and the exact short-transfer delta")
        try queuedSharePipe.fileHandleForWriting.close()
        try queuedSharePipe.fileHandleForReading.close()

        let invalidShareTimestampCoordinator =
            RotorFSConnectionEventCoordinator(limit: 65_536)
        invalidShareTimestampCoordinator.configureShareTelemetry(
            for: queuedShareID, path: queuedShareTelemetryURL.path)
        let invalidShareTimestampPipe = Pipe()
        let missingShareTimestamp = Data("""
            {"access":"read_write","clientFingerprint":"\(String(repeating: "a", count: 64))","event":"session_connected","runtimeTransport":"rdma","shareID":"\(queuedShareID.uuidString)","trustID":"\(queuedShareID.uuidString)","telemetryReadBytes":1000,"telemetrySessionID":"\(queuedShareSessionID.uuidString)","telemetryWrittenBytes":2000}
            """.utf8)
        let malformedShareTimestamp = Data("""
            {"access":"read_write","clientFingerprint":"\(String(repeating: "a", count: 64))","event":"session_connected","runtimeTransport":"rdma","shareID":"\(queuedShareID.uuidString)","trustID":"\(queuedShareID.uuidString)","telemetryObservedAtNanoseconds":"invalid","telemetryReadBytes":1000,"telemetrySessionID":"\(queuedShareSessionID.uuidString)","telemetryWrittenBytes":2000}
            """.utf8)
        let futureShareTimestamp = Data("""
            {"access":"read_write","clientFingerprint":"\(String(repeating: "a", count: 64))","event":"session_connected","runtimeTransport":"rdma","shareID":"\(queuedShareID.uuidString)","trustID":"\(queuedShareID.uuidString)","telemetryObservedAtNanoseconds":51,"telemetryReadBytes":1000,"telemetrySessionID":"\(queuedShareSessionID.uuidString)","telemetryWrittenBytes":2000}
            """.utf8)
        try invalidShareTimestampPipe.fileHandleForWriting.write(
            contentsOf: missingShareTimestamp + malformedShareTimestamp +
                futureShareTimestamp)
        try check(
            invalidShareTimestampCoordinator.consumeAvailableData(
                from: invalidShareTimestampPipe.fileHandleForReading,
                observationClock: { 50 }),
            "ingest invalid share checkpoint timestamps")
        let invalidShareTimestampDocuments =
            invalidShareTimestampCoordinator.takeDocuments()
        try check(
            invalidShareTimestampDocuments.count == 3 &&
                invalidShareTimestampDocuments.allSatisfy {
                    $0.observedAtNanoseconds == 50 &&
                        $0.performanceCounter == nil
                },
            "missing, malformed, and future producer timestamps reject their telemetry checkpoints")
        try invalidShareTimestampPipe.fileHandleForWriting.close()
        try invalidShareTimestampPipe.fileHandleForReading.close()

        var rejectedChannelDescriptors = [Int32](repeating: -1, count: 2)
        try check(
            socketpair(
                AF_UNIX, SOCK_STREAM, 0,
                &rejectedChannelDescriptors) == 0,
            "create rejected telemetry acquisition channel")
        let rejectedAgentChannel = FileHandle(
            fileDescriptor: rejectedChannelDescriptors[0],
            closeOnDealloc: true)
        let rejectedSessionChannel = FileHandle(
            fileDescriptor: rejectedChannelDescriptors[1],
            closeOnDealloc: true)
        let rejectedEventCoordinator = RotorFSConnectionEventCoordinator(
            limit: 65_536)
        rejectedEventCoordinator.configureTelemetryAcquisition(
            for: queuedConnectionID,
            acknowledgementHandle: rejectedAgentChannel)
        let unavailableReady = Data("""
            {"cachedAccess":"read_write","cachedPeerName":"Studio","cachedShareName":"Queued Files","connectionID":"\(queuedConnectionID.uuidString)","event":"connection_ready","mountDirectoryCreatedForSession":true,"mountDirectoryDevice":1,"mountDirectoryInode":2,"mountPath":"/Volumes/Queued","mounted":true,"peerTrustID":"\(queuedConnectionID.uuidString)","remoteShareID":"\(queuedConnectionID.uuidString)","runtimeTransport":"rdma","telemetryPath":"\(root.appendingPathComponent("missing-telemetry").path)","trustState":"active"}
            """.utf8)
        try rejectedSessionChannel.write(contentsOf: unavailableReady)
        try check(
            rejectedEventCoordinator.consumeAvailableData(
                from: rejectedAgentChannel,
                observationClock: { 30 }),
            "telemetry mapping failure does not close the data plane")
        try check(
            try rejectedSessionChannel.read(upToCount: 1) == Data([
                RotorFSConnectionTelemetryAcquisitionWire.rejected,
            ]),
            "Agent rejects unavailable telemetry without interrupting the connection")
        try rejectedSessionChannel.close()
        try rejectedAgentChannel.close()

        let failedAcknowledgementTelemetryURL = root.appendingPathComponent(
            "failed-acknowledgement-telemetry")
        try telemetryPage(
            sessionID: queuedSessionID, read: 333, written: 444
        ).write(to: failedAcknowledgementTelemetryURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: failedAcknowledgementTelemetryURL.path)
        var failedAcknowledgementDescriptors = [Int32](repeating: -1, count: 2)
        try check(
            socketpair(
                AF_UNIX, SOCK_STREAM, 0,
                &failedAcknowledgementDescriptors) == 0,
            "create peer-close acknowledgement channel")
        var noSIGPIPE: Int32 = 1
        try check(
            setsockopt(
                failedAcknowledgementDescriptors[0],
                SOL_SOCKET, SO_NOSIGPIPE,
                &noSIGPIPE,
                socklen_t(MemoryLayout.size(ofValue: noSIGPIPE))) == 0,
            "protect acknowledgement writes from SIGPIPE")
        let failedAcknowledgementHandle = FileHandle(
            fileDescriptor: failedAcknowledgementDescriptors[0],
            closeOnDealloc: true)
        try check(Darwin.close(failedAcknowledgementDescriptors[1]) == 0,
                  "close acknowledgement peer before Agent response")
        let failedAcknowledgementPipe = Pipe()
        let failedAcknowledgementCoordinator =
            RotorFSConnectionEventCoordinator(limit: 65_536)
        failedAcknowledgementCoordinator.configureTelemetryAcquisition(
            for: queuedConnectionID,
            acknowledgementHandle: failedAcknowledgementHandle)
        let failedAcknowledgementReady = Data("""
            {"cachedAccess":"read_write","cachedPeerName":"Studio","cachedShareName":"Queued Files","connectionID":"\(queuedConnectionID.uuidString)","event":"connection_ready","mountDirectoryCreatedForSession":true,"mountDirectoryDevice":1,"mountDirectoryInode":2,"mountPath":"/Volumes/Queued","mounted":true,"peerTrustID":"\(queuedConnectionID.uuidString)","remoteShareID":"\(queuedConnectionID.uuidString)","runtimeTransport":"rdma","telemetryPath":"\(failedAcknowledgementTelemetryURL.path)","trustState":"active"}
            """.utf8)
        try failedAcknowledgementPipe.fileHandleForWriting.write(
            contentsOf: failedAcknowledgementReady)
        try check(
            !failedAcknowledgementCoordinator.consumeAvailableData(
                from: failedAcknowledgementPipe.fileHandleForReading,
                observationClock: { 40 }),
            "peer-close acknowledgement failure is catchable and closes event processing")
        let failedAcknowledgementSource =
            failedAcknowledgementCoordinator.takePerformanceSource()
        try failedAcknowledgementPipe.fileHandleForWriting.close()
        try failedAcknowledgementPipe.fileHandleForReading.close()
        try FileManager.default.removeItem(
            at: failedAcknowledgementTelemetryURL)
        try check(
            failedAcknowledgementSource?.read() ==
                RotorFSPerformanceCounterReader.Counter(
                    sessionID: queuedSessionID,
                    readBytes: 333, writtenBytes: 444),
            "peer-close write failure preserves acquired counters for orderly cleanup")
        try failedAcknowledgementHandle.close()

        let controlRequestID = UUID()
        let controlShareID = UUID()
        let controlTrustID = UUID()
        let controlFingerprint = String(repeating: "c", count: 64)
        let matchingControlResult = RotorFSShareRuntimeEvent(
            event: "control_result", shareID: controlShareID,
            trustID: controlTrustID,
            clientFingerprint: controlFingerprint, access: .readWrite,
            runtimeTransport: "rdma",
            telemetryObservedAtNanoseconds: nil, telemetrySessionID: nil,
            telemetryReadBytes: nil, telemetryWrittenBytes: nil,
            requestID: controlRequestID,
            command: 1, success: true, code: "resolved_first",
            message: "The share server resolved the request.")
        let mismatchedControlResult = RotorFSShareRuntimeEvent(
            event: "control_result", shareID: UUID(),
            trustID: controlTrustID,
            clientFingerprint: controlFingerprint, access: .readWrite,
            runtimeTransport: "rdma",
            telemetryObservedAtNanoseconds: nil, telemetrySessionID: nil,
            telemetryReadBytes: nil, telemetryWrittenBytes: nil,
            requestID: controlRequestID,
            command: 1, success: true, code: nil, message: nil)
        let invalidControlResult = RotorFSShareRuntimeEvent(
            event: "control_result", shareID: controlShareID,
            trustID: controlTrustID,
            clientFingerprint: controlFingerprint, access: nil,
            runtimeTransport: "plaintext",
            telemetryObservedAtNanoseconds: nil, telemetrySessionID: nil,
            telemetryReadBytes: nil, telemetryWrittenBytes: nil,
            requestID: controlRequestID,
            command: 1, success: true, code: nil, message: nil)

        let cancelledFirstCoordinator = RotorFSShareControlCoordinator()
        try check(
            cancelledFirstCoordinator.begin(
                requestID: controlRequestID, shareID: controlShareID,
                trustID: controlTrustID,
                fingerprint: controlFingerprint, expectedCommand: 1),
            "begin cancel-first share control request")
        cancelledFirstCoordinator.cancel(message: "The channel closed first.")
        try check(
            !cancelledFirstCoordinator.resolve(mismatchedControlResult),
            "a late correlation mismatch remains unhandled after cancellation")
        try check(
            !cancelledFirstCoordinator.resolve(invalidControlResult),
            "a late invalid payload remains unhandled after cancellation")
        try check(
            cancelledFirstCoordinator.resolve(matchingControlResult),
            "a matching late control result is handled after cancellation")
        let cancelledFirstResponse = cancelledFirstCoordinator.wait(timeout: 0)
        try check(
            cancelledFirstResponse?.success == false &&
                cancelledFirstResponse?.code == "control_channel_closed" &&
                cancelledFirstResponse?.message == "The channel closed first.",
            "cancel then resolve preserves the channel-closed response")

        let mismatchedFirstCoordinator = RotorFSShareControlCoordinator()
        try check(
            mismatchedFirstCoordinator.begin(
                requestID: controlRequestID, shareID: controlShareID,
                trustID: controlTrustID,
                fingerprint: controlFingerprint, expectedCommand: 1) &&
                mismatchedFirstCoordinator.resolve(
                    mismatchedControlResult),
            "an initial correlation mismatch completes the control request")
        try check(
            mismatchedFirstCoordinator.wait(timeout: 0)?.code ==
                "mismatched_control_result",
            "an initial correlation mismatch preserves its existing response")

        let invalidFirstCoordinator = RotorFSShareControlCoordinator()
        try check(
            invalidFirstCoordinator.begin(
                requestID: controlRequestID, shareID: controlShareID,
                trustID: controlTrustID,
                fingerprint: controlFingerprint, expectedCommand: 1) &&
                invalidFirstCoordinator.resolve(invalidControlResult),
            "an initial invalid payload completes the control request")
        try check(
            invalidFirstCoordinator.wait(timeout: 0)?.code ==
                "invalid_control_result",
            "an initial invalid payload preserves its existing response")

        let resolvedFirstCoordinator = RotorFSShareControlCoordinator()
        try check(
            resolvedFirstCoordinator.begin(
                requestID: controlRequestID, shareID: controlShareID,
                trustID: controlTrustID,
                fingerprint: controlFingerprint, expectedCommand: 1),
            "begin resolve-first share control request")
        try check(
            resolvedFirstCoordinator.resolve(matchingControlResult),
            "resolve the share control request before cancellation")
        resolvedFirstCoordinator.cancel(message: "The channel closed later.")
        let resolvedFirstResponse = resolvedFirstCoordinator.wait(timeout: 0)
        try check(
            resolvedFirstResponse?.success == true &&
                resolvedFirstResponse?.code == "resolved_first" &&
                resolvedFirstResponse?.message ==
                    "The share server resolved the request.",
            "resolve then cancel preserves the resolved response")

        let share = RotorFSShareRecord(
            id: sharedID, name: "Studio Files", path: "/tmp/Studio Files",
            port: 19_820, access: .readWrite)
        let connection = RotorFSConnectionRecord(
            id: sharedID, peerTrustID: firstTrustID,
            remoteShareID: sharedID,
            cachedPeerName: "Studio", cachedShareName: "Studio Files",
            cachedPort: 19_820,
            mountPath: "/Volumes/Remote Studio", mounted: false,
            cachedAccess: .readWrite, catalogObservedAt: Date(timeIntervalSince1970: 1),
            trustState: "active",
            runtimeTransport: nil, routeClass: nil)
        let readOnlyRuntime = connection.withLiveState(
            mounted: true, trustState: "verified", runtimeTransport: "rdma",
            routeClass: "thunderbolt", runtimeAccess: .readOnly)
        try check(readOnlyRuntime.cachedAccess == .readWrite && readOnlyRuntime.runtimeAccess == .readOnly,
                  "effective mounted access is distinct from the remote catalog grant")
        let retainedAccess = readOnlyRuntime.withLiveState(
            mounted: true, trustState: "pinned_unverified", runtimeTransport: nil,
            routeClass: nil)
        try check(retainedAccess.runtimeAccess == .readOnly &&
                  retainedAccess.withLiveState(mounted: false, trustState: "active",
                    runtimeTransport: nil, routeClass: nil).runtimeAccess == nil,
                  "effective access survives a contained mount and clears after eject")
        let fingerprint = String(repeating: "a", count: 64)
        let firstRuntimeFingerprint = String(repeating: "b", count: 64)
        let secondRuntimeFingerprint = String(repeating: "c", count: 64)
        let trustCreatedAt = ISO8601DateFormatter().date(
            from: "2026-08-20T00:00:00Z")!
        let peer = RotorFSTrustedPeer(
            id: firstTrustID, displayName: "MacBook",
            fingerprint: firstRuntimeFingerprint,
            state: .active, createdAt: trustCreatedAt,
            activatedAt: trustCreatedAt,
            revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
            routeHints: [
                RotorFSPeerRouteHint(
                    host: "macbook.local", controlPort: 19_819,
                    directAddress: "10.0.20.1", rdmaDevice: "rdma_en3",
                    authenticatedAt: trustCreatedAt),
                RotorFSPeerRouteHint(
                    host: "macbook.local", controlPort: 19_819,
                    directAddress: nil, rdmaDevice: nil,
                    authenticatedAt: trustCreatedAt.addingTimeInterval(60)),
            ],
            hardwareModel: "Mac17,2",
            catalog: RotorFSPeerCatalogSnapshot(
                observedAt: trustCreatedAt.addingTimeInterval(120),
                shares: [RotorFSRemoteShare(
                    id: sharedID, name: "Studio Files", port: 19_820,
                    access: .readWrite, desiredState: .running,
                    available: true, unavailableReason: nil)]))
        let secondPeer = RotorFSTrustedPeer(
            id: secondTrustID, displayName: "Studio Backup",
            fingerprint: secondRuntimeFingerprint,
            state: .active, createdAt: trustCreatedAt,
            activatedAt: trustCreatedAt,
            revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
            routeHints: [
                RotorFSPeerRouteHint(
                    host: "backup.local", controlPort: 19_819,
                    directAddress: "10.0.20.2", rdmaDevice: "rdma_en4",
                    authenticatedAt: trustCreatedAt),
                RotorFSPeerRouteHint(
                    host: "backup.local", controlPort: 19_819,
                    directAddress: nil, rdmaDevice: nil,
                    authenticatedAt: trustCreatedAt.addingTimeInterval(60)),
            ])
        try write([share], to: sharesURL)
        try write([connection], to: connectionsURL)
        try write(RotorFSIdentityStatus(
            status: "configured", fingerprint: fingerprint, detail: nil,
            hardwareModel: "Mac15,14"),
            to: identityURL)
        try write([peer, secondPeer], to: peersURL)
        try write(RotorFSReadiness(
            result: "pass", bridgeAddress: "169.254.20.1",
            rdmaDevice: "rdma0", identityStatus: "configured",
            discoveryAvailable: true, issues: []), to: checkURL)
        let runtimeSessions = [
            RotorFSServiceRuntimeSession(
                shareID: sharedID, trustID: firstTrustID,
                clientFingerprint: firstRuntimeFingerprint,
                access: .readOnly, runtimeTransport: "rdma"),
            RotorFSServiceRuntimeSession(
                shareID: sharedID, trustID: secondTrustID,
                clientFingerprint: secondRuntimeFingerprint,
                access: .readWrite,
                runtimeTransport: "authenticated_tcp"),
        ]
        let runtimeSessionData = try JSONEncoder().encode(runtimeSessions)
        setenv(
            "ROTORFS_TEST_SERVICE_RUNTIME_SESSIONS",
            String(decoding: runtimeSessionData, as: UTF8.self), 1)

        try verifyPreHandoffHostedConnectionExit(
            root: root.appendingPathComponent(
                "hosted-connection-exit", isDirectory: true),
            helperURL: hostedMockURL, connection: connection)
        try verifyPreHandoffShareEOF(
            root: root.appendingPathComponent(
                "hosted-share-eof", isDirectory: true),
            helperURL: hostedMockURL, share: share)

        // Every supervisor below hosts its shares and connections through
        // the process-backed launchers, whose hosted mock runs from a copy
        // in a bundle and reads the `ROTORFS_TEST_SERVICE_*` environment.
        let bundledMockURL = try makeHostedMockBundle(
            root: root.appendingPathComponent(
                "hosted-session", isDirectory: true),
            helperURL: hostedMockURL)

        let secondShare = RotorFSShareRecord(
            id: UUID(), name: "Archive", path: "/tmp/Archive",
            port: 19_821, access: .readOnly)
        try write([share, secondShare], to: sharesURL)
        let stopRebuildSupervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: bundledMockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: bundledMockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
                connectionExactMountInspector: testExactMountIsPresent)
        var durableReply = stopRebuildSupervisor.activate()
        try check(
            durableReply.success &&
                durableReply.status.shares.allSatisfy {
                    $0.share.desiredState == .running
                },
            "new supervisors start every durably running share")
        let peersBeforeDurableStop = try Data(contentsOf: peersURL)
        durableReply = stopRebuildSupervisor.stopShare(id: sharedID)
        try check(
            durableReply.success &&
                durableReply.status.shares.first {
                    $0.share.id == sharedID
                }?.share.desiredState == .stopped,
            "stop persists durable share intent before runtime transition")
        try waitUntil("one durable share stops without affecting another") {
            let statuses = stopRebuildSupervisor.status().status.shares
            return statuses.first { $0.share.id == sharedID }?.state == .stopped &&
                statuses.first { $0.share.id == secondShare.id }?.state == .running
        }
        try check(
            try Data(contentsOf: peersURL) == peersBeforeDurableStop,
            "durable stop preserves existing peer trust")
        stopRebuildSupervisor.shutdown()
        try waitUntil("first durable supervisor shuts down") {
            stopRebuildSupervisor.status().status.shares.allSatisfy {
                $0.state == .stopped
            }
        }

        let startRebuildSupervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: bundledMockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: bundledMockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
                connectionExactMountInspector: testExactMountIsPresent)
        durableReply = startRebuildSupervisor.activate()
        try check(
            durableReply.success &&
                durableReply.status.shares.first {
                    $0.share.id == sharedID
                }?.state == .stopped,
            "supervisor rebuild preserves one stopped share and other shares")
        try waitUntil("supervisor rebuild restarts the other durable share") {
            startRebuildSupervisor.status().status.shares.first {
                $0.share.id == secondShare.id
            }?.state == .running
        }
        durableReply = startRebuildSupervisor.startShare(id: sharedID)
        try check(
            durableReply.status.shares.first {
                $0.share.id == sharedID
            }?.share.desiredState == .running,
            "start persists durable running intent")
        try waitUntil("durably restarted share runs") {
            startRebuildSupervisor.status().status.shares.first {
                $0.share.id == sharedID
            }?.state == .running
        }
        startRebuildSupervisor.shutdown()
        try waitUntil("second durable supervisor shuts down") {
            startRebuildSupervisor.status().status.shares.allSatisfy {
                $0.state == .stopped
            }
        }

        let runningRebuildSupervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: bundledMockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: bundledMockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
                connectionExactMountInspector: testExactMountIsPresent)
        durableReply = runningRebuildSupervisor.activate()
        try check(
            durableReply.success &&
                durableReply.status.shares.allSatisfy {
                    $0.share.desiredState == .running
                },
            "supervisor rebuild restores durably running shares")
        try waitUntil("rebuilt durably running shares become ready") {
            runningRebuildSupervisor.status().status.shares.allSatisfy {
                $0.state == .running
            }
        }
        runningRebuildSupervisor.shutdown()
        try waitUntil("third durable supervisor shuts down") {
            runningRebuildSupervisor.status().status.shares.allSatisfy {
                $0.state == .stopped
            }
        }
        try verifyConfigurationReset(
            share: share, sharesURL: sharesURL,
            connectionsURL: connectionsURL, bundledMockURL: bundledMockURL)
        try write([share], to: sharesURL)
        try Data().write(to: logURL)

        let gatedSupervisor = RotorFSShareSupervisor(
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
                connectionExactMountInspector: testExactMountIsPresent)
        let gatedReload = gatedSupervisor.reloadConnection(id: sharedID)
        try check(
            !gatedReload.success && (try commands(at: logURL)).isEmpty,
            "UUID connection reload cannot read config before activation completes")
        let gatedSupervisorTrustRefusal = gatedSupervisor.trustAndConnect(
            discoveryID: UUID(), shareID: UUID()).error?.code
        let gatedSupervisorTrustOnlyRefusal = gatedSupervisor.trustPeer(
            discoveryID: UUID(), expectation: .named("en7")).error?.code
        try check(
            gatedSupervisor.readiness().error?.code == "inventory_unavailable" &&
                gatedSupervisor.discoverPhysicalPeers().error?.code ==
                    "inventory_unavailable",
            "App verbs are refused before activation completes")
        gatedSupervisor.shutdown()

        // Without a trust provider (the service-testing default), an
        // activated supervisor answers both trust verbs through the same
        // verb path with one unavailable shape, told apart by step alone.
        let unavailableTrustSupervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: bundledMockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: bundledMockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
                connectionExactMountInspector: testExactMountIsPresent)
        try check(
            unavailableTrustSupervisor.activate().success,
            "the provider-less supervisor activates")
        let unavailableTrustOnly = unavailableTrustSupervisor.trustPeer(
            discoveryID: UUID(), expectation: .named("en7")).error
        let unavailableTrustConnect = unavailableTrustSupervisor.trustAndConnect(
            discoveryID: UUID(), shareID: UUID()).error
        try check(
            unavailableTrustOnly?.step == "peer_trust" &&
                unavailableTrustConnect?.step == "peer_trust_connect" &&
                unavailableTrustOnly?.code == "command_failed" &&
                unavailableTrustOnly?.code == unavailableTrustConnect?.code &&
                unavailableTrustOnly?.message ==
                    unavailableTrustConnect?.message &&
                unavailableTrustOnly?.recovery ==
                    unavailableTrustConnect?.recovery,
            "an unavailable trust provider answers the trust-only verb with the trust-connect shape")
        unavailableTrustSupervisor.shutdown()
        try waitUntil("the provider-less supervisor shuts down") {
            unavailableTrustSupervisor.status().status.shares.allSatisfy {
                $0.state == .stopped
            }
        }
        try Data().write(to: logURL)

        let peerControlRetryMarker = root.appendingPathComponent(
            "peer-control-failed-once")
        setenv(
            "ROTORFS_TEST_SERVICE_PEER_CONTROL_FAIL_ONCE",
            peerControlRetryMarker.path, 1)
        let peerControlRetryLauncher = RotorFSTestHostedPeerControlLauncher()
        let peerTrustProvider = RotorFSTestPeerTrustProvider()
        let peerCatalogProvider = RotorFSTestPeerCatalogProvider()
        let peerControlRetrySupervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: bundledMockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: bundledMockURL),
            hostedPeerControlLauncher: peerControlRetryLauncher,
            inventoryProvider: RotorFSTestInventoryProvider(),
            peerCatalogProvider: peerCatalogProvider,
            peerTrustProvider: peerTrustProvider,
                connectionExactMountInspector: testExactMountIsPresent)
        // The share access change below waits for its share to stop and
        // start again, which is sure to come.
        peerControlRetrySupervisor.shareTransitionTimeoutOverride =
            TimeInterval(testEventGuardSeconds)
        var peerControlRetryReply = peerControlRetrySupervisor.activate()
        try check(peerControlRetryReply.success,
                  "inventory activation is independent from peer-control retry")
        try waitUntil("peer-control process retries independently") {
            let starts = try? commands(at: logURL)
                .filter { $0 == "peer-control|serve" }.count
            let status = peerControlRetrySupervisor.status().status
            return starts == 2 && status.peerControl.state == .running &&
                status.shares.first?.state == .running
        }
        // The hosted server reaches the supervisor through its context:
        // share availability from the supervisor's own status, trust
        // activation through the supervisor's peer operations, and the
        // trust notification through the handler the Agent installs.
        guard let peerControlContext = peerControlRetryLauncher.latestContext
        else {
            throw TestFailure(
                description:
                    "the hosted peer-control launcher records its context")
        }
        let availability = try peerControlContext.shareAvailability()
        let runningStatus = peerControlRetrySupervisor.status()
        guard let runningShare = runningStatus.status.shares.first else {
            throw TestFailure(description: "one share is running")
        }
        try check(
            availability[runningShare.share.id]?.available == true &&
                availability.count == runningStatus.status.shares.count,
            "hosted peer-control sees the running share as available")
        let statusWithoutProcess = RotorFSServiceStatus(
            agentProcessIdentifier:
                runningStatus.status.agentProcessIdentifier,
            inventoryError: nil, presentationError: nil,
            identity: runningStatus.status.identity,
            discoveryAvailable: runningStatus.status.discoveryAvailable,
            trustedPeers: runningStatus.status.trustedPeers,
            peerControl: runningStatus.status.peerControl,
            shares: [RotorFSServiceShareStatus(
                share: runningShare.share, state: .running,
                processIdentifier: nil, detail: nil)],
            connections: [])
        let withoutProcess =
            try RotorFSPeerControlShareAvailability.fromServiceStatus(
                RotorFSServiceReply(
                    success: true, message: nil,
                    status: statusWithoutProcess))
        try check(
            withoutProcess[runningShare.share.id]?.available == false &&
                withoutProcess[runningShare.share.id]?
                    .unavailableReason != nil,
            "a running share without a process is unavailable to peers")
        let duplicatedStatus = RotorFSServiceStatus(
            agentProcessIdentifier:
                runningStatus.status.agentProcessIdentifier,
            inventoryError: nil, presentationError: nil,
            identity: nil, discoveryAvailable: nil, trustedPeers: nil,
            peerControl: runningStatus.status.peerControl,
            shares: [runningShare, runningShare], connections: [])
        try check(
            (try? RotorFSPeerControlShareAvailability.fromServiceStatus(
                RotorFSServiceReply(
                    success: true, message: nil,
                    status: duplicatedStatus))) == nil,
            "a status listing one share twice is rejected")
        try check(
            (try? RotorFSPeerControlShareAvailability.fromServiceStatus(
                RotorFSServiceReply(
                    success: false, message: "inventory unavailable",
                    status: duplicatedStatus))) == nil,
            "a failed status reply yields no availability")
        let unknownTrustID = UUID()
        var unknownActivationFailed = false
        do {
            try peerControlContext.runtimeLifecycle.activate(unknownTrustID)
        } catch {
            unknownActivationFailed = true
        }
        try check(
            unknownActivationFailed,
            "hosted peer-control activation of an unknown trust fails")
        final class NotifiedTrust: @unchecked Sendable {
            private let lock = NSLock()
            private var value: UUID?
            func set(_ id: UUID) { lock.lock(); value = id; lock.unlock() }
            func get() -> UUID? {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }
        let notifiedTrust = NotifiedTrust()
        peerControlRetrySupervisor.trustRequestNotificationHandler = {
            trustID in
            notifiedTrust.set(trustID)
        }
        peerControlContext.runtimeLifecycle.trustAwaitsApproval(
            unknownTrustID)
        try check(
            notifiedTrust.get() == unknownTrustID,
            "hosted peer-control trust request notification reaches the Agent handler")
        // And the other end of it: a request that has stopped awaiting an
        // answer reaches the handler that takes the banner back, or the
        // Mac keeps saying another one wants trust with nothing behind it.
        let endedTrust = NotifiedTrust()
        peerControlRetrySupervisor.trustRequestEndedHandler = { trustID in
            endedTrust.set(trustID)
        }
        peerControlContext.runtimeLifecycle.trustRequestEnded(unknownTrustID)
        try check(
            endedTrust.get() == unknownTrustID,
            "hosted peer-control trust request ending reaches the Agent handler")
        // Trust and Don't Trust are answered inside the server that holds
        // the epoch, so the Agent's verbs run the answers that server
        // handed out and refuse while none is there to answer with.
        let answeredTrustID = UUID()
        let unanswerable = peerControlRetrySupervisor.approvePendingTrust(
            trustID: answeredTrustID)
        try check(
            !unanswerable.success &&
                unanswerable.message?.contains(
                    "isn’t listening for other computers") == true &&
                !peerControlRetrySupervisor.declinePendingTrust(
                    trustID: answeredTrustID).success,
            "an Agent whose peer-control server holds no answers refuses to answer a trust request")
        final class Answered: @unchecked Sendable {
            private let lock = NSLock()
            private var value: [String] = []
            func append(_ entry: String) {
                lock.lock(); value.append(entry); lock.unlock()
            }
            func get() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }
        let answered = Answered()
        peerControlContext.trustRequestAnswersChanged(
            RotorFSPeerTrustRequestAnswers(
                approve: { id in
                    answered.append("approve:\(id.uuidString.lowercased())")
                    return RotorFSTrustedPeer(
                        id: id, displayName: "Test Peer",
                        fingerprint: String(repeating: "e", count: 64),
                        state: .prepared, createdAt: Date(),
                        activatedAt: nil, revokedAt: nil,
                        remoteRevocationAcknowledgedAt: nil, routeHints: [])
                },
                decline: { id in
                    answered.append("decline:\(id.uuidString.lowercased())")
                    return false
                }))
        // The server hands its answers over on its own thread, so they
        // land on the supervisor queue; one status reply is ordered behind
        // that and proves they are installed before the verbs run.
        _ = peerControlRetrySupervisor.status()
        let approval = peerControlRetrySupervisor.approvePendingTrust(
            trustID: answeredTrustID)
        let refusal = peerControlRetrySupervisor.declinePendingTrust(
            trustID: answeredTrustID)
        try check(
            approval.success &&
                approval.message == "Approved the pending peer trust request \(answeredTrustID.uuidString.lowercased())." &&
                refusal.success &&
                refusal.message == "No pending peer trust request \(answeredTrustID.uuidString.lowercased()) remains." &&
                answered.get() == [
                    "approve:\(answeredTrustID.uuidString.lowercased())",
                    "decline:\(answeredTrustID.uuidString.lowercased())",
                ],
            "the Agent's Pair and Decline verbs run the server's own answers, and a request already gone is not a failure")
        peerControlContext.trustRequestAnswersChanged(nil)

        // The App's readiness, share, connection and identity verbs run
        // through the same provider and present the command errors the
        // App shows.
        let identityBytes = try Data(contentsOf: identityURL)
        let verbReadiness = peerControlRetrySupervisor.readiness()
        try check(
            verbReadiness.error == nil &&
                verbReadiness.value?.identity.status == "configured",
            "the readiness verb answers from the inventory provider")
        let addedShare = peerControlRetrySupervisor.addShare(
            name: "Verb Share", path: root.path, readOnly: true)
        guard let verbShare = addedShare.value else {
            throw TestFailure(
                description: "share add verb returns the saved share: " +
                    (addedShare.error?.message ?? "-"))
        }
        try check(
            peerControlRetrySupervisor.addShare(
                name: "Verb Share", path: root.path, readOnly: true)
                .error?.code == "duplicate_name",
            "share add verb presents the command error")
        // The folder grant the Agent minted in its own panel, handed back
        // by the App with the share it proposes: one that resolves to the
        // folder, one it can no longer resolve, and an empty one. How a
        // share is named and saved is the store's own.
        let grantedFolder = root.appendingPathComponent("Granted Folder")
        try FileManager.default.createDirectory(
            at: grantedFolder, withIntermediateDirectories: true)
        let grantedShareID = UUID()
        let grantedShare = peerControlRetrySupervisor.addShare(
            id: grantedShareID, name: "Granted Share",
            bookmark: try RotorFSShareFolderGrant.grant(for: grantedFolder),
            readOnly: true)
        try check(
            grantedShare.error == nil &&
                grantedShare.value?.id == grantedShareID &&
                grantedShare.value?.path.hasSuffix("Granted Folder") == true,
            "share add from a folder grant saves the proposed share at the granted folder")
        if let granted = grantedShare.value {
            _ = peerControlRetrySupervisor.removeShare(id: granted.id)
        }
        let vanishing = root.appendingPathComponent("Vanishing Folder")
        try FileManager.default.createDirectory(
            at: vanishing, withIntermediateDirectories: true)
        let vanishingGrant = try RotorFSShareFolderGrant.grant(for: vanishing)
        try FileManager.default.removeItem(at: vanishing)
        try check(
            peerControlRetrySupervisor.addShare(
                id: UUID(), name: "Vanished Share", bookmark: vanishingGrant,
                readOnly: true)
                .error?.code == "invalid_path",
            "share add from a grant that no longer resolves is refused")
        try check(
            peerControlRetrySupervisor.addShare(
                id: UUID(), name: "Empty Grant", bookmark: Data(),
                readOnly: true)
                .error?.code == "invalid_path",
            "share add from an empty grant is refused")
        try check(
            peerControlRetrySupervisor.removeShare(id: verbShare.id)
                .value?.message.contains("Removed share") == true,
            "share remove verb removes the saved share")
        try check(
            peerControlRetrySupervisor.removeShare(id: verbShare.id)
                .error?.code == "not_found",
            "share remove verb presents not_found for an absent share")
        try check(
            peerControlRetrySupervisor.removeConnection(id: UUID())
                .error?.code == "not_found",
            "connection remove verb presents not_found for an absent connection")
        try write(
            RotorFSIdentityStatus(
                status: "not_configured", fingerprint: nil,
                detail: "The RotorFS identity is not configured."),
            to: identityURL)
        try check(
            peerControlRetrySupervisor.readiness()
                .value?.identity.status == "not_configured" &&
                peerControlRetrySupervisor.createIdentity()
                    .value?.status == "configured" &&
                peerControlRetrySupervisor.readiness()
                    .value?.identity.status == "configured",
            "identity create verb creates the identity the readiness verb then reports")
        let verbRoundTrip = RotorFSServiceValueReply<RotorFSServiceMessage>(
            error: RotorFSCommandError(
                code: "not_found", step: "share_removal",
                message: "gone", recovery: "refresh"))
        try check(
            (try RotorFSServiceCoding.decoder().decode(
                RotorFSServiceValueReply<RotorFSServiceMessage>.self,
                from: RotorFSServiceCoding.encode(verbRoundTrip))) == verbRoundTrip,
            "verb replies round-trip their command error")
        let datedPeer = RotorFSTrustedPeer(
            id: UUID(), displayName: "Dated Peer",
            fingerprint: String(repeating: "d", count: 64), state: .active,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            activatedAt: Date(timeIntervalSince1970: 1_700_000_100),
            revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
            routeHints: [])
        let datedReply = RotorFSServiceValueReply<RotorFSTrustedPeer>(
            value: datedPeer)
        try check(
            (try RotorFSServiceCoding.decoder().decode(
                RotorFSServiceValueReply<RotorFSTrustedPeer>.self,
                from: RotorFSServiceCoding.encode(datedReply))) == datedReply &&
                String(decoding: RotorFSServiceCoding.encode(datedReply), as: UTF8.self)
                    .contains("2023-11-14T22:13:20Z"),
            "value replies carry dates as ISO-8601, as the client decodes them")
        try identityBytes.write(to: identityURL)

        // The App's peer verbs answer from the peer catalog provider on the
        // peer-verb queue and present the command errors the App shows.
        let discovered = peerControlRetrySupervisor.discoverPhysicalPeers()
        try check(
            discovered.value?.status == .available &&
                discovered.value?.peers.first?.discoveryID ==
                    RotorFSTestPeerCatalogProvider.physicalPeerID,
            "the discovery verb answers from the peer catalog provider")
        try check(
            peerControlRetrySupervisor.peerCatalog(
                discoveryID: RotorFSTestPeerCatalogProvider.physicalPeerID)
                .value?.first?.id == RotorFSTestPeerCatalogProvider.remoteShareID,
            "the catalog verb answers the physical peer's shares")
        try check(
            peerControlRetrySupervisor.peerCatalog(discoveryID: UUID())
                .error?.code == "not_found" &&
                peerControlRetrySupervisor.browsePeer(trustID: UUID())
                    .error?.code == "not_found",
            "peer verbs present not_found for an absent peer or trust")
        // A browse that answered authenticated a route and recorded its
        // hint. The status the App reads carries the peer list as the
        // supervisor last read it, so the browse reads it again: the hint
        // reaches the App on the next poll, not on the next reload.
        let peersBeforeBrowse = try Data(contentsOf: peersURL)
        let browsedTrustID = RotorFSTestPeerCatalogProvider.browsedTrustID
        try write(
            [RotorFSTrustedPeer(
                id: browsedTrustID, displayName: "Browsed Peer",
                fingerprint: String(repeating: "b", count: 64),
                state: .active, createdAt: Date(), activatedAt: Date(),
                revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
                routeHints: [RotorFSPeerRouteHint(
                    host: "browsed.lan", controlPort: 19_819,
                    directAddress: nil, rdmaDevice: nil,
                    authenticatedAt: Date(
                        timeIntervalSinceReferenceDate: 700_000_000),
                    linkClass: .ethernet)])],
            to: peersURL)
        try check(
            peerControlRetrySupervisor.status().status.trustedPeers?
                .contains { $0.id == browsedTrustID } != true,
            "the status carries the peer list as last read, not the file on disk")
        try check(
            peerControlRetrySupervisor.browsePeer(trustID: browsedTrustID)
                .value?.first?.id ==
                RotorFSTestPeerCatalogProvider.remoteShareID,
            "a browse of a trusted Mac answers its shares")
        try check(
            peerControlRetrySupervisor.status().status.trustedPeers?
                .first { $0.id == browsedTrustID }?
                .routeHints.first?.linkClass == .ethernet,
            "a browse that answered read the peer list again, so the status carries the hint it recorded")
        try peersBeforeBrowse.write(to: peersURL)
        _ = peerControlRetrySupervisor.browsePeer(trustID: browsedTrustID)
        try check(
            peerControlRetrySupervisor.status().status.trustedPeers?
                .contains { $0.id == browsedTrustID } != true,
            "the peer list read after the next browse is the file as restored")
        // A client that goes away cancels its verb: the wait ends at once
        // and the operation sees the stop request. The client goes away
        // once the verb is in its hold, and the hold is lifted once the
        // verb saw its stop.
        peerCatalogProvider.hold.arm()
        let catalogCancellation = RotorFSAbandonedFlag()
        let catalogHeldFirst = cancelInHold(
            peerCatalogProvider.hold, catalogCancellation)
        let cancelledCatalog = peerControlRetrySupervisor.peerCatalog(
            discoveryID: RotorFSTestPeerCatalogProvider.physicalPeerID,
            cancellation: catalogCancellation)
        try check(
            catalogHeldFirst.value == 1,
            "the cancelled catalog reached its hold before its client went away")
        try check(
            cancelledCatalog.error?.message.contains("cancelled") == true,
            "a cancelled peer verb ends at once instead of waiting for its deadline")
        try waitUntil("the cancelled catalog stopped walking its routes") {
            peerCatalogProvider.hold.stops == 1
        }
        peerCatalogProvider.hold.disarm()
        try check(
            peerControlRetrySupervisor.peerCatalog(
                discoveryID: RotorFSTestPeerCatalogProvider.physicalPeerID)
                .value?.isEmpty == false,
            "a catalog after the cancelled one answers")

        // The App's trust verbs run through the trust provider with the
        // supervisor as their runtime side.
        try check(
            gatedSupervisorTrustRefusal == "inventory_unavailable" &&
                gatedSupervisorTrustOnlyRefusal == "inventory_unavailable",
            "the trust verbs are refused before activation completes")
        try check(
            peerControlRetrySupervisor.trustAndConnect(
                discoveryID: UUID(), shareID: UUID())
                .error?.code == "not_found",
            "the trust-connect verb presents not_found for an absent peer")
        peerTrustProvider.hold.arm()
        let trustCancellation = RotorFSAbandonedFlag()
        let trustHeldFirst = cancelInHold(
            peerTrustProvider.hold, trustCancellation)
        let cancelledTrust = peerControlRetrySupervisor.trustAndConnect(
            discoveryID: UUID(), shareID: UUID(),
            cancellation: trustCancellation)
        try check(
            trustHeldFirst.value == 1,
            "the cancelled trust transaction reached its hold before its client went away")
        try check(
            cancelledTrust.error?.message.contains("cancelled") == true,
            "a cancelled trust transaction ends its wait at once")
        try waitUntil("the cancelled trust transaction observed its stop request") {
            peerTrustProvider.observedStops == 1
        }
        peerTrustProvider.hold.disarm()
        // The trust-only verb runs the same head on the same queue: the
        // same absent-peer refusal, and a client that goes away stops it.
        try check(
            peerControlRetrySupervisor.trustPeer(
                discoveryID: UUID(), expectation: .named("en7")).error?.code ==
                "not_found",
            "the trust verb presents not_found for an absent peer")
        peerTrustProvider.hold.arm()
        let trustOnlyCancellation = RotorFSAbandonedFlag()
        let trustOnlyHeldFirst = cancelInHold(
            peerTrustProvider.hold, trustOnlyCancellation)
        let cancelledTrustOnly = peerControlRetrySupervisor.trustPeer(
            discoveryID: UUID(), expectation: .named("en7"),
            cancellation: trustOnlyCancellation)
        try check(
            trustOnlyHeldFirst.value == 1,
            "the cancelled trust-only transaction reached its hold before its client went away")
        try check(
            cancelledTrustOnly.error?.message.contains("cancelled") == true &&
                cancelledTrustOnly.error?.step == "peer_trust",
            "a cancelled trust-only transaction ends its wait at once")
        try waitUntil("the cancelled trust-only transaction observed its stop request") {
            peerTrustProvider.observedStops == 2
        }
        peerTrustProvider.hold.disarm()
        // A sheet with one cable to choose between names no port: its
        // request expects that one link, and the provider is asked to
        // prove it rather than a port nobody was shown. A request with no
        // sheet behind it expects no link at all.
        try check(
            peerControlRetrySupervisor.trustPeer(
                discoveryID: UUID(), expectation: .single).error?.code ==
                "not_found" &&
                peerControlRetrySupervisor.trustPeer(
                    discoveryID: UUID(), expectation: .any).error?.code ==
                    "not_found",
            "the trust verb presents not_found for a request that named no port")
        try check(
            peerTrustProvider.observedExpectations == [
                .named("en7"), .named("en7"), .single, .any,
            ],
            "the trust verb did not reach the provider with exactly what each request expected")
        // The fixture trusts no peer: the share connection's reconciliation
        // and the revocation's runtime removal are refused by the supervisor
        // itself, which proves both reach it through the control and the
        // lifecycle rather than a service client.
        try check(
            peerControlRetrySupervisor.connectShare(
                trustID: UUID(), shareID: UUID())
                .error?.message.contains("exact trusted peer") == true,
            "the connect-share verb reaches the supervisor's trust control")
        let revoked = peerControlRetrySupervisor.revokePeerTrust(trustID: UUID())
        try check(
            revoked.error?.message.contains("exact trusted peer") == true,
            "the revoke verb reaches the supervisor's runtime lifecycle")

        // The share access change runs its fence, pause, lease, commit,
        // reload protocol inside the Agent against the hosted share.
        let sharesBeforeAccess = try Data(contentsOf: sharesURL)
        let accessChanged = peerControlRetrySupervisor.changeShareAccess(
            id: runningShare.share.id, access: .readOnly)
        try check(
            accessChanged.error == nil &&
                accessChanged.value?.access == .readOnly,
            "share access verb pauses, commits, and reloads the hosted share")
        try waitUntil("the reloaded share runs with the saved access") {
            let share = peerControlRetrySupervisor.status().status.shares
                .first { $0.share.id == runningShare.share.id }
            return share?.share.access == .readOnly &&
                share?.state == .running && share?.processIdentifier != nil
        }
        try check(
            peerControlRetrySupervisor.changeShareAccess(
                id: runningShare.share.id, access: .readOnly)
                .value?.access == .readOnly,
            "share access verb with no change returns the saved share")
        setenv(
            "ROTORFS_TEST_SERVICE_UNMANAGED_SHARE_ID",
            runningShare.share.id.uuidString.lowercased(), 1)
        let leaseBusy = peerControlRetrySupervisor.changeShareAccess(
            id: runningShare.share.id, access: .readWrite)
        unsetenv("ROTORFS_TEST_SERVICE_UNMANAGED_SHARE_ID")
        try check(
            leaseBusy.error?.code == "system_error" &&
                leaseBusy.error?.message.contains("already running or changing") == true,
            "a held runtime lease fails the access change before the commit")
        try waitUntil("a lease-busy access change resumes the share unchanged") {
            let share = peerControlRetrySupervisor.status().status.shares
                .first { $0.share.id == runningShare.share.id }
            return share?.share.access == .readOnly && share?.state == .running
        }
        setenv("ROTORFS_TEST_SERVICE_ACCESS_COMMIT", "uncommitted", 1)
        let uncommitted = peerControlRetrySupervisor.changeShareAccess(
            id: runningShare.share.id, access: .readWrite)
        try check(
            uncommitted.error?.code == "command_failed" &&
                uncommitted.error?.message.contains("was not committed") == true,
            "an uncommitted access change presents the commit failure")
        try waitUntil("an uncommitted access change resumes the share unchanged") {
            let share = peerControlRetrySupervisor.status().status.shares
                .first { $0.share.id == runningShare.share.id }
            return share?.share.access == .readOnly && share?.state == .running
        }
        setenv("ROTORFS_TEST_SERVICE_ACCESS_COMMIT", "ambiguous", 1)
        let ambiguousChange = peerControlRetrySupervisor.changeShareAccess(
            id: runningShare.share.id, access: .readWrite)
        let afterAmbiguous = peerControlRetrySupervisor.status().status
        unsetenv("ROTORFS_TEST_SERVICE_ACCESS_COMMIT")
        try check(
            ambiguousChange.error?.code == "configuration_commit_ambiguous" &&
                afterAmbiguous.inventoryError != nil &&
                afterAmbiguous.shares.first {
                    $0.share.id == runningShare.share.id
                }?.state == .stopped,
            "an ambiguous access commit leaves the share stopped with the inventory fenced")
        try check(
            peerControlRetrySupervisor.changeShareAccess(
                id: runningShare.share.id, access: .readWrite)
                .error?.code == "inventory_unavailable",
            "a fenced inventory refuses another access change")
        try sharesBeforeAccess.write(to: sharesURL)
        peerControlRetrySupervisor.shutdown()
        try waitUntil("peer-control process stops on Agent shutdown") {
            let status = peerControlRetrySupervisor.status().status
            return status.peerControl.state == .stopped &&
                status.peerControl.processIdentifier == nil &&
                status.shares.allSatisfy { $0.state == .stopped }
        }
        peerControlRetryReply = peerControlRetrySupervisor.status()
        try check(
            peerControlRetryReply.status.peerControl.detail == nil,
            "peer-control shutdown clears the prior transient failure")

        setenv(
            "ROTORFS_TEST_SERVICE_PEER_CONTROL_DENY_LOCAL_NETWORK", "en0", 1)
        let deniedListenerLauncher = RotorFSTestHostedPeerControlLauncher()
        let deniedListenerSupervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: bundledMockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: bundledMockURL),
            hostedPeerControlLauncher: deniedListenerLauncher,
            inventoryProvider: RotorFSTestInventoryProvider(),
                connectionExactMountInspector: testExactMountIsPresent)
        try check(
            deniedListenerSupervisor.activate().success,
            "activation succeeds while the listener reports a denial")
        try waitUntil("a live listener denial surfaces while running") {
            let status = deniedListenerSupervisor.status().status
            return status.peerControl.state == .running &&
                status.peerControl.detail ==
                    RotorFSLocalNetworkPermission.guidance
        }
        // A second listener waits too, then the first is allowed: the
        // guidance stays until no listener waits, and then goes while
        // the same server keeps running.
        guard let deniedListenerContext = deniedListenerLauncher.latestContext
        else {
            throw TestFailure(
                description:
                    "the denied listener's server was not launched")
        }
        let secondListener = UUID()
        deniedListenerContext.localNetworkPermissionRequired(
            "en1", secondListener)
        deniedListenerContext.localNetworkPermissionRestored(
            "en0", RotorFSTestHostedPeerControlLauncher.firstDeniedListener)
        deniedListenerContext.localNetworkPermissionRestored("en9", UUID())
        // The supervisor takes these on its serial queue, ahead of the
        // status read below.
        try check(
            deniedListenerSupervisor.status().status.peerControl.detail ==
                RotorFSLocalNetworkPermission.guidance,
            "the guidance stays while another listener still waits for Local Network permission")
        // The second listener is replaced on its interface while the
        // permission is still denied. The replacement reports its
        // denial before the cancelled listener's last report arrives,
        // and that late report leaves the replacement's denial alone.
        let replacementListener = UUID()
        deniedListenerContext.localNetworkPermissionRequired(
            "en1", replacementListener)
        deniedListenerContext.localNetworkPermissionRestored(
            "en1", secondListener)
        try check(
            deniedListenerSupervisor.status().status.peerControl.detail ==
                RotorFSLocalNetworkPermission.guidance,
            "a replaced listener's last report leaves the guidance of the listener that replaced it")
        deniedListenerContext.localNetworkPermissionRestored(
            "en1", replacementListener)
        try waitUntil("the guidance goes once macOS allows the listeners") {
            let status = deniedListenerSupervisor.status().status
            return status.peerControl.state == .running &&
                status.peerControl.detail == nil
        }
        deniedListenerSupervisor.shutdown()
        try waitUntil("denied-listener supervisor stops") {
            deniedListenerSupervisor.status().status
                .peerControl.state == .stopped
        }
        unsetenv("ROTORFS_TEST_SERVICE_PEER_CONTROL_DENY_LOCAL_NETWORK")
        unsetenv("ROTORFS_TEST_SERVICE_PEER_CONTROL_FAIL_ONCE")
        try Data().write(to: logURL)

        try verifyShutdownBudgetAndOwnershipRetry(
            mockURL: bundledMockURL, connection: connection,
            sharesURL: sharesURL, connectionsURL: connectionsURL)

        try Data().write(to: logURL)

        let performanceClock = RotorFSTestMonotonicClock(
            1_000_000_000_000)
        // Named so the tests below can make a live session's volume
        // disappear, as either Finder eject or extension termination can.
        let connectionLauncher = RotorFSTestHostedConnectionLauncher(
            mockURL: bundledMockURL)
        // The mount table this supervisor reads. It holds the volume
        // unless a step says otherwise: a session that never mounted
        // anything leaves nothing in it, and the Agent reads it whenever
        // a session ends without saying where its volume stands.
        let mountTable = RotorFSTestExactMountInspectionFixture(
            .present("/Volumes/Test"))
        // The connection whose volume read-ahead is still opening, if any.
        let openingVolume = Mutex<UUID?>(nil)
        let supervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: bundledMockURL),
            hostedConnectionLauncher: connectionLauncher,
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
            connectionExactMountInspector: { _ in mountTable.current },
            readAheadIsOpeningVolume: { id in
                openingVolume.withLock { $0 == id }
            },
            monotonicClock: performanceClock.read)
        defer { supervisor.shutdown() }
        // Some of the tests below hold an inventory call open while they
        // wait on a session.
        supervisor.inventoryTimeoutOverride = heldInventoryDeadline
        // A share's answer to a control request is sure to come, except
        // where a test has the share keep it back.
        supervisor.peerControlTimeoutOverride =
            TimeInterval(testEventGuardSeconds)
        // So is a share's start or stop, and a connection's pause.
        supervisor.shareTransitionTimeoutOverride =
            TimeInterval(testEventGuardSeconds)
        // And the end of a connection session a peer disconnect stops.
        supervisor.peerConnectionStopTimeoutOverride =
            TimeInterval(testEventGuardSeconds)

        // Teardown models a Finder eject. The session only observes
        // absence, so it must not infer user intent from this fixture.
        func ejectConnection(_ label: String) throws {
            try check(
                connectionLauncher.ejectSession(for: sharedID),
                "eject \(label)")
            try waitUntil("\(label) stops after its volume is ejected") {
                let status = supervisor.status().status.connections[0]
                return status.state == .stopped && !status.connection.mounted
            }
        }
        // A check that nothing restarts the connection takes the rungs
        // the supervisor schedules for it from here on. It reads the status
        // first, behind whatever the supervisor queue still had to handle,
        // which may set a rung; then it fires every rung taken, and those
        // they set in turn, and reads the status behind them: whatever
        // they would start has then started.
        func takeConnectionTimers() -> RotorFSTestSupervisorTimers {
            let timers = RotorFSTestSupervisorTimers {
                $0 == .reconnectRung && $1 == sharedID
            }
            supervisor.timerTestScheduler = timers.scheduler
            return timers
        }
        func connectionAfterItsTimers(
            _ timers: RotorFSTestSupervisorTimers
        ) -> RotorFSServiceConnectionStatus {
            _ = supervisor.status()
            for _ in 0..<3 {
                guard timers.fireAll() > 0 else { break }
                _ = supervisor.status()
            }
            let status = supervisor.status().status.connections[0]
            supervisor.timerTestScheduler = nil
            return status
        }

        var reply = supervisor.activate()
        try check(reply.success, "initial inventory reload")
        try check(reply.status.shares.count == 1, "share inventory")
        try check(reply.status.connections.count == 1, "connection inventory")
        try check(
            reply.status.identity?.status == "configured" &&
                reply.status.identity?.hardwareModel == "Mac15,14",
            "identity presentation inventory carries this Mac's hardware model")
        try check(
            reply.status.discoveryAvailable == true,
            "discovery availability inventory")
        try check(
            reply.status.trustedPeers == [peer, secondPeer],
            "trusted-peer presentation inventory")
        try check(
            reply.status.trustedPeers?[0].hardwareModel ==
                "Mac17,2" &&
                reply.status.trustedPeers?[0].catalog?.shares.map(\.id) ==
                    [sharedID] &&
                reply.status.trustedPeers?[1].hardwareModel == nil &&
                reply.status.trustedPeers?[1].catalog == nil,
            "status carries each trusted Mac's hardware model and last catalog")
        // The one trust banner RotorFS posts announces a request somebody
        // here has to answer, so the row it is validated against is a
        // prepared epoch waiting on this Mac.
        let requestingPeer = RotorFSTrustedPeer(
            id: firstTrustID, displayName: "MacBook",
            fingerprint: firstRuntimeFingerprint,
            state: .prepared, createdAt: trustCreatedAt,
            activatedAt: nil, revokedAt: nil,
            remoteRevocationAcknowledgedAt: nil,
            routeHints: peer.routeHints,
            pendingApproval: .awaitingLocalApproval)
        try write([requestingPeer, secondPeer], to: peersURL)
        let validatedNotificationSubject = try supervisor
            .validatedPendingTrustRequestForNotification(
                trustID: firstTrustID)
        try check(
            validatedNotificationSubject.peer == requestingPeer &&
                validatedNotificationSubject.localFingerprint == fingerprint,
            "notification peer is reloaded by exact unanswered trust UUID with this Mac's fingerprint")
        let notificationDescriptor =
            RotorFSTrustNotificationPublisher.descriptor(
                for: validatedNotificationSubject.peer,
                localFingerprint:
                    validatedNotificationSubject.localFingerprint)
        let pairingCode = RotorFSPairingCode.derive(
            fingerprint, firstRuntimeFingerprint)!
        try check(
            notificationDescriptor == RotorFSTrustNotificationDescriptor(
                identifier: firstTrustID.uuidString.lowercased(),
                title: "MacBook Wants to Pair with This Mac",
                subtitle:
                    "Pairing code \(RotorFSPairingCode.display(pairingCode))",
                body: "Open RotorFS to compare the code and decide."),
            "agent notification content uses the validated peer, the pairing code, and the UUID identifier")
        let codelessDescriptor = RotorFSTrustNotificationPublisher.descriptor(
            for: validatedNotificationSubject.peer, localFingerprint: nil)
        try check(
            codelessDescriptor.subtitle == nil &&
                codelessDescriptor.identifier ==
                    firstTrustID.uuidString.lowercased(),
            "a trust notification without this Mac's fingerprint drops only the pairing code")
        try write([peer, secondPeer], to: peersURL)
        let interruption = RotorFSConnectionInterruption(
            eventID: UUID(), connectionID: sharedID,
            occurredAt: Date(timeIntervalSince1970: 2),
            previousTransport: "rdma", cause: .transportLost,
            mountOutcome: .exactAbsent,
            detail: "The volume is no longer mounted.",
            resumable: false,
            diagnosticReason: .relayEnded)
        // The folder and the Mac every banner below names, as the Agent
        // reads them off the saved connection where the event lands.
        let interruptionSubject = RotorFSConnectionInterruptionSubject(
            folderName: "Studio Files", macName: "Studio",
            macTrustID: firstTrustID)
        // The notification reports what became of the volume, not what
        // RotorFS did to it: RotorFS never unmounts one.
        func interruptionReporting(
            _ outcome: RotorFSConnectionInterruptionMountOutcome,
            resumable: Bool = true,
            cause: RotorFSConnectionInterruptionCause? = nil
        ) -> RotorFSConnectionInterruption {
            RotorFSConnectionInterruption(
                eventID: interruption.eventID,
                connectionID: interruption.connectionID,
                occurredAt: interruption.occurredAt,
                previousTransport: interruption.previousTransport,
                cause: cause ?? interruption.cause, mountOutcome: outcome,
                detail: interruption.detail, resumable: resumable,
                diagnosticReason: interruption.diagnosticReason)
        }
        let readOnlyInterruption =
            RotorFSTrustNotificationPublisher.descriptor(
                for: interruption, access: .readOnly, trust: .standing,
                subject: interruptionSubject)
        let readWriteInterruption =
            RotorFSTrustNotificationPublisher.descriptor(
                for: interruption, access: .readWrite, trust: .standing,
                subject: interruptionSubject)
        let presentInterruptionNotice =
            RotorFSTrustNotificationPublisher.descriptor(
                for: interruptionReporting(.exactPresent),
                access: .readWrite, trust: .standing,
                subject: interruptionSubject)
        let unresolvedInterruption =
            RotorFSTrustNotificationPublisher.descriptor(
                for: interruptionReporting(.unproved),
                access: .readWrite, trust: .standing,
                subject: interruptionSubject)
        // An exact volume a session left with no directory to resume it
        // through: still mounted, and nothing anywhere can resume it, so
        // the banner names the eject rather than a press that would be
        // refused.
        let strandedInterruptionNotice =
            RotorFSTrustNotificationPublisher.descriptor(
                for: interruptionReporting(.exactPresent, resumable: false),
                access: .readWrite, trust: .standing,
                subject: interruptionSubject)
        // The same three volumes under a trust that is gone. Every verb
        // one of these banners could name needs an active epoch, so none
        // of them names one: what follows the eject is the trust, with
        // the Mac whose card carries it, exactly as the row reads. The
        // resumable volume is the proof that the trust wins over the
        // press — the readiness a banner carries is the durable half
        // alone, and it cannot see a revocation.
        let revokedAbsentInterruption =
            RotorFSTrustNotificationPublisher.descriptor(
                for: interruption, access: .readOnly,
                trust: .removed(peerName: "Studio"),
                subject: interruptionSubject)
        let revokedResumableNotice =
            RotorFSTrustNotificationPublisher.descriptor(
                for: interruptionReporting(.exactPresent),
                access: .readWrite, trust: .removed(peerName: "Studio"),
                subject: interruptionSubject)
        let revokedStrandedNotice =
            RotorFSTrustNotificationPublisher.descriptor(
                for: interruptionReporting(.exactPresent, resumable: false),
                access: .readOnly, trust: .removed(peerName: "Studio"),
                subject: interruptionSubject)
        let revokedUnresolvedInterruption =
            RotorFSTrustNotificationPublisher.descriptor(
                for: interruptionReporting(.unproved),
                access: .readWrite, trust: .removed(peerName: "Studio"),
                subject: interruptionSubject)
        try check(
            readOnlyInterruption.title ==
                "Connection Interrupted" &&
                readOnlyInterruption.body.contains(
                    "The volume is no longer mounted") &&
                !readOnlyInterruption.body.contains(
                    "might not have been saved") &&
                readWriteInterruption.body.contains(
                    "Some in-progress changes might not have been saved") &&
                presentInterruptionNotice.title ==
                    "Connection Needs Attention" &&
                presentInterruptionNotice.body.contains(
                    "Open RotorFS to reconnect it") &&
                !presentInterruptionNotice.body.contains("Eject") &&
                unresolvedInterruption.title ==
                    "Connection Needs Attention" &&
                unresolvedInterruption.body.contains(
                    "could not tell whether the volume is still mounted") &&
                strandedInterruptionNotice.title ==
                    "Connection Needs Attention" &&
                strandedInterruptionNotice.body.contains(
                    "The connection ended and the volume is still mounted. Eject it in Finder, then connect again.") &&
                !strandedInterruptionNotice.body.contains("reconnect"),
            "read-only, read-write, unresolved, and unresumable interruption notifications are truthful")
        try check(
            revokedAbsentInterruption.title == "Connection Interrupted" &&
                revokedAbsentInterruption.body ==
                    "The volume is no longer mounted. Pairing with Studio again makes its folders available." &&
                revokedResumableNotice.title ==
                    "Connection Needs Attention" &&
                revokedResumableNotice.body ==
                    "The connection ended and the volume is still mounted. Eject it in Finder; pairing with Studio again makes its folders available. Some in-progress changes might not have been saved." &&
                revokedStrandedNotice.body ==
                    "The connection ended and the volume is still mounted. Eject it in Finder; pairing with Studio again makes its folders available." &&
                // The one outcome that names no press says the same
                // whatever the trust is doing: it sends the reader to
                // the row, which carries the whole answer.
                revokedUnresolvedInterruption.body ==
                    unresolvedInterruption.body,
            "an interruption under a revoked trust names the trust as the way back and never a press")
        try check(
            [readOnlyInterruption, readWriteInterruption,
             presentInterruptionNotice, unresolvedInterruption,
             strandedInterruptionNotice, revokedAbsentInterruption,
             revokedResumableNotice, revokedStrandedNotice]
                .allSatisfy { !$0.body.contains("RotorFS unmounted") },
            "no interruption notification claims RotorFS unmounted the folder")
        try check(
            [revokedAbsentInterruption, revokedResumableNotice,
             revokedStrandedNotice]
                .allSatisfy {
                    !$0.body.contains("connect again") &&
                        !$0.body.contains("reconnect")
                },
            "no banner under a revoked trust names Connect or Reconnect")
        // The subtitle names the folder and the Mac, which the event
        // alone cannot, and every banner from one Mac shares its thread:
        // a pulled cable interrupts each of that Mac's folders at once,
        // and the banners stack as one group rather than as look-alikes.
        // Another folder on the same Mac joins the thread; another Mac,
        // even one with the same name, starts its own.
        let secondFolderNotice =
            RotorFSTrustNotificationPublisher.descriptor(
                for: interruption, access: .readOnly, trust: .standing,
                subject: RotorFSConnectionInterruptionSubject(
                    folderName: "Archive", macName: "Studio",
                    macTrustID: firstTrustID))
        let otherMacNotice =
            RotorFSTrustNotificationPublisher.descriptor(
                for: interruption, access: .readOnly, trust: .standing,
                subject: RotorFSConnectionInterruptionSubject(
                    folderName: "Studio Files", macName: "Studio",
                    macTrustID: secondTrustID))
        let firstMacThread = "connection-interruption." +
            firstTrustID.uuidString.lowercased()
        let secondMacThread = "connection-interruption." +
            secondTrustID.uuidString.lowercased()
        try check(
            [readOnlyInterruption, readWriteInterruption,
             presentInterruptionNotice, unresolvedInterruption,
             strandedInterruptionNotice, revokedAbsentInterruption,
             revokedResumableNotice, revokedStrandedNotice,
             revokedUnresolvedInterruption]
                .allSatisfy {
                    $0.subtitle == "\u{201C}Studio Files\u{201D} from Studio" &&
                        $0.threadIdentifier == firstMacThread
                } &&
                secondFolderNotice.subtitle ==
                    "\u{201C}Archive\u{201D} from Studio" &&
                secondFolderNotice.threadIdentifier == firstMacThread &&
                secondFolderNotice.identifier ==
                    readOnlyInterruption.identifier &&
                otherMacNotice.threadIdentifier == secondMacThread,
            "an interruption banner names the folder and the Mac, and groups by the Mac's trust")
        // A Mac that ended the connection is named as the one that did:
        // the session heard it close the share session. Every other
        // cause keeps the plain sentence, and the title stays the
        // outcome's either way.
        let serverEndedAbsent =
            RotorFSTrustNotificationPublisher.descriptor(
                for: interruptionReporting(.exactAbsent, cause: .serverEnded),
                access: .readOnly, trust: .standing,
                subject: interruptionSubject)
        let serverEndedResumable =
            RotorFSTrustNotificationPublisher.descriptor(
                for: interruptionReporting(.exactPresent, cause: .serverEnded),
                access: .readWrite, trust: .standing,
                subject: interruptionSubject)
        let serverEndedStranded =
            RotorFSTrustNotificationPublisher.descriptor(
                for: interruptionReporting(
                    .exactPresent, resumable: false, cause: .serverEnded),
                access: .readOnly, trust: .standing,
                subject: interruptionSubject)
        let serverEndedUnresolved =
            RotorFSTrustNotificationPublisher.descriptor(
                for: interruptionReporting(.unproved, cause: .serverEnded),
                access: .readOnly, trust: .standing,
                subject: interruptionSubject)
        let serverEndedRevokedAbsent =
            RotorFSTrustNotificationPublisher.descriptor(
                for: interruptionReporting(.exactAbsent, cause: .serverEnded),
                access: .readOnly, trust: .removed(peerName: "Studio"),
                subject: interruptionSubject)
        let serverEndedRevokedPresent =
            RotorFSTrustNotificationPublisher.descriptor(
                for: interruptionReporting(.exactPresent, cause: .serverEnded),
                access: .readOnly, trust: .removed(peerName: "Studio"),
                subject: interruptionSubject)
        try check(
            serverEndedAbsent.title == "Connection Interrupted" &&
                serverEndedAbsent.body ==
                    "Studio ended the connection. The volume is no longer mounted. Open RotorFS to connect again." &&
                serverEndedResumable.title == "Connection Needs Attention" &&
                serverEndedResumable.body ==
                    "Studio ended the connection and the volume is still mounted. Open RotorFS to reconnect it. Some in-progress changes might not have been saved." &&
                serverEndedStranded.body ==
                    "Studio ended the connection and the volume is still mounted. Eject it in Finder, then connect again." &&
                serverEndedUnresolved.title == "Connection Needs Attention" &&
                serverEndedUnresolved.body ==
                    "Studio ended the connection and RotorFS could not tell whether the volume is still mounted. Open RotorFS for details." &&
                serverEndedRevokedAbsent.body ==
                    "Studio ended the connection. The volume is no longer mounted. Pairing with Studio again makes its folders available." &&
                serverEndedRevokedPresent.body ==
                    "Studio ended the connection and the volume is still mounted. Eject it in Finder; pairing with Studio again makes its folders available." &&
                [readOnlyInterruption, presentInterruptionNotice,
                 unresolvedInterruption, strandedInterruptionNotice,
                 revokedAbsentInterruption, revokedResumableNotice]
                    .allSatisfy { !$0.body.contains("Studio ended") },
            "a Mac that ended the connection leads the banner, and every other cause keeps the plain sentence")
        // A restart is one event, so the volumes it found still mounted
        // share one notice: the folder and its Mac for one, the count for
        // several. A volume the restart's reading found gone or could not
        // read is the rare race between the inventory and that reading,
        // and keeps its own per-folder notice, so it is no part of this
        // one — not its count, not its write warning, not its event.
        func restartAdoption(
            _ outcome: RotorFSConnectionInterruptionMountOutcome,
            folder: String = "Studio Files",
            access: RotorFSWireAccess = .readOnly,
            trust: RotorFSConnectionInterruptionTrust = .standing,
            eventID: UUID = UUID()
        ) -> RotorFSConnectionRestartAdoption {
            RotorFSConnectionRestartAdoption(
                interruption: RotorFSConnectionInterruption(
                    eventID: eventID, connectionID: UUID(),
                    occurredAt: Date(timeIntervalSince1970: 4),
                    previousTransport: "rdma", cause: .agentRestarted,
                    mountOutcome: outcome,
                    detail: "RotorFS restarted and the volume is still mounted.",
                    resumable: false, sessionAccess: access,
                    diagnosticReason: .mountAdoptedAtAgentStart),
                access: access, trust: trust,
                subject: RotorFSConnectionInterruptionSubject(
                    folderName: folder, macName: "Studio",
                    macTrustID: firstTrustID))
        }
        let firstRestartEventID = UUID()
        let restartIdentifier = "connection-interruption.restart." +
            firstRestartEventID.uuidString.lowercased()
        let restartThread = "connection-interruption.restart"
        func restartNotice(
            _ adoptions: [RotorFSConnectionRestartAdoption]
        ) throws -> RotorFSConnectionInterruptionNotificationDescriptor {
            guard let descriptor = RotorFSTrustNotificationPublisher
                .restartDescriptor(for: adoptions) else {
                throw TestFailure(
                    description: "a restart that found a volume still mounted has a notice")
            }
            return descriptor
        }
        let oneRestart = try restartNotice([
            restartAdoption(.exactPresent, eventID: firstRestartEventID)])
        let oneRestartWriting = try restartNotice([
            restartAdoption(
                .exactPresent, access: .readWrite,
                eventID: firstRestartEventID)])
        let oneRestartRevoked = try restartNotice([
            restartAdoption(
                .exactPresent, trust: .removed(peerName: "Studio"),
                eventID: firstRestartEventID)])
        let severalRestart = try restartNotice([
            restartAdoption(.exactPresent, eventID: firstRestartEventID),
            restartAdoption(.exactPresent, folder: "Archive",
                            access: .readWrite),
            restartAdoption(.exactPresent, folder: "Renders"),
        ])
        let severalRestartRevoked = try restartNotice([
            restartAdoption(.exactPresent, eventID: firstRestartEventID),
            restartAdoption(.exactPresent, folder: "Archive",
                            trust: .removed(peerName: "Studio")),
        ])
        let racedRestart = try restartNotice([
            restartAdoption(.exactAbsent, folder: "Archive",
                            access: .readWrite),
            restartAdoption(.unproved, folder: "Renders",
                            access: .readWrite),
            restartAdoption(.exactPresent, eventID: firstRestartEventID),
        ])
        try check(
            oneRestart == RotorFSConnectionInterruptionNotificationDescriptor(
                identifier: restartIdentifier,
                title: "Connection Needs Attention",
                subtitle: "\u{201C}Studio Files\u{201D} from Studio",
                body: "RotorFS restarted and the volume is still mounted. Eject it in Finder, then connect again.",
                threadIdentifier: restartThread) &&
                oneRestartWriting.body == oneRestart.body +
                    " Some in-progress changes might not have been saved." &&
                oneRestartRevoked.body ==
                    "RotorFS restarted and the volume is still mounted. Eject it in Finder; pairing with Studio again makes its folders available." &&
                oneRestartRevoked.subtitle == oneRestart.subtitle,
            "one volume a restart found names its folder and Mac, and a trust that is gone ends the sentence at the eject")
        try check(
            severalRestart == RotorFSConnectionInterruptionNotificationDescriptor(
                identifier: restartIdentifier,
                title: "Connection Needs Attention",
                subtitle: "3 folders",
                body: "RotorFS restarted and the volumes are still mounted. Eject them in Finder, then connect again. Some in-progress changes might not have been saved.",
                threadIdentifier: restartThread) &&
                severalRestartRevoked.subtitle == "2 folders" &&
                severalRestartRevoked.body ==
                    "RotorFS restarted and the volumes are still mounted. Eject them in Finder.",
            "several volumes a restart found share one notice that counts them, warns once for any writer, and names no Connect when any trust is gone")
        try check(
            racedRestart == oneRestart &&
                RotorFSTrustNotificationPublisher.restartDescriptor(for: [
                    restartAdoption(.exactAbsent),
                    restartAdoption(.unproved),
                ]) == nil &&
                RotorFSTrustNotificationPublisher.restartDescriptor(
                    for: []) == nil,
            "a volume the restart found gone or could not read is no part of the restart notice")
        let restartNotices = [
            oneRestart, oneRestartWriting, oneRestartRevoked,
            severalRestart, severalRestartRevoked,
        ]
        try check(
            zip(restartNotices,
                ["RFS-362", "RFS-362", "RFS-364", "RFS-363", "RFS-365"])
                .allSatisfy { notice, code in
                    RotorFSReportCode.matching(notice.body)?.code == code &&
                        RotorFSReportCode.display(notice.body) == notice.body
                } &&
                RotorFSReportCode.rfs364.mac(in: oneRestartRevoked.body) ==
                    "Studio",
            "every restart notice body carries its own report code, and the removed trust's Mac is the code's Mac")
        try check(
            restartNotices.allSatisfy {
                !$0.body.contains("econnect") &&
                    !$0.body.contains("RotorFS unmounted")
            },
            "no restart notice names Reconnect or claims RotorFS unmounted a volume")
        let laterInterruption = RotorFSConnectionInterruption(
            eventID: UUID(), connectionID: sharedID,
            occurredAt: Date(timeIntervalSince1970: 3),
            previousTransport: "rdma", cause: .transportLost,
            mountOutcome: .exactAbsent,
            detail: "A later exact interruption.",
            resumable: false,
            diagnosticReason: .relayEnded)
        // Notifications off: the publisher completes each notification as
        // a suppressed success before it touches the notification center.
        let suppressedPublisher = RotorFSTrustNotificationPublisher(
            centerProvider: {
                fatalError("a suppressed notification reached the center")
            },
            notificationsEnabled: { false })
        final class SuppressedResults: @unchecked Sendable {
            private let lock = NSLock()
            private var texts = [String]()
            func record(_ result: RotorFSTrustNotificationResult) {
                lock.lock()
                texts.append(
                    "\(result.success) \(result.suppressed) \(result.message ?? "-")")
                lock.unlock()
            }
            var snapshot: [String] {
                lock.lock()
                defer { lock.unlock() }
                return texts
            }
        }
        let suppressedResults = SuppressedResults()
        suppressedPublisher.publish(
            interruption: laterInterruption, access: .readWrite,
            trust: .standing, subject: interruptionSubject
        ) { suppressedResults.record($0) }
        suppressedPublisher.publish(
            peer: peer, localFingerprint: fingerprint,
            publicationBegan: DispatchTime.now().uptimeNanoseconds
        ) { suppressedResults.record($0) }
        try check(
            suppressedResults.snapshot == [
                "true true RotorFS notifications are disabled.",
                "true true RotorFS notifications are disabled.",
            ],
            "a disabled Notifications preference suppresses every notification as a recorded success")
        // A restart's one notice goes through the same publisher. The
        // volumes it found gone or could not read go first, each on its
        // own, and only the restart notice answers the caller.
        let restartPublisher = RotorFSTrustNotificationPublisher(
            centerProvider: {
                fatalError("a suppressed restart notice reached the center")
            },
            notificationsEnabled: { false })
        let restartResults = SuppressedResults()
        let publishedRestart = [
            restartAdoption(.exactAbsent, folder: "Archive"),
            restartAdoption(.exactPresent, eventID: firstRestartEventID),
            restartAdoption(.exactPresent, folder: "Renders"),
        ]
        restartPublisher.publish(restartAdoptions: publishedRestart) {
            restartResults.record($0)
        }
        try check(
            restartResults.snapshot == [
                "true true RotorFS notifications are disabled.",
            ],
            "only a restart's one notice answers the caller")
        // The App Group is named by a key every bundle's Info.plist
        // carries, so the constant is pinned to that key's spelling.
        try check(
            RotorFSNotificationPreference.isEnabled(in: nil) &&
                RotorFSNotificationPreference.applicationGroupInfoDictionaryKey ==
                "RotorFSIPCApplicationGroup",
            "the Notifications preference defaults to enabled and lives in the App Group suite")
        // The shared-memory group has a key of its own, in the Agent's and
        // the extension's Info.plist. A sandboxed shared memory name is the
        // group, a slash and the object's name in 31 bytes, so the group's
        // length is pinned with its spelling. An unsigned build's key holds
        // the suffix without a team, which names no group, and neither does
        // this test's own bundle.
        let sharedMemoryGroup =
            RotorFSSharedMemoryGroup.identifier(from: "TEAMID1234.rotorfs")
        try check(
            RotorFSSharedMemoryGroup.infoDictionaryKey ==
                "RotorFSSharedMemoryGroup" &&
                sharedMemoryGroup == "TEAMID1234.rotorfs" &&
                31 - (sharedMemoryGroup?.utf8.count ?? 31) - 1 == 12 &&
                RotorFSSharedMemoryGroup.identifier(from: "rotorfs") == nil &&
                RotorFSSharedMemoryGroup.identifier(from: ".rotorfs") == nil &&
                RotorFSSharedMemoryGroup.identifier(
                    from: "TEAMID1234.com.dev7a.RotorFS.ipc") == nil &&
                RotorFSSharedMemoryGroup.identifier(from: "") == nil &&
                RotorFSSharedMemoryGroup.identifier(from: nil) == nil &&
                RotorFSSharedMemoryGroup.identifier(from: 7) == nil &&
                RotorFSSharedMemoryGroup.identifier(in: .main) == nil,
            "the shared-memory group is read from its own Info.plist key and leaves a name 12 bytes")
        // Only this process can ask macOS whether its notifications are
        // delivered, so the answer is remembered for the status reply. The
        // App reads these exact words.
        let authorizationCache = RotorFSNotificationAuthorizationCache()
        try check(
            authorizationCache.value == nil,
            "an Agent that has not asked yet reports no authorization")
        authorizationCache.record(.denied)
        try check(
            authorizationCache.value == "denied" &&
                RotorFSNotificationAuthorizationCache.value(for: .authorized)
                == "authorized" &&
                RotorFSNotificationAuthorizationCache.value(for: .denied)
                == "denied" &&
                RotorFSNotificationAuthorizationCache.value(
                    for: .notDetermined) == "notDetermined" &&
                RotorFSNotificationAuthorizationCache.value(for: .provisional)
                == "provisional",
            "the notification authorization the status carries names the four statuses a Mac app can hold")
        var deniedStatus = supervisor.status().status
        try check(
            try RotorFSServiceCoding.decodeReply(
                RotorFSServiceCoding.encode(RotorFSServiceReply(
                    success: true, message: nil, status: deniedStatus))
            ).status.notificationAuthorization == nil,
            "a status without an authorization answer decodes as none")
        deniedStatus.notificationAuthorization = authorizationCache.value
        try check(
            try RotorFSServiceCoding.decodeReply(
                RotorFSServiceCoding.encode(RotorFSServiceReply(
                    success: true, message: nil, status: deniedStatus))
            ).status.notificationAuthorization == "denied",
            "the service channel carries the notification authorization to the App")
        // RotorFS is the channel for an arriving trust request whenever
        // it is running, and the banner is the channel when it is not. The
        // Agent knows RotorFS is there from the app's own five-second
        // poll, and reads that poll against the moment the request was
        // proved. Two looks decide it, and neither withholds the banner
        // for good: the arrival asks whether anything is there to ask the
        // person, and one window later a second look asks what that
        // something did with it. The stamp goes down before the reply it
        // belongs to is delivered, so a poll answered with the request is
        // only ever a claim on the arrival, made good by the process
        // behind it still running when the window is out.
        let arrival: UInt64 = 100_000_000_000
        func poll(
            _ moment: UInt64, pid: pid_t = 501
        ) -> RotorFSAppPollRecord.Poll {
            RotorFSAppPollRecord.Poll(
                processIdentifier: pid, uptimeNanoseconds: moment)
        }
        // The one liveness the pure rules are given, driven here rather
        // than by a process to kill: the app is running, or it is gone.
        let running: (pid_t) -> Bool = { _ in true }
        let quit: (pid_t) -> Bool = { _ in false }
        func channel(
            lastPoll: RotorFSAppPollRecord.Poll?, at moment: UInt64 = arrival,
            isProcessRunning: (pid_t) -> Bool = { _ in true }
        ) -> RotorFSAppPollRecord.TrustNotificationChannel {
            RotorFSAppPollRecord.trustNotificationChannel(
                lastPoll: lastPoll, trustRequestedAt: moment,
                isProcessRunning: isProcessRunning)
        }
        try check(
            channel(lastPoll: nil) == .publishes,
            "a request that lands with no app poll behind it publishes the banner")
        try check(
            channel(lastPoll: poll(arrival - 15_000_000_000)) == .publishes,
            "a request that lands after three missed app polls publishes the banner")
        try check(
            channel(
                lastPoll: poll(arrival - 1), isProcessRunning: quit
            ) == .publishes &&
                channel(
                    lastPoll: poll(arrival), isProcessRunning: quit
                ) == .publishes,
            "a poll from a process that has already quit publishes the banner at once, however recent it is")
        try check(
            channel(
                lastPoll: poll(arrival - 14_999_999_999),
                isProcessRunning: running) == .deferred &&
                channel(
                    lastPoll: poll(arrival - 1), isProcessRunning: running
                ) == .deferred &&
                channel(
                    lastPoll: poll(arrival), isProcessRunning: running
                ) == .deferred &&
                channel(
                    lastPoll: poll(arrival + 1), isProcessRunning: running
                ) == .deferred,
            "a running app that polled inside the window is left the request for one window, whether or not its reply could have carried it")
        let appPollRecord = RotorFSAppPollRecord()
        try check(
            appPollRecord.lastPoll == nil,
            "an Agent no app has polled has no poll to leave a request to")
        appPollRecord.record(
            processIdentifier: 501, now: arrival - 10_000_000_000)
        appPollRecord.record(
            processIdentifier: 502, now: arrival - 5_000_000_000)
        try check(
            appPollRecord.lastPoll == RotorFSAppPollRecord.Poll(
                processIdentifier: 502,
                uptimeNanoseconds: arrival - 5_000_000_000),
            "the record keeps the app's last poll and the process that made it")
        try check(
            channel(lastPoll: appPollRecord.lastPoll) == .deferred &&
                channel(
                    lastPoll: appPollRecord.lastPoll,
                    at: arrival + 20_000_000_000) == .publishes,
            "an app that stopped polling gets its banners back")
        // The second look, one window on. An app that is still there has
        // polled three times by now, so the banner is withheld for exactly
        // one shape: a poll stamped at or after the arrival from a process
        // that is still running. That app was answered with the request
        // and lived to read it, or its next poll carries it.
        func publishesDeferred(
            lastPoll: RotorFSAppPollRecord.Poll?,
            isProcessRunning: (pid_t) -> Bool
        ) -> Bool {
            RotorFSAppPollRecord.publishesDeferredTrustNotification(
                lastPoll: lastPoll, trustRequestedAt: arrival,
                isProcessRunning: isProcessRunning)
        }
        try check(
            !publishesDeferred(
                lastPoll: poll(arrival), isProcessRunning: running) &&
                !publishesDeferred(
                    lastPoll: poll(arrival + 60_000_000_000),
                    isProcessRunning: running),
            "a running app that was answered with the arriving request keeps it, however late the look runs")
        try check(
            publishesDeferred(
                lastPoll: poll(arrival), isProcessRunning: quit) &&
                publishesDeferred(
                    lastPoll: poll(arrival + 1), isProcessRunning: quit),
            "an app stamped with a poll it never lived to be answered with publishes the banner after all")
        try check(
            publishesDeferred(
                lastPoll: poll(arrival - 1), isProcessRunning: running) &&
                publishesDeferred(
                    lastPoll: poll(arrival - 1), isProcessRunning: quit),
            "a deferred banner whose app never polled again publishes when the window is out, running or not")
        try check(
            publishesDeferred(lastPoll: nil, isProcessRunning: running),
            "a record emptied behind the deferral publishes the banner")
        try check(
            RotorFSAppPollRecord.appProcessHasQuit(
                processIdentifier: .max) &&
                !RotorFSAppPollRecord.appProcessHasQuit(
                    processIdentifier: ProcessInfo.processInfo
                        .processIdentifier),
            "a process the kernel no longer knows has quit, and a running one has not")
        // A banner leaves with the question it announces, and the one
        // window the removal cannot reach on its own is a publication
        // already in flight: the center has not accepted its request yet,
        // so there is nothing under the identifier to take back, and the
        // `add` that lands after delivers a banner over a request already
        // answered. So every ending is written down before it is acted on,
        // and the publication reads it once its own `add` has landed.
        let endedRequests = RotorFSAnnouncedTrustRequests()
        let publicationBegan: UInt64 = 100_000_000_000
        let announcedTrust = firstTrustID.uuidString.lowercased()
        let otherTrust = UUID().uuidString.lowercased()
        try check(
            !endedRequests.hasEndedSince(
                identifier: announcedTrust,
                publicationBegan: publicationBegan,
                now: publicationBegan + 1_000_000),
            "a request nobody has answered leaves the banner it announced standing")
        endedRequests.recordEnded(
            identifier: announcedTrust, now: publicationBegan + 500_000)
        try check(
            endedRequests.hasEndedSince(
                identifier: announcedTrust,
                publicationBegan: publicationBegan,
                now: publicationBegan + 1_000_000) &&
                !endedRequests.hasEndedSince(
                    identifier: otherTrust,
                    publicationBegan: publicationBegan,
                    now: publicationBegan + 1_000_000),
            "a request that ends while its banner is in flight is taken back, and only that request's banner")
        // The moment is what makes the answer: a Mac whose request was
        // withdrawn can ask again a second later, and the banner for that
        // second request must not be taken back for the answer somebody
        // gave the first.
        try check(
            !endedRequests.hasEndedSince(
                identifier: announcedTrust,
                publicationBegan: publicationBegan + 1_000_000,
                now: publicationBegan + 2_000_000),
            "an ending older than the publication belongs to a request that publication already supersedes")
        try check(
            !endedRequests.hasEndedSince(
                identifier: announcedTrust,
                publicationBegan: publicationBegan,
                now: publicationBegan + 500_000 +
                    RotorFSAnnouncedTrustRequests.memoryNanoseconds),
            "an ending older than the window covers no publication and is forgotten")
        for index in 0...RotorFSAnnouncedTrustRequests.capacity {
            endedRequests.recordEnded(
                identifier: "ended-\(index)",
                now: publicationBegan + 1_000_000 + UInt64(index))
        }
        try check(
            !endedRequests.hasEndedSince(
                identifier: "ended-0", publicationBegan: publicationBegan,
                now: publicationBegan + 2_000_000) &&
                endedRequests.hasEndedSince(
                    identifier:
                        "ended-\(RotorFSAnnouncedTrustRequests.capacity)",
                    publicationBegan: publicationBegan,
                    now: publicationBegan + 2_000_000),
            "the oldest ending goes when the record is full, and the latest is kept")
        // Two publications of one request whose completions land out of
        // order: the newer one removes the banner, the older one's late
        // `add` recreates it, and the older completion takes it back
        // again. Both answer yes to the same question, because the ending
        // is later than both and nothing began after it. A publication
        // that began after the ending is a new request's, and neither of
        // the old completions may touch its banner.
        let overlapping = RotorFSAnnouncedTrustRequests()
        overlapping.recordPublicationBegan(
            identifier: announcedTrust, now: publicationBegan)
        overlapping.recordPublicationBegan(
            identifier: announcedTrust, now: publicationBegan + 1_000_000)
        overlapping.recordEnded(
            identifier: announcedTrust, now: publicationBegan + 2_000_000)
        try check(
            overlapping.bannerBelongsToEndedRequest(
                identifier: announcedTrust,
                publicationBegan: publicationBegan,
                now: publicationBegan + 3_000_000) &&
                overlapping.bannerBelongsToEndedRequest(
                    identifier: announcedTrust,
                    publicationBegan: publicationBegan + 1_000_000,
                    now: publicationBegan + 3_000_000) &&
                !overlapping.bannerBelongsToEndedRequest(
                    identifier: otherTrust,
                    publicationBegan: publicationBegan,
                    now: publicationBegan + 3_000_000),
            "both publications of one ended request take the banner back, whichever completion lands last")
        overlapping.recordPublicationBegan(
            identifier: announcedTrust, now: publicationBegan + 4_000_000)
        try check(
            !overlapping.bannerBelongsToEndedRequest(
                identifier: announcedTrust,
                publicationBegan: publicationBegan,
                now: publicationBegan + 5_000_000) &&
                !overlapping.bannerBelongsToEndedRequest(
                    identifier: announcedTrust,
                    publicationBegan: publicationBegan + 1_000_000,
                    now: publicationBegan + 5_000_000) &&
                !overlapping.bannerBelongsToEndedRequest(
                    identifier: announcedTrust,
                    publicationBegan: publicationBegan + 4_000_000,
                    now: publicationBegan + 5_000_000),
            "a publication that began after the ending is a new request's, and no completion of the old one touches its banner")
        // The other end of the same race: a banner posted under an
        // identifier replaces whatever stood under it, so a publication
        // that began after this one owns what is standing there now and an
        // earlier publication's late `add` must not take it away. Only a
        // publication newer than the one asking counts; its own, and an
        // older one, leave the answer alone.
        let reasked = RotorFSAnnouncedTrustRequests()
        reasked.recordPublicationBegan(
            identifier: announcedTrust, now: publicationBegan)
        reasked.recordEnded(
            identifier: announcedTrust, now: publicationBegan + 500_000)
        try check(
            !reasked.laterPublicationBegan(
                identifier: announcedTrust, after: publicationBegan,
                now: publicationBegan + 1_000_000) &&
                !reasked.laterPublicationBegan(
                    identifier: otherTrust, after: publicationBegan,
                    now: publicationBegan + 1_000_000),
            "a publication took its own moment, or another Mac's, for a later one")
        reasked.recordPublicationBegan(
            identifier: announcedTrust, now: publicationBegan + 1_000_000)
        try check(
            reasked.hasEndedSince(
                identifier: announcedTrust,
                publicationBegan: publicationBegan,
                now: publicationBegan + 2_000_000) &&
                reasked.laterPublicationBegan(
                    identifier: announcedTrust, after: publicationBegan,
                    now: publicationBegan + 2_000_000) &&
                !reasked.laterPublicationBegan(
                    identifier: announcedTrust,
                    after: publicationBegan + 1_000_000,
                    now: publicationBegan + 2_000_000),
            "the banner a re-asked request delivered is taken back for the answer somebody gave the first")
        try check(
            !reasked.laterPublicationBegan(
                identifier: announcedTrust, after: publicationBegan,
                now: publicationBegan + 1_000_000 +
                    RotorFSAnnouncedTrustRequests.memoryNanoseconds),
            "a publication older than the window covers no banner and is forgotten")
        try write(
            [requestingPeer, requestingPeer, secondPeer], to: peersURL)
        var rejectedAmbiguousNotificationPeer = false
        do {
            _ = try supervisor.validatedPendingTrustRequestForNotification(
                trustID: firstTrustID)
        } catch {
            rejectedAmbiguousNotificationPeer = true
        }
        try check(
            rejectedAmbiguousNotificationPeer,
            "notification validation rejects duplicate trust UUIDs")
        // An epoch that is not an unanswered request is never announced:
        // the trust that became active was answered by the person here,
        // and a prepared epoch this Mac started is that person waiting.
        let answeredNotificationPeer = RotorFSTrustedPeer(
            id: peer.id, displayName: peer.displayName,
            fingerprint: peer.fingerprint, state: .prepared,
            createdAt: peer.createdAt, activatedAt: nil,
            revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
            routeHints: peer.routeHints,
            pendingApproval: .awaitingRemoteApproval)
        var rejectedSettledNotificationPeers = 0
        for settled in [peer, answeredNotificationPeer] {
            try write([settled, secondPeer], to: peersURL)
            do {
                _ = try supervisor
                    .validatedPendingTrustRequestForNotification(
                        trustID: firstTrustID)
            } catch {
                rejectedSettledNotificationPeers += 1
            }
        }
        try check(
            rejectedSettledNotificationPeers == 2,
            "notification validation rejects an active trust and one this Mac is waiting on")
        try write([requestingPeer, secondPeer], to: peersURL)
        try check(
            try supervisor.validatedPendingTrustRequestForNotification(
                trustID: firstTrustID).peer == requestingPeer,
            "notification peer validation recovers from signed inventory")
        try write([peer, secondPeer], to: peersURL)
        try check(
            reply.status.peerControl.state == .running &&
                reply.status.peerControl.processIdentifier != nil,
            "the persistent signed peer-control service is supervised independently")
        try check(
            reply.status.presentationError == nil,
            "presentation inventory has no false error")
        try waitUntil("configured share starts automatically") {
            supervisor.status().status.shares[0].state == .running
        }
        try check(
            reply.status.connections[0].state == .stopped,
            "saved connection does not auto-mount")
        try waitUntil("share command is recorded") {
            let values = try? commands(at: logURL)
            return values?.contains("peer-control|serve") == true &&
                values?.contains("share|\(sharedID.uuidString.lowercased())") == true
        }
        try check(
            try commands(at: logURL).contains(
                "share|\(sharedID.uuidString.lowercased())"),
            "agent launches the share's hosted session by its UUID")
        try waitUntil("two authenticated share sessions are mapped") {
            supervisor.status().status.shares.first?.runtimeSessions ==
                runtimeSessions
        }
        let newlySavedConnection = RotorFSConnectionRecord(
            id: UUID(), peerTrustID: secondTrustID,
            remoteShareID: UUID(),
            cachedPeerName: "Studio Backup",
            cachedShareName: "Archive", cachedPort: 19_821,
            mountPath: "/Volumes/Newly Saved Link", mounted: false,
            cachedAccess: .readOnly,
            catalogObservedAt: Date(timeIntervalSince1970: 2),
            trustState: "active", runtimeTransport: nil, routeClass: nil)
        try write([connection, newlySavedConnection], to: connectionsURL)
        reply = supervisor.reloadConnection(id: newlySavedConnection.id)
        try check(
            reply.success && reply.status.connections.first {
                $0.connection.id == newlySavedConnection.id
            }?.state == .stopped,
            "UUID connection reload imports a newly saved exact connection")
        try write([connection], to: connectionsURL)
        reply = supervisor.reload()
        try check(
            reply.success && reply.status.connections.count == 1 &&
                reply.status.connections[0].connection.id == sharedID,
            "inventory reload removes the stopped import fixture")
        let runtimeStatus = supervisor.status().status.shares[0]
        try check(
            runtimeStatus.runtimeSessionError == nil,
            "confirmed runtime sessions are available")
        let unavailablePerformance = supervisor.performance()
        try check(
            unavailablePerformance.state == .unavailable &&
                unavailablePerformance.counters.isEmpty &&
                unavailablePerformance.transports == ["mixed"],
            "active transport remains truthful when counters are unavailable")
        let decodedPerformance = try JSONDecoder().decode(
            RotorFSServicePerformanceSnapshot.self,
            from: RotorFSServiceCoding.encode(unavailablePerformance))
        try check(
            decodedPerformance == unavailablePerformance,
            "XPC coding preserves independent performance transport state")
        let contractCompletion: UInt64 = 123_456_789
        let contractSource = UUID()
        let contractSession = UUID()
        let contractPerformance = RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: contractCompletion + 1,
            state: .disconnected,
            counters: [
                RotorFSServicePerformanceCounter(
                    sourceID: contractSource,
                    sessionID: contractSession, kind: .share,
                    readBytes: 100, writtenBytes: 400,
                    completedAtNanoseconds: contractCompletion - 1,
                    isFinal: false),
                RotorFSServicePerformanceCounter(
                    sourceID: contractSource,
                    sessionID: contractSession, kind: .share,
                    readBytes: 123, writtenBytes: 456,
                    completedAtNanoseconds: contractCompletion,
                    isFinal: true),
            ],
            transports: [], detail: nil)
        let decodedContractPerformance = try JSONDecoder().decode(
            RotorFSServicePerformanceSnapshot.self,
            from: RotorFSServiceCoding.encode(contractPerformance))
        try check(
            decodedContractPerformance == contractPerformance &&
                decodedContractPerformance.counters[0]
                    .completedAtNanoseconds == contractCompletion - 1 &&
                !decodedContractPerformance.counters[0].isFinal &&
                decodedContractPerformance.counters[1]
                    .completedAtNanoseconds == contractCompletion,
            "XPC coding preserves baseline and final checkpoint timestamps")
        let unavailableRuntimeStatus = RotorFSServiceShareStatus(
            share: share, state: .running, processIdentifier: 1,
            detail: nil)
        let emptyRuntimeStatus = RotorFSServiceShareStatus(
            share: share, state: .running, processIdentifier: 1,
            detail: nil, runtimeSessions: [])
        try check(
            unavailableRuntimeStatus.runtimeSessions == nil &&
                emptyRuntimeStatus.runtimeSessions == [],
            "nil runtime inventory remains distinct from confirmed empty")
        let runtimeCoding = RotorFSServiceCoding.encode(supervisor.status())
        let decodedRuntimeCoding = try RotorFSServiceCoding.decodeReply(
            runtimeCoding)
        try check(
            decodedRuntimeCoding.status.shares[0].runtimeSessions ==
                runtimeSessions,
            "XPC coding preserves authenticated runtime sessions")

        let sharePID = runtimeStatus.processIdentifier
        setenv("ROTORFS_TEST_SERVICE_PERSISTENCE_FAIL", "true", 1)
        reply = supervisor.stopShare(id: sharedID)
        unsetenv("ROTORFS_TEST_SERVICE_PERSISTENCE_FAIL")
        try check(
            !reply.success &&
                reply.status.shares[0].share.desiredState == .running &&
                reply.status.shares[0].state == .running &&
                reply.status.shares[0].processIdentifier == sharePID &&
                reply.message?.contains("runtime was left unchanged") == true,
            "persistence failure preserves prior durable and runtime state")
        setenv(
            "ROTORFS_TEST_SERVICE_REPLY_FAIL_AFTER_PERSIST", "true", 1)
        reply = supervisor.stopShare(id: sharedID)
        unsetenv("ROTORFS_TEST_SERVICE_REPLY_FAIL_AFTER_PERSIST")
        try check(
            reply.success &&
                reply.status.shares[0].share.desiredState == .stopped &&
                reply.message?.contains(
                    "inventory confirmed the saved intent") == true,
            "lost mutation reply recovers from the durable saved inventory")
        try waitUntil("recovered durable stop reaches runtime") {
            supervisor.status().status.shares[0].state == .stopped
        }
        reply = supervisor.startShare(id: sharedID)
        try check(reply.success, "restart after recovered durable stop")
        try waitUntil("restart after recovered durable stop runs") {
            let status = supervisor.status().status.shares[0]
            return status.state == .running &&
                status.runtimeSessions == runtimeSessions &&
                status.runtimeSessionError == nil
        }
        let peersBeforeDisconnect = try Data(contentsOf: peersURL)
        reply = supervisor.startConnection(id: sharedID)
        try check(reply.success, "start the outbound mount by UUID")
        try waitUntil("outbound mount is active before peer disconnect") {
            let status = supervisor.status().status.connections[0]
            return status.state == .running && status.connection.mounted
        }
        let controlsBeforePeerDisconnect = try controlRequests(
            at: controlLogURL).count
        reply = supervisor.disconnectPeer(trustID: firstTrustID)
        try check(reply.success, "disconnect one exact peer trust epoch")
        try check(
            reply.status.connections[0].state == .stopped &&
                !reply.status.connections[0].connection.mounted &&
                reply.status.shares[0].state == .running &&
                reply.status.shares[0].runtimeSessions == [runtimeSessions[1]],
            "peer disconnect unmounts matching outbound state and preserves unrelated inbound state")
        let peerDisconnectRequests = try controlRequests(at: controlLogURL)
        try check(
            peerDisconnectRequests.count == controlsBeforePeerDisconnect + 1 &&
                peerDisconnectRequests.last?["bytes"] as? Int == 188 &&
                peerDisconnectRequests.last?["magic"] as? Int == 0x5253_4643 &&
                peerDisconnectRequests.last?["version"] as? Int == 2 &&
                peerDisconnectRequests.last?["command"] as? Int == 1 &&
                peerDisconnectRequests.last?["shareID"] as? String ==
                    sharedID.uuidString.lowercased() &&
                peerDisconnectRequests.last?["trustID"] as? String ==
                    firstTrustID.uuidString.lowercased() &&
                peerDisconnectRequests.last?["clientFingerprint"] as? String ==
                    firstRuntimeFingerprint &&
                peerDisconnectRequests.last?["rdmaDevice"] as? String ==
                    "rdma_en3",
            "peer disconnect uses the exact 188-byte v2 trust-epoch and device control wire")
        try check(
            try Data(contentsOf: peersURL) == peersBeforeDisconnect,
            "peer disconnect preserves saved trust")

        let controlsBeforeUnknownPeer = peerDisconnectRequests.count
        reply = supervisor.disconnectPeer(trustID: UUID())
        try check(
            !reply.success &&
                (try controlRequests(at: controlLogURL)).count ==
                    controlsBeforeUnknownPeer,
            "an unknown trust epoch is rejected before runtime mutation")

        let thirdTrustID = UUID()
        let thirdFingerprint = String(repeating: "d", count: 64)
        let thirdPeer = RotorFSTrustedPeer(
            id: thirdTrustID, displayName: "New Peer",
            fingerprint: thirdFingerprint, state: .active,
            createdAt: trustCreatedAt, activatedAt: trustCreatedAt,
            revokedAt: nil,
            remoteRevocationAcknowledgedAt: nil,
            routeHints: [RotorFSPeerRouteHint(
                host: "new.local", controlPort: 19_819,
                directAddress: "10.0.20.3", rdmaDevice: "rdma_en5",
                authenticatedAt: trustCreatedAt)])
        try write([share, secondShare], to: sharesURL)
        reply = supervisor.reload()
        try check(reply.success, "add a second running share for peer activation")
        try waitUntil("both shares run before peer activation") {
            let shares = supervisor.status().status.shares
            return shares.count == 2 && shares.allSatisfy { $0.state == .running }
        }
        try write([peer, secondPeer, thirdPeer], to: peersURL)
        try Data("timeout:\(secondShare.id.uuidString.lowercased())".utf8)
            .write(to: controlModeURL)
        let controlsBeforeActivation = try controlRequests(
            at: controlLogURL).count
        // The second share keeps its answer back, so the Agent waits for
        // it with a deadline that has already passed. The other share's
        // answer always ends its own wait: an answer that came after its
        // deadline would reach that share's events as an unexpected
        // control result and mark its sessions stale.
        supervisor.peerControlExpiredShareTestID = secondShare.id
        reply = supervisor.reconcilePeerTrust(trustID: thirdTrustID)
        supervisor.peerControlExpiredShareTestID = nil
        try check(
            !reply.success &&
                (reply.message ?? "").contains(
                    "share \(secondShare.id.uuidString.lowercased()) timed out confirming the peer add") &&
                !(reply.message ?? "").contains(sharedID.uuidString.lowercased()),
            "report one uncertain share while activating an exact trust epoch")
        // The reply names the trust and the share for the log. A person
        // is shown RFS-435's sentence in its place.
        try check(
            (reply.message ?? "").contains(
                thirdTrustID.uuidString.lowercased()) &&
                RotorFSReportCode.matching(reply.message ?? "")?.code ==
                    "RFS-435" &&
                RotorFSReportCode.display(reply.message ?? "") ==
                    RotorFSReportCode.shownAs["RFS-435"],
            "an incomplete reconciliation is shown as its authored sentence")
        // A share logs a request once it has read the request and its
        // mode, which the passed deadline does not wait for, so clearing
        // the mode below cannot reach the held share's answer.
        try waitUntil("both running shares read the activation request") {
            ((try? controlRequests(at: controlLogURL))?.count ?? 0) >=
                controlsBeforeActivation + 2
        }
        var peerControlRequests = try controlRequests(at: controlLogURL)
        let activationRequests = Array(peerControlRequests.suffix(2))
        try check(
            activationRequests.count == 2 &&
                activationRequests.allSatisfy {
                    $0["command"] as? Int == 2 &&
                        $0["trustID"] as? String ==
                            thirdTrustID.uuidString.lowercased() &&
                        $0["clientFingerprint"] as? String == thirdFingerprint &&
                        $0["rdmaDevice"] as? String == "rdma_en5"
                } &&
                Set(activationRequests.compactMap {
                    $0["shareID"] as? String
                }) == Set([
                    sharedID.uuidString.lowercased(),
                    secondShare.id.uuidString.lowercased(),
                ]),
            "trust activation targets every running share with the exact epoch and fingerprint")
        // An uncertain add is already fail-closed (the peer stays
        // denied), so no share is stopped; the activation owner retries.
        try waitUntil("an uncertain add keeps every share serving") {
            let shares = supervisor.status().status.shares
            return shares.count == 2 &&
                shares.allSatisfy { $0.state == .running }
        }
        try Data().write(to: controlModeURL)
        reply = supervisor.reconcilePeerTrust(trustID: thirdTrustID)
        try check(
            reply.success,
            "activation reconciliation converges after the add timeout clears")
        reply = supervisor.stopShare(id: secondShare.id)
        try check(reply.success, "stop the second share before removing it")
        try waitUntil("the second share stops before inventory removal") {
            supervisor.status().status.shares.first {
                $0.share.id == secondShare.id
            }?.state == .stopped
        }
        try write([share], to: sharesURL)
        reply = supervisor.reload()
        try check(
            reply.success && reply.status.shares.count == 1 &&
                reply.status.shares[0].share.id == sharedID &&
                reply.status.shares[0].state == .running,
            "removing the stopped fixture preserves the successfully updated share")

        let revokingSecondPeer = RotorFSTrustedPeer(
            id: secondPeer.id, displayName: secondPeer.displayName,
            fingerprint: secondPeer.fingerprint, state: .revoking,
            createdAt: secondPeer.createdAt,
            activatedAt: secondPeer.activatedAt, revokedAt: nil,
            remoteRevocationAcknowledgedAt: nil,
            routeHints: secondPeer.routeHints)
        try write([peer, revokingSecondPeer, thirdPeer], to: peersURL)
        reply = supervisor.reconcilePeerTrust(trustID: secondTrustID)
        try check(
            reply.success && reply.status.shares[0].runtimeSessions == [],
            "revocation removes the exact blocked epoch and disconnects its session")
        peerControlRequests = try controlRequests(at: controlLogURL)
        try check(
            peerControlRequests.last?["command"] as? Int == 3 &&
                peerControlRequests.last?["trustID"] as? String ==
                    secondTrustID.uuidString.lowercased() &&
                peerControlRequests.last?["clientFingerprint"] as? String ==
                    secondRuntimeFingerprint &&
                peerControlRequests.last?["rdmaDevice"] as? String ==
                    "rdma_en4",
            "revocation sends the exact epoch removal only after signed state is revoking")

        try write([peer, secondPeer, thirdPeer], to: peersURL)
        reply = supervisor.reloadShare(id: sharedID)
        try check(reply.success, "reload share after peer runtime operations")
        try waitUntil("runtime sessions recover before malformed event") {
            let status = supervisor.status().status.shares[0]
            return status.state == .running &&
                status.runtimeSessions == runtimeSessions &&
                status.runtimeSessionError == nil
        }
        setenv("ROTORFS_TEST_SERVICE_MALFORMED_SESSION_EVENT", "true", 1)
        reply = supervisor.reloadShare(id: sharedID)
        try check(reply.success, "reload share with malformed runtime event")
        try waitUntil("malformed runtime event marks sessions stale") {
            let status = supervisor.status().status.shares[0]
            return status.runtimeSessions == [runtimeSessions[0]] &&
                status.runtimeSessionError?.contains("invalid") == true
        }
        try check(
            supervisor.status().status.shares[0].runtimeSessionError != nil,
            "a later valid session event cannot clear an incomplete baseline")
        unsetenv("ROTORFS_TEST_SERVICE_MALFORMED_SESSION_EVENT")
        let startsBeforeStaleRefresh = try commands(at: logURL)
            .filter { $0 == "share|\(sharedID.uuidString.lowercased())" }.count
        reply = supervisor.reload()
        try check(
            reply.success &&
                reply.message?.contains(
                    "Restarting 1 share(s) to rebuild authenticated session state.") == true,
            "inventory refresh restarts a running share with stale sessions")
        try waitUntil("runtime sessions recover after malformed event") {
            let status = supervisor.status().status.shares[0]
            let starts = try? commands(at: logURL)
                .filter { $0 == "share|\(sharedID.uuidString.lowercased())" }.count
            return starts == startsBeforeStaleRefresh + 1 &&
                status.state == .running &&
                status.runtimeSessions == runtimeSessions &&
                status.runtimeSessionError == nil
        }

        setenv("ROTORFS_TEST_SERVICE_RUNTIME_SESSIONS", "[]", 1)
        reply = supervisor.reloadShare(id: sharedID)
        try check(reply.success, "reload share with no authenticated sessions")
        try waitUntil("share confirms a clean empty runtime session set") {
            let status = supervisor.status().status.shares[0]
            return status.state == .running &&
                status.runtimeSessions == [] &&
                status.runtimeSessionError == nil
        }
        // Discard the terminal outcome from the populated epoch stopped above.
        _ = supervisor.performance()
        let cleanEmptyPerformance = supervisor.performance()
        try check(
            cleanEmptyPerformance.state == .disconnected &&
                cleanEmptyPerformance.counters.isEmpty &&
                cleanEmptyPerformance.transports.isEmpty,
            "a confirmed empty share remains disconnected")

        setenv("ROTORFS_TEST_SERVICE_MALFORMED_SESSION_EVENT", "true", 1)
        reply = supervisor.reloadShare(id: sharedID)
        try check(reply.success,
                  "reload empty share with an invalid first session event")
        try waitUntil("empty runtime session state becomes stale") {
            let status = supervisor.status().status.shares[0]
            return status.state == .running &&
                status.runtimeSessions == [] &&
                status.runtimeSessionError?.contains("invalid") == true
        }
        let staleEmptyPerformance = supervisor.performance()
        try check(
            staleEmptyPerformance.state == .unavailable &&
                staleEmptyPerformance.counters.isEmpty &&
                staleEmptyPerformance.transports.isEmpty &&
                staleEmptyPerformance.detail?.contains("Studio Files") == true &&
                !staleEmptyPerformance.discardedCheckpoints,
            "an unparsed first session keeps empty share telemetry unavailable, with the checkpoints the Agent holds untouched")

        unsetenv("ROTORFS_TEST_SERVICE_MALFORMED_SESSION_EVENT")
        setenv(
            "ROTORFS_TEST_SERVICE_RUNTIME_SESSIONS",
            String(decoding: runtimeSessionData, as: UTF8.self), 1)
        reply = supervisor.reloadShare(id: sharedID)
        try check(reply.success,
                  "reload share after empty stale session coverage")
        try waitUntil("runtime sessions recover after empty stale coverage") {
            let status = supervisor.status().status.shares[0]
            return status.state == .running &&
                status.runtimeSessions == runtimeSessions &&
                status.runtimeSessionError == nil
        }

        try write([share, secondShare], to: sharesURL)
        reply = supervisor.reload()
        try check(reply.success, "add an unaffected share for access changes")
        try waitUntil("both access-change shares are running") {
            let shares = supervisor.status().status.shares
            return shares.count == 2 && shares.allSatisfy {
                $0.state == .running && $0.processIdentifier != nil
            } && shares.first {
                $0.share.id == secondShare.id
            }?.runtimeSessions != nil
        }
        let unaffectedBeforeAccess = supervisor.status().status.shares.first {
            $0.share.id == secondShare.id
        }
        try check(
            unaffectedBeforeAccess?.processIdentifier != nil,
            "record the unaffected share process before changing access")
        try Data().write(to: logURL)
        let readOnlyShare = RotorFSShareRecord(
            id: share.id, name: share.name, path: share.path,
            port: share.port, access: .readOnly,
            desiredState: .running)
        let accessPause = supervisor.pauseShare(id: sharedID)
        let pausedReadWriteShare = accessPause.status.shares.first {
            $0.share.id == sharedID
        }
        let unaffectedAfterPause = accessPause.status.shares.first {
            $0.share.id == secondShare.id
        }
        try check(
            accessPause.success && accessPause.pauseToken != nil &&
                pausedReadWriteShare?.share.access == .readWrite &&
                pausedReadWriteShare?.state == .stopped &&
                pausedReadWriteShare?.processIdentifier == nil,
            "confirm the old read-write process exited before saving read-only access")
        try check(
            unaffectedAfterPause?.state == .running &&
                unaffectedAfterPause?.processIdentifier ==
                    unaffectedBeforeAccess?.processIdentifier &&
                unaffectedAfterPause?.runtimeSessions ==
                    unaffectedBeforeAccess?.runtimeSessions,
            "access pause preserves the unrelated share process and sessions")
        let unownedReload = supervisor.reloadShare(id: sharedID)
        try check(
            !unownedReload.success &&
                unownedReload.status.shares.first {
                    $0.share.id == sharedID
                }.map {
                    $0.state == .stopped && $0.processIdentifier == nil
                } == true,
            "an unrelated reload cannot clear an access maintenance pause")
        try write([readOnlyShare, secondShare], to: sharesURL)
        reply = supervisor.reloadShare(
            id: sharedID, pauseToken: accessPause.pauseToken)
        let runningReadOnlyShare = reply.status.shares.first {
            $0.share.id == sharedID
        }
        let unaffectedAfterReadOnly = reply.status.shares.first {
            $0.share.id == secondShare.id
        }
        try check(
            reply.success && reply.pauseToken == accessPause.pauseToken &&
                runningReadOnlyShare?.state == .running &&
                runningReadOnlyShare?.processIdentifier != nil &&
                runningReadOnlyShare?.share.access == .readOnly &&
                runningReadOnlyShare?.runtimeSessions != nil,
            "confirm the read-only replacement is ready before reload success")
        try check(
            unaffectedAfterReadOnly?.state == .running &&
                unaffectedAfterReadOnly?.processIdentifier ==
                    unaffectedBeforeAccess?.processIdentifier &&
                unaffectedAfterReadOnly?.runtimeSessions ==
                    unaffectedBeforeAccess?.runtimeSessions,
            "access restart affects only the selected share")

        let failurePause = supervisor.pauseShare(id: sharedID)
        let stoppedBeforeFailedReload = failurePause.status.shares.first {
            $0.share.id == sharedID
        }
        try check(
            failurePause.success && failurePause.pauseToken != nil &&
                stoppedBeforeFailedReload?.state == .stopped &&
                stoppedBeforeFailedReload?.processIdentifier == nil,
            "confirm the exact share is stopped before a failing reload")
        try write([share, secondShare], to: sharesURL)
        let startsBeforeFailedReload = try commands(at: logURL)
            .filter { $0 == "share|\(sharedID.uuidString.lowercased())" }.count
        // The share's retries are taken from the supervisor's clock, so a
        // retry it scheduled is seen whenever it would come due.
        let failedReloadRetries = RotorFSTestSupervisorTimers {
            $0 == .shareRetry && $1 == sharedID
        }
        supervisor.timerTestScheduler = failedReloadRetries.scheduler
        setenv(
            "ROTORFS_TEST_SERVICE_SHARE_START_FAIL",
            sharedID.uuidString.lowercased(), 1)
        reply = supervisor.reloadShare(
            id: sharedID, pauseToken: failurePause.pauseToken)
        unsetenv("ROTORFS_TEST_SERVICE_SHARE_START_FAIL")
        let failedReloadShare = reply.status.shares.first {
            $0.share.id == sharedID
        }
        let unaffectedAfterFailure = reply.status.shares.first {
            $0.share.id == secondShare.id
        }
        try check(
            !reply.success && failedReloadShare?.state == .stopped &&
                failedReloadShare?.processIdentifier == nil &&
                failedReloadShare?.share.access == .readWrite,
            "return an injected restart failure synchronously and leave the share stopped")
        try check(
            unaffectedAfterFailure?.state == .running &&
                unaffectedAfterFailure?.processIdentifier ==
                    unaffectedBeforeAccess?.processIdentifier &&
                unaffectedAfterFailure?.runtimeSessions ==
                    unaffectedBeforeAccess?.runtimeSessions,
            "failed access restart preserves the unrelated share")
        // The reply came after the failure was handled on the supervisor
        // queue, where a retry would have been scheduled; the status is
        // read behind it.
        try check(
            supervisor.status().status.shares.first {
                $0.share.id == sharedID
            }?.state == .stopped &&
                failedReloadRetries.delays(.shareRetry).isEmpty &&
                (try commands(at: logURL))
                    .filter { $0 == "share|\(sharedID.uuidString.lowercased())" }
                    .count == startsBeforeFailedReload + 1,
            "a failed explicit reload does not retry the affected share")
        supervisor.timerTestScheduler = nil
        reply = supervisor.reloadShare(id: sharedID)
        let recoveredReadWriteShare = reply.status.shares.first {
            $0.share.id == sharedID
        }
        try check(
            reply.success && recoveredReadWriteShare?.state == .running &&
                recoveredReadWriteShare?.processIdentifier != nil &&
                recoveredReadWriteShare?.share.access == .readWrite &&
                recoveredReadWriteShare?.runtimeSessions != nil,
            "confirm a later read-write replacement is ready before success")

        let ownershipPause = supervisor.pauseShare(id: sharedID)
        guard let ownershipToken = ownershipPause.pauseToken else {
            throw TestFailure(
                description: "access maintenance pause returns an exact token")
        }
        try check(
            ownershipPause.success && ownershipPause.status.shares.first {
                $0.share.id == sharedID
            }.map {
                $0.state == .stopped && $0.processIdentifier == nil
            } == true,
            "confirm exact ownership starts from a stopped share")
        reply = supervisor.reloadShare(
            id: sharedID, pauseToken: ownershipToken + "-stale")
        try check(
            !reply.success && reply.status.shares.first {
                $0.share.id == sharedID
            }.map {
                $0.state == .stopped && $0.processIdentifier == nil
            } == true,
            "a stale access token fails closed with the selected share stopped")
        try check(
            reply.status.shares.first {
                $0.share.id == secondShare.id
            }?.processIdentifier == unaffectedBeforeAccess?.processIdentifier,
            "a stale access token does not affect another share")
        reply = supervisor.reloadShare(id: sharedID)
        try check(
            !reply.success,
            "a tokenless reload cannot bypass the still-held maintenance pause")
        reply = supervisor.reloadShare(
            id: sharedID, pauseToken: ownershipToken)
        try check(
            reply.success &&
                reply.status.shares.first {
                $0.share.id == sharedID
            }.map {
                $0.state == .running && $0.processIdentifier != nil
            } == true,
            "an explicit reload can recover after stale ownership fails closed")

        let ambiguousPause = supervisor.pauseShare(id: sharedID)
        guard let ambiguousToken = ambiguousPause.pauseToken else {
            throw TestFailure(
                description: "ambiguous configuration coverage needs an exact pause token")
        }
        let ambiguous = supervisor.markShareConfigurationAmbiguous(
            id: sharedID, pauseToken: ambiguousToken,
            detail: "injected ambiguous configuration commit")
        try check(
            ambiguous.success && ambiguous.pauseToken == ambiguousToken &&
                ambiguous.status.inventoryError ==
                    "injected ambiguous configuration commit" &&
                ambiguous.status.shares.first {
                    $0.share.id == sharedID
                }.map {
                    $0.state == .stopped && $0.processIdentifier == nil
                } == true,
            "an ambiguous configuration commit did not keep the exact share stopped with unavailable inventory")
        let blockedAmbiguousResume = supervisor.resumeShare(
            id: sharedID, pauseToken: ambiguousToken)
        try check(
            !blockedAmbiguousResume.success &&
                blockedAmbiguousResume.status.shares.first {
                    $0.share.id == sharedID
                }?.state == .stopped,
            "unavailable inventory did not block a paused share restart")
        reply = supervisor.reload()
        try check(
            reply.success && reply.status.inventoryError == nil &&
                reply.status.shares.first {
                    $0.share.id == sharedID
                }?.state == .stopped,
            "a full inventory reload did not preserve the exact maintenance pause")
        reply = supervisor.resumeShare(
            id: sharedID, pauseToken: ambiguousToken)
        try check(
            reply.success && reply.pauseToken == ambiguousToken,
            "the exact maintenance owner could not resume after inventory recovery")
        try waitUntil("ambiguous configuration recovery becomes ready") {
            supervisor.status().status.shares.first {
                $0.share.id == sharedID
            }.map {
                $0.state == .running && $0.processIdentifier != nil
            } == true
        }

        let stoppedAccessPause = supervisor.pauseShare(id: sharedID)
        try check(
            stoppedAccessPause.success &&
                stoppedAccessPause.pauseToken != nil &&
                stoppedAccessPause.status.shares.first {
                    $0.share.id == sharedID
                }?.state == .stopped,
            "stop the selected share before durable stopped access coverage")
        let stoppedReadOnlyShare = RotorFSShareRecord(
            id: share.id, name: share.name, path: share.path,
            port: share.port, access: .readOnly,
            desiredState: .stopped)
        try write([stoppedReadOnlyShare, secondShare], to: sharesURL)
        reply = supervisor.reloadShare(
            id: sharedID, pauseToken: stoppedAccessPause.pauseToken)
        try check(
            reply.success &&
                reply.pauseToken == stoppedAccessPause.pauseToken &&
                reply.status.shares.first {
                $0.share.id == sharedID
            }.map {
                $0.state == .stopped && $0.processIdentifier == nil &&
                    $0.share.access == .readOnly &&
                    $0.share.desiredState == .stopped
            } == true,
            "reload saved access while the selected share remains stopped")
        let alreadyStoppedPause = supervisor.pauseShare(id: sharedID)
        try check(
            alreadyStoppedPause.success &&
                alreadyStoppedPause.pauseToken != nil &&
                alreadyStoppedPause.status.shares.first {
                    $0.share.id == sharedID
                }?.state == .stopped,
            "an already stopped share receives exact maintenance ownership")
        let stoppedReadWriteShare = RotorFSShareRecord(
            id: share.id, name: share.name, path: share.path,
            port: share.port, access: .readWrite,
            desiredState: .stopped)
        try write([stoppedReadWriteShare, secondShare], to: sharesURL)
        reply = supervisor.reloadShare(
            id: sharedID, pauseToken: alreadyStoppedPause.pauseToken)
        let unaffectedAfterStoppedChange = reply.status.shares.first {
            $0.share.id == secondShare.id
        }
        try check(
            reply.success &&
                reply.pauseToken == alreadyStoppedPause.pauseToken &&
                reply.status.shares.first {
                $0.share.id == sharedID
            }.map {
                $0.state == .stopped && $0.processIdentifier == nil &&
                    $0.share.access == .readWrite &&
                    $0.share.desiredState == .stopped
            } == true,
            "a stopped share changes access and stays stopped")
        try check(
            unaffectedAfterStoppedChange?.state == .running &&
                unaffectedAfterStoppedChange?.processIdentifier ==
                    unaffectedBeforeAccess?.processIdentifier &&
                unaffectedAfterStoppedChange?.runtimeSessions ==
                    unaffectedBeforeAccess?.runtimeSessions,
            "stopped access mutation preserves the unrelated share")

        try write([share, secondShare], to: sharesURL)
        reply = supervisor.reloadShare(id: sharedID)
        try check(
            reply.success && reply.status.shares.first {
                $0.share.id == sharedID
            }?.state == .running,
            "restore the selected running share after access coverage")
        try write([share], to: sharesURL)
        reply = supervisor.reload()
        try waitUntil("removed access fixture reaches terminal stop proof") {
            supervisor.status().status.shares.count == 1
        }
        let removedAccessStatus = supervisor.status()
        try check(
            reply.success && removedAccessStatus.status.shares.count == 1 &&
                removedAccessStatus.status.shares[0].share.id == sharedID &&
                removedAccessStatus.status.shares[0].state == .running,
            "remove the unaffected access fixture")

        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_PEER",
            "Authenticated Studio", 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_SHARE",
            "Authenticated Studio Files", 1)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_ACCESS", "read_only", 1)
        reply = supervisor.startConnection(id: sharedID)
        try check(reply.success, "start UUID connection")
        try waitUntil("connection broker is supervised after explicit start") {
            supervisor.status().status.connections[0].state == .running
        }
        try waitUntil("connection command is recorded") {
            (try? commands(at: logURL).contains("connection|\(sharedID.uuidString.lowercased())")) == true
        }
        try waitUntil("live connection security state is forwarded") {
            let status = supervisor.status().status.connections[0].connection
            return status.mounted && status.trustState == "verified" &&
                status.runtimeTransport == "rdma" &&
                status.routeClass == "thunderbolt" &&
                status.cachedPeerName == "Authenticated Studio" &&
                status.cachedShareName == "Authenticated Studio Files" &&
                status.cachedAccess == .readOnly
        }

        // Maintenance needs the connection off, and only an eject can take
        // it off, so a mounted connection is refused by name.
        let mountedPause = supervisor.pauseConnection(id: sharedID)
        try check(
            !mountedPause.success && mountedPause.pauseToken == nil &&
                mountedPause.message?.contains(
                    "Eject it in Finder before this maintenance operation.")
                    == true &&
                supervisor.status().status.connections[0].state == .running,
            "a maintenance pause refuses a mounted connection intact")
        // Read-ahead's first open of a volume can outlast the connection: a
        // forced unmount takes the volume out of the mount table while macOS
        // still holds the open. The status says so while the volume is
        // mounted, and still does once the connection ended and a reload
        // found no volume to take a mount path from.
        func readAheadIsOpening() -> Bool {
            supervisor.status().status.connections[0].readAheadIsOpeningVolume
        }
        try check(!readAheadIsOpening(),
                  "a volume read-ahead has opened is not reported")
        openingVolume.withLock { $0 = UUID() }
        try check(!readAheadIsOpening(),
                  "nor is a volume beside one that read-ahead still opens")
        openingVolume.withLock { $0 = sharedID }
        try check(readAheadIsOpening(),
                  "a mounted volume that read-ahead still opens is reported")
        try ejectConnection("the connection before its reload")
        try write([RotorFSConnectionRecord(
            id: connection.id, peerTrustID: connection.peerTrustID,
            remoteShareID: connection.remoteShareID,
            cachedPeerName: connection.cachedPeerName,
            cachedShareName: connection.cachedShareName,
            cachedPort: connection.cachedPort,
            mountPath: "", mounted: false,
            cachedAccess: connection.cachedAccess,
            catalogObservedAt: connection.catalogObservedAt,
            trustState: connection.trustState, runtimeTransport: nil,
            routeClass: nil)], to: connectionsURL)
        reply = supervisor.reload()
        try check(
            reply.success &&
                reply.status.connections[0].connection.mountPath.isEmpty &&
                reply.status.connections[0].readAheadIsOpeningVolume,
            "an open that outlasts its connection is reported after a reload")
        openingVolume.withLock { $0 = nil }
        try check(!readAheadIsOpening(), "until it returns")
        let connectionReloadPause = supervisor.pauseConnection(id: sharedID)
        guard let connectionReloadToken = connectionReloadPause.pauseToken else {
            throw TestFailure(
                description: "connection reload pause returns an ownership token")
        }
        try waitUntil("connection reload pause unmounts") {
            let status = supervisor.status().status.connections[0]
            return status.state == .stopped && !status.connection.mounted
        }
        let updatedConnection = RotorFSConnectionRecord(
            id: connection.id, peerTrustID: connection.peerTrustID,
            remoteShareID: connection.remoteShareID,
            cachedPeerName: "Updated Studio",
            cachedShareName: connection.cachedShareName,
            cachedPort: connection.cachedPort,
            mountPath: connection.mountPath, mounted: false,
            cachedAccess: connection.cachedAccess,
            catalogObservedAt: connection.catalogObservedAt,
            trustState: connection.trustState, runtimeTransport: nil,
            routeClass: nil)
        try write([updatedConnection], to: connectionsURL)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_PEER",
            updatedConnection.cachedPeerName, 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_SHARE",
            updatedConnection.cachedShareName, 1)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_ACCESS", "read_write", 1)
        reply = supervisor.reloadConnection(id: sharedID)
        try check(
            !reply.success,
            "a tokenless reload cannot bypass a connection maintenance pause")
        reply = supervisor.reloadConnection(
            id: sharedID, pauseToken: connectionReloadToken)
        try check(
            reply.success && reply.pauseToken == connectionReloadToken,
            "reload a paused saved connection by UUID with its exact token")
        try waitUntil("reloaded saved connection mounts") {
            let status = supervisor.status().status.connections[0]
            return status.state == .running && status.connection.mounted &&
                status.connection.cachedPeerName == "Updated Studio"
        }
        try check(
            !supervisor.resumeConnection(
                id: sharedID, pauseToken: connectionReloadToken).success,
            "an obsolete pause token fails closed against the reloaded connection")

        try ejectConnection("the reloaded connection")
        let restoreConnectionPause = supervisor.pauseConnection(id: sharedID)
        guard restoreConnectionPause.pauseToken != nil else {
            throw TestFailure(
                description: "restoring connection config returns a pause token: " +
                    (restoreConnectionPause.message ?? "no message") +
                    " state=" +
                    (restoreConnectionPause.status.connections.first?.state.rawValue ??
                        "missing") + " detail=" +
                    (restoreConnectionPause.status.connections.first?.detail ??
                        "none") + " mounted=" +
                    String(
                        restoreConnectionPause.status.connections.first?
                            .connection.mounted ?? false))
        }
        try waitUntil("updated connection stops before restoring config") {
            let status = supervisor.status().status.connections[0]
            return status.state == .stopped && !status.connection.mounted
        }
        try write([connection], to: connectionsURL)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_PEER", "Studio", 1)
        guard let restoreConnectionToken = restoreConnectionPause.pauseToken
        else {
            throw TestFailure(
                description: "restore pause token disappeared")
        }
        reply = supervisor.reloadConnection(
            id: sharedID, pauseToken: restoreConnectionToken)
        try check(reply.success,
                  "reload the restored saved connection by UUID")
        try waitUntil("restored saved connection mounts") {
            let status = supervisor.status().status.connections[0]
            return status.state == .running && status.connection.mounted &&
                status.connection.cachedPeerName == connection.cachedPeerName
        }

        try ejectConnection("the restored connection")
        let connectionResumePause = supervisor.pauseConnection(id: sharedID)
        guard let connectionResumeToken = connectionResumePause.pauseToken else {
            throw TestFailure(
                description: "connection resume pause returns an ownership token")
        }
        reply = supervisor.resumeConnection(
            id: sharedID, pauseToken: connectionResumeToken)
        try check(
            reply.success && reply.pauseToken == connectionResumeToken,
            "resume a paused saved connection by UUID")
        try waitUntil("UUID-resumed connection mounts") {
            let status = supervisor.status().status.connections[0]
            return status.state == .running && status.connection.mounted
        }

        try check(
            try commands(at: logURL).contains("connection|\(sharedID.uuidString.lowercased())"),
            "agent launches the connection's hosted session by its UUID")

        let startsBeforeOverlap = try commands(at: logURL)
            .filter { $0 == "connection|\(sharedID.uuidString.lowercased())" }.count
        // Stop cannot reach a mounted connection, and says so without
        // touching it: the session, its mount, and its detail all stay.
        reply = supervisor.stopConnection(id: sharedID)
        let mountedStopStatus = supervisor.status().status.connections[0]
        try check(
            !reply.success &&
                reply.message?.contains(
                    "is mounted. Eject it in Finder to disconnect.") == true &&
                mountedStopStatus.state == .running &&
                mountedStopStatus.connection.mounted,
            "Stop refuses a mounted connection and leaves it running")
        // The refusal proves nothing about the mount, so it must not fence
        // Connect: after the eject, Connect starts the connection again.
        try ejectConnection("the UUID connection")
        reply = supervisor.startConnection(id: sharedID)
        try check(reply.success, "restart the UUID connection after its eject")
        try waitUntil("connection restarts after an eject") {
            let connectionStarts = try? commands(at: logURL)
                .filter { $0 == "connection|\(sharedID.uuidString.lowercased())" }.count
            return connectionStarts == startsBeforeOverlap + 1 &&
                supervisor.status().status.connections[0].state == .running
        }

        let maintenancePause = supervisor.pauseShare(id: sharedID)
        guard let maintenancePauseToken = maintenancePause.pauseToken else {
            throw TestFailure(
                description: "maintenance pause returns an ownership token")
        }
        let decodedPause = try RotorFSServiceCoding.decodeReply(
            RotorFSServiceCoding.encode(maintenancePause))
        try check(decodedPause.pauseToken == maintenancePauseToken,
                  "XPC coding preserves the maintenance pause token")
        try check(maintenancePause.success,
                  "maintenance pause begins stopping the share")
        reply = supervisor.startShare(id: sharedID)
        try check(!reply.success,
                  "maintenance pause rejects an overlapping start")
        try waitUntil("maintenance-paused share stops") {
            supervisor.status().status.shares[0].state == .stopped
        }
        reply = supervisor.stopShare(id: sharedID)
        try check(!reply.success,
                  "a user stop fails closed against an active maintenance pause")
        reply = supervisor.resumeShare(
            id: sharedID, pauseToken: maintenancePauseToken)
        try check(
            reply.success && reply.pauseToken == maintenancePauseToken,
            "maintenance resume consumes and echoes its exact token")
        reply = supervisor.startShare(id: sharedID)
        try check(reply.success, "explicit start after maintenance pause")
        try waitUntil("share restarts after explicit start") {
            supervisor.status().status.shares[0].state == .running
        }

        let cancelledTrustPause = supervisor.pauseShare(id: sharedID)
        guard let cancelledTrustToken = cancelledTrustPause.pauseToken else {
            throw TestFailure(
                description: "trust pause returns an ownership token")
        }
        reply = supervisor.resumeShare(
            id: sharedID, pauseToken: cancelledTrustToken)
        try check(
            reply.success && reply.pauseToken == cancelledTrustToken,
            "cancelling while a share is stopping restores its owned pause token")
        try waitUntil("share restarts after cancelled foreground trust operation") {
            supervisor.status().status.shares[0].state == .running
        }

        reply = supervisor.stopShare(id: sharedID)
        try check(reply.success, "stop UUID share")
        try waitUntil("share stops") {
            supervisor.status().status.shares[0].state == .stopped
        }
        reply = supervisor.reload()
        try check(reply.success, "refresh service inventory")
        try check(
            reply.status.shares[0].state == .stopped,
            "inventory refresh preserves a durably stopped share")
        reply = supervisor.startShare(id: sharedID)
        try check(reply.success, "resume share after trust pause")
        try waitUntil("share resumes after trust pause") {
            supervisor.status().status.shares[0].state == .running
        }
        reply = supervisor.stopShare(id: sharedID)
        try check(reply.success, "stop resumed share before replacing inventory")
        try waitUntil("resumed share stops") {
            supervisor.status().status.shares[0].state == .stopped
        }

        let missingIdentity = RotorFSShareRecord(
            id: UUID(), name: "Missing Identity", path: "/tmp/Missing",
            port: 19_821, access: .readOnly)
        // The failing share's retries are taken from the supervisor's
        // clock, so each is seen as it is scheduled and comes due when the
        // test fires it.
        let missingIdentityRetries = RotorFSTestSupervisorTimers {
            $0 == .shareRetry && $1 == missingIdentity.id
        }
        supervisor.timerTestScheduler = missingIdentityRetries.scheduler
        func missingIdentityStarts() -> Int? {
            try? commands(at: logURL).filter {
                $0 == "share|\(missingIdentity.id.uuidString.lowercased())"
            }.count
        }
        try write([missingIdentity], to: sharesURL)
        setenv(
            "ROTORFS_TEST_SERVICE_SHARE_IDENTITY_FAIL",
            missingIdentity.id.uuidString.lowercased(), 1)
        reply = supervisor.reload()
        try check(reply.success, "reload changed inventory")
        try waitUntil("identity error is reported") {
            let status = supervisor.status().status.shares[0]
            return status.state == .failed &&
                status.detail?.contains("identity is not configured") == true
        }
        try fire(missingIdentityRetries, .shareRetry, after: 1,
                 "the failed share's first retry")
        try waitUntil("failed share makes its first retry") {
            missingIdentityStarts() == 2
        }
        try fire(missingIdentityRetries, .shareRetry, after: 2,
                 "the failed share's second retry, past its first retry delay")
        try waitUntil("failed share makes its second retry") {
            missingIdentityStarts() == 3
        }
        try checkDelays(
            missingIdentityRetries, .shareRetry, [1, 2, 5],
            "failed share advances beyond its first retry delay")
        for _ in 0..<3 {
            reply = supervisor.reload()
            try check(
                reply.success && reply.status.shares[0].state == .failed,
                "refresh inventory during retry backoff")
        }
        try check(
            missingIdentityRetries.delays(.shareRetry) == [1, 2, 5] &&
                missingIdentityStarts() == 3,
            "inventory refresh preserves the pending retry backoff")
        unsetenv("ROTORFS_TEST_SERVICE_SHARE_IDENTITY_FAIL")

        let encoded = RotorFSServiceCoding.encode(supervisor.status())
        let decoded = try RotorFSServiceCoding.decodeReply(encoded)
        try check(
            decoded.status.connections[0].state == .running,
            "reload preserves an explicitly supervised connection")
        try check(
            decoded.status.shares[0].detail?.contains("identity") == true,
            "XPC reply preserves a clear identity failure")
        try check(
            decoded.status.identity?.fingerprint == fingerprint &&
                decoded.status.identity?.hardwareModel ==
                    "Mac15,14" &&
                decoded.status.trustedPeers == [peer, secondPeer, thirdPeer] &&
                decoded.status.trustedPeers?[0].catalog?.shares.map(\.id) ==
                    [sharedID] &&
                decoded.status.peerControl.state == .running,
            "XPC reply preserves secret-free presentation inventory")
        // The pending retry comes due, and the share starts now that its
        // identity is there.
        try fire(missingIdentityRetries, .shareRetry, after: 5,
                 "the failed share's third retry")
        try waitUntil("the failed share's third retry starts it") {
            supervisor.status().status.shares[0].state == .running &&
                missingIdentityStarts() == 4
        }
        supervisor.timerTestScheduler = nil

        try write([connection], to: connectionsURL)
        try ejectConnection("the connection before the cleanup-failure test")

        // mounted=false is only presentation while startup owns a live job.
        // Exercise both sides of admission and a ready event whose telemetry
        // ACK has been sent but whose semantic handoff has not reached Agent.
        for phase in ["before admission", "before ready", "before ready apply"] {
            let gateStarted = root.appendingPathComponent(
                "connection-startup-stop-\(phase)-started")
            let gateRelease = root.appendingPathComponent(
                "connection-startup-stop-\(phase)-release")
            let mountedRouted = DispatchSemaphore(value: 0)
            let readyRouteReached = DispatchSemaphore(value: 0)
            let readyRouteRelease = DispatchSemaphore(value: 0)
            let mountedRouteOnce = RotorFSTestOneShot()
            let routeOnce = RotorFSTestOneShot()
            var releaseDescriptor: Int32 = -1
            try check(mkfifo(gateRelease.path, 0o600) == 0,
                      "create \(phase) Stop gate")
            setenv("ROTORFS_TEST_HOSTED_BLOCK_STARTED",
                   gateStarted.path, 1)
            setenv("ROTORFS_TEST_HOSTED_BLOCK_RELEASE",
                   gateRelease.path, 1)
            if phase == "before ready apply" {
                // A connect emits its mounted event before its readiness,
                // and the two can reach the Agent in separate reads, so
                // the session is held between them: the mounted event is
                // routed and taken first, and the barrier below is the
                // ready event's own — after its telemetry
                // acknowledgement, before the supervisor applies it.
                setenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND",
                       "connection after mount", 1)
                supervisor.connectionDocumentRouteTestInterleave = {
                    if mountedRouteOnce.claim() {
                        mountedRouted.signal()
                        return
                    }
                    guard routeOnce.claim() else { return }
                    readyRouteReached.signal()
                    holdForTestRelease(
                        readyRouteRelease,
                        "the Stop phase loop's ready route hook")
                }
            } else {
                setenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND",
                       "connection \(phase)", 1)
            }
            func openGateRelease() {
                guard releaseDescriptor < 0 else { return }
                releaseDescriptor = Darwin.open(
                    gateRelease.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
            }
            func releaseStartup() {
                openGateRelease()
                if phase == "before ready apply" {
                    readyRouteRelease.signal()
                }
            }
            defer {
                releaseStartup()
                if releaseDescriptor >= 0 { Darwin.close(releaseDescriptor) }
                supervisor.connectionDocumentRouteTestInterleave = nil
                unsetenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND")
                unsetenv("ROTORFS_TEST_HOSTED_BLOCK_STARTED")
                unsetenv("ROTORFS_TEST_HOSTED_BLOCK_RELEASE")
            }

            let connectionStart =
                "connection|\(sharedID.uuidString.lowercased())"
            let startsBefore = try commands(at: logURL).filter {
                $0 == connectionStart
            }.count
            reply = supervisor.startConnection(id: sharedID)
            try check(reply.success, "start connection \(phase) Stop test")
            try waitUntil("connection reaches \(phase) Stop barrier") {
                FileManager.default.fileExists(atPath: gateStarted.path)
            }
            if phase == "before ready apply" {
                try check(
                    mountedRouted.wait(timeout: .now() + testEventGuard) == .success,
                    "the mounted event reaches the Agent before the session emits its readiness")
                // The writer is held until the session is past the gate:
                // a writer that closed before the session's own open
                // would leave the fifo without one.
                openGateRelease()
                try check(
                    readyRouteReached.wait(timeout: .now() + testEventGuard) == .success,
                    "ready reaches the pre-apply Stop barrier")
            }
            // A hosted session is the Agent's own process from its launch,
            // before and after the supervisor admits it.
            let starting = supervisor.status().status.connections[0]
            try check(
                starting.state == .starting && !starting.connection.mounted &&
                    starting.processIdentifier == getpid(),
                "\(phase) Stop fixture has the expected admission state")
            for _ in 0..<2 {
                reply = supervisor.stopConnection(id: sharedID)
                let pending = reply.status.connections[0]
                try check(
                    !reply.success &&
                        reply.message?.contains("still starting") == true &&
                        pending.state == .starting &&
                        !pending.connection.mounted &&
                        pending.processIdentifier == starting.processIdentifier &&
                        pending.interruption == nil,
                    "Stop \(phase) stays pending without claiming exact absence or touching the live startup job")
            }

            releaseStartup()
            try waitUntil("pending Stop \(phase) preserves ready handoff") {
                let status = supervisor.status().status.connections[0]
                return status.state == .running && status.connection.mounted &&
                    status.detail == nil
            }
            let readyPID = supervisor.status().status.connections[0]
                .processIdentifier
            try check(
                readyPID != nil &&
                    (starting.processIdentifier == nil ||
                        readyPID == starting.processIdentifier) &&
                    (try commands(at: logURL).filter {
                        $0 == connectionStart
                    }.count) == startsBefore + 1,
                "pending Stop \(phase) preserves desired running and launch generation")
            // Once the mount is up, Stop has nothing it can do. It must
            // refuse without booting out the job or disturbing the mount.
            reply = supervisor.stopConnection(id: sharedID)
            try check(
                !reply.success &&
                    reply.message?.contains(
                        "Eject it in Finder to disconnect.") == true &&
                    reply.status.connections[0].state == .running &&
                    reply.status.connections[0].connection.mounted &&
                    reply.status.connections[0].processIdentifier == readyPID,
                "Stop after \(phase) refuses the mounted connection intact")
            try ejectConnection("the \(phase) Stop fixture")
        }

        // Hold the supervisor queue while the connection writes its final
        // stopped event and exact Stop result, then closes the channel. This
        // reproduces the real ordering in which EOF can arrive before the
        // queued semantic handoff. EOF must not turn the buffered success
        // result into a failed Stop or restart the connection.
        do {
            let stopStarted = root.appendingPathComponent(
                "connection-stop-eof-started")
            let stopRelease = root.appendingPathComponent(
                "connection-stop-eof-release")
            let stopClosed = root.appendingPathComponent(
                "connection-stop-eof-closed")
            let reloadStarted = root.appendingPathComponent(
                "connection-stop-reload-started")
            let reloadRelease = root.appendingPathComponent(
                "connection-stop-reload-release")
            try check(mkfifo(stopRelease.path, 0o600) == 0,
                      "create final Stop response gate")
            try check(mkfifo(reloadRelease.path, 0o600) == 0,
                      "create final Stop supervisor-queue gate")
            setenv(
                "ROTORFS_TEST_SERVICE_CONNECTION_STOP_STARTED",
                stopStarted.path, 1)
            setenv(
                "ROTORFS_TEST_SERVICE_CONNECTION_STOP_RELEASE",
                stopRelease.path, 1)
            setenv(
                "ROTORFS_TEST_SERVICE_CONNECTION_STOP_CLOSED",
                stopClosed.path, 1)
            defer {
                releaseTestFIFO(stopRelease, timeout: .nanoseconds(0))
                releaseTestFIFO(reloadRelease, timeout: .nanoseconds(0))
                unsetenv(
                    "ROTORFS_TEST_SERVICE_CONNECTION_STOP_STARTED")
                unsetenv(
                    "ROTORFS_TEST_SERVICE_CONNECTION_STOP_RELEASE")
                unsetenv(
                    "ROTORFS_TEST_SERVICE_CONNECTION_STOP_CLOSED")
                unsetenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND")
                unsetenv("ROTORFS_TEST_HOSTED_BLOCK_STARTED")
                unsetenv("ROTORFS_TEST_HOSTED_BLOCK_RELEASE")
            }

            let startsBeforeEOFStop = try commands(at: logURL).filter {
                $0 == "connection|\(sharedID.uuidString.lowercased())"
            }.count
            reply = supervisor.startConnection(id: sharedID)
            try check(reply.success,
                      "start connection for final Stop EOF ordering")
            try waitUntil("final Stop EOF connection mounts") {
                let status = supervisor.status().status.connections[0]
                return status.state == .running && status.connection.mounted
            }

            let routeOnce = RotorFSTestOneShot()
            let documentRouteReached = DispatchSemaphore(value: 0)
            let documentRouteRelease = DispatchSemaphore(value: 0)
            let terminationEnqueued = DispatchSemaphore(value: 0)
            supervisor.connectionDocumentRouteTestInterleave = {
                guard routeOnce.claim() else { return }
                documentRouteReached.signal()
                holdForTestRelease(
                    documentRouteRelease,
                    "the final eject's document route hook")
            }
            supervisor.runtimeExitEnqueueTestObserver = {
                terminationEnqueued.signal()
            }
            let finalEOFTimers = takeConnectionTimers()
            defer {
                documentRouteRelease.signal()
                supervisor.connectionDocumentRouteTestInterleave = nil
                supervisor.runtimeExitEnqueueTestObserver = nil
                supervisor.timerTestScheduler = nil
            }

            try check(connectionLauncher.ejectSession(for: sharedID),
                      "eject the final-EOF connection's volume")
            try waitUntil("connection reaches the gated eject") {
                FileManager.default.fileExists(atPath: stopStarted.path)
            }

            setenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND", "share list", 1)
            setenv(
                "ROTORFS_TEST_HOSTED_BLOCK_STARTED",
                reloadStarted.path, 1)
            setenv(
                "ROTORFS_TEST_HOSTED_BLOCK_RELEASE",
                reloadRelease.path, 1)
            let reloadReplies = RotorFSServiceReplyCollector()
            let reloadFinished = DispatchGroup()
            reloadFinished.enter()
            DispatchQueue.global().async {
                reloadReplies.append(supervisor.reload())
                reloadFinished.leave()
            }
            try waitUntil("supervisor queue blocks before final Stop EOF") {
                FileManager.default.fileExists(atPath: reloadStarted.path)
            }

            try check(releaseTestFIFO(stopRelease),
                      "release the final Stop response after its reader arrives")
            try check(
                documentRouteReached.wait(timeout: .now() + testEventGuard) == .success,
                "final eject documents reach the pre-apply route barrier")
            try waitUntil("connection closes after its eject event") {
                FileManager.default.fileExists(atPath: stopClosed.path)
            }
            try check(
                terminationEnqueued.wait(timeout: .now() + testEventGuard) == .success,
                "process termination is enqueued before final eject document application")
            documentRouteRelease.signal()
            try check(releaseTestFIFO(reloadRelease),
                      "release the blocked reload after its reader arrives")
            try check(
                reloadFinished.wait(timeout: .now() + testEventGuard) == .success,
                "reload returns after final eject EOF")
            let finalEOFReloadReplies = reloadReplies.snapshot
            try check(finalEOFReloadReplies.count == 1,
                      "one reload reply after final eject EOF")
            try check(finalEOFReloadReplies.allSatisfy(\.success),
                      "reload succeeds after final eject EOF: \(finalEOFReloadReplies.compactMap(\.message))")
            try waitUntil("final eject EOF stays stopped") {
                let status = supervisor.status().status.connections[0]
                return status.state == .stopped &&
                    !status.connection.mounted
            }
            let afterFinalEOF = connectionAfterItsTimers(finalEOFTimers)
            try check(
                afterFinalEOF.state == .stopped &&
                    afterFinalEOF.processIdentifier == nil &&
                    (try commands(at: logURL)).filter {
                        $0 == "connection|\(sharedID.uuidString.lowercased())"
                    }.count == startsBeforeEOFStop + 1,
                "final eject EOF did not restart the connection")
        }

        // The helpers below build supervisors of their own over the same
        // inventory, and none of them is about shares: an empty share list
        // keeps every one of their activations from hosting this one. Its
        // runtime here stops first, so no retry of its own starts a server
        // while the list is empty.
        reply = supervisor.stopShare(id: missingIdentity.id)
        try check(reply.success, "stop the hosting fixture before the helpers")
        try waitUntil("the hosting fixture stops before the helpers") {
            supervisor.status().status.shares[0].state == .stopped
        }
        let sharesBeforeHelpers = try Data(contentsOf: sharesURL)
        try write([RotorFSShareRecord](), to: sharesURL)

        try verifyRestartAdoptsEveryMountedVolumeAtOnce(
            mockURL: bundledMockURL, connection: connection,
            connectionsURL: connectionsURL)

        try verifyAdoptedVolumeDirectoryGoesWithItsEject(
            mockURL: bundledMockURL, connection: connection,
            connectionsURL: connectionsURL)

        try verifySessionCannotClaimARestart(
            mockURL: bundledMockURL, connection: connection,
            connectionsURL: connectionsURL)

        try verifyBusyConnectionLeaseRefusesConnect(
            mockURL: bundledMockURL, connection: connection,
            connectionsURL: connectionsURL)

        try verifyMountedSessionCannotEndBusy(
            mockURL: bundledMockURL, connection: connection,
            connectionsURL: connectionsURL)

        try verifyMountAbsenceResolvesTheReconnectFence(
            mockURL: bundledMockURL, connection: connection,
            connectionsURL: connectionsURL)

        let policySuite = "com.dev7a.RotorFS.tests.sharding-policy." + UUID().uuidString
        let policyDefaults = UserDefaults(suiteName: policySuite)!
        defer { policyDefaults.removePersistentDomain(forName: policySuite) }
        try check(RotorFSMultiLinkPreference.sessionPolicy(in: policyDefaults) == .multiLink,
                  "multiple Thunderbolt links are used unless the user turned them off")
        for (enabled, expected) in [(false, RotorFSConnectionShardingPolicy.singleLink),
                                    (true, .multiLink)] {
            RotorFSMultiLinkPreference.setEnabled(enabled, in: policyDefaults)
            try check(RotorFSMultiLinkPreference.sessionPolicy(in: policyDefaults) == expected,
                      "a fresh session snapshots the one switch from its source preference")
        }
        // "Use for RotorFS", one switch a Thunderbolt port, stored against
        // the receptacle the hardware numbers, which a restart cannot
        // rename: every port is on until the user turns one off, and
        // turning the last one back on leaves nothing stored.
        try check(RotorFSPortPreference.receptaclesOff(in: policyDefaults).isEmpty &&
                  RotorFSPortPreference.isAllowed(receptacle: 3, in: policyDefaults) &&
                  policyDefaults.object(forKey: RotorFSPortPreference.key) == nil,
                  "every Thunderbolt port carries folders unless the user turned it off")
        RotorFSPortPreference.setAllowed(false, receptacle: 3, in: policyDefaults)
        RotorFSPortPreference.setAllowed(false, receptacle: 1, in: policyDefaults)
        try check(RotorFSPortPreference.receptaclesOff(in: policyDefaults) == [1, 3] &&
                  !RotorFSPortPreference.isAllowed(receptacle: 3, in: policyDefaults) &&
                  RotorFSPortPreference.isAllowed(receptacle: 2, in: policyDefaults) &&
                  policyDefaults.array(forKey: RotorFSPortPreference.key) as? [Int] == [1, 3],
                  "a port's switch is stored against its receptacle")
        let somePorts = [
            RotorFSThunderboltPort(receptacle: 1, interfaceName: "en5", isLinked: true),
            RotorFSThunderboltPort(receptacle: 2, interfaceName: "en6", isLinked: true),
        ]
        try check(RotorFSPortPreference.interfacesOff(
                    ports: somePorts, in: policyDefaults) == ["en5"],
                  "a receptacle that is off names its interface as macOS names it now, and one this Mac does not show names none")
        // The Agent's reading: the preference each time, the registry only
        // when the preference changed or the interfaces did, and the core
        // told only when the ports that are off changed.
        final class Held<Value>: @unchecked Sendable {
            private let lock = NSLock()
            private var held: Value
            init(_ value: Value) { held = value }
            var value: Value {
                lock.lock()
                defer { lock.unlock() }
                return held
            }
            func set(_ value: Value) {
                lock.lock()
                held = value
                lock.unlock()
            }
        }
        let registryReads = Held(0)
        let namedPorts = Held(somePorts)
        let coreCalls = Held([[String]]())
        let registryUnreadable = Held(false)
        let folderPorts = RotorFSFolderPorts(
            ports: {
                registryReads.set(registryReads.value + 1)
                return registryUnreadable.value ? nil : namedPorts.value
            },
            defaults: { UserDefaults(suiteName: policySuite) })
        let retireCalls = Held(0)
        folderPorts.install(
            core: { coreCalls.set(coreCalls.value + [$0]) },
            retire: { retireCalls.set(retireCalls.value + 1) },
            linksUp: { 3 })
        try check(retireCalls.value == 1 && folderPorts.linksUp() == 3,
                  "a starting Agent retires the links of the ports that are off, having no folder to hand over")
        try check(folderPorts.interfacesOff == ["en5"] &&
                  folderPorts.devicesOff == ["rdma_en5"] &&
                  coreCalls.value == [["rdma_en5"]] && registryReads.value == 1,
                  "a starting Agent hands the core the ports that are off")
        try check(!folderPorts.refresh(interfacesChanged: false) &&
                  registryReads.value == 1 && coreCalls.value.count == 1,
                  "a poll that finds the preference unchanged reads no registry and tells the core nothing")
        // macOS names the ports again: the same receptacle, another name.
        namedPorts.set([
            RotorFSThunderboltPort(receptacle: 1, interfaceName: "en9", isLinked: true),
            RotorFSThunderboltPort(receptacle: 2, interfaceName: "en5", isLinked: true),
        ])
        try check(folderPorts.refresh(interfacesChanged: true) &&
                  folderPorts.interfacesOff == ["en9"] &&
                  coreCalls.value.last == ["rdma_en9"],
                  "the switch follows its receptacle when macOS names the ports again")
        try check(!folderPorts.refresh(interfacesChanged: true) &&
                  coreCalls.value.count == 2,
                  "an interface change that moves no port tells the core nothing")
        RotorFSPortPreference.setAllowed(false, receptacle: 2, in: policyDefaults)
        try check(folderPorts.refresh(interfacesChanged: false) &&
                  folderPorts.devicesOff == ["rdma_en5", "rdma_en9"] &&
                  coreCalls.value.last == ["rdma_en5", "rdma_en9"],
                  "a port the user turned off is off at the next poll")
        // A registry that cannot be read says nothing about any port: the
        // ports that were off stay off, the core is told nothing, and the
        // next reading is taken as if this one had not happened.
        registryUnreadable.set(true)
        RotorFSPortPreference.setAllowed(true, receptacle: 2, in: policyDefaults)
        let callsBeforeFailure = coreCalls.value.count
        try check(!folderPorts.refresh(interfacesChanged: false) &&
                  !folderPorts.refresh(interfacesChanged: true) &&
                  folderPorts.devicesOff == ["rdma_en5", "rdma_en9"] &&
                  coreCalls.value.count == callsBeforeFailure,
                  "a registry that cannot be read turned a port on for folders")
        registryUnreadable.set(false)
        try check(folderPorts.refresh(interfacesChanged: false) &&
                  folderPorts.devicesOff == ["rdma_en9"] &&
                  coreCalls.value.last == ["rdma_en9"],
                  "the reading after a failed one must be taken, though the preference has not changed since")
        for receptacle in [1, 2, 3] {
            RotorFSPortPreference.setAllowed(true, receptacle: receptacle, in: policyDefaults)
        }
        let readsBefore = registryReads.value
        try check(folderPorts.refresh(interfacesChanged: false) &&
                  folderPorts.interfacesOff.isEmpty && coreCalls.value.last == [] &&
                  registryReads.value == readsBefore &&
                  policyDefaults.object(forKey: RotorFSPortPreference.key) == nil,
                  "every port on again stores nothing, reads no registry and tells the core none is off")
        // The App writes the fastReads switch through UserDefaults; the
        // Agent's read lanes read the same key through CFPreferences, from
        // the same suite.
        let fastReadsSuite = "com.dev7a.RotorFS.tests.fast-reads." + UUID().uuidString
        let fastReadsDefaults = UserDefaults(suiteName: fastReadsSuite)!
        defer { fastReadsDefaults.removePersistentDomain(forName: fastReadsSuite) }
        try check(RotorFSFastReadsPreference.isEnabled(in: fastReadsDefaults) &&
                    RotorFSFastReadsPreference.isEnabled(inApplicationGroup: fastReadsSuite) &&
                    RotorFSFastReadsPreference.isEnabled(inApplicationGroup: nil) &&
                    RotorFSFastReadsPreference.isEnabled(inApplicationGroup: ""),
                  "shared folders are served faster unless the user turned it off")
        for enabled in [false, true] {
            RotorFSFastReadsPreference.setEnabled(enabled, in: fastReadsDefaults)
            try check(RotorFSFastReadsPreference.isEnabled(in: fastReadsDefaults) == enabled &&
                        RotorFSFastReadsPreference.isEnabled(inApplicationGroup: fastReadsSuite)
                            == enabled,
                      "the read lanes see the switch the App wrote")
        }
        // The App writes the small-reads switch through UserDefaults; the
        // extension's volumes read it through CFPreferences, from the same
        // suite, under the key Core/RotorFSCore.h names.
        let smallReadsSuite = "com.dev7a.RotorFS.tests.small-reads." + UUID().uuidString
        let smallReadsDefaults = UserDefaults(suiteName: smallReadsSuite)!
        defer { smallReadsDefaults.removePersistentDomain(forName: smallReadsSuite) }
        try check(RotorFSSmallReadsPreference.key == RotorFSVolumeSmallReadsKey &&
                    RotorFSSmallReadsPreference.key != RotorFSFastReadsPreference.key &&
                    RotorFSSmallReadsPreference.isEnabled(in: smallReadsDefaults) &&
                    RotorFSSmallReadsPreference.isEnabled(in: nil),
                  "small reads from other Macs are faster unless the user turned it off")
        for enabled in [false, true] {
            RotorFSSmallReadsPreference.setEnabled(enabled, in: smallReadsDefaults)
            let suite = smallReadsSuite as CFString
            CFPreferencesAppSynchronize(suite)
            let read = CFPreferencesCopyAppValue(RotorFSVolumeSmallReadsKey as CFString, suite) as? Bool
            try check(RotorFSSmallReadsPreference.isEnabled(in: smallReadsDefaults) == enabled &&
                        RotorFSFastReadsPreference.isEnabled(in: smallReadsDefaults) &&
                        read == enabled,
                      "the extension's volumes see the small-reads switch the App wrote, apart from extra cores")
        }
        // The App writes the read-ahead switch through UserDefaults; the Agent
        // reads it from the same suite when a folder connects or resumes, and
        // running workers poll it through CFPreferences so turning it off stops
        // hints on connected folders right away.
        let readAheadSuite = "com.dev7a.RotorFS.tests.read-ahead." + UUID().uuidString
        let readAheadDefaults = UserDefaults(suiteName: readAheadSuite)!
        defer { readAheadDefaults.removePersistentDomain(forName: readAheadSuite) }
        try check(RotorFSReadAheadPreference.key != RotorFSSmallReadsPreference.key &&
                    RotorFSReadAheadPreference.key != RotorFSFastReadsPreference.key &&
                    RotorFSReadAheadPreference.isEnabled(in: readAheadDefaults) &&
                    RotorFSReadAheadPreference.isEnabled(in: nil) &&
                    RotorFSReadAheadPreference.isEnabled(inApplicationGroup: readAheadSuite) &&
                    RotorFSReadAheadPreference.isEnabled(inApplicationGroup: nil) &&
                    RotorFSReadAheadPreference.isEnabled(inApplicationGroup: ""),
                  "read-ahead in large files is on unless the user turned it off")
        for enabled in [false, true] {
            RotorFSReadAheadPreference.setEnabled(enabled, in: readAheadDefaults)
            try check(RotorFSReadAheadPreference.isEnabled(in: readAheadDefaults) == enabled &&
                        RotorFSReadAheadPreference.isEnabled(inApplicationGroup: readAheadSuite)
                            == enabled &&
                        RotorFSSmallReadsPreference.isEnabled(in: readAheadDefaults),
                      "the read-ahead switch round-trips through UserDefaults and CFPreferences apart from small reads")
        }
        // Truth table for the connection session's kernel read-ahead gate:
        // a present Read Only or Read & Write mount over RDMA with the Settings
        // switch on may start the worker; every other case returns a fixed skip
        // reason word.
        let readOnlyMount = TLMountRecord(
            source: "rotorfs://\(UUID().uuidString.lowercased())",
            fileSystemType: "rotorfs",
            mountPoint: "/Volumes/Models",
            readOnly: true)
        let readWriteMount = TLMountRecord(
            source: readOnlyMount.source,
            fileSystemType: "rotorfs",
            mountPoint: "/Volumes/Models",
            readOnly: false)
        try check(
            RotorFSReadAheadStartGate.decision(
                standingMount: .present(readOnlyMount),
                transport: .rdma,
                preferenceEnabled: true) == .start(readOnlyMount) &&
            RotorFSReadAheadStartGate.decision(
                standingMount: .present(readWriteMount),
                transport: .rdma,
                preferenceEnabled: true) == .start(readWriteMount) &&
            RotorFSReadAheadStartGate.decision(
                standingMount: .present(readOnlyMount),
                transport: .rdma,
                preferenceEnabled: false) == .skip(reason: "disabled_in_settings") &&
            RotorFSReadAheadStartGate.decision(
                standingMount: .present(readWriteMount),
                transport: .rdma,
                preferenceEnabled: false) == .skip(reason: "disabled_in_settings") &&
            RotorFSReadAheadStartGate.decision(
                standingMount: .present(readOnlyMount),
                transport: .authenticatedTCP,
                preferenceEnabled: true) == .skip(reason: "not_rdma") &&
            RotorFSReadAheadStartGate.decision(
                standingMount: .present(readWriteMount),
                transport: .authenticatedTCP,
                preferenceEnabled: true) == .skip(reason: "not_rdma") &&
            RotorFSReadAheadStartGate.decision(
                standingMount: .absent,
                transport: .rdma,
                preferenceEnabled: true) == .skip(reason: "no_standing_mount") &&
            RotorFSReadAheadStartGate.decision(
                standingMount: .unavailable("mount table busy"),
                transport: .rdma,
                preferenceEnabled: true) == .skip(reason: "no_standing_mount"),
            "the kernel read-ahead start gate accepts Read Only and Read & Write RDMA mounts and enforces transport, mount, and Settings preference with fixed skip reasons")
        let sessionSource = try flattenedSource("Agent/RotorFSConnectionSession.swift")
        let adviceGateSlice = sourceSlice(
            sessionSource,
            from: "RotorFSReadAheadStartGate.decision(",
            through: "func reportAdministrativeStop()")
        try check(
            adviceGateSlice.contains("preferenceEnabled: RotorFSReadAheadPreference.isEnabled()") &&
            adviceGateSlice.contains("if broker.startKernelAdvice(on: record)") &&
            adviceGateSlice.contains("kernel_advice_start") &&
            adviceGateSlice.contains("access=\\(access, privacy: .public)") &&
            adviceGateSlice.contains("kernel_advice_skip"),
            "the connection session consults RotorFSReadAheadPreference through the start gate and logs start with access only when accepted")
        // The App writes the folder-updates switch through UserDefaults; the
        // extension's volumes read it through CFPreferences, from the same
        // suite, under the key Core/RotorFSCore.h names.
        let folderUpdatesSuite = "com.dev7a.RotorFS.tests.folder-updates." + UUID().uuidString
        let folderUpdatesDefaults = UserDefaults(suiteName: folderUpdatesSuite)!
        defer { folderUpdatesDefaults.removePersistentDomain(forName: folderUpdatesSuite) }
        try check(RotorFSFolderUpdatesPreference.minimumSystem.majorVersion ==
                    Int(RotorFSVolumeFolderUpdatesMinimumMajor) &&
                    RotorFSFolderUpdatesPreference.minimumSystem.minorVersion ==
                    Int(RotorFSVolumeFolderUpdatesMinimumMinor),
                  "the App disables the switch below the macOS the extension follows changes from")
        try check(RotorFSFolderUpdatesPreference.key == RotorFSVolumeFolderUpdatesKey &&
                    RotorFSFolderUpdatesPreference.isEnabled(in: folderUpdatesDefaults) &&
                    RotorFSFolderUpdatesPreference.isEnabled(in: nil),
                  "new items from other Macs show right away unless the user turned it off")
        for enabled in [false, true] {
            RotorFSFolderUpdatesPreference.setEnabled(enabled, in: folderUpdatesDefaults)
            let suite = folderUpdatesSuite as CFString
            CFPreferencesAppSynchronize(suite)
            let read = CFPreferencesCopyAppValue(RotorFSVolumeFolderUpdatesKey as CFString, suite) as? Bool
            try check(RotorFSFolderUpdatesPreference.isEnabled(in: folderUpdatesDefaults) == enabled &&
                        read == enabled,
                      "the extension's volumes see the switch the App wrote")
        }
        // The removals switch takes the same path, under its own key.
        let removalsSuite = "com.dev7a.RotorFS.tests.removals." + UUID().uuidString
        let removalsDefaults = UserDefaults(suiteName: removalsSuite)!
        defer { removalsDefaults.removePersistentDomain(forName: removalsSuite) }
        try check(RotorFSRemovalsPreference.key == RotorFSVolumeRemovalsKey &&
                    RotorFSRemovalsPreference.isEnabled(in: removalsDefaults) &&
                    RotorFSRemovalsPreference.isEnabled(in: nil),
                  "items other Macs remove are watched for unless the user turned it off")
        for enabled in [false, true] {
            RotorFSRemovalsPreference.setEnabled(enabled, in: removalsDefaults)
            let suite = removalsSuite as CFString
            CFPreferencesAppSynchronize(suite)
            let read = CFPreferencesCopyAppValue(RotorFSVolumeRemovalsKey as CFString, suite) as? Bool
            try check(RotorFSRemovalsPreference.isEnabled(in: removalsDefaults) == enabled &&
                        RotorFSFolderUpdatesPreference.isEnabled(in: removalsDefaults) &&
                        read == enabled,
                      "the extension's volumes see the removals switch the App wrote, apart from folder updates")
        }
        try verifyReconnectResumesTheInterruptedConnection(
            mockURL: bundledMockURL, connection: connection,
            connectionsURL: connectionsURL, logURL: logURL,
            peer: peer, peersURL: peersURL)

        try verifyAutomaticReconnectResumesTheInterruptedConnection(
            mockURL: bundledMockURL, connection: connection,
            connectionsURL: connectionsURL, logURL: logURL)

        try verifyAutomaticReconnectNamesThePressPastItsWindow(
            mockURL: bundledMockURL, connection: connection,
            connectionsURL: connectionsURL, logURL: logURL)
        try verifyConnectionUpgradeMovesTheRunningVolume(
            mockURL: bundledMockURL, connection: connection,
            connectionsURL: connectionsURL, logURL: logURL)
        try verifyLostLinkResumesAtOnce(
            mockURL: bundledMockURL, connection: connection,
            connectionsURL: connectionsURL, logURL: logURL)
        try verifyAutomaticFasterLinkMovesTheRunningVolume(
            mockURL: bundledMockURL, connection: connection,
            connectionsURL: connectionsURL, logURL: logURL,
            peer: peer, peersURL: peersURL)

        try verifyInterruptionBannerNamesTheRemovedTrust(
            mockURL: bundledMockURL, connection: connection,
            connectionsURL: connectionsURL, peer: peer, peersURL: peersURL)

        try verifyMountedUnderAnUnreadableTableStaysResumable(
            mockURL: bundledMockURL, connection: connection,
            connectionsURL: connectionsURL, logURL: logURL)

        try verifyForgottenRecordRetiresTheFencedConnection(
            mockURL: bundledMockURL, connection: connection,
            connectionsURL: connectionsURL)

        try verifyStopLeavingTheVolumeMounted(
            mockURL: bundledMockURL, connection: connection,
            connectionsURL: connectionsURL)
        try sharesBeforeHelpers.write(to: sharesURL)

        try Data().write(to: logURL)
        reply = supervisor.startShare(id: missingIdentity.id)
        try check(reply.success, "start hosting before outgoing mount disappearance")
        try waitUntil("hosting is ready before outgoing mount disappearance") {
            supervisor.status().status.shares[0].state == .running
        }
        let shareBeforeDisappearance = supervisor.status().status.shares[0]
        reply = supervisor.startConnection(id: sharedID)
        try check(reply.success, "start connection for the eject teardown")
        try waitUntil("connection mounts before the eject teardown") {
            let status = supervisor.status().status.connections[0]
            let starts = try? commands(at: logURL)
                .filter { $0 == "connection|\(sharedID.uuidString.lowercased())" }.count
            return starts == 1 && status.state == .running &&
                status.connection.mounted
        }
        try ejectConnection("the named connection")
        try check(
            {
                let status = supervisor.status().status.connections[0]
                return status.connection.trustState == "pinned_unverified" &&
                    status.connection.runtimeTransport == nil &&
                    status.detail == nil
            }(),
            "mount disappearance, a Finder eject, clears transport and ends the connection with no detail")
        let shareAfterDisappearance = supervisor.status().status.shares[0]
        try check(
            shareAfterDisappearance.state == .running &&
                shareAfterDisappearance.processIdentifier ==
                    shareBeforeDisappearance.processIdentifier &&
                shareAfterDisappearance.share.desiredState == .running,
            "outgoing mount disappearance leaves the independently hosted share running")
        try check(
            try commands(at: logURL).filter {
                $0 == "connection|\(sharedID.uuidString.lowercased())"
            }.count == 1,
            "mount disappearance does not implicitly launch a replacement mount")
        reply = supervisor.startConnection(id: sharedID)
        try check(reply.success, "restart connection after the eject")
        try waitUntil("connection restarts after the eject") {
            let status = supervisor.status().status.connections[0]
            let starts = try? commands(at: logURL)
                .filter { $0 == "connection|\(sharedID.uuidString.lowercased())" }.count
            return starts == 2 && status.state == .running &&
                status.connection.mounted
        }
        try ejectConnection("the restarted connection")
        reply = supervisor.stopShare(id: missingIdentity.id)
        try check(reply.success, "stop the independent hosting fixture")
        try waitUntil("independent hosting fixture stops") {
            supervisor.status().status.shares[0].state == .stopped
        }

        setenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL", "true", 1)
        let terminalTimers = takeConnectionTimers()
        reply = supervisor.startConnection(id: sharedID)
        try check(reply.success, "start connection before terminal session event")
        try waitUntil("terminal session requires explicit reconnect") {
            let status = supervisor.status().status.connections[0]
            let starts = try? commands(at: logURL)
                .filter { $0 == "connection|\(sharedID.uuidString.lowercased())" }.count
            return starts == 3 && status.state == .stopped &&
                !status.connection.mounted &&
                status.interruption?.cause == .serverEnded &&
                status.interruption?.mountOutcome == .exactAbsent &&
                status.interruption?.previousTransport == "rdma"
        }
        let afterTerminal = connectionAfterItsTimers(terminalTimers)
        try check(
            afterTerminal.state == .stopped &&
                afterTerminal.processIdentifier == nil &&
                (try commands(at: logURL))
                    .filter { $0 == "connection|\(sharedID.uuidString.lowercased())" }.count == 3,
            "terminal session does not transparently restart")
        guard let firstInterruption = supervisor.status().status
            .connections[0].interruption else {
            throw TestFailure(
                description: "terminal session exposes its interruption UUID")
        }
        reply = supervisor.dismissConnectionInterruption(
            connectionID: sharedID, eventID: UUID())
        try check(
            !reply.success &&
                reply.status.connections[0].interruption == firstInterruption,
            "warning dismissal rejects a changed interruption event UUID")
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
        reply = supervisor.startConnection(id: sharedID)
        try check(reply.success, "explicitly reconnect after terminal session")
        try waitUntil("explicit reconnect starts a new connection") {
            let status = supervisor.status().status.connections[0]
            let starts = try? commands(at: logURL)
                .filter { $0 == "connection|\(sharedID.uuidString.lowercased())" }.count
            return starts == 4 && status.state == .running &&
                status.connection.mounted && status.interruption == nil
        }
        try ejectConnection("the explicit reconnect")

        let startsBeforeConnectionFailure = try commands(at: logURL)
            .filter {
                $0 == "connection|\(sharedID.uuidString.lowercased())"
            }.count
        // The session fails before it mounts, so nothing of it is in the
        // mount table the Agent reads when it ends.
        mountTable.set(.absent)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_START_FAIL", "true", 1)
        let failedStartTimers = takeConnectionTimers()
        reply = supervisor.startConnection(id: sharedID)
        try check(
            reply.success,
            "accept explicit connection start for failure test")
        try waitUntil("failed connection stops its explicit intent") {
            let status = supervisor.status().status.connections[0]
            let starts = try? commands(at: logURL)
                .filter {
                    $0 == "connection|\(sharedID.uuidString.lowercased())"
                }.count
            return starts == startsBeforeConnectionFailure + 1 &&
                status.state == .failed &&
                status.detail?.contains(
                    "File System Extensions approval is required") == true
        }
        let connectionFailureDetail = supervisor.status().status
            .connections[0].detail
        for _ in 0..<3 {
            reply = supervisor.reload()
            try check(reply.success, "refresh after failed connection start")
            let status = reply.status.connections[0]
            try check(
                status.state == .failed &&
                    status.detail == connectionFailureDetail,
                "inventory refresh preserves the failed connection diagnosis")
        }
        let afterFailedStart = connectionAfterItsTimers(failedStartTimers)
        try check(
            afterFailedStart.state == .failed &&
                afterFailedStart.processIdentifier == nil &&
                (try commands(at: logURL))
                    .filter {
                        $0 == "connection|\(sharedID.uuidString.lowercased())"
                    }.count == startsBeforeConnectionFailure + 1,
            "inventory refresh does not restart a failed explicit connection")
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_START_FAIL")
        mountTable.set(.present("/Volumes/Test"))
        reply = supervisor.startConnection(id: sharedID)
        try check(reply.success, "explicit retry starts the failed connection")
        try waitUntil("explicit retry mounts the failed connection") {
            let status = supervisor.status().status.connections[0]
            return status.state == .running && status.connection.mounted
        }
        try ejectConnection("the explicit retry connection")

        let activeShareIDs = supervisor.status().status.shares.compactMap {
            $0.state == .running && $0.processIdentifier != nil
                ? $0.share.id : nil
        }
        for activeShareID in activeShareIDs {
            reply = supervisor.stopShare(id: activeShareID)
            try check(
                reply.success,
                "stop the active share before connection telemetry coverage")
        }
        try waitUntil("connection telemetry fixture stops its active shares") {
            supervisor.status().status.shares.allSatisfy {
                $0.processIdentifier == nil
            }
        }
        _ = supervisor.performance()
        let isolatedConnectionPerformance = supervisor.performance()
        try check(
            isolatedConnectionPerformance.state == .disconnected &&
                isolatedConnectionPerformance.counters.isEmpty &&
                isolatedConnectionPerformance.transports.isEmpty,
            "connection telemetry coverage starts without an unrelated active data plane")
        let performanceHistoryHorizon =
            rotorFSPerformanceHistorySeconds * 1_000_000_000
        func completePerformanceSession(
            sessionID: UUID, readBytes: UInt64, writtenBytes: UInt64,
            completedAt: UInt64, telemetryURL: URL,
            removeTelemetryBeforeStop: Bool = false
        ) throws {
            try telemetryPage(
                sessionID: sessionID, read: readBytes, written: writtenBytes
            ).write(to: telemetryURL)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: telemetryURL.path)
            setenv(
                "ROTORFS_TEST_SERVICE_TELEMETRY_PATH",
                telemetryURL.path, 1)
            performanceClock.set(completedAt - 1)
            reply = supervisor.startConnection(id: sharedID)
            try check(reply.success, "start connection with final counters")
            try waitUntil("connection with final counters mounts") {
                let status = supervisor.status().status.connections[0]
                return status.state == .running && status.connection.mounted
            }
            if removeTelemetryBeforeStop {
                try FileManager.default.removeItem(at: telemetryURL)
                try check(
                    !FileManager.default.fileExists(atPath: telemetryURL.path),
                    "broker cleanup removes the telemetry path before the delayed stop event")
            }
            performanceClock.set(completedAt)
            // The final counters are recorded from the stop event itself,
            // whatever its reason, so an eject captures them too.
            try ejectConnection("the connection with final counters")
        }

        let delayedStopSessionID = UUID(
            uuidString: "01234567-89ab-cdef-0123-456789abcdef")!
        let delayedStopTelemetryURL = root.appendingPathComponent(
            "connection-final-counters")
        let delayedStopCompletedAt: UInt64 = 1_000_000_000_000
        try completePerformanceSession(
            sessionID: delayedStopSessionID,
            readBytes: 12_345, writtenBytes: 67_890,
            completedAt: delayedStopCompletedAt,
            telemetryURL: delayedStopTelemetryURL,
            removeTelemetryBeforeStop: true)
        performanceClock.set(
            delayedStopCompletedAt + performanceHistoryHorizon - 1)
        let retainedFinalPerformance = supervisor.performance()
        try check(
            retainedFinalPerformance.state == .disconnected &&
                retainedFinalPerformance.transports.isEmpty &&
                retainedFinalPerformance.counters == [
                    RotorFSServicePerformanceCounter(
                        sourceID: sharedID,
                        sessionID: delayedStopSessionID,
                        kind: .connection,
                        readBytes: 12_345, writtenBytes: 67_890,
                        completedAtNanoseconds:
                            delayedStopCompletedAt - 1,
                        isFinal: false),
                    RotorFSServicePerformanceCounter(
                        sourceID: sharedID,
                        sessionID: delayedStopSessionID,
                        kind: .connection,
                        readBytes: 12_345, writtenBytes: 67_890,
                        completedAtNanoseconds: delayedStopCompletedAt,
                        isFinal: true),
                ],
            "a just-inside-horizon final is retained after telemetry-path cleanup")
        let emittedOncePerformance = supervisor.performance()
        try check(
            emittedOncePerformance.state == .disconnected &&
                emittedOncePerformance.counters.isEmpty,
            "an in-window final is emitted exactly once")

        let unavailableSessionID = UUID()
        let unavailableCompletedAt: UInt64 = 3_000_000_000_000
        try completePerformanceSession(
            sessionID: unavailableSessionID,
            readBytes: 31_000, writtenBytes: 32_000,
            completedAt: unavailableCompletedAt,
            telemetryURL: root.appendingPathComponent(
                "unavailable-aging-final-counters"))
        let missingTelemetryURL = root.appendingPathComponent(
            "missing-active-telemetry")
        setenv(
            "ROTORFS_TEST_SERVICE_TELEMETRY_PATH",
            missingTelemetryURL.path, 1)
        performanceClock.set(
            unavailableCompletedAt + performanceHistoryHorizon)
        reply = supervisor.startConnection(id: sharedID)
        try check(reply.success,
                  "start active connection with unavailable telemetry")
        try waitUntil("connection with unavailable telemetry mounts") {
            let status = supervisor.status().status.connections[0]
            return status.state == .running && status.connection.mounted
        }
        let unavailableAgingPerformance = supervisor.performance()
        try check(
            unavailableAgingPerformance.state == .unavailable &&
                unavailableAgingPerformance.counters.isEmpty &&
                unavailableAgingPerformance.transports == ["rdma"] &&
                unavailableAgingPerformance.detail ==
                    "A RotorFS data plane did not provide its performance counters at a session change." &&
                unavailableAgingPerformance.discardedCheckpoints,
            "an unavailable snapshot still expires old queued finals, and a session change whose counters never arrived says the checkpoints are discarded")
        let healedSessionID = UUID()
        try telemetryPage(
            sessionID: healedSessionID, read: 51, written: 52
        ).write(to: missingTelemetryURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: missingTelemetryURL.path)
        performanceClock.set(
            unavailableCompletedAt + performanceHistoryHorizon + 1)
        let healedPerformance = supervisor.performance()
        try check(
            healedPerformance.state == .available &&
                healedPerformance.counters.contains {
                    $0.sessionID == healedSessionID && !$0.isFinal &&
                        $0.kind == .connection &&
                        $0.trustID == firstTrustID
                },
            "a late counter page heals connection telemetry without a reconnect and attributes the live counter to the connection's trusted Mac")
        performanceClock.set(
            unavailableCompletedAt + performanceHistoryHorizon + 2)
        try ejectConnection("the connection with unavailable telemetry")
        let healedFinalPerformance = supervisor.performance()
        let afterUnavailableRecovery = supervisor.performance()
        try check(
            healedFinalPerformance.state == .disconnected &&
                healedFinalPerformance.counters.contains {
                    $0.sessionID == healedSessionID && $0.isFinal
                } &&
                !healedFinalPerformance.counters.contains {
                    $0.readBytes == 31_000
                } &&
                afterUnavailableRecovery.state == .disconnected &&
                afterUnavailableRecovery.counters.isEmpty,
            "the healed source yields finals at stop and expired finals stay gone")

        let duplicateSessionID = UUID()
        let duplicateCompletedAt: UInt64 = 4_000_000_000_000
        let duplicateTelemetryURL = root.appendingPathComponent(
            "duplicate-final-counters")
        try completePerformanceSession(
            sessionID: duplicateSessionID,
            readBytes: 41_000, writtenBytes: 42_000,
            completedAt: duplicateCompletedAt,
            telemetryURL: duplicateTelemetryURL)
        try completePerformanceSession(
            sessionID: duplicateSessionID,
            readBytes: 43_000, writtenBytes: 44_000,
            completedAt: duplicateCompletedAt +
                performanceHistoryHorizon - 1,
            telemetryURL: duplicateTelemetryURL)
        performanceClock.set(
            duplicateCompletedAt + performanceHistoryHorizon)
        let duplicateExpiredPerformance = supervisor.performance()
        let afterDuplicateExpiry = supervisor.performance()
        try check(
            duplicateExpiredPerformance.state == .disconnected &&
                duplicateExpiredPerformance.counters == [
                    RotorFSServicePerformanceCounter(
                        sourceID: sharedID,
                        sessionID: duplicateSessionID,
                        kind: .connection,
                        readBytes: 41_000, writtenBytes: 42_000,
                        completedAtNanoseconds: duplicateCompletedAt - 1,
                        isFinal: false),
                    RotorFSServicePerformanceCounter(
                        sourceID: sharedID,
                        sessionID: duplicateSessionID,
                        kind: .connection,
                        readBytes: 41_000, writtenBytes: 42_000,
                        completedAtNanoseconds: duplicateCompletedAt,
                        isFinal: true),
                    RotorFSServicePerformanceCounter(
                        sourceID: sharedID,
                        sessionID: duplicateSessionID,
                        kind: .connection,
                        readBytes: 43_000, writtenBytes: 44_000,
                        completedAtNanoseconds: duplicateCompletedAt +
                            performanceHistoryHorizon - 2,
                        isFinal: false),
                    RotorFSServicePerformanceCounter(
                        sourceID: sharedID,
                        sessionID: duplicateSessionID,
                        kind: .connection,
                        readBytes: 43_000, writtenBytes: 44_000,
                        completedAtNanoseconds: duplicateCompletedAt +
                            performanceHistoryHorizon - 1,
                        isFinal: true),
                ] &&
                afterDuplicateExpiry.counters.isEmpty,
            "changed same-session checkpoints preserve boundary and recent pairs once")

        // What meters an active connection is the map the coordinator
        // took as the ready event entered its stream, not the pathname
        // that event named: the session's broker is free to unlink the
        // page the moment its acquisition is acknowledged, and the ready
        // event reaches the supervisor queue after that. Here the
        // pathname is removed while the ready event waits at that queue,
        // and the connection is metered all the same.
        let retainedMapSessionID = UUID()
        let retainedMapTelemetryURL = root.appendingPathComponent(
            "retained-map-telemetry")
        try telemetryPage(
            sessionID: retainedMapSessionID, read: 61, written: 62
        ).write(to: retainedMapTelemetryURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: retainedMapTelemetryURL.path)
        setenv(
            "ROTORFS_TEST_SERVICE_TELEMETRY_PATH",
            retainedMapTelemetryURL.path, 1)
        let afterMountStarted = root.appendingPathComponent(
            "connection-after-mount-started")
        let afterMountRelease = root.appendingPathComponent(
            "connection-after-mount-release")
        try check(
            mkfifo(afterMountRelease.path, 0o600) == 0,
            "create the after-mount gate")
        setenv(
            "ROTORFS_TEST_HOSTED_BLOCK_COMMAND", "connection after mount", 1)
        setenv(
            "ROTORFS_TEST_HOSTED_BLOCK_STARTED", afterMountStarted.path, 1)
        setenv(
            "ROTORFS_TEST_HOSTED_BLOCK_RELEASE", afterMountRelease.path, 1)
        let mountedRouted = DispatchSemaphore(value: 0)
        let readyRouteReached = DispatchSemaphore(value: 0)
        let readyRouteRelease = DispatchSemaphore(value: 0)
        let mountedRouteOnce = RotorFSTestOneShot()
        let readyRouteOnce = RotorFSTestOneShot()
        // The mounted event is routed first and on its own — the session
        // holds the gate until the Agent has taken it — so the barrier
        // below is the ready event's, after its acquisition and before
        // the supervisor applies it.
        supervisor.connectionDocumentRouteTestInterleave = {
            if mountedRouteOnce.claim() {
                mountedRouted.signal()
                return
            }
            guard readyRouteOnce.claim() else { return }
            readyRouteReached.signal()
            holdForTestRelease(
                readyRouteRelease,
                "the removed telemetry pathname's ready route hook")
        }
        performanceClock.set(5_000_000_000_000)
        reply = supervisor.startConnection(id: sharedID)
        try check(
            reply.success,
            "start the connection whose telemetry pathname is removed")
        try check(
            mountedRouted.wait(timeout: .now() + testEventGuard) == .success,
            "the mounted event reaches the Agent before the session emits its readiness")
        try waitUntil("the session reaches the after-mount gate") {
            FileManager.default.fileExists(atPath: afterMountStarted.path)
        }
        // The writer is held until the session is past the gate: a
        // writer that closed before the session's own open would leave
        // the fifo without one, and the session would wait for ever.
        let afterMountDescriptor = Darwin.open(
            afterMountRelease.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        try check(
            afterMountDescriptor >= 0, "release the after-mount gate")
        try check(
            readyRouteReached.wait(timeout: .now() + testEventGuard) == .success,
            "the acknowledged ready event reaches its supervisor-queue barrier")
        try FileManager.default.removeItem(at: retainedMapTelemetryURL)
        try check(
            !FileManager.default.fileExists(
                atPath: retainedMapTelemetryURL.path),
            "broker cleanup removes the telemetry pathname before the ready event is applied")
        readyRouteRelease.signal()
        try waitUntil("the connection whose pathname was removed mounts") {
            let status = supervisor.status().status.connections[0]
            return status.state == .running && status.connection.mounted
        }
        Darwin.close(afterMountDescriptor)
        supervisor.connectionDocumentRouteTestInterleave = nil
        unsetenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND")
        unsetenv("ROTORFS_TEST_HOSTED_BLOCK_STARTED")
        unsetenv("ROTORFS_TEST_HOSTED_BLOCK_RELEASE")
        let retainedMapPerformance = supervisor.performance()
        try check(
            retainedMapPerformance.state == .available &&
                retainedMapPerformance.transports == ["rdma"] &&
                !retainedMapPerformance.discardedCheckpoints &&
                retainedMapPerformance.counters.contains {
                    $0.completedAtNanoseconds == nil &&
                        $0.sourceID == sharedID &&
                        $0.sessionID == retainedMapSessionID &&
                        $0.kind == .connection &&
                        $0.readBytes == 61 && $0.writtenBytes == 62 &&
                        $0.trustID == firstTrustID
                },
            "an active connection is metered from the map the coordinator acquired, with the pathname gone before the ready event was applied")
        try ejectConnection("the connection whose pathname was removed")
        let retainedMapFinal = supervisor.performance()
        try check(
            retainedMapFinal.state == .disconnected &&
                retainedMapFinal.counters.contains {
                    $0.sessionID == retainedMapSessionID && $0.isFinal &&
                        $0.readBytes == 61 && $0.writtenBytes == 62
                },
            "the same map yields the final counters when that connection ends")
        unsetenv("ROTORFS_TEST_SERVICE_TELEMETRY_PATH")

        // The inventory scenarios below hold the inventory command, and the
        // test ends the wait for it with the supervisor's expiry trigger,
        // as the deadline would. An overlapping reload waits for admission
        // on the supervisor queue, which the stalled pass holds until that
        // wait ends; the stalled pass is then held as it returns, before it
        // clears admission, until the overlapping reload has joined it. The
        // replies come while the command is still held, so they came at the
        // deadline and not when the command ended. The reload observer
        // counts each join: a call queued behind an abandoned one times out
        // in the same words, so the replies alone cannot tell a join from a
        // pass of its own.
        let overlaps = Mutex(0)
        let overlapJoined = DispatchSemaphore(value: 0)
        let stalledPassReturns = RotorFSTestOneShot()
        supervisor.reloadPassTestObserver = { event in
            switch event {
            case .overlappedPassCaptured:
                overlaps.withLock { $0 += 1 }
                overlapJoined.signal()
            case .admittedPassReturned:
                guard stalledPassReturns.claim() else { return }
                holdForTestRelease(
                    overlapJoined,
                    "the stalled pass until the overlapping reload joins it")
            case .admittedPassCleared:
                break
            }
        }
        let stalledInventoryExpiry = RotorFSAbandonedFlag()
        supervisor.inventoryExpiryTestTrigger = stalledInventoryExpiry
        setenv("ROTORFS_TEST_SERVICE_HANG_COMMAND", "share list", 1)
        let hangLogURL = root.appendingPathComponent("hang.log")
        FileManager.default.createFile(
            atPath: hangLogURL.path, contents: Data())
        setenv("ROTORFS_TEST_SERVICE_HANG_LOG", hangLogURL.path, 1)
        let concurrentReloads = RotorFSServiceReplyCollector()
        let reloadsFinished = DispatchGroup()
        reloadsFinished.enter()
        DispatchQueue.global().async {
            concurrentReloads.append(supervisor.reload())
            reloadsFinished.leave()
        }
        try waitUntil("the stalled inventory attempt begins") {
            (try? Data(contentsOf: hangLogURL))?.isEmpty == false
        }
        reloadsFinished.enter()
        DispatchQueue.global().async {
            concurrentReloads.append(supervisor.reload())
            reloadsFinished.leave()
        }
        stalledInventoryExpiry.set()
        try check(
            reloadsFinished.wait(timeout: .now() + testEventGuard) == .success,
            "overlapping reloads return within \(testEventGuardSeconds) seconds of the inventory deadline while the stalled command is held")
        supervisor.reloadPassTestObserver = nil
        supervisor.inventoryExpiryTestTrigger = nil
        unsetenv("ROTORFS_TEST_SERVICE_HANG_COMMAND")
        unsetenv("ROTORFS_TEST_SERVICE_HANG_LOG")
        try check(
            overlaps.withLock { $0 } == 1 &&
                concurrentReloads.snapshot.count == 2 &&
                concurrentReloads.snapshot.allSatisfy {
                    !$0.success &&
                        $0.message?.contains("inventory command timed out") == true
                },
            "overlapping reloads share the stalled inventory result")
        try check(
            String(
                decoding: (try? Data(contentsOf: hangLogURL)) ?? Data(),
                as: UTF8.self) == "share list\n",
            "overlapping reloads coalesce onto a single stalled inventory attempt")
        let timedOutStatus = supervisor.status()
        try check(
            !timedOutStatus.success &&
                timedOutStatus.status.inventoryError?.contains(
                    "inventory command timed out") == true,
            "responsive status marks timed-out inventory unavailable")
        reply = supervisor.reload()
        try check(reply.success,
                  "inventory reload recovers after a timed-out call")

        // Pin the admission contract: a fresh supervisor's first activation
        // stalls in an inventory command. A reload admitted during that
        // window must wait for the in-flight activation and reuse its
        // reply; it must not return the overlap fallback or any reply
        // recorded before the activation.
        setenv(
            "ROTORFS_TEST_SERVICE_HANG_COMMAND",
            "share list", 1)
        try Data().write(to: hangLogURL)
        setenv("ROTORFS_TEST_SERVICE_HANG_LOG", hangLogURL.path, 1)
        let overlapSupervisor = RotorFSShareSupervisor(
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
                connectionExactMountInspector: testExactMountIsPresent)
        overlapSupervisor.inventoryTimeoutOverride = heldInventoryDeadline
        let activationExpiry = RotorFSAbandonedFlag()
        overlapSupervisor.inventoryExpiryTestTrigger = activationExpiry
        let activationOverlaps = Mutex(0)
        let activationJoined = DispatchSemaphore(value: 0)
        let activationReturns = RotorFSTestOneShot()
        overlapSupervisor.reloadPassTestObserver = { event in
            switch event {
            case .overlappedPassCaptured:
                activationOverlaps.withLock { $0 += 1 }
                activationJoined.signal()
            case .admittedPassReturned:
                guard activationReturns.claim() else { return }
                holdForTestRelease(
                    activationJoined,
                    "the stalled activation until the reload joins it")
            case .admittedPassCleared:
                break
            }
        }
        let stalledActivation = RotorFSServiceReplyCollector()
        let overlappedReloads = RotorFSServiceReplyCollector()
        let activationFinished = DispatchGroup()
        activationFinished.enter()
        DispatchQueue.global().async {
            stalledActivation.append(overlapSupervisor.activate())
            activationFinished.leave()
        }
        try waitUntil("the stalled activation inventory attempt begins") {
            (try? Data(contentsOf: hangLogURL))?.isEmpty == false
        }
        activationFinished.enter()
        DispatchQueue.global().async {
            overlappedReloads.append(overlapSupervisor.reload())
            activationFinished.leave()
        }
        activationExpiry.set()
        try check(
            activationFinished.wait(timeout: .now() + testEventGuard) ==
                .success,
            "the stalled activation and its reload return within \(testEventGuardSeconds) seconds of the inventory deadline")
        overlapSupervisor.reloadPassTestObserver = nil
        overlapSupervisor.inventoryExpiryTestTrigger = nil
        unsetenv("ROTORFS_TEST_SERVICE_HANG_COMMAND")
        unsetenv("ROTORFS_TEST_SERVICE_HANG_LOG")
        try check(
            activationOverlaps.withLock { $0 } == 1 &&
                overlappedReloads.snapshot.count == 1 &&
                overlappedReloads.snapshot.allSatisfy {
                    !$0.success &&
                        $0.message?.contains(
                            "inventory command timed out") == true
                } &&
                stalledActivation.snapshot.count == 1 &&
                stalledActivation.snapshot.allSatisfy {
                    !$0.success &&
                        $0.message?.contains(
                            "inventory command timed out") == true
                } &&
                String(
                    decoding: (try? Data(contentsOf: hangLogURL)) ?? Data(),
                    as: UTF8.self) ==
                    "share list\n",
            "a reload overlapping a stalled activation waits for and reuses its result")
        overlapSupervisor.shutdown()

        // A waiter must read the reply of the exact pass it overlapped,
        // even when a later pass completes before the waiter is scheduled.
        // The seam runs a full second pass after the stalled pass clears
        // itself but before its waiter is released, so the waiter would
        // observe the newer reply if replies were held in one shared slot.
        let sharedSlotExpiry = RotorFSAbandonedFlag()
        supervisor.inventoryExpiryTestTrigger = sharedSlotExpiry
        setenv("ROTORFS_TEST_SERVICE_HANG_COMMAND", "share list", 1)
        try Data().write(to: hangLogURL)
        setenv("ROTORFS_TEST_SERVICE_HANG_LOG", hangLogURL.path, 1)
        let stalledPassReplies = RotorFSServiceReplyCollector()
        let interleavedReplies = RotorFSServiceReplyCollector()
        let waiterReplies = RotorFSServiceReplyCollector()
        let overlapPassFinished = DispatchGroup()
        // Signalled once the waiter has captured the in-flight pass, which
        // is the point its result becomes bound to that pass.
        let waiterJoinedPass = DispatchSemaphore(value: 0)
        let waitersJoined = Mutex(0)
        // The hold and the interleave run for the stalled pass only, not
        // for the pass the interleave starts.
        let stalledReturnOnce = RotorFSTestOneShot()
        let interleaveOnce = RotorFSTestOneShot()
        supervisor.reloadPassTestObserver = { event in
            switch event {
            case .overlappedPassCaptured:
                waitersJoined.withLock { $0 += 1 }
                waiterJoinedPass.signal()
            case .admittedPassReturned:
                guard stalledReturnOnce.claim() else { return }
                holdForTestRelease(
                    waiterJoinedPass,
                    "the stalled shared-slot pass until its waiter joins it")
            case .admittedPassCleared:
                guard interleaveOnce.claim() else { return }
                // The stalled pass has recorded its timeout and released
                // admission; let this pass succeed, with no expiry, so the
                // replies differ.
                unsetenv("ROTORFS_TEST_SERVICE_HANG_COMMAND")
                supervisor.inventoryExpiryTestTrigger = nil
                interleavedReplies.append(supervisor.reload())
            }
        }
        overlapPassFinished.enter()
        DispatchQueue.global().async {
            stalledPassReplies.append(supervisor.reload())
            overlapPassFinished.leave()
        }
        try waitUntil("the shared-slot stalled inventory attempt begins") {
            (try? Data(contentsOf: hangLogURL))?.isEmpty == false
        }
        overlapPassFinished.enter()
        DispatchQueue.global().async {
            waiterReplies.append(supervisor.reload())
            overlapPassFinished.leave()
        }
        sharedSlotExpiry.set()
        try check(
            overlapPassFinished.wait(timeout: .now() + testEventGuard) ==
                .success,
            "the stalled pass and its waiter return within \(testEventGuardSeconds) seconds of the inventory deadline")
        supervisor.reloadPassTestObserver = nil
        supervisor.inventoryExpiryTestTrigger = nil
        unsetenv("ROTORFS_TEST_SERVICE_HANG_COMMAND")
        unsetenv("ROTORFS_TEST_SERVICE_HANG_LOG")
        try check(
            waitersJoined.withLock { $0 } == 1,
            "the overlapping reload joins the stalled pass before it ends")
        try check(
            stalledPassReplies.snapshot.count == 1 &&
                stalledPassReplies.snapshot.allSatisfy {
                    !$0.success &&
                        $0.message?.contains(
                            "inventory command timed out") == true
                } &&
                interleavedReplies.snapshot.count == 1 &&
                interleavedReplies.snapshot.allSatisfy(\.success) &&
                waiterReplies.snapshot.count == 1 &&
                waiterReplies.snapshot.allSatisfy {
                    !$0.success &&
                        $0.message?.contains(
                            "inventory command timed out") == true
                },
            "a waiter reads its own pass's reply after a later pass completes")
        reply = supervisor.reload()
        try check(reply.success,
                  "inventory reload recovers after an interleaved pass")

        setenv("ROTORFS_TEST_SERVICE_JSON_INVENTORY_ERROR", "true", 1)
        reply = supervisor.reload()
        try check(
            !reply.success &&
                reply.message ==
                    "The identity is inaccessible. Unlock the login Keychain and retry." &&
                reply.message?.contains("{\"error\"") == false,
            "structured inventory failures present message and recovery without raw JSON")
        unsetenv("ROTORFS_TEST_SERVICE_JSON_INVENTORY_ERROR")
        reply = supervisor.reload()
        try check(reply.success,
                  "inventory reload recovers after a structured inventory failure")

        try Data("{invalid".utf8).write(to: peersURL, options: .atomic)
        reply = supervisor.reload()
        try check(
            reply.success,
            "presentation failure does not block lifecycle inventory")
        try check(
            reply.status.trustedPeers == nil &&
                reply.status.presentationError?.contains("trusted peers") == true,
            "unavailable trusted-peer inventory is not reported as empty")

        supervisor.shutdown()
        try waitUntil("primary supervisor shuts down") {
            supervisor.status().status.shares.allSatisfy {
                $0.state == .stopped
            }
        }
        try write([RotorFSTrustedPeer](), to: peersURL)
        try write([RotorFSShareRecord](), to: sharesURL)
        let restartedConnection = RotorFSConnectionRecord(
            id: connection.id, peerTrustID: connection.peerTrustID,
            remoteShareID: connection.remoteShareID,
            cachedPeerName: connection.cachedPeerName,
            cachedShareName: connection.cachedShareName,
            cachedPort: connection.cachedPort,
            mountPath: root.appendingPathComponent(
                "restart-mount", isDirectory: true).path,
            mounted: false, cachedAccess: connection.cachedAccess,
            catalogObservedAt: connection.catalogObservedAt,
            trustState: connection.trustState, runtimeTransport: nil,
            routeClass: nil)
        try write([restartedConnection], to: connectionsURL)
        let restartedWarningSupervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: bundledMockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: bundledMockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
                connectionExactMountInspector: testExactMountIsPresent)
        reply = restartedWarningSupervisor.activate()
        try check(
            reply.success && reply.status.connections.count == 1 &&
                reply.status.connections[0].interruption == nil,
            "an Agent restart clears the in-memory interruption warning")
        restartedWarningSupervisor.shutdown()
        try verifyUnprovedConnectionMountFailsClosed(
            mockURL: bundledMockURL,
            connection: restartedConnection,
            connectionsURL: connectionsURL)
        try write([RotorFSConnectionRecord](), to: connectionsURL)

        let retiredShare = RotorFSShareRecord(
            id: UUID(), name: "Retired Owner", path: "/tmp/RetiredOwner",
            port: 19_822, access: .readOnly)
        let retiredStopStarted = root.appendingPathComponent(
            "retired-stop-started")
        let retiredStopRelease = root.appendingPathComponent(
            "retired-stop-release")
        setenv(
            "ROTORFS_TEST_SERVICE_SHARE_STOP_ID",
            retiredShare.id.uuidString.lowercased(), 1)
        setenv(
            "ROTORFS_TEST_SERVICE_SHARE_STOP_STARTED",
            retiredStopStarted.path, 1)
        setenv(
            "ROTORFS_TEST_SERVICE_SHARE_STOP_RELEASE",
            retiredStopRelease.path, 1)
        // A failed check must not leave the stopping server waiting on its
        // release.
        defer {
            FileManager.default.createFile(
                atPath: retiredStopRelease.path, contents: Data())
        }
        try write([retiredShare], to: sharesURL)
        try Data().write(to: logURL)
        let retiredSupervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: bundledMockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: bundledMockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
                connectionExactMountInspector: testExactMountIsPresent)
        // The held stop exits when the test releases it, so the reloads
        // below see it stopping however long they take.
        retiredSupervisor.shareTransitionTimeoutOverride =
            TimeInterval(testEventGuardSeconds)
        reply = retiredSupervisor.activate()
        try check(
            reply.success,
            "retired-owner fixture starts its exact managed generation")
        try waitUntil("retired-owner fixture emits share readiness") {
            let status = retiredSupervisor.status().status.shares.first
            return status?.state == .running &&
                status?.runtimeSessions != nil
        }
        try write([RotorFSShareRecord](), to: sharesURL)
        reply = retiredSupervisor.reload()
        try waitUntil("removed running item reaches its stop gate") {
            FileManager.default.fileExists(atPath: retiredStopStarted.path)
        }
        try check(
            reply.success && reply.status.shares.count == 1 &&
                reply.status.shares[0].share.id == retiredShare.id &&
                reply.status.shares[0].state == .stopping,
            "removed running item remains owned and visible until terminal stop proof")
        reply = retiredSupervisor.reload()
        try check(
            reply.success && reply.status.shares.count == 1 &&
                reply.status.shares[0].state == .stopping,
            "repeated absent inventory does not discard or duplicate the stopping owner")
        try write([retiredShare], to: sharesURL)
        reply = retiredSupervisor.reload()
        try check(
            reply.success && reply.status.shares.count == 1 &&
                reply.status.shares[0].state == .stopping,
            "a reappearing exact item waits for the old generation to stop")
        FileManager.default.createFile(
            atPath: retiredStopRelease.path, contents: Data())
        try waitUntil("reappearing exact item starts only after old exit") {
            let status = retiredSupervisor.status().status.shares.first
            let starts = try? commands(at: logURL).filter {
                $0 == "share|\(retiredShare.id.uuidString.lowercased())"
            }.count
            return status?.state == .running && starts == 2
        }
        try write([RotorFSShareRecord](), to: sharesURL)
        reply = retiredSupervisor.reload()
        try waitUntil("retired item leaves inventory only after terminal proof") {
            retiredSupervisor.status().status.shares.isEmpty
        }
        try check(
            reply.success,
            "terminally stopped retired item is removed from Agent ownership")
        retiredSupervisor.shutdown()
        unsetenv("ROTORFS_TEST_SERVICE_SHARE_STOP_ID")
        unsetenv("ROTORFS_TEST_SERVICE_SHARE_STOP_STARTED")
        unsetenv("ROTORFS_TEST_SERVICE_SHARE_STOP_RELEASE")

        let launchFailureShare = RotorFSShareRecord(
            id: UUID(), name: "Launchd Failure", path: "/tmp/Launchd",
            port: 19_823, access: .readOnly, desiredState: .stopped)
        try write([launchFailureShare], to: sharesURL)
        let launchFailureSupervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: bundledMockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: bundledMockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
                connectionExactMountInspector: testExactMountIsPresent)
        reply = launchFailureSupervisor.activate()
        try check(
            reply.success && reply.status.shares[0].state == .stopped,
            "durably stopped launchd fixture does not start")
        setenv(
            "ROTORFS_TEST_SERVICE_SHARE_START_FAIL",
            launchFailureShare.id.uuidString.lowercased(), 1)
        reply = launchFailureSupervisor.startShare(
            id: launchFailureShare.id)
        try waitUntil("launchd transition failure is reported") {
            launchFailureSupervisor.status().status.shares[0].state == .failed
        }
        let launchFailureStatus = launchFailureSupervisor.status().status
            .shares[0]
        try check(
            launchFailureStatus.share.desiredState == .running &&
                launchFailureStatus.state == .failed &&
                launchFailureStatus.detail?.contains(
                    "could not start the hosted share server") == true,
            "hosted share launch failure keeps durable intent and runtime truth explicit")
        unsetenv("ROTORFS_TEST_SERVICE_SHARE_START_FAIL")
        reply = launchFailureSupervisor.stopShare(
            id: launchFailureShare.id)
        try check(
            reply.success &&
                reply.status.shares[0].share.desiredState == .stopped,
            "stop after launchd failure cancels retry and persists stopped intent")
        launchFailureSupervisor.shutdown()

        let staleShare = RotorFSShareRecord(
            id: UUID(), name: "Stale Share", path: "/tmp/Stale",
            port: 19_824, access: .readOnly)
        try write([staleShare], to: sharesURL)
        let staleSupervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: bundledMockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: bundledMockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
                connectionExactMountInspector: testExactMountIsPresent)
        reply = staleSupervisor.activate()
        try check(reply.success, "stale-runtime fixture starts")
        try waitUntil("stale-runtime fixture is running") {
            staleSupervisor.status().status.shares[0].state == .running
        }
        let replacementShare = RotorFSShareRecord(
            id: UUID(), name: staleShare.name, path: staleShare.path,
            port: staleShare.port, access: staleShare.access,
            desiredState: .stopped)
        try write([replacementShare], to: sharesURL)
        reply = staleSupervisor.stopShare(id: staleShare.id)
        try check(
            !reply.success &&
                reply.status.inventoryError?.contains(
                    "could not confirm the exact saved share") == true &&
                reply.message?.contains("stopped the last-known runtime fail closed") == true,
            "stale stable-ID mutation fails closed and marks inventory unavailable")
        try waitUntil("stale runtime stops") {
            staleSupervisor.status().status.shares[0].state == .stopped
        }
        let staleStatus = staleSupervisor.status()
        try check(
            !staleStatus.success &&
                staleStatus.status.inventoryError != nil &&
                staleStatus.status.shares[0].share.id == staleShare.id,
            "status exposes cached share state only as stale after ambiguous recovery")
        let blockedStaleStart = staleSupervisor.startShare(id: staleShare.id)
        try check(
            !blockedStaleStart.success &&
                blockedStaleStart.message ==
                    "\(RotorFSReportCode.rfs374.message) \(RotorFSReportCode.rfs374.recovery)" &&
                blockedStaleStart.status.shares[0].state == .stopped,
            "stale inventory blocks lifecycle mutation while preserving fail-closed runtime")
        reply = staleSupervisor.reload()
        try check(
            reply.success &&
                reply.status.inventoryError == nil &&
                reply.status.shares.count == 1 &&
                reply.status.shares[0].share.id == replacementShare.id &&
                reply.status.shares[0].share.desiredState == .stopped &&
                reply.status.shares[0].state == .stopped,
            "rebuild adopts only the replacement share's durable stopped state")
        staleSupervisor.shutdown()

        // --- Audit-coverage rows (correction round) ---

        // A hosted connection launch failure fails the start closed: no
        // session runs and the explicit connect intent is dropped.
        try write([RotorFSShareRecord](), to: sharesURL)
        try write([restartedConnection], to: connectionsURL)
        try write([peer], to: peersURL)
        try Data().write(to: controlModeURL)
        // No session ran, so nothing is in the mount table the Agent
        // reads when the failed launch ends.
        let rejectingSupervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: bundledMockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: bundledMockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
            connectionExactMountInspector: { _ in .absent })
        _ = rejectingSupervisor.activate()
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_LAUNCH_FAIL",
            restartedConnection.id.uuidString.lowercased(), 1)
        _ = rejectingSupervisor.startConnection(id: restartedConnection.id)
        try waitUntil("a hosted connection launch failure fails the start closed") {
            let status = rejectingSupervisor.status().status.connections.first
            return status?.state == .failed &&
                status?.detail?.contains(
                    "could not start the hosted connection session") == true
        }
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_LAUNCH_FAIL")
        rejectingSupervisor.shutdown()
        try write([RotorFSConnectionRecord](), to: connectionsURL)

        // An unproved unmanaged runtime keeps revocation incomplete.
        let unmanagedSupervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: bundledMockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: bundledMockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
                connectionExactMountInspector: testExactMountIsPresent)
        // Its shares answer every control request.
        unmanagedSupervisor.peerControlTimeoutOverride =
            TimeInterval(testEventGuardSeconds)
        let unmanagedShare = RotorFSShareRecord(
            id: share.id, name: share.name, path: share.path,
            port: share.port, access: share.access,
            desiredState: .stopped)
        let unmanagedRevokingPeer = RotorFSTrustedPeer(
            id: peer.id, displayName: peer.displayName,
            fingerprint: peer.fingerprint, state: .revoking,
            createdAt: peer.createdAt, activatedAt: peer.activatedAt,
            revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
            routeHints: peer.routeHints)
        try write([unmanagedShare], to: sharesURL)
        try write([unmanagedRevokingPeer], to: peersURL)
        reply = unmanagedSupervisor.activate()
        try check(reply.success, "unmanaged-probe fixture activates")
        setenv(
            "ROTORFS_TEST_SERVICE_UNMANAGED_SHARE_ID",
            share.id.uuidString.lowercased(), 1)
        reply = unmanagedSupervisor.revokePeerRuntime(trustID: peer.id)
        unsetenv("ROTORFS_TEST_SERVICE_UNMANAGED_SHARE_ID")
        try check(
            !reply.success &&
                reply.message?.contains("unmanaged runtime owner") == true,
            "an unproved unmanaged runtime reported revocation complete")
        reply = unmanagedSupervisor.revokePeerRuntime(trustID: peer.id)
        try check(
            reply.success,
            "revocation converges once the unmanaged runtime is proved absent")
        unmanagedSupervisor.shutdown()

        // A runtime removal that lands between an add plan's prepare and
        // apply phases rejects the stale add.
        let fenceSupervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: bundledMockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: bundledMockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
                connectionExactMountInspector: testExactMountIsPresent)
        // Its shares answer every control request.
        fenceSupervisor.peerControlTimeoutOverride =
            TimeInterval(testEventGuardSeconds)
        let fenceTrustID = UUID()
        let fencePeer = RotorFSTrustedPeer(
            id: fenceTrustID, displayName: "Fence Peer",
            fingerprint: String(repeating: "e", count: 64),
            state: .active, createdAt: trustCreatedAt,
            activatedAt: trustCreatedAt, revokedAt: nil,
            remoteRevocationAcknowledgedAt: nil,
            routeHints: [RotorFSPeerRouteHint(
                host: "fence.local", controlPort: 19_819,
                directAddress: "10.0.20.9", rdmaDevice: "rdma_en9",
                authenticatedAt: trustCreatedAt)])
        let fenceRevokingPeer = RotorFSTrustedPeer(
            id: fenceTrustID, displayName: "Fence Peer",
            fingerprint: fencePeer.fingerprint, state: .revoking,
            createdAt: trustCreatedAt, activatedAt: trustCreatedAt,
            revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
            routeHints: fencePeer.routeHints)
        try write([share], to: sharesURL)
        try write([peer, fencePeer], to: peersURL)
        reply = fenceSupervisor.activate()
        try check(reply.success, "stale-add fence fixture activates")
        try waitUntil("stale-add fence share is serving") {
            fenceSupervisor.status().status.shares.first?.state == .running
        }
        fenceSupervisor.peerOperationTestInterleave = {
            [weak fenceSupervisor] in
            guard let fenceSupervisor else { return }
            fenceSupervisor.peerOperationTestInterleave = nil
            try? write([peer, fenceRevokingPeer], to: peersURL)
            _ = fenceSupervisor.revokePeerRuntime(trustID: fenceTrustID)
        }
        reply = fenceSupervisor.reconcilePeerTrust(trustID: fenceTrustID)
        try check(
            !reply.success &&
                reply.message?.contains("removal intervened") == true,
            "a stale add plan was applied after a runtime removal")
        fenceSupervisor.shutdown()

        try verifyRetirementCensus(
            root: root, sharesURL: sharesURL,
            connectionsURL: connectionsURL, bundledMockURL: bundledMockURL)

        let expiredHolds = RotorFSTestExpiredHolds.shared.all
        try check(
            expiredHolds.isEmpty,
            "every test hold ended at its release, not at its \(testEventGuardSeconds)-second guard: \(expiredHolds.joined(separator: "; "))")

        print("RotorFSServiceTests passed")
    }

    /// The share server's event lines as the supervisor reads them: whole
    /// lines from the event descriptor, decoded with its own decoder.
    private struct EventLines {
        let descriptor: Int32
        private var pending = Data()

        init(descriptor: Int32) {
            self.descriptor = descriptor
        }

        /// The next line, which the server is sure to write.
        mutating func next() throws -> RotorFSShareRuntimeEvent {
            let deadline = DispatchTime.now() + testEventGuard
            while true {
                if let end = pending.firstIndex(of: 0x0a) {
                    let line = pending[pending.startIndex...end]
                    pending.removeSubrange(pending.startIndex...end)
                    return try JSONDecoder().decode(
                        RotorFSShareRuntimeEvent.self, from: Data(line))
                }
                var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                guard DispatchTime.now() < deadline,
                      poll(&ready, 1, 100) >= 0 else {
                    throw TestFailure(
                        description: "no event line arrived within \(testEventGuardSeconds) seconds")
                }
                var bytes = [UInt8](repeating: 0, count: 512)
                let count = ready.revents == 0 ? 0 : Darwin.read(
                    descriptor, &bytes, bytes.count)
                guard count >= 0 else {
                    throw TestFailure(description: "the event stream failed")
                }
                pending.append(contentsOf: bytes[0..<count])
            }
        }
    }

    /// The hosted share runtime's control and event channels: all four ends
    /// are close-on-exec and raise no SIGPIPE, the server's ends too, since
    /// the server writes its event lines on its end of the event pair. A
    /// share folder that does not exist stops the server before it listens,
    /// and the runtime holds every end open until `finish`.
    private static func verifyHostedShareRuntimeChannels(root: URL) throws {
        let lease = try TLRuntimeLease(
            lockURL: root.appendingPathComponent("hosted-share-channels.lock"),
            unavailableMessage: "the hosted share test's lease is held",
            inheritedByExec: false)
        let configuration = RotorFSShareServerConfiguration(
            bindAddress: "127.0.0.1", port: 29_313,
            root: root.appendingPathComponent("hosted-share-channels-missing").path,
            shareID: UUID(), name: "Hosted Channels", readOnly: true,
            telemetryPath: nil, peers: [])
        let runtime = try RotorFSHostedShareRuntime.launch(
            configuration: configuration, lease: lease, onExit: { _, _ in })
        try check(
            runtime.waitForExit(until: .now() + testEventGuard),
            "a hosted share over a missing folder exits")
        for (end, descriptor) in [
            ("the Agent's event end", runtime.eventHandle.fileDescriptor),
            ("the Agent's control end", runtime.controlHandle.fileDescriptor),
            ("the server's event end", runtime.serverEvents),
            ("the server's control end", runtime.serverControl),
        ] {
            var noSignal: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            try check(
                getsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, &length) == 0 &&
                    noSignal != 0,
                "\(end) of a hosted share raises no SIGPIPE")
            try check(
                fcntl(descriptor, F_GETFD) & FD_CLOEXEC != 0,
                "\(end) of a hosted share is close-on-exec")
        }
        try check(runtime.finish(), "the exited hosted share finishes")
    }

    /// The Rust share server as the Swift host starts it, without a
    /// listener: the configuration's share, access, telemetry page and
    /// trusted peers reach Rust, and its share_ready and control_result
    /// lines decode with the supervisor's own decoder.
    private static func verifyHostedShareServerLines(root: URL) throws {
        let folder = root.appendingPathComponent(
            "hosted-share-lines", isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        let page = root.appendingPathComponent("hosted-share-lines-page")
        let shareID = UUID()
        let trusted = RotorFSShareServerConfiguration.Peer(
            trustID: UUID(), fingerprint: String(repeating: "ab", count: 32),
            rdmaDevice: "rdma_en3")
        let configuration = RotorFSShareServerConfiguration(
            bindAddress: "127.0.0.1", port: 29_311, root: folder.path,
            shareID: shareID, name: "Hosted Lines", readOnly: true,
            telemetryPath: page.path, peers: [trusted])
        var control = [Int32](repeating: -1, count: 2)
        var events = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &control) == 0,
              socketpair(AF_UNIX, SOCK_STREAM, 0, &events) == 0 else {
            throw TestFailure(description: "socketpair failed")
        }
        defer { (control + events).filter { $0 >= 0 }.forEach { Darwin.close($0) } }
        let folderDescriptor = Darwin.open(
            folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folderDescriptor >= 0 else {
            throw TestFailure(description: "the share folder did not open")
        }
        let server: RotorFSRustShareServer
        do {
            defer { Darwin.close(folderDescriptor) }
            server = try RotorFSRustShareServer(
                configuration: configuration, root: folderDescriptor,
                control: control[1], events: events[1])
        }
        var lines = EventLines(descriptor: events[0])
        func request(
            _ trustID: UUID, _ fingerprint: String, _ device: String?,
            _ command: UInt32, share: UUID? = nil
        ) throws -> RotorFSShareRuntimeEvent {
            let requestID = UUID()
            guard let wire = RotorFSShareControlWire.request(
                requestID: requestID, shareID: share ?? shareID,
                trustID: trustID, fingerprint: fingerprint, rdmaDevice: device,
                command: command),
                wire.withUnsafeBytes({
                    Darwin.write(control[0], $0.baseAddress!, $0.count)
                }) == wire.count else {
                throw TestFailure(description: "the control request was not sent")
            }
            let result = try lines.next()
            try check(
                result.event == "control_result" &&
                    result.requestID == requestID &&
                    result.command == command &&
                    result.shareID == share ?? shareID &&
                    result.trustID == trustID &&
                    result.clientFingerprint == fingerprint &&
                    result.access == .readOnly && result.runtimeTransport == nil,
                "a control result names its request, share, peer and the share's access")
            return result
        }

        let ready = try lines.next()
        try check(
            ready.event == "share_ready" && ready.shareID == shareID &&
                FileManager.default.fileExists(atPath: page.path),
            "the server announces the configured share and creates its telemetry page")
        let disconnected = try request(
            trusted.trustID, trusted.fingerprint, trusted.rdmaDevice,
            RotorFSShareControlWire.disconnectCommand)
        let removed = try request(
            trusted.trustID, trusted.fingerprint, trusted.rdmaDevice,
            RotorFSShareControlWire.removeTrustedPeerCommand)
        let unknown = try request(
            UUID(), String(repeating: "cd", count: 32), nil,
            RotorFSShareControlWire.removeTrustedPeerCommand)
        let wrongShare = try request(
            trusted.trustID, trusted.fingerprint, nil,
            RotorFSShareControlWire.addTrustedPeerCommand, share: UUID())
        let added = try request(
            UUID(), String(repeating: "ef", count: 32), "rdma_en4",
            RotorFSShareControlWire.addTrustedPeerCommand)
        try check(
            disconnected.success == false &&
                disconnected.code == "not_connected" &&
                removed.success == true && removed.code == nil &&
                unknown.success == false && unknown.code == "not_authorized" &&
                wrongShare.success == false && wrongShare.code == "wrong_share" &&
                added.success == true,
            "the configured peer is trusted from the start and the registry answers every control")
        try check(server.destroy() == 0, "the server stops and joins its threads")
    }

    /// The share folder's FSEvents stream beside the Rust server, as the
    /// watch's own count of the streams it started shows it. A server no
    /// client polls starts no stream at any maintain pass, and its destroy
    /// closes the watch's descriptor all the same. Over a TLS session, a
    /// poll before any stream runs answers Reset, and the one maintain pass
    /// after it starts a stream, which journals a name created in the
    /// folder. The pass after the stream reports that the folder moved
    /// starts one new stream, which watches the folder at its new path
    /// since it reports the next move too, and destroy stops the stream
    /// before the server and closes every descriptor of the folder they
    /// held. The test waits on FSEvents itself, under the guard, since the
    /// stream's deliveries are what it checks. When a journal stops wanting
    /// its stream is decided in Rust over the clock its tests pass in
    /// (CoreRust/src/server/changes_tests.rs), and the Rust owner tests
    /// poll the journal over a session as share opcode 16.
    private static func verifyHostedShareWatch(root: URL) throws {
        let folder = root.appendingPathComponent(
            "hosted-share-watch", isDirectory: true)
        let moved = root.appendingPathComponent(
            "hosted-share-watch-moved", isDirectory: true)
        let movedAgain = root.appendingPathComponent(
            "hosted-share-watch-moved-again", isDirectory: true)
        let sub = folder.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(
            at: sub, withIntermediateDirectories: true)
        var control = [Int32](repeating: -1, count: 2)
        var events = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &control) == 0,
              socketpair(AF_UNIX, SOCK_STREAM, 0, &events) == 0 else {
            throw TestFailure(description: "socketpair failed")
        }
        defer { (control + events).filter { $0 >= 0 }.forEach { Darwin.close($0) } }
        let shareID = UUID()
        func serve(
            _ peers: [RotorFSShareServerConfiguration.Peer] = [], port: UInt16 = 29_312
        ) throws -> RotorFSRustShareServer {
            let folderDescriptor = Darwin.open(
                folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard folderDescriptor >= 0 else {
                throw TestFailure(description: "the share folder did not open")
            }
            defer { Darwin.close(folderDescriptor) }
            return try RotorFSRustShareServer(
                configuration: RotorFSShareServerConfiguration(
                    bindAddress: "127.0.0.1", port: port, root: folder.path,
                    shareID: shareID, name: "Hosted Watch", readOnly: false,
                    telemetryPath: nil, peers: peers),
                root: folderDescriptor, control: control[1], events: events[1])
        }
        var shared = stat()
        try check(lstat(folder.path, &shared) == 0, "the share folder is there")
        // The descriptors this process holds on the share folder, which
        // keeps its inode wherever it moves. Other threads of the suite
        // open and close descriptors of their own as these steps run, so
        // only these are counted.
        func onFolder() -> Int {
            ((try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd")) ?? [])
                .compactMap { Int32($0) }
                .filter { descriptor in
                    var held = stat()
                    return fstat(descriptor, &held) == 0 &&
                        held.st_dev == shared.st_dev && held.st_ino == shared.st_ino
                }.count
        }

        let unserved = onFolder()
        let unpolled = try serve()
        for _ in 0..<3 {
            try check(unpolled.maintain() == 0, "a maintain pass with no poll")
        }
        try check(unpolled.watchStreamsStarted == 0, "no stream runs before a client polls")
        try check(onFolder() > unserved, "the unpolled server holds the folder")
        try check(unpolled.destroy() == 0, "the server stops its watch, then its threads")
        try check(
            onFolder() == unserved,
            "the server and its watch close every descriptor they opened on the folder")

        let (serverIdentity, serverFingerprint) = try inMemoryTLSIdentity()
        let (clientIdentity, clientFingerprint) = try inMemoryTLSIdentity()
        let listener = try RotorFSTLSListener(
            address: "127.0.0.1", port: 0, identity: serverIdentity)
        defer { listener.cancel() }
        let trustID = UUID()
        let unwatched = onFolder()
        let server = try serve(
            [.init(trustID: trustID, fingerprint: clientFingerprint.rawValue, rdmaDevice: "")],
            port: listener.port)
        // A failed check stops the server before its sockets close.
        var serving = true
        defer { if serving { _ = server.destroy() } }
        // The session's connect, accept, records and replies are sure to
        // come; the guard only ends a hang.
        let guardMilliseconds = Int32(testEventGuardSeconds * 1000)
        let client = try RotorFSTLSChannel.connect(
            host: "127.0.0.1", port: listener.port, identity: clientIdentity,
            expectedPeer: serverFingerprint, timeoutMilliseconds: guardMilliseconds)
        defer { client.cancel() }
        let channel = RotorFSTLSChannels.retainedHandle(
            try listener.accept(timeoutMilliseconds: guardMilliseconds))
        guard server.accept(channel) == 0 else {
            Unmanaged<RotorFSTLSChannel>.fromOpaque(channel).release()
            throw TestFailure(description: "the server refused the trusted channel")
        }
        func send(_ bytes: [UInt8]) throws {
            try check(
                bytes.withUnsafeBytes {
                    client.write($0.baseAddress!, count: $0.count, timeoutMilliseconds: guardMilliseconds)
                } == 0,
                "the client's record is sent")
        }
        func receive(_ count: Int) throws -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: count)
            var received = 0
            while received < count {
                let got = bytes.withUnsafeMutableBytes {
                    client.read(
                        into: $0.baseAddress! + received, count: count - received,
                        timeoutMilliseconds: guardMilliseconds)
                }
                guard got > 0 else {
                    throw TestFailure(description: "the server's record was cut short")
                }
                received += got
            }
            return bytes
        }
        var hello = [UInt8](repeating: 0, count: MemoryLayout<TLShareHelloWire>.size)
        for (offset, value) in [
            (0, UInt32(TLShareHelloMagic)), (4, UInt32(TLShareProtocolVersion)),
            (8, UInt32(TLShareFlagBulkTCP)),
        ] {
            withUnsafeBytes(of: value.bigEndian) {
                hello.replaceSubrange(offset..<(offset + 4), with: $0)
            }
        }
        withUnsafeBytes(of: shareID.uuid) { hello.replaceSubrange(16..<32, with: $0) }
        withUnsafeBytes(of: trustID.uuid) { hello.replaceSubrange(32..<48, with: $0) }
        try send(hello)
        try check(
            try receive(MemoryLayout<TLShareConfigWire>.size)[8..<12].allSatisfy { $0 == 0 },
            "the trusted peer's bulk-TCP session is granted")
        var requests: UInt64 = 0
        // A reply's entry: a directory's inode, its flags and the name that
        // follows them.
        struct Entry: Equatable {
            let inode: UInt64
            let flags: UInt32
            var name = ""
        }
        // One Changes poll of the journal at the cursor: whether it reset,
        // the journal and cursor it named, and its entries.
        func poll(
            _ journal: UInt64, _ cursor: UInt64
        ) throws -> (reset: Bool, journal: UInt64, cursor: UInt64, entries: [Entry]) {
            requests += 1
            var request = TLShareRequestWire()
            request.magic = UInt32(TLShareRequestMagic).bigEndian
            request.version = UInt32(TLShareProtocolVersion).bigEndian
            request.operation = TLShareOperationChanges.rawValue.bigEndian
            request.requestID = requests.bigEndian
            request.handle = journal.bigEndian
            request.generation = cursor.bigEndian
            try send(withUnsafeBytes(of: request) { Array($0) })
            let response = try receive(MemoryLayout<TLShareResponseWire>.size)
                .withUnsafeBytes { $0.loadUnaligned(as: TLShareResponseWire.self) }
            try check(
                UInt64(bigEndian: response.requestID) == requests &&
                    UInt32(bigEndian: response.status) == 0,
                "the poll is answered")
            let payload = try receive(Int(UInt32(bigEndian: response.payloadLength)))
            let size = MemoryLayout<TLShareChangeWire>.size
            var entries: [Entry] = []
            var offset = 0
            while offset + size <= payload.count {
                let entry = payload.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: offset, as: TLShareChangeWire.self)
                }
                let end = offset + size + Int(UInt32(bigEndian: entry.nameLength))
                guard end <= payload.count else { break }
                entries.append(
                    Entry(
                        inode: UInt64(bigEndian: entry.inode), flags: UInt32(bigEndian: entry.flags),
                        name: String(decoding: payload[(offset + size)..<end], as: UTF8.self)))
                offset = end
            }
            try check(
                offset == payload.count && entries.count == Int(UInt64(bigEndian: response.size)),
                "the entries fill the payload")
            return (
                UInt32(bigEndian: response.mode) == UInt32(TLShareChangesReset),
                UInt64(bigEndian: response.handle),
                UInt64(bigEndian: response.bytesTransferred),
                entries)
        }
        let dormant = try poll(0, 0)
        try check(
            dormant.reset && dormant.entries.isEmpty,
            "a poll before any stream runs answers Reset")
        try check(server.maintain() == 0, "the maintain pass after the poll")
        try check(server.watchStreamsStarted == 1, "the maintain pass after a poll starts a stream")
        let started = try poll(dormant.journal, dormant.cursor)
        try check(
            started.reset && started.journal == dormant.journal &&
                started.cursor > dormant.cursor,
            "the stream's start resets the journal")
        var directory = stat()
        try check(lstat(sub.path, &directory) == 0, "the folder's directory is there")
        let created = Darwin.open(
            sub.appendingPathComponent("new").path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC,
            0o600)
        try check(created >= 0, "a name is created in the folder")
        Darwin.close(created)
        try waitUntil("the stream to journal the directory of the new name") {
            (try? poll(started.journal, started.cursor))?.entries == [Entry(inode: directory.st_ino, flags: 0)]
        }
        // A directory that comes and goes there journals that directory
        // with its name, as a subtree, and that directory plainly again, and
        // resets nothing.
        let gone = sub.appendingPathComponent("gone").path
        try check(mkdir(gone, 0o700) == 0 && rmdir(gone) == 0, "a directory comes and goes in the folder")
        try waitUntil("the stream to journal the directory where a directory went away as a subtree") {
            (try? poll(started.journal, started.cursor))?.entries == [
                Entry(inode: directory.st_ino, flags: UInt32(TLShareChangeSubtree), name: "gone"),
                Entry(inode: directory.st_ino, flags: 0),
            ]
        }
        // A file removed there journals that directory with its name, as
        // gone, and resets nothing.
        try check(
            unlink(sub.appendingPathComponent("new").path) == 0, "a file is removed from the folder")
        try waitUntil("the stream to journal the directory where a file went away as gone") {
            (try? poll(started.journal, started.cursor))?.entries.contains(
                Entry(inode: directory.st_ino, flags: UInt32(TLShareChangeGone), name: "new")) == true
        }
        try FileManager.default.moveItem(at: folder, to: moved)
        try waitUntil("the stream to report the folder's move") { server.watchMoveReported }
        try check(
            server.maintain() == 0 && server.watchStreamsStarted == 2,
            "the maintain pass after the folder's move starts one new stream")
        // That pass cleared the old stream's report once the stream had
        // stopped, so only the new stream can report this move.
        try FileManager.default.moveItem(at: moved, to: movedAgain)
        try waitUntil("the new stream to report the folder's next move") {
            server.watchMoveReported
        }
        try check(
            server.maintain() == 0 && server.watchStreamsStarted == 3,
            "the maintain pass after the next move starts the watch at the new path")
        try check(onFolder() > unwatched, "the server and its watch hold the folder")
        serving = false
        try check(server.destroy() == 0, "the server stops its watch, then its threads")
        try check(
            onFolder() == unwatched,
            "the server and its watch close the folder's descriptors after its streams ran")
    }

    /// The ends of one share session a test drives: the server's channel,
    /// with the one retain the server takes, and the table it is reached
    /// through; the fingerprint and link the server sees on it; the client's
    /// end; and whether the channel was freed.
    private struct HostedShareSessionEnds {
        let channel: UnsafeMutableRawPointer
        let table: RotorFSChannelIO
        let fingerprint: String
        let link: RotorFSLinkClass?
        let send: ([UInt8]) -> Bool
        /// Up to the count's bytes, fewer when the client's end fails.
        let receive: (Int) -> [UInt8]
        let close: () -> Void
        let released: () -> Bool
    }

    /// A session's lines as the Rust server writes them for the supervisor:
    /// a bulk-TCP session over a socket pair channel table, on a read-only
    /// share with a telemetry page, connects and disconnects, and both
    /// session events decode with the supervisor's own decoder, naming the
    /// share, the peer, the access, the session's transport, the channel's
    /// link and the page's session and counters. The server releases the
    /// channel once it is destroyed.
    private static func verifyHostedShareSessionLines(root: URL) throws {
        var session = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &session) == 0 else {
            throw TestFailure(description: "socketpair failed")
        }
        var noSIGPIPE: Int32 = 1
        for descriptor in session {
            _ = setsockopt(
                descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE,
                socklen_t(MemoryLayout<Int32>.size))
        }
        // The server's end of the session belongs to its channel object.
        let client = session[1]
        let fingerprint = String(repeating: "ab", count: 32)
        weak var released: RotorFSTestServerChannel?
        let channel: UnsafeMutableRawPointer
        do {
            let object = RotorFSTestServerChannel(
                descriptor: session[0], fingerprint: fingerprint,
                link: "thunderbolt")
            released = object
            channel = Unmanaged.passRetained(object).toOpaque()
        }
        try verifyHostedShareSession(
            root: root, name: "Hosted Sessions", port: 29_313,
            ends: HostedShareSessionEnds(
                channel: channel, table: RotorFSTestServerChannel.table,
                fingerprint: fingerprint, link: .thunderbolt,
                send: { Darwin.write(client, $0, $0.count) == $0.count },
                receive: { count in
                    var bytes = [UInt8](repeating: 0, count: count)
                    var received = 0
                    while received < count {
                        let got = bytes.withUnsafeMutableBytes {
                            Darwin.read(client, $0.baseAddress! + received, count - received)
                        }
                        guard got > 0 else { break }
                        received += got
                    }
                    return Array(bytes[0..<received])
                },
                close: { _ = Darwin.close(client) },
                released: { released == nil }))
    }

    /// The same session through the Swift TLS layer and the channel table
    /// the hosts hand Rust (`RotorFSTLSChannels.io`), as the share server
    /// host runs it: a listener and a pinned client with identities built
    /// in memory, the accepted channel handed to the server on a retained
    /// handle, the peer named by the fingerprint the handshake verified, and
    /// no link over loopback. The client's Finish ends the session, and the
    /// server releases the channel it took.
    private static func verifyHostedShareSessionOverTLS(root: URL) throws {
        let (serverIdentity, serverFingerprint) = try inMemoryTLSIdentity()
        let (clientIdentity, clientFingerprint) = try inMemoryTLSIdentity()
        let listener = try RotorFSTLSListener(
            address: "127.0.0.1", port: 0, identity: serverIdentity)
        defer { listener.cancel() }
        // The session's connect, accept, records, replies and Finish are
        // sure to come; the guard only ends a hang.
        let guardMilliseconds = Int32(testEventGuardSeconds * 1000)
        let client = try RotorFSTLSChannel.connect(
            host: "127.0.0.1", port: listener.port, identity: clientIdentity,
            expectedPeer: serverFingerprint, timeoutMilliseconds: guardMilliseconds)
        defer { client.cancel() }
        weak var released: RotorFSTLSChannel?
        let channel: UnsafeMutableRawPointer
        do {
            let accepted = try listener.accept(timeoutMilliseconds: guardMilliseconds)
            released = accepted
            channel = RotorFSTLSChannels.retainedHandle(accepted)
        }
        try verifyHostedShareSession(
            root: root, name: "Hosted TLS Sessions", port: listener.port,
            ends: HostedShareSessionEnds(
                channel: channel, table: RotorFSTLSChannels.io,
                fingerprint: clientFingerprint.rawValue, link: nil,
                send: { bytes in
                    bytes.withUnsafeBytes {
                        client.write($0.baseAddress!, count: $0.count, timeoutMilliseconds: guardMilliseconds)
                    } == 0
                },
                receive: { count in
                    var bytes = [UInt8](repeating: 0, count: count)
                    var received = 0
                    while received < count {
                        let got = bytes.withUnsafeMutableBytes {
                            client.read(
                                into: $0.baseAddress! + received, count: count - received,
                                timeoutMilliseconds: guardMilliseconds)
                        }
                        guard got > 0 else { break }
                        received += got
                    }
                    return Array(bytes[0..<received])
                },
                close: {
                    _ = client.finish(timeoutMilliseconds: guardMilliseconds)
                    client.cancel()
                },
                released: { released == nil }))
    }

    /// The Agent's attach of a lane carries its request's deadline into
    /// the core (`RotorFSLinkConfig.deadline`). No link is up to this peer,
    /// so the attach opens a channel for a link hello, and this host's
    /// connect refuses the address at once: its scope names an interface
    /// this Mac has not. With a deadline that has passed the attach opens
    /// no channel, and answers `ETIMEDOUT` in place of the connect's error,
    /// with no attachment and no region.
    private static func verifyHostedLinkAttachDeadline() throws {
        let (identity, fingerprint) = try inMemoryTLSIdentity()
        let links = TLAgentLinks.hosted(stop: TLEngineStopFlag())
        let regionName = "/rfs-svc-\(getpid())"
        func attach(deadline: Double) -> Int32 {
            let attached = links.attach(TLLinkAttachRequest(
                address: "fe80::1%rfsnone0", port: 9, device: "rdma_en0",
                peerFingerprint: fingerprint.rawValue,
                localGID: Data([0xfe, 0x80] + [UInt8](repeating: 0, count: 13) + [1]),
                remoteGID: Data([0xfe, 0x80] + [UInt8](repeating: 0, count: 13) + [2]),
                trustID: UUID(), shareID: UUID(), regionName: regionName,
                identity: identity, deadline: deadline, writes: false))
            let leftBehind = regionName.withCString { shm_unlink($0) } == 0
            return attached.attachment.folder == nil && !leftBehind
                ? attached.code : -1
        }
        let unbounded = attach(deadline: 0)
        try check(
            unbounded == ENXIO,
            "an attach with no link up asks its host for a channel: \(unbounded)")
        let late = attach(deadline: TLCredentialAnswerPolicy.now() - 1)
        try check(
            late == ETIMEDOUT,
            "an attach whose deadline has passed opens no channel: \(late)")
    }

    /// A TLS identity built in memory and its certificate's fingerprint.
    private static func inMemoryTLSIdentity() throws -> (SecIdentity, TLSPKIFingerprint) {
        // A key that is never stored: no Keychain item is read or written.
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey([
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
        ] as CFDictionary, &error) else {
            throw TestFailure(description: "an in-memory TLS key was not made")
        }
        let der = try TLX509Certificate.makeSelfSigned(privateKey: key)
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let identity = SecIdentityCreate(nil, certificate, key) else {
            throw TestFailure(description: "an in-memory TLS identity was not made")
        }
        return (identity, try TLSPKIFingerprint.certificateFingerprint(certificate))
    }

    /// Serves one bulk-TCP session on `ends` from a Rust server over a
    /// read-only share with a telemetry page, and checks the session's
    /// lines and the channel's release; see the callers.
    private static func verifyHostedShareSession(
        root: URL, name: String, port: UInt16, ends: HostedShareSessionEnds
    ) throws {
        var clientOpen = true
        defer { if clientOpen { ends.close() } }
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        let page = root.appendingPathComponent("\(name) page")
        let shareID = UUID()
        let trustID = UUID()
        var control = [Int32](repeating: -1, count: 2)
        var events = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &control) == 0,
              socketpair(AF_UNIX, SOCK_STREAM, 0, &events) == 0 else {
            ends.table.release?(ends.channel)
            throw TestFailure(description: "socketpair failed")
        }
        defer {
            (control + events).filter { $0 >= 0 }.forEach { Darwin.close($0) }
        }
        var peer = RotorFSServerPeer()
        withUnsafeBytes(of: trustID.uuid) { trust in
            withUnsafeMutableBytes(of: &peer.trust) { $0.copyMemory(from: trust) }
        }
        withUnsafeMutableBytes(of: &peer.fingerprint) {
            $0.copyBytes(from: ends.fingerprint.utf8)
        }
        let folderDescriptor = Darwin.open(
            folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folderDescriptor >= 0 else {
            ends.table.release?(ends.channel)
            throw TestFailure(description: "the share folder did not open")
        }
        var table = ends.table
        var error: Int32 = 0
        let server = name.withCString { name in
            "127.0.0.1".withCString { address in
                page.path.withCString { telemetry in
                    var config = RotorFSServerHostConfig()
                    config.root = folderDescriptor
                    withUnsafeBytes(of: shareID.uuid) { share in
                        withUnsafeMutableBytes(of: &config.share) {
                            $0.copyMemory(from: share)
                        }
                    }
                    config.name = name
                    config.readOnly = true
                    config.address = address
                    config.port = port
                    config.peerCount = 1
                    config.telemetry = telemetry
                    config.events = events[1]
                    config.control = control[1]
                    return withUnsafePointer(to: &peer) { peer in
                        withUnsafePointer(to: &table) { table in
                            config.peers = peer
                            config.channel = table
                            return RotorFSServerCreate(&config, &error)
                        }
                    }
                }
            }
        }
        Darwin.close(folderDescriptor)
        guard let server else {
            ends.table.release?(ends.channel)
            throw TestFailure(description: "the server did not start: \(error)")
        }
        // A failed check stops the server before its event socket closes.
        var serving = true
        defer { if serving { _ = RotorFSServerDestroy(server) } }
        var lines = EventLines(descriptor: events[0])
        let ready = try lines.next()
        try check(ready.event == "share_ready" && ready.shareID == shareID,
                  "the session server announces its share")
        guard RotorFSServerAccept(server, ends.channel) == 0 else {
            ends.table.release?(ends.channel)
            throw TestFailure(description: "the server refused the trusted channel")
        }

        var hello = [UInt8](repeating: 0, count: MemoryLayout<TLShareHelloWire>.size)
        for (offset, value) in [
            (0, UInt32(TLShareHelloMagic)), (4, UInt32(TLShareProtocolVersion)),
            (8, UInt32(TLShareFlagBulkTCP)),
        ] {
            withUnsafeBytes(of: value.bigEndian) {
                hello.replaceSubrange(offset..<(offset + 4), with: $0)
            }
        }
        withUnsafeBytes(of: shareID.uuid) { hello.replaceSubrange(16..<32, with: $0) }
        withUnsafeBytes(of: trustID.uuid) { hello.replaceSubrange(32..<48, with: $0) }
        let size = MemoryLayout<TLShareConfigWire>.size
        let reply = ends.send(hello) ? ends.receive(size) : []
        func word(_ offset: Int) -> UInt32 {
            reply[offset..<(offset + 4)].reduce(0) { $0 << 8 | UInt32($1) }
        }
        try check(
            reply.count == size && word(0) == UInt32(TLShareConfigMagic) &&
                word(8) == 0 && word(116) == TLShareTransportTCP.rawValue,
            "the trusted peer's bulk-TCP session is granted")

        func describesSession(_ event: RotorFSShareRuntimeEvent) -> Bool {
            event.shareID == shareID && event.trustID == trustID &&
                event.clientFingerprint == ends.fingerprint &&
                event.access == .readOnly &&
                event.runtimeTransport == "authenticated_tcp" &&
                event.linkClass == ends.link &&
                (event.telemetryObservedAtNanoseconds ?? 0) > 0 &&
                event.telemetrySessionID != nil &&
                event.telemetryReadBytes == 0 && event.telemetryWrittenBytes == 0
        }
        let connected = try lines.next()
        try check(
            connected.event == "session_connected" && describesSession(connected),
            "a session_connected line decodes with its share, peer, access, transport, link and page")
        ends.close()
        clientOpen = false
        let disconnected = try lines.next()
        try check(
            disconnected.event == "session_disconnected" &&
                describesSession(disconnected) &&
                disconnected.telemetrySessionID == connected.telemetrySessionID &&
                disconnected.telemetryObservedAtNanoseconds! >=
                    connected.telemetryObservedAtNanoseconds!,
            "a session_disconnected line follows the client's close with the same page session")
        serving = false
        try check(RotorFSServerDestroy(server) == 0,
                  "the session server stops and joins its threads")
        try check(ends.released(), "the server released the channel it took")
    }

    /// The supervisor writes the share server's
    /// `TLShareServerControlRequestWire` byte for byte: 188 bytes, its
    /// integers in network byte order, and each field at the offset the C
    /// header asserts. The offsets are spelled out here, so a field that
    /// moved in the header or in the encoder fails here rather than at the
    /// server.
    private static func verifyShareControlRequestLayout() throws {
        let requestID = UUID(
            uuidString: "11111111-2222-4333-8444-555555555555")!
        let shareID = UUID(
            uuidString: "66666666-7777-4888-8999-aaaaaaaaaaaa")!
        let trustID = UUID(
            uuidString: "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff")!
        let fingerprint = String(repeating: "0123456789abcdef", count: 4)
        func encoded(
            device: String?,
            command: UInt32 = RotorFSShareControlWire.addTrustedPeerCommand
        ) -> [UInt8]? {
            RotorFSShareControlWire.request(
                requestID: requestID, shareID: shareID, trustID: trustID,
                fingerprint: fingerprint, rdmaDevice: device,
                command: command).map { [UInt8]($0) }
        }
        func word(_ bytes: [UInt8], at offset: Int) -> UInt32 {
            bytes[offset..<(offset + 4)].reduce(0) { $0 << 8 | UInt32($1) }
        }
        func uuidBytes(_ value: UUID) -> [UInt8] {
            withUnsafeBytes(of: value.uuid) { Array($0) }
        }
        guard let bytes = encoded(device: "rdma_en5") else {
            throw TestFailure(
                description: "a valid share control request was not encoded")
        }
        try check(
            bytes.count == 188 &&
                MemoryLayout<TLShareServerControlRequestWire>.size == 188,
            "the share control request is not 188 bytes")
        try check(
            word(bytes, at: 0) == UInt32(TLShareServerControlMagic) &&
                word(bytes, at: 4) == UInt32(TLShareServerControlVersion) &&
                word(bytes, at: 8) ==
                    UInt32(TLShareServerControlAddTrustedPeer),
            "the share control magic, version or command is misplaced")
        try check(
            Array(bytes[12..<28]) == uuidBytes(requestID) &&
                Array(bytes[28..<44]) == uuidBytes(shareID) &&
                Array(bytes[44..<60]) == uuidBytes(trustID) &&
                Array(bytes[60..<124]) == Array(fingerprint.utf8) &&
                Array(bytes[124..<132]) == Array("rdma_en5".utf8) &&
                bytes[132..<188].allSatisfy { $0 == 0 },
            "a share control field is not at its wire offset")
        typealias Wire = TLShareServerControlRequestWire
        try check(
            MemoryLayout<Wire>.offset(of: \.requestID) == 12 &&
                MemoryLayout<Wire>.offset(of: \.shareID) == 28 &&
                MemoryLayout<Wire>.offset(of: \.trustID) == 44 &&
                MemoryLayout<Wire>.offset(of: \.fingerprint) == 60 &&
                MemoryLayout<Wire>.offset(of: \.rdmaDevice) == 124,
            "the imported share control request moved a field")
        for (command, wire) in [
            (RotorFSShareControlWire.disconnectCommand,
             TLShareServerControlDisconnectPeer),
            (RotorFSShareControlWire.addTrustedPeerCommand,
             TLShareServerControlAddTrustedPeer),
            (RotorFSShareControlWire.removeTrustedPeerCommand,
             TLShareServerControlRemoveTrustedPeer),
        ] {
            try check(
                encoded(device: nil, command: command).map { request in
                    word(request, at: 8) == UInt32(wire) &&
                        request[124..<188].allSatisfy { $0 == 0 }
                } == true,
                "the share control command \(wire) was not encoded")
        }
        // The device name keeps a terminating zero inside its field.
        try check(
            encoded(device: String(repeating: "a", count: 63))?.count == 188 &&
                encoded(device: String(repeating: "a", count: 64)) == nil,
            "a device name that fills its field was encoded")
    }

    private static func verifyConnectionConfigurationIdentity() throws {
        let connectionID = UUID()
        let trustID = UUID()
        let saved = RotorFSConnectionRecord(
            id: connectionID, peerTrustID: trustID,
            remoteShareID: connectionID,
            cachedPeerName: "Studio", cachedShareName: "Studio Files",
            cachedPort: 19_820,
            mountPath: "/Volumes/Remote Studio", mounted: false,
            cachedAccess: .readWrite,
            catalogObservedAt: Date(timeIntervalSince1970: 1),
            trustState: "active", runtimeTransport: nil, routeClass: nil)
        let observed = RotorFSConnectionRecord(
            id: saved.id, peerTrustID: saved.peerTrustID,
            remoteShareID: saved.remoteShareID,
            cachedPeerName: "Studio Renamed",
            cachedShareName: "Studio Files Renamed",
            cachedPort: 19_821,
            mountPath: saved.mountPath, mounted: true,
            cachedAccess: .readOnly,
            catalogObservedAt: Date(timeIntervalSince1970: 2),
            trustState: "active", runtimeTransport: "authenticated_tcp",
            routeClass: "ethernet")
        try check(
            saved.hasSameConfiguration(as: observed),
            "a catalog observation must not read as a configuration change")
        // The link a live route runs over is runtime state the Agent
        // stamps beside the transport, and a saved row carries neither.
        let live = saved.withLiveState(
            mounted: true, trustState: "active",
            runtimeTransport: "authenticated_tcp", routeClass: "wifi")
        try check(
            live.routeClass == "wifi" &&
                live.runtimeTransport == "authenticated_tcp" &&
                saved.routeClass == nil &&
                saved.hasSameConfiguration(as: live),
            "live state carries the link its route runs over and changes no configuration")
        let moved = RotorFSConnectionRecord(
            id: saved.id, peerTrustID: saved.peerTrustID,
            remoteShareID: saved.remoteShareID,
            cachedPeerName: saved.cachedPeerName,
            cachedShareName: saved.cachedShareName,
            cachedPort: saved.cachedPort,
            mountPath: "/Volumes/Elsewhere", mounted: saved.mounted,
            cachedAccess: saved.cachedAccess,
            catalogObservedAt: saved.catalogObservedAt,
            trustState: saved.trustState,
            runtimeTransport: saved.runtimeTransport,
            routeClass: saved.routeClass)
        try check(
            saved.hasSameConfiguration(as: moved),
            "the system-chosen mount path is runtime state, not configuration")
        let retargeted = RotorFSConnectionRecord(
            id: saved.id, peerTrustID: saved.peerTrustID,
            remoteShareID: UUID(),
            cachedPeerName: saved.cachedPeerName,
            cachedShareName: saved.cachedShareName,
            cachedPort: saved.cachedPort,
            mountPath: saved.mountPath, mounted: saved.mounted,
            cachedAccess: saved.cachedAccess,
            catalogObservedAt: saved.catalogObservedAt,
            trustState: saved.trustState,
            runtimeTransport: saved.runtimeTransport,
            routeClass: saved.routeClass)
        try check(
            !saved.hasSameConfiguration(as: retargeted),
            "a remote share change is a configuration change")
    }

    /// The production Finder grant import, using real bookmarks and
    /// temporary folders. These unsandboxed cases check validation and
    /// the retained grant; signed App-to-Agent handoff and restart access
    /// require their separate sandboxed integration check.
    private static func verifySelectedShareFolderGrant() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rotorfs-selected-folder-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("Chosen Folder", isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func rejects(_ bookmark: Data, _ message: String) throws {
            do {
                _ = try RotorFSShareFolderGrant.adoptSelectedFolder(bookmark)
            } catch TLProductError.invalidPath {
                return
            }
            throw TestFailure(description: message)
        }

        try rejects(Data(), "an empty Finder grant is refused")
        try rejects(Data([0x01, 0x02, 0x03]), "a malformed Finder grant is refused")
        try rejects(
            Data(repeating: 0, count: RotorFSShareFolderGrant.maximumBookmarkBytes + 1),
            "an oversized Finder grant is refused before resolution")

        let contents = Data("finder grant test".utf8)
        let file = folder.appendingPathComponent("readable.txt")
        try contents.write(to: file)
        let temporaryGrant = try folder.bookmarkData(
            options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let chosen = try RotorFSShareFolderGrant.adoptSelectedFolder(temporaryGrant)
        try check(
            chosen.name == "Chosen Folder" &&
                URL(fileURLWithPath: chosen.path).resolvingSymlinksInPath().path ==
                folder.resolvingSymlinksInPath().path &&
                !chosen.grant.isEmpty &&
                chosen.grant.count <= RotorFSShareFolderGrant.maximumBookmarkBytes,
            "a Finder selection returns the resolved folder and a bounded Agent grant")
        // The Agent's own access: the grant it adopts is the one it minted
        // while the folder has not moved, and it reopens the folder after
        // the import's access has ended.
        let adopted = try RotorFSShareFolderGrant.withAdoptedGrant(
            chosen.grant) { path, bookmark in (path: path, bookmark: bookmark) }
        try check(
            adopted.bookmark == chosen.grant,
            "the Agent keeps the grant it minted for a folder that has not moved")
        let retained = try RotorFSShareFolderGrant.beginAccess(chosen.grant)
        do {
            defer { retained.access.end() }
            try check(
                try Data(contentsOf: retained.access.url.appendingPathComponent("readable.txt")) == contents &&
                    RotorFSShareFolderGrant.withResolvedFolder(
                        chosen.grant, { $0.path }) == retained.access.url.path,
                "the Agent grant reopens the selected folder after import access ends")
        }
        try rejects(
            file.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil),
            "a selected file is refused")

        let package = root.appendingPathComponent("Example.app", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try rejects(
            package.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil),
            "a selected package is refused")

        let removed = root.appendingPathComponent("Removed Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: removed, withIntermediateDirectories: true)
        let removedGrant = try removed.bookmarkData(
            options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        try FileManager.default.removeItem(at: removed)
        try rejects(removedGrant, "a folder removed before import is refused")
        // The folder moves: the grant follows it to its new location.
        let moved = root.appendingPathComponent("Moved Folder", isDirectory: true)
        try FileManager.default.moveItem(at: folder, to: moved)
        try check(
            RotorFSShareFolderGrant.withResolvedFolder(chosen.grant, { $0.path })?
                .hasSuffix("Moved Folder") == true,
            "a moved folder's grant resolves to its new location")
        try FileManager.default.removeItem(at: moved)
        try check(
            RotorFSShareFolderGrant.withResolvedFolder(chosen.grant, { $0.path }) == nil,
            "an adopted grant does not keep a removed folder available")
    }

    /// The Agent's folder chooser over a stand-in panel: one panel at a
    /// time, a second request refused while one is open, a chosen folder
    /// answered with a grant the Agent adopts, a cancelled panel answered
    /// with no folder, a cancelled session closing its panel once, an
    /// item that is not a folder refused, and a panel that could not be
    /// shown answered as an error. Where each panel opens is part of it:
    /// the home folder until a choice is recorded, the recorded folder
    /// after one, and home again for a record that no longer resolves.
    private static func verifyShareFolderChooser() throws {
        typealias Outcome = RotorFSShareFolderChooser.PanelOutcome
        final class Panel: @unchecked Sendable {
            private let lock = NSLock()
            private var completion: (@Sendable (Outcome) -> Void)?
            private var cancelCount = 0

            /// Where the chooser told this panel to open.
            let start: URL

            init(
                _ start: URL,
                _ completion: @escaping @Sendable (Outcome) -> Void
            ) {
                self.start = start
                self.completion = completion
            }

            var cancels: Int { lock.withLock { cancelCount } }

            func finish(_ outcome: Outcome) {
                let completion = lock.withLock { () -> (@Sendable (Outcome) -> Void)? in
                    defer { self.completion = nil }
                    return self.completion
                }
                completion?(outcome)
            }

            func cancel() {
                lock.withLock { cancelCount += 1 }
                finish(.cancelled)
            }
        }
        final class Box<Value>: @unchecked Sendable {
            private let condition = NSCondition()
            private var values: [Value] = []

            func append(_ value: Value) {
                condition.withLock {
                    values.append(value)
                    condition.broadcast()
                }
            }
            var all: [Value] { condition.withLock { values } }

            /// Replies arrive off the presenter's thread: each one wakes
            /// this wait, and the guard only ends a wait for a reply that
            /// never comes.
            func awaiting(_ count: Int) -> [Value] {
                let deadline = Date(
                    timeIntervalSinceNow: TimeInterval(testEventGuardSeconds))
                condition.lock()
                defer { condition.unlock() }
                while values.count < count,
                      condition.wait(until: deadline) {}
                return values
            }
        }
        let panels = Box<Panel>()
        let replies = Box<RotorFSServiceValueReply<RotorFSShareFolderChoice>>()
        // The record of the last chosen folder is the Agent's own, so the
        // test gives the chooser a suite of its own rather than writing
        // where the developer's defaults live.
        let suiteName = "com.dev7a.RotorFS.tests.\(UUID().uuidString)"
        guard let suite = UserDefaults(suiteName: suiteName) else {
            throw TestFailure(
                description: "the folder chooser test suite opens")
        }
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }
        let home = RotorFSShareFolderChooser.homeDirectory
        let chooser = RotorFSShareFolderChooser(presenter: { start, completion in
            let panel = Panel(start, completion)
            panels.append(panel)
            return { panel.cancel() }
        }, defaults: suite)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rotorfs-folder-chooser-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("Chosen Folder", isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let first = chooser.choose { replies.append($0) }
        try check(
            first != nil && chooser.isPresenting && panels.all.count == 1 &&
                replies.all.isEmpty,
            "the chooser opens one panel and waits for it")
        let second = chooser.choose { replies.append($0) }
        try check(
            second == nil && panels.all.count == 1 &&
                replies.awaiting(1).last?.error?.code == "folder_chooser_busy",
            "a second request while a panel is open is refused at once")
        panels.all[0].finish(.chose(folder))
        let chosen = replies.awaiting(2).last?.value?.folder
        try check(
            !chooser.isPresenting && chosen?.path == folder.path &&
                chosen?.name == "Chosen Folder",
            "a chosen folder is answered with its path and name: \(String(describing: replies.all.last))")
        // The grant resolves to the folder's real path (the temporary
        // directory is reached through a symbolic link).
        let adoptedPath = try chosen.map {
            try RotorFSShareFolderGrant.withAdoptedGrant($0.grant) {
                path, _ in path
            }
        }
        try check(
            adoptedPath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
                == folder.resolvingSymlinksInPath().path,
            "a chosen folder is answered with a grant the Agent adopts: \(adoptedPath ?? "-") vs \(folder.resolvingSymlinksInPath().path)")

        let cancelledSession = chooser.choose { replies.append($0) }
        cancelledSession?.cancel()
        cancelledSession?.cancel()
        try check(
            panels.all.count == 2 && panels.all[1].cancels == 1 &&
                replies.awaiting(3).last?.value?.folder == nil &&
                replies.all.last?.error == nil && !chooser.isPresenting,
            "a cancelled session closes its panel once and answers no folder")

        _ = chooser.choose { replies.append($0) }
        panels.all[2].finish(.cancelled)
        try check(
            replies.awaiting(4).last?.value?.folder == nil &&
                replies.all.last?.error == nil && !chooser.isPresenting,
            "a panel the user cancelled answers no folder")

        let file = root.appendingPathComponent("not-a-folder")
        try Data("x".utf8).write(to: file)
        _ = chooser.choose { replies.append($0) }
        panels.all[3].finish(.chose(file))
        try check(
            replies.awaiting(5).last?.error?.code == "invalid_path" &&
                !chooser.isPresenting,
            "an item that is not a folder is refused and the chooser is free again")

        _ = chooser.choose { replies.append($0) }
        panels.all[4].finish(.unavailable)
        try check(
            replies.awaiting(6).last?.error?.code == "folder_chooser_unavailable" &&
                !chooser.isPresenting,
            "a panel that could not be shown is a command error, not a cancel")

        // Where each panel was told to open. The first was asked before
        // anything was recorded, so it opened at home; every panel after
        // the folder was chosen opened at that folder. The panel cannot be
        // asked this — `NSOpenPanel.directoryURL` answers its own constant
        // default before `begin`, never AppKit's memory — so the record is
        // RotorFS's and this is the whole of what feeds the dialog.
        try check(
            panels.all[0].start == home &&
                chooser.lastChosenFolder()?.path == folder.path &&
                panels.all[1].start == folder &&
                panels.all[4].start == folder,
            "the dialog opens at home until a folder is chosen, then at that folder")
        // The refused choice of panel[3] was a file, and RotorFS records
        // only a folder it could grant, so it did not move the record.
        try check(
            suite.string(
                forKey: RotorFSShareFolderChooser.lastChosenFolderKey)
                == folder.path,
            "a choice RotorFS could not grant leaves the record where it was")
        // The rule itself: the recorded folder, or home where there is
        // none or it no longer resolves to a directory.
        let elsewhere = URL(
            fileURLWithPath: "/Users/rotorfs-test", isDirectory: true)
        let removed = root.appendingPathComponent(
            "removed", isDirectory: true)
        try check(
            RotorFSShareFolderChooser.startDirectory(
                remembered: nil, home: elsewhere) == elsewhere &&
                RotorFSShareFolderChooser.startDirectory(
                    remembered: removed, home: elsewhere) == elsewhere &&
                RotorFSShareFolderChooser.startDirectory(
                    remembered: file, home: elsewhere) == elsewhere &&
                RotorFSShareFolderChooser.startDirectory(
                    remembered: folder, home: elsewhere) == folder,
            "the dialog opens at the recorded folder, and at home for none, a file, or one that is gone")
        // The home comes from the password database, so it names the login
        // account's folder rather than the calling process's own. This
        // test is unsandboxed, so the two are the same folder; in the
        // Agent `NSHomeDirectory()` is its sandbox container instead,
        // which holds nothing the user would share.
        try check(
            home.path == NSHomeDirectory() &&
                RotorFSShareFolderChooser.isReachableDirectory(home),
            "the panel's home is the login account's own folder: \(home.path)")
    }

    /// The Agent's listener admits the app alone: its client requirement
    /// names one signing identifier, the app's, under this team.
    private static func verifyControlClientRequirementAdmitsOnlyTheApp()
        throws
    {
        try check(
            RotorFSCodeSigning.controlClientRequirement(
                teamIdentifier: "ABCDE12345") ==
                "anchor apple generic and certificate leaf[subject.OU] = " +
                "\"ABCDE12345\" and (identifier \"\(rotorFSAppSigningIdentifier)\")",
            "the Agent's XPC listener admits a client other than the app")
    }

    /// The Agent's second listener admits the `rotorfs` command alone, by
    /// its own signing identifier under this team, on a service of its own
    /// named below the same App Group as the app's, so the sandboxed Agent
    /// can check in to it.
    private static func verifyCommandClientRequirementAdmitsOnlyTheCommand()
        throws
    {
        try check(
            rotorFSCommandSigningIdentifier == "com.dev7a.RotorFS.command" &&
                RotorFSCodeSigning.commandClientRequirement(
                    teamIdentifier: "ABCDE12345") ==
                "anchor apple generic and certificate leaf[subject.OU] = " +
                "\"ABCDE12345\" and (identifier \"com.dev7a.RotorFS.command\")",
            "the Agent's command listener admits a client other than the rotorfs command")
        let commandService = rotorFSAgentCommandMachServiceName(
            teamIdentifier: "TEAMID1234")
        try check(
            commandService == "TEAMID1234.com.dev7a.RotorFS.ipc.command" &&
                commandService.hasPrefix(
                    "TEAMID1234.\(rotorFSApplicationGroupSuffix).") &&
                commandService != rotorFSAgentMachServiceName(
                    teamIdentifier: "TEAMID1234"),
            "the command's service is not its own, named below the App Group: \(commandService)")
    }

    /// The command's interface carries the handshake, the status and the
    /// four verbs that connect a folder or refresh a folder list, and
    /// nothing else, each declared exactly as the app's interface declares
    /// it: one client decodes the replies of both, and nothing that pairs,
    /// shares a folder or asks the person here anything is reachable
    /// through it.
    private static func verifyCommandInterfaceCarriesOnlyItsVerbs() throws {
        func methods(
            _ declared: Protocol, required: Bool, instance: Bool = true
        ) -> [String: String] {
            var count: UInt32 = 0
            guard let list = protocol_copyMethodDescriptionList(
                declared, required, instance, &count) else { return [:] }
            defer { free(list) }
            var result: [String: String] = [:]
            for index in 0..<Int(count) {
                let method = list[index]
                result[method.name.map(NSStringFromSelector) ?? ""] =
                    method.types.map { String(cString: $0) } ?? ""
            }
            return result
        }
        let command = methods(
            RotorFSAgentCommandXPCProtocol.self, required: true)
        let app = methods(RotorFSAgentXPCProtocol.self, required: true)
        try check(
            Set(command.keys) == [
                "handshakeWithClientProtocolVersion:reply:",
                "statusWithReply:",
                "startConnectionWithId:reply:",
                "reconnectConnectionWithId:eventID:reply:",
                "connectShareWithTrustID:shareID:reply:",
                "browsePeerWithTrustID:reply:",
            ],
            "the command interface carries other verbs than its six: \(command.keys.sorted())")
        try check(
            methods(RotorFSAgentCommandXPCProtocol.self, required: false)
                .isEmpty &&
                methods(
                    RotorFSAgentCommandXPCProtocol.self, required: true,
                    instance: false).isEmpty &&
                methods(
                    RotorFSAgentCommandXPCProtocol.self, required: false,
                    instance: false).isEmpty,
            "the command interface declares an optional or class method")
        try check(
            command.allSatisfy { !$0.value.isEmpty && app[$0.key] == $0.value },
            "a command verb is declared otherwise than the app's same verb")
    }

    /// The Agent's process file is only typechecked, so the command
    /// listener's wiring is proved by text, read with its whitespace
    /// folded: the listener on the command's own service under the
    /// command's requirement, the narrow interface exported with a service
    /// object of its own, both listeners' user check, a delegate kept for
    /// the run loop, and a stop that invalidates both listeners. The
    /// command's code path — its service, its delegate and the client
    /// connection both services share — never stamps the app's poll, so a
    /// command that polls cannot hold back a pairing request's banner, and
    /// reaches neither the folder chooser nor the notification publisher.
    private static func verifyCommandServiceIsNotTheApp() throws {
        let agentMainSource = try flattenedSource("Agent/RotorFSAgentMain.swift")
        try check(
            agentMainSource.contains(
                "let commandListener = NSXPCListener( machServiceName: rotorFSAgentCommandMachServiceName( teamIdentifier: teamIdentifier))") &&
                agentMainSource.contains(
                    "commandListener.delegate = commandDelegate commandListener.setConnectionCodeSigningRequirement( RotorFSCodeSigning.commandClientRequirement( teamIdentifier: teamIdentifier)) commandListener.resume()") &&
                agentMainSource.contains(
                    "listener.invalidate() commandListener.invalidate() supervisor.shutdown()") &&
                agentMainSource.contains(
                    "withExtendedLifetime(commandDelegate) { withExtendedLifetime(delegate) { application.run() } }") &&
                agentMainSource.contains(
                    "service, through: RotorFSAgentXPCProtocol.self, on: connection) { service.clientDidDisconnect() }"),
            "the Agent's command listener is not wired to its own service, requirement and interface for the life of the run loop")
        let sharedConnection = sourceSlice(
            agentMainSource,
            from: "private final class RotorFSAgentClientConnection",
            through: "private final class RotorFSAgentService:")
        let commandSide = sourceSlice(
            agentMainSource,
            from: "private final class RotorFSAgentCommandService:",
            through: "final class RotorFSAgentPerformanceRecorder")
        try check(
            sharedConnection.contains(
                "guard connection.effectiveUserIdentifier == geteuid() else {") &&
                sharedConnection.contains(
                    "guard protocolGate.perform(operation) else {") &&
                agentMainSource.components(
                    separatedBy: "guard RotorFSAgentClientConnection.runsAsAgentUser(connection) else {")
                    .count == 3 &&
                commandSide.contains(
                    "RotorFSAgentCommandService(client: client), through: RotorFSAgentCommandXPCProtocol.self, on: connection) { client.clientDidDisconnect() }") &&
                commandSide.contains(
                    "client.perform(reply: reply) { reply(RotorFSServiceCoding.encode(client.supervisor.status())) }") &&
                !commandSide.contains("RotorFSAgentXPCProtocol"),
            "the command listener does not check the client's user, or exports more than the command's interface and service")
        for reach in [
            "noteAppClientPoll", "appPoll", "AppPoll", "folderChooser",
            "folderChoice", "notificationPublisher",
            "carryingNotificationState",
        ] {
            try check(
                !sharedConnection.isEmpty && !commandSide.isEmpty &&
                    !sharedConnection.contains(reach) &&
                    !commandSide.contains(reach),
                "the rotorfs command's code path reaches \(reach)")
        }
    }

    /// What only a signed build gets past: this unsigned test process has
    /// no Keychain identity, so the share server stops at a folder that
    /// does not open and, with the folder open, at the identity before it
    /// listens, and the route probe stops at the identity before it opens
    /// the local RDMA device. Neither writes an event or a record first.
    private static func verifyHostsStopAtTheIdentity(root: URL) throws {
        let identityRefusal = TLIdentityError.securityFailure(
            TLIdentityError.missingAccessGroup.localizedDescription)
            .localizedDescription
        let folder = root.appendingPathComponent(
            "identity-ordering-share", isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        func serve(_ path: String) throws -> (failure: String, events: Data) {
            let host = try RotorFSShareServerHost(
                configuration: TLProductCommands.serverConfiguration(
                    for: TLShareDefinition(
                        id: UUID(), name: "Identity Ordering", path: path,
                        port: 29_312, readOnly: true, desiredState: .running),
                    trustedPeers: [], bindAddress: "127.0.0.1"))
            // A host that did get past its start ends at once, rather than
            // serving for as long as the test runs.
            host.requestStop()
            let control = Pipe()
            let events = Pipe()
            var failure = "no error"
            do {
                try host.run(
                    control: control.fileHandleForReading.fileDescriptor,
                    events: events.fileHandleForWriting.fileDescriptor)
            } catch {
                failure = "\(error)"
            }
            try events.fileHandleForWriting.close()
            return (failure, events.fileHandleForReading.readDataToEndOfFile())
        }
        let absent = try serve(
            root.appendingPathComponent("identity-ordering-absent").path)
        try check(
            absent.failure ==
                "the share's folder could not be opened: No such file or directory" &&
                absent.events.isEmpty,
            "a share server whose folder does not open stops there: \(absent.failure)")
        let open = try serve(folder.path)
        try check(
            open.failure == identityRefusal && open.events.isEmpty,
            "a share server with its folder open stops at the identity before it listens: \(open.failure)")

        let probe = try RotorFSHelperHost(command: .routeProbe(
            TLShareRouteProbeCommand(
                address: "127.0.0.1", port: 1, rdmaDevice: "rdma_absent0",
                peerFingerprint: String(
                    repeating: "0123456789abcdef", count: 4),
                trustID: UUID(), shareID: UUID())))
        let records = Pipe()
        let probeFailure = probe.run(
            events: records.fileHandleForWriting.fileDescriptor)
        try records.fileHandleForWriting.close()
        try check(
            probeFailure?.text == identityRefusal &&
                records.fileHandleForReading.readDataToEndOfFile().isEmpty,
            "a route probe stops at the identity before it opens the RDMA device: \(probeFailure?.text ?? "no failure")")
    }

    /// The RDMA helper's bounded modes hosted on Agent threads through the
    /// Swift helper host: a command the helper cannot run is refused before
    /// a thread starts, a mode that fails ends on its own with the helper's
    /// failure text and no records, and a stop request ends a run before
    /// its deadline. Where a mode fails depends on the host's Keychain and
    /// network, so each check accepts every place it can fail. The stop is
    /// raised before the run first looks, so it lands before the mode can
    /// wait for a peer, which it does only on a host whose Keychain lets it
    /// listen.
    private static func verifyHostedHelper() throws {
        let challenge = String(repeating: "a", count: 64)
        let identityRefusal = TLIdentityError.securityFailure(
            TLIdentityError.missingAccessGroup.localizedDescription)
            .localizedDescription
        func proof(
            _ mode: RotorFSPeerProofHelperMode, address: String, port: UInt16
        ) -> RotorFSHelperCommand {
            .peerProof(RotorFSPeerProofHelperCommand(
                mode: mode, address: address, rdmaDevice: "rdma0", port: port,
                transactionID: UUID(), trustID: UUID(), challenge: challenge))
        }
        // A command the coordinator built wrongly is refused by the host
        // before a descriptor or thread exists.
        var refusedMode = "no error"
        do {
            _ = try RotorFSHostedHelper.run(
                .peerProof(RotorFSPeerProofHelperCommand(
                    mode: .client, address: "127.0.0.1", rdmaDevice: "rdma0",
                    port: 1, transactionID: UUID(), trustID: UUID(),
                    challenge: String(challenge.dropLast()))),
                timeout: 5, stopRequested: { false })
        } catch let error as RotorFSHostedRuntimeError {
            refusedMode = error.localizedDescription
        }
        try check(
            refusedMode == "The hosted helper rejected its arguments: " +
                "challenge must contain exactly 64 hexadecimal digits",
            "a hosted helper refuses a command it cannot run before it starts: \(refusedMode)")

        let refused = try RotorFSHostedHelper.run(
            proof(.client, address: "127.0.0.1", port: 1),
            timeout: TimeInterval(testEventGuardSeconds),
            stopRequested: { false })
        // In this unsigned test process the mode fails before it connects,
        // at the Keychain identity; on a host with one it fails at the
        // closed port. Either way the failure carries the helper's text.
        try check(
            refused.status == 1 && !refused.failure.isEmpty &&
                !refused.stopped && !refused.timedOut &&
                refused.output.isEmpty,
            "a hosted proof client that cannot run fails with the helper's failure text: \(refused.failure)")

        // The server loads the identity first too. Where the client failed
        // at it, the server fails there as well and ends on its own, so it
        // runs with no stop. Where the identity loads, the server would
        // listen and wait for a peer, so it runs only with the stop below.
        if refused.failure == identityRefusal {
            let unstopped = try RotorFSHostedHelper.run(
                proof(.server, address: "127.0.0.1", port: 0),
                timeout: TimeInterval(testEventGuardSeconds),
                stopRequested: { false })
            try check(
                unstopped.status == 1 &&
                    unstopped.failure == identityRefusal &&
                    !unstopped.stopped && !unstopped.timedOut &&
                    unstopped.output.isEmpty,
                "a hosted proof server with no identity fails at it with the helper's text and no records, before its deadline: \(unstopped.failure); timed out: \(unstopped.timedOut)")
        }

        // The stop is raised before the run first looks, so the run is
        // stopped whether the mode then fails at its identity or listens,
        // and ends with the helper's text: the identity's failure, or the
        // stop's.
        let server = try RotorFSHostedHelper.run(
            proof(.server, address: "127.0.0.1", port: 0),
            timeout: TimeInterval(testEventGuardSeconds),
            stopRequested: { true })
        try check(
            server.stopped && !server.timedOut && server.status == 1 &&
                !server.failure.isEmpty,
            "a hosted proof server that is stopped ends before its deadline with the helper's text: \(server.failure)")
        if server.stopped, !server.output.isEmpty {
            let text = String(decoding: server.output, as: UTF8.self)
            try check(
                text.hasSuffix("\n") &&
                    text.split(separator: "\n").count == 1 &&
                    text.contains("\"event\":\"peer_proof_ready\""),
                "a hosted proof server reports readiness before it is stopped")
        }
    }

    private static func verifyPreHandoffHostedConnectionExit(
        root: URL, helperURL: URL,
        connection: RotorFSConnectionRecord
    ) throws {
        let fileManager = FileManager.default
        let application = root.appendingPathComponent(
            "RotorFSTest.app", isDirectory: true)
        let executableDirectory = application.appendingPathComponent(
            "Contents/MacOS", isDirectory: true)
        let resources = application.appendingPathComponent(
            "Contents/Resources", isDirectory: true)
        // Gates, markers, the inventory the Agent reads and the telemetry
        // page the session rewrites stay out of the bundle, which nothing
        // writes after its first spawn: a write into an application bundle
        // within milliseconds of an executable inside it being spawned
        // fails with EPERM and stalls that executable.
        let control = root.appendingPathComponent("hosted-connection-control")
        try fileManager.createDirectory(
            at: control, withIntermediateDirectories: true)
        let inventory = root.appendingPathComponent(
            "hosted-connection-inventory")
        try fileManager.createDirectory(
            at: inventory, withIntermediateDirectories: true)
        setenv("ROTORFS_TEST_HOSTED_CONTROL_DIR", control.path, 1)
        defer { unsetenv("ROTORFS_TEST_HOSTED_CONTROL_DIR") }
        let mockURL = executableDirectory.appendingPathComponent("rotorfs")
        try fileManager.createDirectory(
            at: executableDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(
            at: resources, withIntermediateDirectories: true)
        try fileManager.copyItem(at: helperURL, to: mockURL)
        try fileManager.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: mockURL.path)

        try write([RotorFSShareRecord](),
                  to: inventory.appendingPathComponent("shares.json"))
        try write([connection],
                  to: inventory.appendingPathComponent("connections.json"))
        try write(
            RotorFSIdentityStatus(
                status: "configured",
                fingerprint: String(repeating: "d", count: 64), detail: nil),
            to: inventory.appendingPathComponent("identity.json"))
        try write([RotorFSTrustedPeer](),
                  to: inventory.appendingPathComponent("peers.json"))
        try write(
            RotorFSReadiness(
                result: "pass", bridgeAddress: "169.254.20.1",
                rdmaDevice: "rdma0", identityStatus: "configured",
                discoveryAvailable: true, issues: []),
            to: inventory.appendingPathComponent("check.json"))

        let sessionID = UUID(
            uuidString: "13572468-2468-1357-2468-135724681357")!
        let telemetryURL = control.appendingPathComponent("telemetry")
        try telemetryPage(
            sessionID: sessionID, read: 45_000, written: 91_000
        ).write(to: telemetryURL)
        try telemetryPage(
            sessionID: sessionID, read: 45_678, written: 91_011
        ).write(to: resources.appendingPathComponent("connection-final-telemetry"))
        try fileManager.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: telemetryURL.path)
        let ready = """
            {"cachedAccess":"read_write","cachedPeerName":"\(connection.cachedPeerName)","cachedShareName":"\(connection.cachedShareName)","connectionID":"\(connection.id.uuidString)","event":"connection_ready","mountDirectoryCreatedForSession":true,"mountDirectoryDevice":1,"mountDirectoryInode":2,"mountPath":"\(connection.mountPath)","mounted":true,"peerTrustID":"\(connection.peerTrustID.uuidString)","remoteShareID":"\(connection.remoteShareID.uuidString)","runtimeTransport":"rdma","telemetryPath":"\(telemetryURL.path)","trustState":"verified"}
            """
        let stopped = """
            {"cachedAccess":"read_write","cachedPeerName":"\(connection.cachedPeerName)","cachedShareName":"\(connection.cachedShareName)","connectionID":"\(connection.id.uuidString)","event":"connection_stopped","mountDirectoryCreatedForSession":true,"mountDirectoryDevice":1,"mountDirectoryInode":2,"mountPath":"\(connection.mountPath)","mounted":false,"peerTrustID":"\(connection.peerTrustID.uuidString)","remoteShareID":"\(connection.remoteShareID.uuidString)","runtimeTransport":null,"stopReason":"administrative","telemetryPath":"\(telemetryURL.path)","trustState":"pinned_unverified"}
            """
        try Data(ready.utf8).write(
            to: resources.appendingPathComponent("ready.json"))
        try Data(stopped.utf8).write(
            to: resources.appendingPathComponent("stopped.json"))

        let connectionGate = control.appendingPathComponent("connection-gate")
        let gateStarted = control.appendingPathComponent("connection-gate-started")
        let exitedMarker = control.appendingPathComponent("connection-exited")
        let exitBeforeAuthorization = control.appendingPathComponent("connection-exit-before-authorization")
        let launchHold = root.appendingPathComponent("launch-hold")
        let launchHoldStarted = root.appendingPathComponent(
            "launch-hold-started")
        let inventoryStarted = root.appendingPathComponent(
            "inventory-started")
        let inventoryRelease = root.appendingPathComponent(
            "inventory-release")
        try check(mkfifo(connectionGate.path, 0o600) == 0,
                  "create hosted connection gate")
        try check(mkfifo(launchHold.path, 0o600) == 0,
                  "create hosted launch hold")
        try check(mkfifo(inventoryRelease.path, 0o600) == 0,
                  "create supervisor handoff gate")
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_LAUNCH_HOLD",
            launchHold.path, 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_LAUNCH_HOLD_STARTED",
            launchHoldStarted.path, 1)

        let observedCompletion: UInt64 = 5_000_000_000_000
        let delayedProcessing = observedCompletion + 30_000_000_000
        let observationClock = RotorFSTestMonotonicClock(
            observedCompletion)
        let hostedLauncher = RotorFSTestHostedConnectionLauncher(
            mockURL: mockURL, fromResources: true)
        // None of these sessions leaves a volume behind: the early exits
        // end before they mount, and the gated one reports its stop. The
        // Agent reads this table when a session ends without saying.
        let supervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(
                mockURL: mockURL, fromResources: true),
            hostedConnectionLauncher: hostedLauncher,
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(resources: inventory),
            connectionExactMountInspector: { _ in .absent },
                monotonicClock: observationClock.read)
        // The handoff below holds an inventory call open while the session
        // ends.
        supervisor.inventoryTimeoutOverride = heldInventoryDeadline
        // Each session's exit report is on the supervisor queue once its
        // enqueue is counted here, so a supervisor call made after the
        // count runs after the exit report.
        let exitsEnqueued = RotorFSTestCounter()
        supervisor.runtimeExitEnqueueTestObserver = { exitsEnqueued.add(1) }
        defer {
            releaseTestFIFO(connectionGate, timeout: .nanoseconds(0))
            releaseTestFIFO(launchHold, timeout: .nanoseconds(0))
            releaseTestFIFO(inventoryRelease, timeout: .nanoseconds(0))
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_LAUNCH_HOLD")
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_LAUNCH_HOLD_STARTED")
            unsetenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND")
            unsetenv("ROTORFS_TEST_HOSTED_BLOCK_STARTED")
            unsetenv("ROTORFS_TEST_HOSTED_BLOCK_RELEASE")
            supervisor.shutdown()
        }
        var reply = supervisor.activate()
        try check(
            reply.success && reply.status.connections.count == 1,
            "hosted supervisor loads its saved connection")
        _ = supervisor.performance()

        // A session that ends before the supervisor admits its launch: the
        // exit report waits on the owner object and completes at admission.
        try Data().write(to: exitBeforeAuthorization)
        reply = supervisor.startConnection(id: connection.id)
        try check(reply.success,
                  "hosted supervisor begins the held early-exit launch")
        try waitUntil("the held launch starts its session") {
            fileManager.fileExists(atPath: launchHoldStarted.path)
        }
        try waitUntil("the session ends before its admission") {
            fileManager.fileExists(atPath: exitedMarker.path)
        }
        let earlyExitPID = try Int32(
            String(contentsOf: exitedMarker, encoding: .utf8))
        try check(earlyExitPID != nil,
                  "the early-exit session reports its process ID")
        try waitUntil("the early-exit session's process is gone") {
            errno = 0
            return Darwin.kill(earlyExitPID!, 0) == -1 && errno == ESRCH
        }
        try waitUntil("the early exit reaches the supervisor queue") {
            exitsEnqueued.value == 1
        }
        try check(
            supervisor.status().status.connections[0].state == .starting,
            "an exit before admission is held until the launch is admitted")
        try check(releaseTestFIFO(launchHold),
                  "release the held launch after its reader arrives")
        try waitUntil("admission completes the held exit") {
            let status = supervisor.status().status.connections[0]
            return status.state == .failed &&
                !status.connection.mounted &&
                status.detail?.contains("ended before its admission") == true
        }
        try fileManager.removeItem(at: exitBeforeAuthorization)
        try fileManager.removeItem(at: exitedMarker)
        try fileManager.removeItem(at: launchHoldStarted)

        // A session that reaches ready, is acknowledged, and ends while the
        // supervisor queue is blocked: admission applies that history.
        reply = supervisor.startConnection(id: connection.id)
        try check(reply.success,
                  "hosted supervisor begins the gated connection")
        try waitUntil("the held launch starts its gated session") {
            fileManager.fileExists(atPath: launchHoldStarted.path) &&
                fileManager.fileExists(atPath: gateStarted.path)
        }
        // The session writes ready and then waits for the acknowledgement
        // that only the admitted channel's coordinator sends.
        try check(releaseTestFIFO(connectionGate),
                  "release the hosted session after its reader arrives")

        setenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND", "share list", 1)
        setenv(
            "ROTORFS_TEST_HOSTED_BLOCK_STARTED",
            inventoryStarted.path, 1)
        setenv(
            "ROTORFS_TEST_HOSTED_BLOCK_RELEASE",
            inventoryRelease.path, 1)
        let reloadReplies = RotorFSServiceReplyCollector()
        let reloadFinished = DispatchGroup()
        reloadFinished.enter()
        DispatchQueue.global().async {
            reloadReplies.append(supervisor.reload())
            reloadFinished.leave()
        }
        try waitUntil("inventory blocks the serial supervisor queue") {
            fileManager.fileExists(atPath: inventoryStarted.path)
        }
        try check(releaseTestFIFO(launchHold),
                  "release the held launch after its reader arrives")
        try waitUntil("the acknowledged session writes its terminal event") {
            fileManager.fileExists(atPath: exitedMarker.path)
        }
        let exitedPID = try Int32(
            String(contentsOf: exitedMarker, encoding: .utf8))
        try check(exitedPID != nil,
                  "the hosted shortest session reports its process ID")
        try waitUntil("the hosted shortest-session process exits") {
            errno = 0
            return Darwin.kill(exitedPID!, 0) == -1 && errno == ESRCH
        }
        // The clock moves only once the session's history has read it:
        // each line on the channel as its handler read it, up to the end
        // of the stream, which clears the handler, and the exit as its
        // report was enqueued.
        try waitUntil("the shortest session's channel is read to its end") {
            hostedLauncher.latestHandle?.channelHandle.readabilityHandler ==
                nil
        }
        try waitUntil("the shortest session's exit reaches the supervisor queue") {
            exitsEnqueued.value == 2
        }
        observationClock.set(delayedProcessing)
        // The supervisor queue is still held by the inventory gate, so no
        // status read here: the ended session's history is applied only
        // after the release below.
        try check(
            reloadFinished.wait(timeout: .now()) == .timedOut,
            "the supervisor queue is still blocked when the session ends")

        try check(releaseTestFIFO(inventoryRelease),
                  "release the inventory operation after its reader arrives")
        reloadFinished.wait()
        try check(
            reloadReplies.snapshot.count == 1 &&
                reloadReplies.snapshot[0].success,
            "release the inventory operation blocking the hosted handoff: " +
                (reloadReplies.snapshot.first?.message ?? "no reply"))
        try waitUntil("admission applies the ended session's history") {
            let status = supervisor.status().status.connections[0]
            return status.state == .stopped &&
                !status.connection.mounted &&
                // The event does not say which side asked for the stop,
                // so the row names neither.
                status.detail ==
                    "The connection ended. Click Connect to open the folder again."
        }
        // The session emitted both checkpoints before the queue applied
        // them: their completion times are the observation times, while the
        // sample time is the later processing clock.
        let performance = supervisor.performance()
        try check(
            performance.state == .disconnected &&
                performance.transports.isEmpty &&
                performance.counters.count == 2 &&
                performance.counters.allSatisfy {
                        $0.sourceID == connection.id &&
                        $0.sessionID == sessionID &&
                        $0.kind == .connection &&
                        $0.completedAtNanoseconds == observedCompletion
                } &&
                performance.counters[0].readBytes == 45_000 &&
                performance.counters[0].writtenBytes == 91_000 &&
                !performance.counters[0].isFinal &&
                performance.counters[1].readBytes == 45_678 &&
                performance.counters[1].writtenBytes == 91_011 &&
                performance.counters[1].isFinal &&
                performance.sampledAtNanoseconds == delayedProcessing,
            "connection baseline and completion values keep their observation times when the Agent applies the session's history later")

        unsetenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND")
        unsetenv("ROTORFS_TEST_HOSTED_BLOCK_STARTED")
        unsetenv("ROTORFS_TEST_HOSTED_BLOCK_RELEASE")

        // A session that ends before admission while an inventory reload
        // removes its connection: the stale admission must consume the
        // recorded exit, or the retired owner would keep the item alive and
        // fenced until the Agent restarted.
        try Data().write(to: exitBeforeAuthorization)
        try fileManager.removeItem(at: exitedMarker)
        try fileManager.removeItem(at: launchHoldStarted)
        reply = supervisor.startConnection(id: connection.id)
        try check(reply.success,
                  "hosted supervisor begins the launch its removal retires")
        try waitUntil("the held launch starts its retired session") {
            fileManager.fileExists(atPath: launchHoldStarted.path)
        }
        try waitUntil("the retired session ends before its admission") {
            fileManager.fileExists(atPath: exitedMarker.path)
        }
        let retiredPID = try Int32(
            String(contentsOf: exitedMarker, encoding: .utf8))
        try check(retiredPID != nil,
                  "the retired session reports its process ID")
        try waitUntil("the retired session's process is gone") {
            errno = 0
            return Darwin.kill(retiredPID!, 0) == -1 && errno == ESRCH
        }
        // The reload below runs on the supervisor queue after the exit
        // report, which records the exit for the held launch.
        try waitUntil("the retired session's exit reaches the supervisor queue") {
            exitsEnqueued.value == 3
        }
        try write([RotorFSConnectionRecord](),
                  to: inventory.appendingPathComponent("connections.json"))
        reply = supervisor.reload()
        try check(reply.success,
                  "reload removes the connection whose launch is held: " +
                    (reply.message ?? "no message"))
        try check(releaseTestFIFO(launchHold),
                  "release the held launch after its reader arrives")
        try waitUntil("the stale admission consumes the recorded exit and retires the item") {
            supervisor.status().status.connections.isEmpty
        }
        try write([connection],
                  to: inventory.appendingPathComponent("connections.json"))
        reply = supervisor.reload()
        try check(
            reply.success && reply.status.connections.count == 1 &&
                reply.status.connections[0].state == .stopped &&
                reply.status.connections[0].processIdentifier == nil,
            "the removed connection reloads without a runtime owner")
        try fileManager.removeItem(at: exitBeforeAuthorization)

        // A launch still in flight when the Agent shuts down: the owner
        // object has no handle yet, so shutdown must wait for the runtime
        // the launcher produces, stop it, and wait for its exit.
        try fileManager.removeItem(at: exitedMarker)
        try fileManager.removeItem(at: launchHoldStarted)
        try? fileManager.removeItem(at: gateStarted)
        reply = supervisor.startConnection(id: connection.id)
        try check(reply.success,
                  "hosted supervisor begins the launch that shutdown interrupts")
        try waitUntil("the held launch starts its session before shutdown") {
            fileManager.fileExists(atPath: launchHoldStarted.path)
        }
        // The launcher made this handle before it ran the session and
        // reached its hold.
        guard let heldSession = hostedLauncher.latestHandle else {
            throw TestFailure(
                description: "Failed: the held launch has a session handle")
        }
        // Shutdown waits for the launch until the test releases it, not
        // for its budget: the release comes once shutdown holds the
        // launch, however long that takes.
        supervisor.hostedConnectionShutdownBudgetOverride =
            .seconds(testEventGuardSeconds)
        let sessionEndedAtReturn = Mutex(false)
        let shutdownFinished = DispatchGroup()
        shutdownFinished.enter()
        DispatchQueue.global().async {
            supervisor.shutdown()
            sessionEndedAtReturn.withLock { $0 = heldSession.hasExited }
            shutdownFinished.leave()
        }
        // Shutdown takes the launches in flight in the same step on the
        // supervisor queue that asks their connections to stop, so the
        // launch is released only once shutdown holds it.
        try waitUntil("shutdown asks the connection whose launch is held to stop") {
            supervisor.status().status.connections.first.map {
                $0.state != .starting
            } == true
        }
        try check(releaseTestFIFO(launchHold),
                  "release the held launch after its reader arrives")
        try check(
            shutdownFinished.wait(timeout: .now() + testEventGuard) ==
                .success,
            "shutdown did not return once the launch it waited for was released")
        // While the supervisor lives, only shutdown waits for a connection
        // session's exit, and it can reach the session only through the
        // launch it waited for: the recorded wait and the exit seen as it
        // returned prove it did not return while the launch was in flight.
        try check(
            !heldSession.lifecycleSnapshot.deadlines.isEmpty,
            "shutdown did not wait for the session of the launch it held, or its \(testEventGuardSeconds)-second budget ran out before the launch produced the session")
        try check(
            sessionEndedAtReturn.withLock { $0 },
            "shutdown returned while a hosted launch was still in flight: its session had not exited")
        try check(
            !hostedLauncher.killSession(for: connection.id),
            "the session launched during shutdown outlived shutdown")
    }

    private static func verifyShutdownBudgetAndOwnershipRetry(
        mockURL: URL, connection: RotorFSConnectionRecord,
        sharesURL: URL, connectionsURL: URL
    ) throws {
        let savedShares = try Data(contentsOf: sharesURL)
        let savedConnections = try Data(contentsOf: connectionsURL)
        defer {
            try? savedShares.write(to: sharesURL)
            try? savedConnections.write(to: connectionsURL)
        }
        try write([RotorFSShareRecord](), to: sharesURL)
        try write([connection], to: connectionsURL)
        let connectionLauncher = RotorFSTestHostedConnectionLauncher(
            mockURL: mockURL)
        let peerLauncher = RotorFSTestHostedPeerControlLauncher()
        let supervisor = RotorFSShareSupervisor(
            hostedConnectionLauncher: connectionLauncher,
            hostedPeerControlLauncher: peerLauncher,
            inventoryProvider: RotorFSTestInventoryProvider(),
            connectionExactMountInspector: testExactMountIsPresent)
        let stopTimeout: TimeInterval = 0.1
        supervisor.hostedConnectionStopTimeoutOverride = stopTimeout
        defer { supervisor.shutdown() }
        try check(supervisor.activate().success,
                  "activate the held shutdown owners")
        try check(supervisor.startConnection(id: connection.id).success,
                  "start the held shutdown connection")
        try waitUntil("the held shutdown connection reaches ready") {
            supervisor.status().status.connections.first?.state == .running
        }
        guard let connectionHandle = connectionLauncher.latestHandle,
              let peerHandle = peerLauncher.latestHandle else {
            throw TestFailure(description: "the held shutdown owners are missing")
        }
        connectionHandle.holdsStopRequests = true
        peerHandle.holdsStopRequests = true
        defer {
            connectionHandle.holdsStopRequests = false
            peerHandle.holdsStopRequests = false
            connectionHandle.requestStop()
            peerHandle.requestStop()
            _ = connectionHandle.waitForExit(until: .now() + testEventGuard)
            _ = peerHandle.waitForExit(until: .now() + testEventGuard)
        }

        // The two handles report a timed-out wait without spending the
        // budget. Inspect the actual deadlines the supervisor supplies:
        // a peer listener must share the connection's budget, not receive
        // a fresh one, and neither timed-out owner may be discarded.
        let initialStopIndex = connectionHandle.lifecycleSnapshot.stops.count
        let shutdownQueue = DispatchQueue(label: "rotorfs.test.administrative-shutdown")
        shutdownQueue.setSpecific(key: connectionHandle.administrativeStopQueueKey, value: true)
        let shutdownStarted = DispatchTime.now().uptimeNanoseconds
        shutdownQueue.sync { supervisor.shutdown() }
        let shutdownReturned = DispatchTime.now().uptimeNanoseconds
        let connectionWaits = connectionHandle.lifecycleSnapshot.deadlines
        let peerWaits = peerHandle.lifecycleSnapshot.deadlines
        try check(connectionWaits.count == 1 && peerWaits == connectionWaits,
                  "connection and peer-control shutdown share one exact deadline")
        try check(connectionWaits[0] >= shutdownStarted + 8_000_000_000 &&
                    connectionWaits[0] <= shutdownReturned + 8_000_000_000,
                  "shutdown passes its eight-second budget to both owners")
        let held = supervisor.status().status
        try check(held.peerControl.state == .stopping &&
                    held.peerControl.processIdentifier != nil &&
                    (held.connections.first?.state == .stopping ||
                     held.connections.first?.state == .failed) &&
                    held.connections.first?.processIdentifier != nil &&
                    !connectionHandle.finish() && !peerHandle.finish() &&
                    !connectionHandle.lifecycleSnapshot.finished &&
                    !peerHandle.lifecycleSnapshot.finished,
                  "a timed-out shutdown keeps both exact owners until observed exit")
        try check(connectionHandle.stopObserved.wait(timeout: .now() + testEventGuard) == .success,
                  "shutdown requested the held connection stop")

        // The peer exits after shutdown already returned. Its exit still
        // has an owner to finish it; the stalled connection remains owned.
        peerHandle.holdsStopRequests = false
        peerHandle.requestStop()
        try waitUntil("late peer-control exit is finished by its owner") {
            let status = supervisor.status().status
            return peerHandle.hasExited && peerHandle.lifecycleSnapshot.finished &&
                status.peerControl.state == .stopped &&
                status.peerControl.processIdentifier == nil &&
                status.connections.first?.processIdentifier != nil
        }

        // Keep the real dispatch timers and retry ladder, but shorten the
        // initial stop deadline instead of waiting for the production 35 s.
        // Semaphores observe stop requests; no polling drives the retry.
        try check(connectionHandle.stopObserved.wait(timeout:
                    .now() + testEventGuard) == .success,
                  "ownership-unconfirmed connection receives its first backed-off stop")
        let firstRetry = connectionHandle.lifecycleSnapshot.stops
        try check(firstRetry.count >= initialStopIndex + 2 &&
                    Double(firstRetry[initialStopIndex + 1] - firstRetry[initialStopIndex]) / 1e9 >=
                        stopTimeout + 0.9,
                  "the first ownership retry waits for the stop timeout and first delay")
        let unconfirmed = supervisor.status().status.connections.first
        try check(unconfirmed?.state == .failed &&
                    unconfirmed?.processIdentifier != nil &&
                    unconfirmed?.connection.mounted == true &&
                    unconfirmed?.detail?.contains("did not observe") == true &&
                    !supervisor.startConnection(id: connection.id).success &&
                    connectionLauncher.launchCount == 1 &&
                    !connectionHandle.hasExited &&
                    !connectionHandle.lifecycleSnapshot.finished,
                  "an unconfirmed stop retains its owner and mounted reconnect fence")
        let statusFinished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = supervisor.status()
            statusFinished.signal()
        }
        try check(statusFinished.wait(timeout: .now() + testEventGuard) == .success,
                  "ownership retry leaves the supervisor queue available")
        try check(connectionHandle.stopObserved.wait(timeout: .now() + testEventGuard) ==
                    .success,
                  "the held connection receives its second backed-off stop")
        let secondRetry = connectionHandle.lifecycleSnapshot.stops
        try check(secondRetry.count >= initialStopIndex + 3 &&
                    Double(secondRetry[initialStopIndex + 2] -
                        secondRetry[initialStopIndex + 1]) / 1e9 >= 1.9,
                  "ownership retry advances to the two-second delay without a busy loop")

        connectionHandle.holdsStopRequests = false
        connectionHandle.requestStop()
        try waitUntil("the held connection's observed exit is finished") {
            connectionHandle.hasExited && connectionHandle.lifecycleSnapshot.finished &&
                supervisor.status().status.connections.first?.processIdentifier == nil
        }
    }

    private static func verifyPreHandoffShareEOF(
        root: URL, helperURL: URL, share: RotorFSShareRecord
    ) throws {
        let fileManager = FileManager.default
        let application = root.appendingPathComponent(
            "RotorFSTest.app", isDirectory: true)
        let executableDirectory = application.appendingPathComponent(
            "Contents/MacOS", isDirectory: true)
        let resources = application.appendingPathComponent(
            "Contents/Resources", isDirectory: true)
        // Gates and markers stay out of the bundle: a write into an
        // application bundle within milliseconds of an executable inside
        // it being spawned fails with EPERM and stalls that executable.
        let control = root.appendingPathComponent("hosted-share-control")
        try fileManager.createDirectory(
            at: control, withIntermediateDirectories: true)
        setenv("ROTORFS_TEST_HOSTED_CONTROL_DIR", control.path, 1)
        defer { unsetenv("ROTORFS_TEST_HOSTED_CONTROL_DIR") }
        let mockURL = executableDirectory.appendingPathComponent("rotorfs")
        try fileManager.createDirectory(
            at: executableDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(
            at: resources, withIntermediateDirectories: true)
        try fileManager.copyItem(at: helperURL, to: mockURL)
        try fileManager.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: mockURL.path)

        try write([share],
                  to: resources.appendingPathComponent("shares.json"))
        try write([RotorFSConnectionRecord](),
                  to: resources.appendingPathComponent("connections.json"))
        try write(
            RotorFSIdentityStatus(
                status: "configured",
                fingerprint: String(repeating: "e", count: 64), detail: nil),
            to: resources.appendingPathComponent("identity.json"))
        try write([RotorFSTrustedPeer](),
                  to: resources.appendingPathComponent("peers.json"))
        try write(
            RotorFSReadiness(
                result: "pass", bridgeAddress: "169.254.20.1",
                rdmaDevice: "rdma0", identityStatus: "configured",
                discoveryAvailable: true, issues: []),
            to: resources.appendingPathComponent("check.json"))

        let observedCompletion: UInt64 = 6_000_000_000_000
        let delayedProcessing = observedCompletion + 30_000_000_000
        let telemetrySession = UUID(
            uuidString: "24681357-1357-2468-1357-246813572468")!
        let controlEOFTrustID = UUID(
            uuidString: "abcdef01-2345-6789-abcd-ef0123456789")!
        try Data().write(to: control.appendingPathComponent("share-exit-before-authorization"))

        let shareGate = control.appendingPathComponent("share-gate")
        let inventoryStarted = root.appendingPathComponent(
            "inventory-started")
        let inventoryRelease = root.appendingPathComponent(
            "inventory-release")
        try check(mkfifo(shareGate.path, 0o600) == 0,
                  "create immediate-close share gate")
        try check(mkfifo(inventoryRelease.path, 0o600) == 0,
                  "create immediate-close supervisor handoff gate")

        setenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND", "identity status", 1)
        setenv(
            "ROTORFS_TEST_HOSTED_BLOCK_STARTED",
            inventoryStarted.path, 1)
        setenv(
            "ROTORFS_TEST_HOSTED_BLOCK_RELEASE",
            inventoryRelease.path, 1)
        let observationClock = RotorFSTestMonotonicClock(
            observedCompletion)
        let launchers = (
            share: RotorFSTestHostedShareLauncher(
                mockURL: mockURL, fromResources: true),
            connection: RotorFSTestHostedConnectionLauncher(
                mockURL: mockURL, fromResources: true))
        let supervisor = RotorFSShareSupervisor(
            hostedShareLauncher: launchers.share,
            hostedConnectionLauncher: launchers.connection,
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(resources: resources),
            connectionExactMountInspector: testExactMountIsPresent,
                monotonicClock: observationClock.read)
        // The activation below holds an inventory call open while the
        // share session ends.
        supervisor.inventoryTimeoutOverride = heldInventoryDeadline
        // The failed share's retry is taken, so the share stays failed
        // however long the checks below take.
        let shareRetries = RotorFSTestSupervisorTimers {
            $0 == .shareRetry && $1 == share.id
        }
        supervisor.timerTestScheduler = shareRetries.scheduler
        let shareExitsEnqueued = DispatchSemaphore(value: 0)
        supervisor.shareExitEnqueueTestObserver = {
            shareExitsEnqueued.signal()
        }
        var shareReleaseDescriptor: Int32 = -1
        defer {
            if shareReleaseDescriptor >= 0 {
                Darwin.close(shareReleaseDescriptor)
            }
            releaseTestFIFO(inventoryRelease, timeout: .nanoseconds(0))
            unsetenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND")
            unsetenv("ROTORFS_TEST_HOSTED_BLOCK_STARTED")
            unsetenv("ROTORFS_TEST_HOSTED_BLOCK_RELEASE")
            supervisor.shutdown()
        }

        let activateReplies = RotorFSServiceReplyCollector()
        let activateFinished = DispatchGroup()
        activateFinished.enter()
        DispatchQueue.global().async {
            activateReplies.append(supervisor.activate())
            activateFinished.leave()
        }
        try waitUntil("presentation inventory blocks share handoff") {
            fileManager.fileExists(atPath: inventoryStarted.path)
        }

        // The hosted mock is spawned from inside the test bundle, and a
        // write into that bundle within milliseconds of the spawn fails
        // with EPERM and stalls the child; the gate is released only once
        // the child reports it is about to block on it.
        try waitUntil("immediate-close share reaches its gate") {
            fileManager.fileExists(
                atPath: control.appendingPathComponent("share-gate-waiting").path)
        }
        let readsBeforeShare = observationClock.readCount
        shareReleaseDescriptor = Darwin.open(
            shareGate.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        try check(shareReleaseDescriptor >= 0,
                  "release the immediate-close share")
        let exitedMarker = control.appendingPathComponent("share-exited")
        try waitUntil("no-acknowledgement share closes after accept") {
            fileManager.fileExists(atPath: exitedMarker.path)
        }
        let exitedPID = try Int32(
            String(contentsOf: exitedMarker, encoding: .utf8))
        try check(exitedPID != nil,
                  "immediate-close share reports its process ID")
        try waitUntil("immediate-close share exits before handoff") {
            errno = 0
            return Darwin.kill(exitedPID!, 0) == -1 && errno == ESRCH
        }
        // The exit callback reads the clock and then enqueues the exit
        // behind the held activation.
        try check(
            shareExitsEnqueued.wait(timeout: .now() + testEventGuard) ==
                .success,
            "the share's exit is enqueued on the supervisor queue within \(testEventGuardSeconds) seconds")
        try check(
            observationClock.readCount >= readsBeforeShare + 1,
            "share terminal callback records observation time")
        observationClock.set(delayedProcessing)
        try check(
            activateFinished.wait(timeout: .now()) == .timedOut,
            "share handoff remains blocked after channel EOF and peer exit")

        try check(releaseTestFIFO(inventoryRelease),
                  "release the inventory operation after its reader arrives")
        activateFinished.wait()
        try check(
            activateReplies.snapshot.count == 1 &&
                activateReplies.snapshot[0].success,
            "release the presentation operation blocking share handoff")
        let status = supervisor.status().status.shares[0]
        try check(
            status.state == .failed &&
                status.share.desiredState == .running &&
                status.detail?.contains("exited unexpectedly") == true,
            "pre-handoff share EOF reaches cleanup and retry state")
        try check(
            shareRetries.delays(.shareRetry) == [1],
            "pre-handoff share EOF schedules the share's first retry: \(shareRetries.delays(.shareRetry))")

        let performance = supervisor.performance()
        try check(
            performance.sampledAtNanoseconds == delayedProcessing &&
                performance.counters.isEmpty,
            "a share that exits before final authorization must not publish telemetry")

        supervisor.timerTestScheduler = nil
        supervisor.shareExitEnqueueTestObserver = nil
        supervisor.shutdown()
        unsetenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND")
        unsetenv("ROTORFS_TEST_HOSTED_BLOCK_STARTED")
        unsetenv("ROTORFS_TEST_HOSTED_BLOCK_RELEASE")
        try fileManager.removeItem(
            at: control.appendingPathComponent("share-exit-before-authorization"))
        let controlFingerprint = String(repeating: "f", count: 64)
        let controlSession = RotorFSServiceRuntimeSession(
            shareID: share.id, trustID: controlEOFTrustID,
            clientFingerprint: controlFingerprint,
            access: .readWrite, runtimeTransport: "rdma")
        let controlPeer = RotorFSTrustedPeer(
            id: controlEOFTrustID, displayName: "Control EOF Peer",
            fingerprint: controlFingerprint, state: .active,
            createdAt: Date(timeIntervalSince1970: 1),
            activatedAt: Date(timeIntervalSince1970: 1),
            revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
            routeHints: [RotorFSPeerRouteHint(
                host: "control-eof.local", controlPort: 19_819,
                directAddress: nil, rdmaDevice: "rdma_en6",
                authenticatedAt: Date(timeIntervalSince1970: 1))])
        try write([controlPeer],
                  to: resources.appendingPathComponent("peers.json"))
        let shareEvents = """
            {"event":"share_ready","shareID":"\(share.id.uuidString)"}
            {"access":"read_write","clientFingerprint":"\(controlFingerprint)","event":"session_connected","runtimeTransport":"rdma","shareID":"\(share.id.uuidString)","telemetryObservedAtNanoseconds":1,"telemetryReadBytes":0,"telemetrySessionID":"\(telemetrySession.uuidString)","telemetryWrittenBytes":0,"trustID":"\(controlEOFTrustID.uuidString)"}
            """
        try Data(shareEvents.utf8).write(
            to: resources.appendingPathComponent("share-events.json"))
        // The hosted share publishes its counter page before its events,
        // so the running share has a live counter to attribute.
        try telemetryPage(
            sessionID: telemetrySession, read: 4_096, written: 8_192
        ).write(to: resources.appendingPathComponent("share-telemetry"))

        let controlSupervisor = RotorFSShareSupervisor(
            hostedShareLauncher: launchers.share,
            hostedConnectionLauncher: launchers.connection,
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(resources: resources),
                connectionExactMountInspector: testExactMountIsPresent)
        defer { controlSupervisor.shutdown() }
        // The share's control channel ends before the deadline does, so
        // the reply below can tell an EOF from a timeout however slowly
        // the EOF comes.
        controlSupervisor.peerControlTimeoutOverride =
            TimeInterval(testEventGuardSeconds)
        // The share the disconnect stops on that EOF is sure to exit.
        controlSupervisor.shareTransitionTimeoutOverride =
            TimeInterval(testEventGuardSeconds)
        let controlActivation = controlSupervisor.activate()
        try check(controlActivation.success,
                  "control EOF supervisor activates")
        try waitUntil("control EOF share exposes a control session") {
            let shareStatus = controlSupervisor.status().status.shares[0]
            return shareStatus.state == .running &&
                shareStatus.runtimeSessions == [controlSession]
        }
        let singleSessionPerformance = controlSupervisor.performance()
        let singleSessionLiveCounters = singleSessionPerformance.counters
            .filter { $0.completedAtNanoseconds == nil }
        try check(
            singleSessionPerformance.state == .available &&
                singleSessionLiveCounters.count == 1 &&
                singleSessionLiveCounters[0].kind == .share &&
                singleSessionLiveCounters[0].sourceID == share.id &&
                singleSessionLiveCounters[0].sessionID == telemetrySession &&
                singleSessionLiveCounters[0].readBytes == 4_096 &&
                singleSessionLiveCounters[0].trustID == controlEOFTrustID &&
                singleSessionPerformance.counters.allSatisfy {
                    $0.completedAtNanoseconds == nil || $0.trustID == nil
                },
            "a share with one authenticated session attributes its live counter to that trusted Mac and no checkpoint claims one")
        let controlReply = controlSupervisor.disconnectPeer(
            trustID: controlEOFTrustID)
        try check(
            controlReply.success &&
                controlReply.message?.contains("control_channel_closed") == true &&
                controlReply.message?.contains("stopped share") == true &&
                controlReply.message?.contains("timed out") == false &&
                fileManager.fileExists(
                    atPath: control.appendingPathComponent("control-request-read").path),
            "share control EOF did not synchronously fail closed and cancel its control waiter: " +
                (controlReply.message ?? "no reply detail"))
        try waitUntil("control EOF cleanup") {
            controlSupervisor.status().status.shares[0].state == .stopped
        }

        // Two authenticated sessions share one counter page, so the bytes
        // belong to no single Mac and the counter names none.
        let secondSessionTrustID = UUID(
            uuidString: "fedcba98-7654-3210-fedc-ba9876543210")!
        let secondSessionFingerprint = String(repeating: "9", count: 64)
        let secondSessionPeer = RotorFSTrustedPeer(
            id: secondSessionTrustID, displayName: "Second Session Peer",
            fingerprint: secondSessionFingerprint, state: .active,
            createdAt: Date(timeIntervalSince1970: 1),
            activatedAt: Date(timeIntervalSince1970: 1),
            revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
            routeHints: [RotorFSPeerRouteHint(
                host: "second-session.local", controlPort: 19_819,
                directAddress: nil, rdmaDevice: "rdma_en7",
                authenticatedAt: Date(timeIntervalSince1970: 1))])
        try write([controlPeer, secondSessionPeer],
                  to: resources.appendingPathComponent("peers.json"))
        let twoSessionEvents = """
            {"event":"share_ready","shareID":"\(share.id.uuidString)"}
            {"access":"read_write","clientFingerprint":"\(controlFingerprint)","event":"session_connected","runtimeTransport":"authenticated_tcp","linkClass":"ethernet","shareID":"\(share.id.uuidString)","telemetryObservedAtNanoseconds":1,"telemetryReadBytes":0,"telemetrySessionID":"\(telemetrySession.uuidString)","telemetryWrittenBytes":0,"trustID":"\(controlEOFTrustID.uuidString)"}
            {"access":"read_only","clientFingerprint":"\(secondSessionFingerprint)","event":"session_connected","runtimeTransport":"rdma","shareID":"\(share.id.uuidString)","telemetryObservedAtNanoseconds":2,"telemetryReadBytes":0,"telemetrySessionID":"\(telemetrySession.uuidString)","telemetryWrittenBytes":0,"trustID":"\(secondSessionTrustID.uuidString)"}
            """
        try Data(twoSessionEvents.utf8).write(
            to: resources.appendingPathComponent("share-events.json"))
        let twoSessionSupervisor = RotorFSShareSupervisor(
            hostedShareLauncher: launchers.share,
            hostedConnectionLauncher: launchers.connection,
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(resources: resources),
                connectionExactMountInspector: testExactMountIsPresent)
        defer { twoSessionSupervisor.shutdown() }
        try check(twoSessionSupervisor.activate().success,
                  "two-session supervisor activates")
        try waitUntil("the share exposes two authenticated sessions") {
            let shareStatus = twoSessionSupervisor.status().status.shares[0]
            return shareStatus.state == .running &&
                shareStatus.runtimeSessions?.count == 2
        }
        try check(twoSessionSupervisor.status().status.shares[0].runtimeSessions?
            .first(where: { $0.trustID == controlEOFTrustID })?.linkClass == .ethernet,
            "the supervisor preserves the accepted inbound Ethernet class")
        let twoSessionPerformance = twoSessionSupervisor.performance()
        let twoSessionLiveCounters = twoSessionPerformance.counters
            .filter { $0.completedAtNanoseconds == nil }
        try check(
            twoSessionPerformance.state == .available &&
                twoSessionLiveCounters.count == 1 &&
                twoSessionLiveCounters[0].kind == .share &&
                twoSessionLiveCounters[0].sourceID == share.id &&
                twoSessionLiveCounters[0].sessionID == telemetrySession &&
                twoSessionLiveCounters[0].trustID == nil,
            "a share with two authenticated sessions attributes its live counter to no single Mac")
        let decodedTwoSessionPerformance = try JSONDecoder().decode(
            RotorFSServicePerformanceSnapshot.self,
            from: RotorFSServiceCoding.encode(twoSessionPerformance))
        try check(
            decodedTwoSessionPerformance == twoSessionPerformance &&
                decodedTwoSessionPerformance.counters.allSatisfy {
                    $0.trustID == nil
                },
            "XPC coding preserves an unattributed counter")

        // The session set changes twice between two samples while it stays
        // non-empty: a second Mac joins, then the first leaves. Each change
        // is a non-final checkpoint carrying the counter at that instant, in
        // order, so the App can end the previous owner's segment there and
        // start the next owner's; the live counter names the one left.
        let secondSession = RotorFSServiceRuntimeSession(
            shareID: share.id, trustID: secondSessionTrustID,
            clientFingerprint: secondSessionFingerprint,
            access: .readOnly, runtimeTransport: "rdma")
        let cycledSessionEvents = """
            {"event":"share_ready","shareID":"\(share.id.uuidString)"}
            {"access":"read_write","clientFingerprint":"\(controlFingerprint)","event":"session_connected","runtimeTransport":"rdma","shareID":"\(share.id.uuidString)","telemetryObservedAtNanoseconds":1,"telemetryReadBytes":0,"telemetrySessionID":"\(telemetrySession.uuidString)","telemetryWrittenBytes":0,"trustID":"\(controlEOFTrustID.uuidString)"}
            {"access":"read_only","clientFingerprint":"\(secondSessionFingerprint)","event":"session_connected","runtimeTransport":"rdma","shareID":"\(share.id.uuidString)","telemetryObservedAtNanoseconds":2,"telemetryReadBytes":100,"telemetrySessionID":"\(telemetrySession.uuidString)","telemetryWrittenBytes":200,"trustID":"\(secondSessionTrustID.uuidString)"}
            {"access":"read_write","clientFingerprint":"\(controlFingerprint)","event":"session_disconnected","runtimeTransport":"rdma","shareID":"\(share.id.uuidString)","telemetryObservedAtNanoseconds":3,"telemetryReadBytes":300,"telemetrySessionID":"\(telemetrySession.uuidString)","telemetryWrittenBytes":500,"trustID":"\(controlEOFTrustID.uuidString)"}
            """
        try Data(cycledSessionEvents.utf8).write(
            to: resources.appendingPathComponent("share-events.json"))
        // The sample is taken inside the history window of the checkpoints,
        // so the store keeps all three rather than the latest stale baseline.
        let cycledClock = RotorFSTestMonotonicClock(5_000_000_000)
        let cycledSupervisor = RotorFSShareSupervisor(
            hostedShareLauncher: launchers.share,
            hostedConnectionLauncher: launchers.connection,
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(resources: resources),
            connectionExactMountInspector: testExactMountIsPresent,
            monotonicClock: cycledClock.read)
        defer { cycledSupervisor.shutdown() }
        try check(cycledSupervisor.activate().success,
                  "cycled-session supervisor activates")
        try waitUntil("the share is left with the second Mac's session") {
            let shareStatus = cycledSupervisor.status().status.shares[0]
            return shareStatus.state == .running &&
                shareStatus.runtimeSessions == [secondSession]
        }
        let cycledPerformance = cycledSupervisor.performance()
        let cycledCheckpoints = cycledPerformance.counters.filter {
            $0.completedAtNanoseconds != nil
        }
        let cycledLiveCounters = cycledPerformance.counters.filter {
            $0.completedAtNanoseconds == nil
        }
        try check(
            cycledPerformance.state == .available &&
                cycledPerformance.sampledAtNanoseconds == 5_000_000_000 &&
                cycledCheckpoints == [
                    RotorFSServicePerformanceCounter(
                        sourceID: share.id, sessionID: telemetrySession,
                        kind: .share, readBytes: 0, writtenBytes: 0,
                        completedAtNanoseconds: 1, isFinal: false),
                    RotorFSServicePerformanceCounter(
                        sourceID: share.id, sessionID: telemetrySession,
                        kind: .share, readBytes: 100, writtenBytes: 200,
                        completedAtNanoseconds: 2, isFinal: false),
                    RotorFSServicePerformanceCounter(
                        sourceID: share.id, sessionID: telemetrySession,
                        kind: .share, readBytes: 300, writtenBytes: 500,
                        completedAtNanoseconds: 3, isFinal: false),
                ] &&
                cycledLiveCounters.count == 1 &&
                cycledLiveCounters[0].sourceID == share.id &&
                cycledLiveCounters[0].sessionID == telemetrySession &&
                cycledLiveCounters[0].readBytes == 4_096 &&
                cycledLiveCounters[0].trustID == secondSessionTrustID,
            "every change of a share's session set records a non-final checkpoint with the counter at that instant, in order, and the live counter names the Mac left")
    }

    /// A sandboxed session told to stop cannot take its volume with it.
    /// That is the designed end state, not an interruption: the data path
    /// is down, the connection is stopped, and the volume is the user's to
    /// eject.
    private static func verifyStopLeavingTheVolumeMounted(
        mockURL: URL, connection: RotorFSConnectionRecord,
        connectionsURL: URL
    ) throws {
        try write([connection], to: connectionsURL)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_STOP_LEAVES_MOUNT", "true", 1)
        defer {
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_STOP_LEAVES_MOUNT")
        }
        let interruptions = RotorFSTestInterruptionCollector()
        let supervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: mockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: mockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
            connectionInterruptionPublisher: {
                interruption, _, trust, subject in
                interruptions.append(
                    interruption, trust: trust, subject: subject)
            },
            connectionExactMountInspector: testExactMountIsPresent)
        defer { supervisor.shutdown() }
        try check(supervisor.activate().success,
                  "activate the volume-left-mounted fixture")
        try check(
            supervisor.startConnection(id: connection.id).success,
            "start the volume-left-mounted connection")
        try waitUntil("the volume-left-mounted connection mounts") {
            let status = supervisor.status().status.connections[0]
            return status.state == .running && status.connection.mounted
        }
        // Agent shutdown is the administrative stop the user cannot avoid.
        supervisor.shutdown()
        let final = supervisor.status().status.connections[0]
        try check(
            final.state == .stopped && final.connection.mounted &&
                final.connection.runtimeTransport == nil &&
                final.interruption == nil &&
                final.detail?.contains(
                    "The volume is still mounted and is now unreachable") ==
                    true &&
                interruptions.snapshot.isEmpty,
            "a stop that leaves the volume mounted is reported as a stop, not an interruption")
        try check(
            !supervisor.startConnection(id: connection.id).success,
            "the volume left behind still fences Connect")
        try write([connection], to: connectionsURL)
    }

    /// Reconnect: the one press that resumes an interrupted connection on
    /// the volume it left mounted. Everything it must refuse is checked
    /// first, because a refusal the user can read is the product, and a
    /// resume that reached a session would already have spent the press.
    /// The proof that a resume never mounts is the launch log: only a
    /// connect session mounts, and its word never appears again. Every
    /// resume carries the sharding policy its connect recorded: the
    /// presses below run under multiple links, and one more connect under
    /// a single link hands that policy to its own resume.
    private static func verifyReconnectResumesTheInterruptedConnection(
        mockURL: URL, connection: RotorFSConnectionRecord,
        connectionsURL: URL, logURL: URL,
        peer: RotorFSTrustedPeer, peersURL: URL
    ) throws {
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_SHARDING_POLICY",
            RotorFSConnectionShardingPolicy.multiLink.rawValue, 1)
        defer { unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_SHARDING_POLICY") }
        try write([connection], to: connectionsURL)
        try Data().write(to: logURL)
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_READY")
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_RELEASE")
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_FAIL")
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_REFUSAL")
        let savedPeers = try Data(contentsOf: peersURL)
        // The kept broker session directory, where the Agent reaches it.
        // The hosted mock reports one name for every interruption it
        // leaves a volume behind on, so the Agent's copy of that name and
        // the directory on disk are the same thing here as in a real
        // session, and letting go of it is observable.
        let container = connectionsURL.deletingLastPathComponent()
            .appendingPathComponent("broker-container", isDirectory: true)
        let keptDirectory = container
            .appendingPathComponent("b", isDirectory: true)
            .appendingPathComponent("mockbr", isDirectory: true)
        try? FileManager.default.removeItem(at: container)
        // Every session binds its own directory under the broker root,
        // and only a session that ends leaving a mounted volume behind
        // keeps it. The mock names one directory for all of them, so the
        // test stands in for each session's own.
        func standInForTheKeptDirectory() throws {
            try FileManager.default.createDirectory(
                at: keptDirectory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try check(
                FileManager.default.createFile(
                    atPath: keptDirectory.appendingPathComponent("s").path,
                    contents: Data(),
                    attributes: [.posixPermissions: 0o600]),
                "stand in for the kept broker socket")
        }
        try standInForTheKeptDirectory()
        let savedContainer = ProcessInfo.processInfo
            .environment["ROTORFS_GROUP_CONTAINER"]
        setenv("ROTORFS_GROUP_CONTAINER", container.path, 1)
        defer {
            if let savedContainer {
                setenv("ROTORFS_GROUP_CONTAINER", savedContainer, 1)
            } else {
                unsetenv("ROTORFS_GROUP_CONTAINER")
            }
        }
        let interruptions = RotorFSTestInterruptionCollector()
        let inspection = RotorFSTestExactMountInspectionFixture(
            .present("/Volumes/Test"))
        let connectionLauncher = RotorFSTestHostedConnectionLauncher(
            mockURL: mockURL)
        let supervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(
                mockURL: mockURL),
            hostedConnectionLauncher: connectionLauncher,
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
            connectionInterruptionPublisher: {
                interruption, _, trust, subject in
                interruptions.append(
                    interruption, trust: trust, subject: subject)
            },
            connectionExactMountInspector: { _ in inspection.current })
        defer { supervisor.shutdown() }
        try check(supervisor.activate().success,
                  "activate the reconnect fixture")
        let itemID = connection.id.uuidString.lowercased()
        func launches(_ word: String) throws -> Int {
            try commands(at: logURL).filter { $0 == "\(word)|\(itemID)" }
                .count
        }

        var refused = supervisor.reconnectConnection(
            id: connection.id, eventID: UUID())
        try check(
            !refused.success && refused.message ==
                "\u{201C}Studio Files\u{201D} is not connected, so there is nothing to reconnect. Click Connect to open it.",
            "a connection with no volume has nothing to reconnect")

        setenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL", "true", 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_MOUNT_OUTCOME",
            "exact_present", 1)
        try check(
            supervisor.startConnection(id: connection.id).success,
            "start the connection the reconnect fixture interrupts")
        try waitUntil("the interrupted volume stays mounted") {
            let status = supervisor.status().status.connections[0]
            return status.state == .failed && status.connection.mounted &&
                status.interruption?.mountOutcome == .exactPresent
        }
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
        guard let interruption = supervisor.status().status
            .connections[0].interruption else {
            throw TestFailure(
                description: "the interrupted connection exposes its event")
        }
        try check(interruption.diagnosticReason == .extensionTerminalReport &&
                  interruptions.snapshot.first?.diagnosticReason == .extensionTerminalReport,
                  "status and notification retain the session's interruption diagnostic reason")
        try check(
            try launches("connection") == 1 && (try launches("reconnect")) == 0,
            "one connect session mounted the reconnect fixture")

        refused = supervisor.reconnectConnection(
            id: connection.id, eventID: UUID())
        try check(
            !refused.success && refused.message ==
                "The interruption changed before Reconnect could start. Look at the folder again, then reconnect.",
            "a press that answered another interruption is refused")

        let revoking = RotorFSTrustedPeer(
            id: peer.id, displayName: peer.displayName,
            fingerprint: peer.fingerprint, state: .revoking,
            createdAt: peer.createdAt, activatedAt: peer.activatedAt,
            revokedAt: Date(), remoteRevocationAcknowledgedAt: nil,
            routeHints: peer.routeHints,
            hardwareModel: peer.hardwareModel, catalog: peer.catalog)
        try write([revoking], to: peersURL)
        try check(supervisor.reload().success,
                  "reload the reconnect fixture onto a revoking trust")
        refused = supervisor.reconnectConnection(
            id: connection.id, eventID: interruption.eventID)
        try check(
            !refused.success && refused.message ==
                "Studio is no longer paired with this Mac, so RotorFS cannot reconnect \u{201C}Studio Files\u{201D}. Eject it in Finder; pairing with Studio again makes its folders available.",
            "a revoked epoch refuses the resume by naming the trust that has to come before any Connect")
        try savedPeers.write(to: peersURL, options: .atomic)
        try check(supervisor.reload().success,
                  "reload the reconnect fixture back onto its trust")

        // The eject can land at any instant, including while the row
        // still offers Reconnect. Looking before refusing is what lets
        // the answer name what is true now.
        inspection.set(.absent)
        refused = supervisor.reconnectConnection(
            id: connection.id, eventID: interruption.eventID)
        try check(
            !refused.success && refused.message ==
                "\u{201C}Studio Files\u{201D} is not mounted, so there is nothing to reconnect. Click Connect to open it again.",
            "a volume ejected meanwhile refuses the resume and says to connect")
        try check(supervisor.status().status.connections[0].interruption?.diagnosticReason ==
                  .extensionTerminalReport,
                  "eject resolution retains the original interruption diagnostic reason")
        try check(
            !FileManager.default.fileExists(atPath: keptDirectory.path),
            "the proved eject let the kept broker session directory go")
        try standInForTheKeptDirectory()
        inspection.set(.present("/Volumes/Test"))
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL", "true", 1)
        try check(
            supervisor.startConnection(id: connection.id).success,
            "connect again after the eject the reconnect fixture proved")
        try waitUntil("the second interruption leaves the volume mounted") {
            let status = supervisor.status().status.connections[0]
            return status.state == .failed && status.connection.mounted &&
                status.interruption?.mountOutcome == .exactPresent &&
                status.interruption?.eventID != interruption.eventID
        }
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
        let interruptedStatus = supervisor.status().status.connections[0]
        guard let resumable = interruptedStatus.interruption else {
            throw TestFailure(
                description: "the second interruption exposes its event")
        }
        let resumedMountPath = interruptedStatus.connection.mountPath
        // This Agent mounted this volume and kept the broker directory
        // its session reported, so the press it is about to accept is the
        // press the row was told it could make.
        try check(
            resumable.resumable,
            "an interruption this Agent can resume publishes it on the status")
        try check(
            FileManager.default.fileExists(atPath: keptDirectory.path),
            "the interrupted connection kept the broker directory its session named")
        // A dismiss takes a notice away and never the record a press acts
        // on. The row withholds Dismiss from exactly this interruption;
        // the Agent refuses it as well, so a client the App does not
        // write cannot leave this mounted volume with no verb at all.
        refused = supervisor.dismissConnectionInterruption(
            connectionID: connection.id, eventID: resumable.eventID)
        try check(
            !refused.success && refused.message ==
                "\u{201C}Studio Files\u{201D} can still be reconnected, so RotorFS keeps its interruption. Reconnect it, or eject it in Finder." &&
                refused.status.connections[0].interruption == resumable,
            "a dismiss on a resumable interruption is refused and leaves the record the press quotes")
        // From here the launch log counts only what the presses start.
        try Data().write(to: logURL)

        // A resume that fails leaves the interruption, its event id, and
        // the volume exactly as they were: the row the person pressed on
        // is the row they get back.
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_FAIL", "true", 1)
        try check(
            supervisor.reconnectConnection(
                id: connection.id,
                eventID: resumable.eventID).success,
            "the verb records the failing resume and returns")
        try waitUntil("the failed resume settles") {
            let status = supervisor.status().status.connections[0]
            return status.state == .failed &&
                status.processIdentifier == nil
        }
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_FAIL")
        var status = supervisor.status().status.connections[0]
        try check(
            status.connection.mounted &&
                status.interruption == resumable &&
                status.detail?.contains(
                    "did not ask RotorFS to reconnect it") == true &&
                interruptions.snapshot.count == 2,
            "a failed resume leaves the interruption and the volume as they were")
        try check(
            try launches("connection") == 0 &&
                (try launches("reconnect")) == 1,
            "a failed resume mounted nothing")

        // The other way a resume fails: the module took the credential,
        // rebound on it, and the rebind failed. Ready waits for that
        // answer, so the refusal reaches the row as the module's own
        // sentence and the interruption the person pressed on stays. A
        // transport failure is the refusal a later press can still get
        // past; the ones that hold for good are proved with the
        // automatic reconnect.
        guard let refusal = TLCredentialBrokerResumeOutcome
            .transportFailure.refusalDetail else {
            throw TestFailure(
                description: "a refused resume outcome carries a sentence")
        }
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_REFUSAL", refusal, 1)
        try check(
            supervisor.reconnectConnection(
                id: connection.id,
                eventID: resumable.eventID).success,
            "the verb records the refused resume and returns")
        try waitUntil("the refused resume settles") {
            let status = supervisor.status().status.connections[0]
            return status.state == .failed &&
                status.processIdentifier == nil
        }
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_REFUSAL")
        status = supervisor.status().status.connections[0]
        try check(
            status.connection.mounted &&
                status.interruption == resumable &&
                status.detail == refusal &&
                interruptions.snapshot.count == 2,
            "a resume the module refused leaves the interruption and says why")
        try check(
            try launches("connection") == 0 &&
                (try launches("reconnect")) == 2,
            "a refused resume mounted nothing")

        // A resume that finds the connection held by another session ends
        // in its first step: the interruption, its event, the volume and
        // the kept directory stay as they were, the press is still
        // offered, and the row says to wait a moment.
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_BUSY", "true", 1)
        try check(
            supervisor.reconnectConnection(
                id: connection.id,
                eventID: resumable.eventID).success,
            "the verb records the resume that finds the connection held")
        try waitUntil("the busy resume settles") {
            let status = supervisor.status().status.connections[0]
            return status.state == .failed &&
                status.processIdentifier == nil &&
                status.detail?.contains("is still ending") == true
        }
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_BUSY")
        status = supervisor.status().status.connections[0]
        try check(
            connectionLauncher.exitStatuses.last ==
                RotorFSSessionExitStatus.busy &&
                status.connection.mounted &&
                status.interruption == resumable &&
                status.detail ==
                    "The previous session for \u{201C}Studio Files\u{201D} is still ending. Wait a moment, then reconnect." &&
                interruptions.snapshot.count == 2 &&
                FileManager.default.fileExists(atPath: keptDirectory.path),
            "a resume that finds the connection held leaves the interruption, the volume and the kept directory, and says to wait")
        try check(
            try launches("connection") == 0 &&
                (try launches("reconnect")) == 3,
            "a busy resume mounted nothing")

        // The resume that works, held at its own gate first: while the
        // press is running, the interruption is what it acts on, and
        // nothing may take that away underneath it.
        let resumeStarted = connectionsURL.deletingLastPathComponent()
            .appendingPathComponent("resume-gate-started")
        let resumeRelease = connectionsURL.deletingLastPathComponent()
            .appendingPathComponent("resume-gate-release")
        try? FileManager.default.removeItem(at: resumeStarted)
        try? FileManager.default.removeItem(at: resumeRelease)
        try check(mkfifo(resumeRelease.path, 0o600) == 0,
                  "create the held resume's gate")
        setenv(
            "ROTORFS_TEST_HOSTED_BLOCK_COMMAND",
            "connection before ready", 1)
        setenv(
            "ROTORFS_TEST_HOSTED_BLOCK_STARTED", resumeStarted.path, 1)
        setenv(
            "ROTORFS_TEST_HOSTED_BLOCK_RELEASE", resumeRelease.path, 1)
        // The resume chooses its route again, so it names the link that
        // route ran over and the Agent carries it beside the transport.
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_ROUTE_CLASS", "ethernet", 1)
        var resumeReleaseDescriptor: Int32 = -1
        defer {
            unsetenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND")
            unsetenv("ROTORFS_TEST_HOSTED_BLOCK_STARTED")
            unsetenv("ROTORFS_TEST_HOSTED_BLOCK_RELEASE")
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_ROUTE_CLASS")
            if resumeReleaseDescriptor < 0 {
                resumeReleaseDescriptor = Darwin.open(
                    resumeRelease.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
            }
            if resumeReleaseDescriptor >= 0 {
                Darwin.close(resumeReleaseDescriptor)
            }
        }
        try check(
            supervisor.reconnectConnection(
                id: connection.id,
                eventID: resumable.eventID).success,
            "the verb records the resume and returns")
        try waitUntil("the held resume reaches its gate") {
            FileManager.default.fileExists(atPath: resumeStarted.path)
        }
        let refusedUnderResume = supervisor.dismissConnectionInterruption(
            connectionID: connection.id, eventID: resumable.eventID)
        try check(
            !refusedUnderResume.success && refusedUnderResume.message ==
                "RotorFS is reconnecting \u{201C}Studio Files\u{201D}. Wait for that to finish, then dismiss the warning if it is still there." &&
                // The event the press quotes is still there. Only the
                // `resumable` the status stamps onto it differs, and it
                // says exactly this: a resume of its own is running.
                refusedUnderResume.status.connections[0]
                    .interruption?.eventID == resumable.eventID,
            "a dismiss under a running resume is refused and leaves the record the press acts on")
        resumeReleaseDescriptor = Darwin.open(
            resumeRelease.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        try check(resumeReleaseDescriptor >= 0, "release the held resume")
        try waitUntil("the resume runs on the same volume") {
            let status = supervisor.status().status.connections[0]
            return status.state == .running && status.connection.mounted &&
                status.interruption == nil
        }
        status = supervisor.status().status.connections[0]
        try check(
            status.connection.runtimeTransport == "authenticated_tcp" &&
                status.connection.routeClass == "ethernet" &&
                status.connection.mountPath == resumedMountPath &&
                status.detail == nil,
            "the resumed volume keeps its mount point and reports its new transport and the link that route runs over")
        try check(
            try launches("connection") == 0 &&
                (try launches("reconnect")) == 4,
            "the resume started no second mount")
        try check(
            connectionLauncher.resumedShardingPolicies ==
                Array(repeating: .multiLink, count: 4),
            "failed, refused, busy and successful resumes carry the sharding policy their connect recorded")
        // The resumed session ends the way every connection ends: the
        // user ejects the volume in Finder and the session reports it.
        // Nothing can be resumed through the kept directory after that,
        // and a directory left behind on every reconnect-and-eject cycle
        // would pile up under the broker root until the Agent restarted.
        try check(
            FileManager.default.fileExists(atPath: keptDirectory.path),
            "the resumed session still binds the directory the connection kept")
        try check(connectionLauncher.ejectSession(for: connection.id),
                  "eject the resumed volume")
        inspection.set(.absent)
        try waitUntil("the ejected resume settles") {
            let status = supervisor.status().status.connections[0]
            return status.state == .stopped &&
                !status.connection.mounted &&
                status.processIdentifier == nil
        }
        try check(
            !FileManager.default.fileExists(atPath: keptDirectory.path),
            "a clean end let the kept broker session directory go")

        // A connect under a single link records that policy instead, and
        // its resume carries it.
        unsetenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND")
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_SHARDING_POLICY",
            RotorFSConnectionShardingPolicy.singleLink.rawValue, 1)
        try standInForTheKeptDirectory()
        inspection.set(.present("/Volumes/Test"))
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL", "true", 1)
        try check(
            supervisor.startConnection(id: connection.id).success,
            "connect the reconnect fixture over a single link")
        try waitUntil("the single-link interruption can be resumed") {
            let status = supervisor.status().status.connections[0]
            return status.state == .failed && status.connection.mounted &&
                status.interruption?.resumable == true
        }
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
        guard let singleLink = supervisor.status().status.connections[0]
            .interruption else {
            throw TestFailure(
                description: "the single-link interruption exposes its event")
        }
        try check(
            supervisor.reconnectConnection(
                id: connection.id, eventID: singleLink.eventID).success,
            "the verb records the single-link resume and returns")
        try waitUntil("the single-link resume runs") {
            let status = supervisor.status().status.connections[0]
            return status.state == .running && status.connection.mounted &&
                status.interruption == nil
        }
        try check(
            connectionLauncher.resumedShardingPolicies ==
                Array(repeating: .multiLink, count: 4) + [.singleLink],
            "a resume carries the sharding policy of the connect it resumes")
        try check(connectionLauncher.ejectSession(for: connection.id),
                  "eject the single-link volume")
        inspection.set(.absent)
        try waitUntil("the ejected single-link resume settles") {
            let status = supervisor.status().status.connections[0]
            return status.state == .stopped &&
                !status.connection.mounted &&
                status.processIdentifier == nil
        }
        unsetenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_MOUNT_OUTCOME")
        try write([connection], to: connectionsURL)
        try Data().write(to: logURL)
    }

    /// Automatic reconnect: the resume a press starts, started by the
    /// Agent on its own ladder while "Reconnect folders automatically" is
    /// on. The banner waits for the first attempt; a failed attempt posts
    /// it and the ladder goes on; a link coming up starts the ladder
    /// again; an attempt that takes leaves the same volume running and no
    /// banner behind; a session that ends without a report holds its
    /// banner the same way; a disconnect of the Mac withdraws the attempts
    /// even from an interruption its stopping session reports after it; the
    /// switch off leaves the press as the only way back; and a resume the
    /// module refused for good is never tried again, by the Agent or by a
    /// press. The launch log proves no attempt
    /// ever mounts.
    private static func verifyAutomaticReconnectResumesTheInterruptedConnection(
        mockURL: URL, connection: RotorFSConnectionRecord,
        connectionsURL: URL, logURL: URL
    ) throws {
        try write([connection], to: connectionsURL)
        try Data().write(to: logURL)
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_FAIL")
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_REFUSAL")
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_REFUSAL_FINAL")
        defer {
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_HOLD")
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_RELEASE")
            unsetenv(
                "ROTORFS_TEST_SERVICE_CONNECTION_MOUNT_TABLE_UNREADABLE")
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_FAIL")
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_REFUSAL")
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_REFUSAL_FINAL")
            unsetenv(
                "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_MOUNT_OUTCOME")
        }
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_MOUNT_OUTCOME",
            "exact_present", 1)
        // The kept broker session directory, as the press's test stands
        // in for it: the mock names one directory for every session.
        let container = connectionsURL.deletingLastPathComponent()
            .appendingPathComponent("broker-container", isDirectory: true)
        let keptDirectory = container
            .appendingPathComponent("b", isDirectory: true)
            .appendingPathComponent("mockbr", isDirectory: true)
        try? FileManager.default.removeItem(at: container)
        func standInForTheKeptDirectory() throws {
            try FileManager.default.createDirectory(
                at: keptDirectory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try check(
                FileManager.default.createFile(
                    atPath: keptDirectory.appendingPathComponent("s").path,
                    contents: Data(),
                    attributes: [.posixPermissions: 0o600]),
                "stand in for the kept broker socket")
        }
        let savedContainer = ProcessInfo.processInfo
            .environment["ROTORFS_GROUP_CONTAINER"]
        setenv("ROTORFS_GROUP_CONTAINER", container.path, 1)
        defer {
            if let savedContainer {
                setenv("ROTORFS_GROUP_CONTAINER", savedContainer, 1)
            } else {
                unsetenv("ROTORFS_GROUP_CONTAINER")
            }
        }
        let interruptions = RotorFSTestInterruptionCollector()
        let inspection = RotorFSTestExactMountInspectionFixture(
            .present("/Volumes/Test"))
        let automatic = RotorFSTestAutomaticReconnectFixture()
        let connectionLauncher = RotorFSTestHostedConnectionLauncher(
            mockURL: mockURL)
        // The test fires the rungs and the banner's hold itself, so each
        // attempt meets what the test set up for it. The third rung is
        // ten minutes away, so only an interface change starts the attempt
        // after it; the test fires it only where it checks that nothing
        // reconnects.
        let supervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(
                mockURL: mockURL),
            hostedConnectionLauncher: connectionLauncher,
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
            connectionInterruptionPublisher: {
                interruption, _, trust, subject in
                interruptions.append(
                    interruption, trust: trust, subject: subject)
            },
            connectionExactMountInspector: { _ in inspection.current },
            automaticReconnectEnabled: { automatic.isEnabled },
            automaticReconnectSchedule: RotorFSAutomaticReconnectSchedule(
                delays: [1, 1.5, 600], windowSeconds: 3_600,
                settleSeconds: 0.1, notificationHoldSeconds: 30,
                flapWindowSeconds: 600),
            interfaceChangeWatcherFactory: automatic.factory)
        defer { supervisor.shutdown() }
        let timers = RotorFSTestSupervisorTimers { _, itemID in
            itemID == connection.id
        }
        supervisor.timerTestScheduler = timers.scheduler
        // The disconnect below waits for a session the test holds until it
        // has seen the disconnect stop it, so its end is sure to come.
        supervisor.peerConnectionStopTimeoutOverride =
            TimeInterval(testEventGuardSeconds)
        try check(supervisor.activate().success,
                  "activate the automatic reconnect fixture")
        let itemID = connection.id.uuidString.lowercased()
        func launches(_ word: String) throws -> Int {
            try commands(at: logURL).filter { $0 == "\(word)|\(itemID)" }
                .count
        }
        func interrupt(_ label: String) throws -> RotorFSConnectionInterruption {
            try standInForTheKeptDirectory()
            inspection.set(.present("/Volumes/Test"))
            setenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL", "true", 1)
            try check(
                supervisor.startConnection(id: connection.id).success,
                "connect the volume \(label)")
            try waitUntil("the interruption \(label) leaves the volume mounted") {
                let status = supervisor.status().status.connections[0]
                return status.state == .failed &&
                    status.connection.mounted &&
                    status.interruption?.mountOutcome == .exactPresent
            }
            // Before the test fires the first rung: the attempt must not
            // meet a session that interrupts itself again.
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
            guard let interruption = supervisor.status().status
                .connections[0].interruption else {
                throw TestFailure(
                    description: "the interruption \(label) exposes its event")
            }
            return interruption
        }
        func ejectTheRunningVolume(_ label: String) throws {
            try check(connectionLauncher.ejectSession(for: connection.id),
                      "eject the volume \(label)")
            inspection.set(.absent)
            try waitUntil("the volume \(label) settles ejected") {
                let status = supervisor.status().status.connections[0]
                return status.state == .stopped &&
                    !status.connection.mounted &&
                    status.processIdentifier == nil
            }
        }

        func waitForTheSessionToEnd(_ label: String) throws {
            try waitUntil("the session \(label) has ended") {
                supervisor.status().status.connections[0]
                    .processIdentifier == nil
            }
        }
        // A check that nothing reconnects the volume reads the status
        // first, behind the interface change the watcher queued, which may
        // set a rung. Then it fires every rung and hold taken, and those
        // they set in turn, and reads the status behind them: whatever
        // they would start has then started.
        func runTheTimersOut() -> RotorFSServiceConnectionStatus {
            _ = supervisor.status()
            for _ in 0..<3 {
                guard timers.fireAll() > 0 else { break }
                _ = supervisor.status()
            }
            return supervisor.status().status.connections[0]
        }

        // Attempts that fail: the banner the interruption held goes out
        // with the first, and the ladder goes on to the next rung.
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_FAIL", "true", 1)
        let failing = try interrupt("whose attempts fail")
        try check(
            interruptions.snapshot.isEmpty,
            "the interruption's banner waits for the first automatic attempt")
        try checkDelays(timers, .heldBanner, [30],
                        "the interruption holds its banner for its deadline")
        try fire(timers, .reconnectRung, after: 1,
                 "the failing ladder's first rung")
        try waitUntil("the first automatic attempt fails and posts the banner") {
            (try? launches("reconnect")) == 1 &&
                interruptions.snapshot.count == 1
        }
        try check(
            interruptions.snapshot.first?.eventID == failing.eventID &&
                interruptions.snapshot.first?.resumable == true &&
                interruptions.snapshot.first?.reconnectsAutomatically == true,
            "the held banner is the interruption's own and says RotorFS keeps trying")
        try fire(timers, .reconnectRung, after: 1.5,
                 "the failing ladder's second rung")
        try waitUntil("the ladder starts its second attempt") {
            (try? launches("reconnect")) == 2 &&
                supervisor.status().status.connections[0]
                    .processIdentifier == nil
        }
        let between = supervisor.status().status.connections[0].interruption
        try check(
            between?.eventID == failing.eventID &&
                between?.resumable == true &&
                between?.reconnectsAutomatically == true &&
                interruptions.snapshot.count == 1,
            "a second failed attempt keeps the interruption, still says RotorFS keeps trying, and posts no second banner")
        try checkDelays(timers, .reconnectRung, [1, 1.5, 600],
                        "the ladder's rungs")

        // The third rung is ten minutes away. A link coming up starts the
        // ladder again after the settle wait, and this attempt takes.
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_FAIL")
        try check(automatic.interfaceChanged(),
                  "the ladder started an interface watcher")
        try fire(timers, .reconnectRung, after: 0.1,
                 "the settle wait after the link came up")
        try waitUntil("the interface change brings the volume back") {
            let status = supervisor.status().status.connections[0]
            return status.state == .running &&
                status.connection.mounted && status.interruption == nil
        }
        try check(
            try launches("connection") == 1 &&
                (try launches("reconnect")) == 3 &&
                interruptions.snapshot.count == 1,
            "the attempt resumed the same volume and mounted nothing")
        try ejectTheRunningVolume("resumed after the interface change")

        // An attempt that takes at once: no banner at all.
        _ = try interrupt("that comes back at once")
        try fire(timers, .reconnectRung, after: 1,
                 "the first rung of the ladder that takes at once")
        try waitUntil("the first automatic attempt brings the volume back") {
            let status = supervisor.status().status.connections[0]
            return status.state == .running &&
                status.connection.mounted && status.interruption == nil
        }
        try check(
            interruptions.snapshot.count == 1 &&
                (try launches("connection")) == 2 &&
                (try launches("reconnect")) == 4,
            "a volume that comes back on the first attempt posts no banner")
        try ejectTheRunningVolume("that came back at once")

        // A link that keeps dropping: the resume takes and the volume
        // drops again at once. That second interruption is news, so its
        // banner goes out without waiting; its attempts come as any
        // ladder's do, from the bottom rung.
        let flapping = try interrupt("that drops again")
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL", "true", 1)
        try fire(timers, .reconnectRung, after: 1,
                 "the first rung of the ladder that drops again")
        try waitUntil("the resumed volume drops again and its banner goes out at once") {
            let status = supervisor.status().status.connections[0]
            return status.interruption.map {
                $0.eventID != flapping.eventID
            } == true && interruptions.snapshot.count == 2
        }
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
        guard let dropped = supervisor.status().status.connections[0]
            .interruption else {
            throw TestFailure(
                description: "the second drop exposes its event")
        }
        try check(
            interruptions.snapshot.last?.eventID == dropped.eventID &&
                interruptions.snapshot.last?.reconnectsAutomatically == true &&
                (try launches("reconnect")) == 5,
            "the banner is the second drop's, says RotorFS keeps trying, and the first drop's was never posted")
        try fire(timers, .reconnectRung, after: 1,
                 "the first rung of the second drop's ladder")
        try waitUntil("the second drop's ladder starts its attempt") {
            (try? launches("reconnect")) == 6
        }
        try waitUntil("the second drop's ladder brings the volume back") {
            let status = supervisor.status().status.connections[0]
            return status.state == .running &&
                status.connection.mounted && status.interruption == nil
        }
        try check(
            interruptions.snapshot.count == 2 &&
                (try launches("connection")) == 3 &&
                (try launches("reconnect")) == 6,
            "the flapping volume came back on its own volume with one banner")
        try ejectTheRunningVolume("that dropped again")

        // A refusal that clears on its own: a mount table that could not
        // be read refuses the attempt before any session starts, posts
        // the banner, and leaves the ladder its next rung, on which the
        // table reads again and the attempt takes.
        let unreadable = try interrupt("under an unreadable mount table")
        inspection.set(.unavailable("The mount table could not be read."))
        try fire(timers, .reconnectRung, after: 1,
                 "the first rung under the unreadable table")
        try waitUntil("the attempt under an unreadable table is refused and posts the banner") {
            interruptions.snapshot.count == 3
        }
        try check(
            interruptions.snapshot.last?.eventID == unreadable.eventID &&
                (try launches("reconnect")) == 6,
            "the refused attempt started no session")
        inspection.set(.present("/Volumes/Test"))
        try fire(timers, .reconnectRung, after: 1.5,
                 "the rung after the refusal")
        try waitUntil("the next rung brings the volume back") {
            let status = supervisor.status().status.connections[0]
            return status.state == .running &&
                status.connection.mounted && status.interruption == nil
        }
        try check(
            try launches("connection") == 4 &&
                (try launches("reconnect")) == 7,
            "the ladder outlived a refusal that cleared on its own")
        try ejectTheRunningVolume("resumed after the table read again")

        // A disconnect of the Mac that lands before the stopping session
        // reports its interruption: the session saw its transport go just
        // before the stop, so the event arrives after the disconnect has
        // run. Nothing reconnects that volume on its own, and with nothing
        // to try its banner goes out at once.
        let hold = container.appendingPathComponent("interruption-hold")
        try? FileManager.default.removeItem(at: hold)
        try? FileManager.default.removeItem(
            atPath: hold.path + ".held")
        try standInForTheKeptDirectory()
        inspection.set(.present("/Volumes/Test"))
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL", "true", 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_HOLD", hold.path, 1)
        try check(supervisor.startConnection(id: connection.id).success,
                  "connect the volume whose Mac is disconnected")
        try waitUntil("the session holds its interruption report") {
            FileManager.default.fileExists(atPath: hold.path + ".held")
        }
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_HOLD")
        let disconnected = DispatchSemaphore(value: 0)
        let disconnectReply = RotorFSTestReplyBox()
        DispatchQueue(label: "test.disconnect").async {
            disconnectReply.set(
                supervisor.disconnectPeer(trustID: connection.peerTrustID))
            disconnected.signal()
        }
        try waitUntil("the disconnect asks the session to stop") {
            supervisor.status().status.connections[0].state == .stopping ||
                disconnectReply.value != nil
        }
        if let early = disconnectReply.value {
            throw TestFailure(
                description: "the disconnect returned before the session ended: \(early.success) \(early.message ?? "")")
        }
        try check(
            FileManager.default.createFile(atPath: hold.path, contents: Data()),
            "release the held interruption report")
        try check(
            disconnected.wait(timeout: .now() + testEventGuard) == .success &&
                disconnectReply.value?.success == true,
            "the disconnect returns once the session has ended")
        try waitUntil("the late interruption is recorded and posted") {
            let status = supervisor.status().status.connections[0]
            return status.processIdentifier == nil &&
                status.connection.mounted &&
                status.interruption?.mountOutcome == .exactPresent &&
                interruptions.snapshot.count == 4
        }
        // Past the first two rungs and a link coming up.
        let disconnectedState = supervisor.status().status.connections[0]
        try check(automatic.interfaceChanged(),
                  "report a link coming up after the disconnect")
        let afterDisconnect = runTheTimersOut()
        try check(
            afterDisconnect.state == disconnectedState.state &&
                afterDisconnect.processIdentifier == nil &&
                afterDisconnect.interruption?.eventID ==
                    disconnectedState.interruption?.eventID &&
                (try launches("reconnect")) == 7 &&
                (try launches("connection")) == 5,
            "nothing reconnects a volume whose Mac the person disconnected")
        inspection.set(.absent)
        try check(supervisor.reload().success,
                  "settle the disconnected volume as ejected")
        try waitUntil("the disconnected volume settles ejected") {
            let status = supervisor.status().status.connections[0]
            return !status.connection.mounted &&
                status.processIdentifier == nil
        }

        // With the switch off the banner goes out at once and nothing
        // reconnects on its own: not the ladder's first two rungs, and not
        // a link coming up. The session lingers after its report until the
        // test lets it end, and the ladder's rungs are scheduled only once
        // it has.
        automatic.setEnabled(false)
        let switchOffRelease = container
            .appendingPathComponent("switch-off-release")
        try? FileManager.default.removeItem(at: switchOffRelease)
        // A failed check must not leave the interrupted session waiting on
        // its release.
        defer {
            _ = FileManager.default.createFile(
                atPath: switchOffRelease.path, contents: Data())
        }
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_RELEASE",
            switchOffRelease.path, 1)
        let manual = try interrupt("with the switch off")
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_RELEASE")
        try waitUntil("the banner goes out at once with the switch off") {
            interruptions.snapshot.count == 5
        }
        try check(
            supervisor.status().status.connections[0]
                .processIdentifier != nil,
            "the session interrupted with the switch off waits to end")
        // Each rung reads the switch once as it comes due. Nothing else
        // reads it until the next status: the banner has gone out, so no
        // held one is left to post.
        let readsBeforeRungs = automatic.switchReads
        try check(
            FileManager.default.createFile(
                atPath: switchOffRelease.path, contents: Data()),
            "let the session interrupted with the switch off end")
        try fire(timers, .reconnectRung, after: 1,
                 "the switch-off ladder's first rung")
        try fire(timers, .reconnectRung, after: 1.5,
                 "the switch-off ladder's second rung")
        try waitUntil("the ladder's first two rungs find the switch off") {
            automatic.switchReads >= readsBeforeRungs + 2
        }
        try waitForTheSessionToEnd("interrupted with the switch off")
        let offStatus = supervisor.status().status.connections[0].interruption
        try check(
            interruptions.snapshot.last?.reconnectsAutomatically == false &&
                offStatus?.resumable == true &&
                offStatus?.reconnectsAutomatically == false,
            "with the switch off the banner and the row name the press")
        try check(
            try launches("reconnect") == 7 &&
                offStatus?.eventID == manual.eventID,
            "the ladder's first two rungs reconnect nothing with the switch off")
        // The settle wait and the next 1.5 s rung both read the switch off,
        // which leaves the ladder on its ten-minute rung.
        let readsBeforeChange = automatic.switchReads
        try check(automatic.interfaceChanged(),
                  "the watcher runs with the switch off")
        try fire(timers, .reconnectRung, after: 0.1,
                 "the settle wait with the switch off")
        try fire(timers, .reconnectRung, after: 1.5,
                 "the rung after the settle wait with the switch off")
        try waitUntil("the link's settle wait and the next rung find the switch off") {
            automatic.switchReads >= readsBeforeChange + 2
        }
        try check(
            try launches("reconnect") == 7 &&
                supervisor.status().status.connections[0].interruption?
                    .eventID == manual.eventID,
            "with the switch off nothing reconnects on its own")

        // Turned on again, nothing is due until the ten-minute rung, so the
        // attempt below is the link's. The module refuses it for good: no
        // later attempt runs, the press is refused with the eject, and the
        // row stops offering it.
        guard let refusal = TLCredentialBrokerResumeOutcome
            .identityMismatch.refusalDetail else {
            throw TestFailure(
                description: "a refused resume outcome carries a sentence")
        }
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_REFUSAL", refusal, 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_RESUME_REFUSAL_FINAL", "true", 1)
        automatic.setEnabled(true)
        try check(try launches("reconnect") == 7,
                  "the switch alone starts nothing before the ladder's next rung")
        try check(automatic.interfaceChanged(),
                  "the watcher still runs with the switch back on")
        try fire(timers, .reconnectRung, after: 0.1,
                 "the settle wait with the switch back on")
        try waitUntil("the module refuses the attempt for good") {
            let status = supervisor.status().status.connections[0]
            return (try? launches("reconnect")) == 8 &&
                status.processIdentifier == nil &&
                status.interruption?.resumable == false
        }
        let status = supervisor.status().status.connections[0]
        try check(
            connectionLauncher.exitStatuses.last ==
                RotorFSSessionExitStatus.resumeRefused &&
                status.connection.mounted &&
                status.interruption?.eventID == manual.eventID &&
                status.detail == refusal,
            "a refusal for good keeps the interruption and says why")
        let pressed = supervisor.reconnectConnection(
            id: connection.id, eventID: manual.eventID)
        try check(
            !pressed.success && pressed.message ==
                "RotorFS cannot resume \u{201C}Studio Files\u{201D} on the volume it left mounted. Eject it in Finder, then connect again.",
            "a press after the refusal is refused with the eject")
        try check(automatic.interfaceChanged(),
                  "report a link coming up after the refusal")
        let afterRefusal = runTheTimersOut()
        try check(
            afterRefusal.processIdentifier == nil &&
                afterRefusal.interruption?.eventID == manual.eventID &&
                afterRefusal.interruption?.resumable == false &&
                (try launches("reconnect")) == 8 &&
                (try launches("connection")) == 6,
            "nothing resumes a volume the module refused for good")
        inspection.set(.absent)
        try check(supervisor.reload().success,
                  "settle the refused volume as ejected")
        try waitUntil("the refused volume settles ejected") {
            let status = supervisor.status().status.connections[0]
            return !status.connection.mounted &&
                status.processIdentifier == nil
        }

        // A session that ends without a report leaves the Agent to read
        // the mount table itself. A volume a resume can still reach holds
        // its banner for the first attempt there too, and an attempt that
        // takes leaves no banner at all.
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_REFUSAL")
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_REFUSAL_FINAL")
        let bannersBeforeUnreported = interruptions.snapshot.count
        let resumesBeforeUnreported = try launches("reconnect")
        try standInForTheKeptDirectory()
        inspection.set(.present("/Volumes/Test"))
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_MOUNT_TABLE_UNREADABLE",
            "true", 1)
        try check(supervisor.startConnection(id: connection.id).success,
                  "connect the volume whose session ends without a report")
        try waitUntil("the session ends without a report and leaves the volume mounted") {
            let status = supervisor.status().status.connections[0]
            return status.processIdentifier == nil &&
                status.connection.mounted &&
                status.interruption?.diagnosticReason ==
                    .sessionEndedWithoutReport
        }
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_MOUNT_TABLE_UNREADABLE")
        try check(
            interruptions.snapshot.count == bannersBeforeUnreported,
            "the Agent's own reading holds the banner for the first attempt")
        try fire(timers, .reconnectRung, after: 1,
                 "the first rung after an unreported end")
        try waitUntil("the first attempt brings the unreported volume back") {
            let status = supervisor.status().status.connections[0]
            return status.state == .running &&
                status.connection.mounted && status.interruption == nil
        }
        try check(
            interruptions.snapshot.count == bannersBeforeUnreported &&
                (try launches("reconnect")) == resumesBeforeUnreported + 1,
            "a volume whose session ended without a report comes back with no banner")
        try ejectTheRunningVolume("that came back after an unreported end")
        try write([connection], to: connectionsURL)
        try Data().write(to: logURL)
    }

    /// `upgradeConnection` upgrades a running connection to the route a
    /// resume chooses now, without an eject. The session hands the volume
    /// over and the resume starts the moment it has ended, with
    /// automatic reconnect off as well as on, and no banner goes out:
    /// nothing failed. A volume that keeps its session answers the press
    /// with the refusal and the connection runs on as it was; a press with
    /// no running connection to upgrade, or a session that claims a
    /// handover nobody asked for, is refused.
    private static func verifyConnectionUpgradeMovesTheRunningVolume(
        mockURL: URL, connection: RotorFSConnectionRecord,
        connectionsURL: URL, logURL: URL
    ) throws {
        try write([connection], to: connectionsURL)
        try Data().write(to: logURL)
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_FAIL")
        let refuseHandover = connectionsURL.deletingLastPathComponent()
            .appendingPathComponent("handover-refuse")
        try? FileManager.default.removeItem(at: refuseHandover)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_HANDOVER_REFUSE",
               refuseHandover.path, 1)
        defer {
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_HANDOVER_REFUSE")
            try? FileManager.default.removeItem(at: refuseHandover)
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_QUEUE_PAIRS_TAKEN")
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_SHARDING_POLICY")
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_FAIL")
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_CAUSE")
            unsetenv(
                "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_MOUNT_OUTCOME")
        }
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_SHARDING_POLICY",
               "multi_link", 1)
        let container = connectionsURL.deletingLastPathComponent()
            .appendingPathComponent("broker-container", isDirectory: true)
        let keptDirectory = container
            .appendingPathComponent("b", isDirectory: true)
            .appendingPathComponent("mockbr", isDirectory: true)
        try? FileManager.default.removeItem(at: container)
        try FileManager.default.createDirectory(
            at: keptDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try check(
            FileManager.default.createFile(
                atPath: keptDirectory.appendingPathComponent("s").path,
                contents: Data(), attributes: [.posixPermissions: 0o600]),
            "stand in for the kept broker socket")
        let savedContainer = ProcessInfo.processInfo
            .environment["ROTORFS_GROUP_CONTAINER"]
        setenv("ROTORFS_GROUP_CONTAINER", container.path, 1)
        defer {
            if let savedContainer {
                setenv("ROTORFS_GROUP_CONTAINER", savedContainer, 1)
            } else {
                unsetenv("ROTORFS_GROUP_CONTAINER")
            }
        }
        let interruptions = RotorFSTestInterruptionCollector()
        let inspection = RotorFSTestExactMountInspectionFixture(
            .present("/Volumes/Test"))
        let automatic = RotorFSTestAutomaticReconnectFixture()
        // Off: the handover's resume is the press's, not the switch's.
        automatic.setEnabled(false)
        let connectionLauncher = RotorFSTestHostedConnectionLauncher(
            mockURL: mockURL)
        // The ports that are off for folders, with the core stood in for:
        // how many links are up on them, and how often they were retired.
        let portSuite = "com.dev7a.RotorFS.tests.port-handover." + UUID().uuidString
        defer {
            UserDefaults(suiteName: portSuite)?
                .removePersistentDomain(forName: portSuite)
        }
        let portLinksUp = RotorFSTestCounter()
        let portRetires = RotorFSTestCounter()
        let folderPorts = RotorFSFolderPorts(
            ports: {
                [RotorFSThunderboltPort(
                    receptacle: 1, interfaceName: "en5", isLinked: true)]
            },
            defaults: { UserDefaults(suiteName: portSuite) })
        folderPorts.install(
            core: { _ in },
            retire: { portRetires.add(1) },
            linksUp: { portLinksUp.value })
        let supervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(
                mockURL: mockURL),
            hostedConnectionLauncher: connectionLauncher,
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
            connectionInterruptionPublisher: {
                interruption, _, trust, subject in
                interruptions.append(
                    interruption, trust: trust, subject: subject)
            },
            connectionExactMountInspector: { _ in inspection.current },
            automaticReconnectEnabled: { automatic.isEnabled },
            automaticReconnectSchedule: RotorFSAutomaticReconnectSchedule(
                delays: [600], windowSeconds: 3_600,
                settleSeconds: 0.1, notificationHoldSeconds: 30,
                flapWindowSeconds: 600),
            interfaceChangeWatcherFactory: automatic.factory,
            folderPorts: folderPorts,
            folderPortHandoverSeconds: 6)
        defer { supervisor.shutdown() }
        // The wait of a port that went off for its folders ends when its
        // links are down, or when the test ends it, and never on the clock.
        supervisor.folderPortHandoverTestExpiry = RotorFSAbandonedFlag()
        func turnPort(on: Bool) throws {
            RotorFSPortPreference.setAllowed(
                on, receptacle: 1, in: UserDefaults(suiteName: portSuite))
            try check(supervisor.reload().success,
                      "the App's poll reads the ports again")
        }
        try check(supervisor.activate().success,
                  "activate the upgrade fixture")
        let itemID = connection.id.uuidString.lowercased()
        func launches(_ word: String) throws -> Int {
            try commands(at: logURL).filter { $0 == "\(word)|\(itemID)" }
                .count
        }
        func current() -> RotorFSServiceConnectionStatus {
            supervisor.status().status.connections[0]
        }

        // Nothing running, nothing to upgrade.
        let idle = supervisor.upgradeConnection(id: connection.id)
        try check(
            !idle.success && idle.message.flatMap(
                RotorFSReportCode.matching)?.code == "RFS-428",
            "a press with no running session is refused: \(idle.message ?? "nil")")

        try check(supervisor.startConnection(id: connection.id).success,
                  "connect the volume to upgrade its connection")
        try waitUntil("the volume is connected over the cable") {
            let status = current()
            return status.state == .running && status.connection.mounted &&
                status.connection.runtimeTransport == "rdma"
        }
        try check(
            current().connection.multiLink == true,
            "the status says the volume reads across several links")
        try check(
            current().detail == nil,
            "a volume over the cable carries no note: \(current().detail ?? "nil")")

        // A volume that keeps its session: the press hears why, and the
        // connection runs on, the same session over the same route.
        try check(
            FileManager.default.createFile(
                atPath: refuseHandover.path, contents: Data()),
            "have the volume refuse the handover")
        let refused = supervisor.upgradeConnection(id: connection.id)
        try check(
            !refused.success && refused.message.flatMap(
                RotorFSReportCode.matching)?.code == "RFS-427",
            "a refused handover answers the press: \(refused.message ?? "nil")")
        try check(
            current().state == .running &&
                current().connection.runtimeTransport == "rdma" &&
                current().interruption == nil &&
                (try launches("connection")) == 1 &&
                (try launches("reconnect")) == 0,
            "the refused handover leaves the connection as it was")
        try FileManager.default.removeItem(at: refuseHandover)

        // Handed over: the resume starts as soon as the session ended, and
        // the volume comes back over the route it chose, with no banner.
        // Its Thunderbolt port has no RDMA queue pair to give, so that
        // route is over the network, and the session says why.
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_QUEUE_PAIRS_TAKEN", "true", 1)
        let moved = supervisor.upgradeConnection(id: connection.id)
        try check(moved.success,
                  "the handover answers the press: \(moved.message ?? "nil")")
        try waitUntil("the resume takes the handed-over volume") {
            let status = current()
            return (try? launches("reconnect")) == 1 &&
                status.state == .running && status.interruption == nil &&
                status.connection.mounted &&
                status.connection.runtimeTransport == "authenticated_tcp"
        }
        try check(
            interruptions.snapshot.isEmpty,
            "a handover posts no banner")
        try check(
            current().connection.multiLink == true,
            "the resumed volume keeps the policy it was mounted with")
        // The folder runs, and its status says why it is not on the cable:
        // the catalog's sentence, which the row shows with its code.
        try check(
            current().detail == RotorFSQueuePairsUnavailable.message &&
                current().detail.flatMap(RotorFSReportCode.matching)?.code ==
                    "RFS-434",
            "a volume downgraded for want of a queue pair says why: \(current().detail ?? "nil")")
        // The next resume finds a queue pair: the note goes with the route.
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_QUEUE_PAIRS_TAKEN")
        let again = supervisor.upgradeConnection(id: connection.id)
        try check(again.success,
                  "the second handover answers the press: \(again.message ?? "nil")")
        try waitUntil("the second resume takes the handed-over volume") {
            let status = current()
            return (try? launches("reconnect")) == 2 &&
                status.state == .running && status.interruption == nil &&
                status.connection.mounted
        }
        try check(
            current().detail == nil,
            "the note outlived the session it described: \(current().detail ?? "nil")")

        // A port that goes off under a running folder: the folder is
        // handed over before the port's links are retired, and they are
        // retired as soon as none is up on it.
        try check(portRetires.value == 1, "the starting Agent's retire")
        connectionLauncher.latestHandle?.linkDevices = ["rdma_en5", "rdma_en6"]
        portLinksUp.set(1)
        try turnPort(on: false)
        try waitUntil("the folder on the port that went off is handed over") {
            let status = current()
            return (try? launches("reconnect")) == 3 &&
                status.state == .running && status.interruption == nil
        }
        try check(portRetires.value == 1 && interruptions.snapshot.isEmpty,
                  "a link that is still up on the port is not retired, and nothing is posted")
        portLinksUp.set(0)
        try waitUntil("the port's links retire once none is up") {
            portRetires.value == 2
        }
        // On again: nothing waits, and whatever was retired is forgotten.
        try turnPort(on: true)
        try check(portRetires.value == 3, "a port that comes on retires at once")
        // A folder on other ports is left alone.
        connectionLauncher.latestHandle?.linkDevices = ["rdma_en6"]
        try turnPort(on: false)
        try check(portRetires.value == 4 && (try launches("reconnect")) == 3 &&
                    current().state == .running,
                  "a folder that does not run over the port is not handed over")
        try turnPort(on: true)
        // A folder that keeps its session keeps the links up: they are
        // retired when the wait is over.
        connectionLauncher.latestHandle?.linkDevices = ["rdma_en5"]
        portLinksUp.set(1)
        try check(
            FileManager.default.createFile(
                atPath: refuseHandover.path, contents: Data()),
            "have the volume refuse the port's handover")
        let handoverRefused = DispatchSemaphore(value: 0)
        supervisor.connectionHandoverRefusedTestObserver = {
            handoverRefused.signal()
        }
        try turnPort(on: false)
        try check(portRetires.value == 5, "the links wait for the folder")
        // The wait ends only once the supervisor has applied the folder's
        // refusal, so the checks after it see what the refusal left.
        try check(
            handoverRefused.wait(timeout: .now() + testEventGuard) ==
                .success,
            "the folder's refusal of the port's handover reaches the supervisor within \(testEventGuardSeconds) seconds")
        supervisor.connectionHandoverRefusedTestObserver = nil
        supervisor.folderPortHandoverTestExpiry?.set()
        try waitUntil("the wait for a folder that did not leave ends") {
            portRetires.value == 6
        }
        supervisor.folderPortHandoverTestExpiry = RotorFSAbandonedFlag()
        try check((try launches("reconnect")) == 3 &&
                    current().state == .running,
                  "the folder that refused was not resumed and keeps its session")
        try FileManager.default.removeItem(at: refuseHandover)
        portLinksUp.set(0)
        try turnPort(on: true)
        try waitUntil("the refused handover is answered") {
            supervisor.upgradeConnection(id: connection.id).success
        }
        try waitUntil("the volume is back after the last handover") {
            let status = current()
            return (try? launches("reconnect")) == 4 &&
                status.state == .running && status.interruption == nil
        }

        // A session claiming a handover nobody asked for is not believed.
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_MOUNT_OUTCOME",
            "exact_present", 1)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_CAUSE",
               "handover", 1)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL", "true", 1)
        try check(connectionLauncher.ejectSession(for: connection.id),
                  "eject the volume whose connection was upgraded")
        inspection.set(.absent)
        try waitUntil("the volume whose connection was upgraded settles ejected") {
            let status = current()
            return status.state == .stopped && !status.connection.mounted &&
                status.processIdentifier == nil
        }
        inspection.set(.present("/Volumes/Test"))
        try check(supervisor.startConnection(id: connection.id).success,
                  "connect a session that claims a handover")
        try waitUntil("the session that claims an unasked handover ends") {
            (try? launches("connection")) == 2 &&
                current().processIdentifier == nil
        }
        try check(
            current().interruption?.cause != .handover &&
                (try launches("reconnect")) == 4,
            "an unasked handover is not believed and starts no resume")
    }

    /// A lost link's interruption — one of a multi-link session's
    /// Thunderbolt links went down while another stayed up, and the volume
    /// holds what apps ask of it — is resumed the moment the session has
    /// ended, with "Reconnect folders automatically" off as well as on and
    /// a ladder whose first rung is ten minutes away, and posts no banner.
    /// The status then carries the lane count the resumed session reads
    /// over, which is what a later upgrade of the connection to more links
    /// reads.
    private static func verifyLostLinkResumesAtOnce(
        mockURL: URL, connection: RotorFSConnectionRecord,
        connectionsURL: URL, logURL: URL
    ) throws {
        try write([connection], to: connectionsURL)
        try Data().write(to: logURL)
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_FAIL")
        let hold = connectionsURL.deletingLastPathComponent()
            .appendingPathComponent("lost-link-hold")
        let held = URL(fileURLWithPath: hold.path + ".held")
        try? FileManager.default.removeItem(at: hold)
        try? FileManager.default.removeItem(at: held)
        defer {
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_HOLD")
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_CAUSE")
            unsetenv(
                "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_MOUNT_OUTCOME")
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_SHARDING_POLICY")
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_READ_LANES")
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_TRANSPORT")
            try? FileManager.default.removeItem(at: hold)
            try? FileManager.default.removeItem(at: held)
        }
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_SHARDING_POLICY",
               "multi_link", 1)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_READ_LANES", "2", 1)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL", "true", 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_MOUNT_OUTCOME",
            "exact_present", 1)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_CAUSE",
               "lane_lost", 1)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_HOLD",
               hold.path, 1)
        let container = connectionsURL.deletingLastPathComponent()
            .appendingPathComponent("broker-container", isDirectory: true)
        let keptDirectory = container
            .appendingPathComponent("b", isDirectory: true)
            .appendingPathComponent("mockbr", isDirectory: true)
        try? FileManager.default.removeItem(at: container)
        try FileManager.default.createDirectory(
            at: keptDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try check(
            FileManager.default.createFile(
                atPath: keptDirectory.appendingPathComponent("s").path,
                contents: Data(), attributes: [.posixPermissions: 0o600]),
            "stand in for the kept broker socket")
        let savedContainer = ProcessInfo.processInfo
            .environment["ROTORFS_GROUP_CONTAINER"]
        setenv("ROTORFS_GROUP_CONTAINER", container.path, 1)
        defer {
            if let savedContainer {
                setenv("ROTORFS_GROUP_CONTAINER", savedContainer, 1)
            } else {
                unsetenv("ROTORFS_GROUP_CONTAINER")
            }
        }
        let interruptions = RotorFSTestInterruptionCollector()
        let inspection = RotorFSTestExactMountInspectionFixture(
            .present("/Volumes/Test"))
        let automatic = RotorFSTestAutomaticReconnectFixture()
        // Off: a link is still up to carry the folder, so the resume is
        // not the switch's to start.
        automatic.setEnabled(false)
        let supervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(
                mockURL: mockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(
                mockURL: mockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
            connectionInterruptionPublisher: {
                interruption, _, trust, subject in
                interruptions.append(
                    interruption, trust: trust, subject: subject)
            },
            connectionExactMountInspector: { _ in inspection.current },
            automaticReconnectEnabled: { automatic.isEnabled },
            automaticReconnectSchedule: RotorFSAutomaticReconnectSchedule(
                delays: [600], windowSeconds: 3_600,
                settleSeconds: 0.1, notificationHoldSeconds: 30,
                flapWindowSeconds: 600),
            interfaceChangeWatcherFactory: automatic.factory)
        defer { supervisor.shutdown() }
        try check(supervisor.activate().success,
                  "activate the lost-link fixture")
        let itemID = connection.id.uuidString.lowercased()
        func launches(_ word: String) throws -> Int {
            try commands(at: logURL).filter { $0 == "\(word)|\(itemID)" }
                .count
        }
        func current() -> RotorFSServiceConnectionStatus {
            supervisor.status().status.connections[0]
        }
        try check(supervisor.startConnection(id: connection.id).success,
                  "connect the multi-link volume")
        try waitUntil("the session is about to report its lost link") {
            FileManager.default.fileExists(atPath: held.path)
        }
        try check(
            current().connection.readLanes == 2,
            "the status says the volume reads over two links")
        // The resume that takes the volume runs on one link and stays up.
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_HOLD")
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_READ_LANES", "1", 1)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_TRANSPORT", "rdma", 1)
        try check(
            FileManager.default.createFile(atPath: hold.path, contents: Data()),
            "let the session report its lost link")
        try waitUntil("the resume takes the volume over the link still up") {
            let status = current()
            return (try? launches("reconnect")) == 1 &&
                status.state == .running && status.interruption == nil &&
                status.connection.mounted &&
                status.connection.runtimeTransport == "rdma"
        }
        try check(
            interruptions.snapshot.isEmpty,
            "a lost link with a link still up posts no banner")
        try check(
            current().connection.readLanes == 1,
            "the status carries the lane count the resumed session reads over")
        try check(
            current().movingToFasterLink == false,
            "the folder is not upgrading its connection to a faster link")
    }

    /// With "Upgrade connections automatically" on, an interface change
    /// makes the Agent look for a faster route once the interfaces are
    /// quiet, and upgrade the connection of each running folder it finds
    /// one for with the handover a press starts: more standalone links than
    /// a multi-link folder reads across, the cable for a folder over the
    /// network, and Ethernet for one over Wi-Fi, which a browse proves. The
    /// status says the folder is upgrading its connection while the volume
    /// hands over, and no banner goes out. A folder's connection is
    /// upgraded on its own once per interface change, an upgrade that
    /// landed where it began is not started again on the same evidence
    /// until the folder's route goes away and it comes back, a scan or
    /// browse that finds nothing faster upgrades nothing, and with the
    /// switch off the Agent neither scans nor upgrades.
    private static func verifyAutomaticFasterLinkMovesTheRunningVolume(
        mockURL: URL, connection: RotorFSConnectionRecord,
        connectionsURL: URL, logURL: URL,
        peer: RotorFSTrustedPeer, peersURL: URL
    ) throws {
        try write([connection], to: connectionsURL)
        let savedPeers = try Data(contentsOf: peersURL)
        defer { try? savedPeers.write(to: peersURL, options: .atomic) }
        try write([peer], to: peersURL)
        try Data().write(to: logURL)
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_RESUME_FAIL")
        let handoverHold = connectionsURL.deletingLastPathComponent()
            .appendingPathComponent("handover-hold")
        let handoverHeld = URL(fileURLWithPath: handoverHold.path + ".held")
        try? FileManager.default.removeItem(at: handoverHold)
        try? FileManager.default.removeItem(at: handoverHeld)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_HANDOVER_HOLD",
               handoverHold.path, 1)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_SHARDING_POLICY",
               "multi_link", 1)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_READ_LANES", "1", 1)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_ROUTE_CLASS", "wifi", 1)
        defer {
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_HANDOVER_HOLD")
            try? FileManager.default.removeItem(at: handoverHold)
            try? FileManager.default.removeItem(at: handoverHeld)
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_SHARDING_POLICY")
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_READ_LANES")
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_ROUTE_CLASS")
        }
        let container = connectionsURL.deletingLastPathComponent()
            .appendingPathComponent("broker-container", isDirectory: true)
        let keptDirectory = container
            .appendingPathComponent("b", isDirectory: true)
            .appendingPathComponent("mockbr", isDirectory: true)
        try? FileManager.default.removeItem(at: container)
        try FileManager.default.createDirectory(
            at: keptDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try check(
            FileManager.default.createFile(
                atPath: keptDirectory.appendingPathComponent("s").path,
                contents: Data(), attributes: [.posixPermissions: 0o600]),
            "stand in for the kept broker socket")
        let savedContainer = ProcessInfo.processInfo
            .environment["ROTORFS_GROUP_CONTAINER"]
        setenv("ROTORFS_GROUP_CONTAINER", container.path, 1)
        defer {
            if let savedContainer {
                setenv("ROTORFS_GROUP_CONTAINER", savedContainer, 1)
            } else {
                unsetenv("ROTORFS_GROUP_CONTAINER")
            }
        }
        let interruptions = RotorFSTestInterruptionCollector()
        let inspection = RotorFSTestExactMountInspectionFixture(
            .present("/Volumes/Test"))
        let automatic = RotorFSTestAutomaticReconnectFixture()
        // Off: an upgrade's resume is the upgrade's own, not the ladder's.
        automatic.setEnabled(false)
        let portSuite = "com.dev7a.RotorFS.tests.port-notice." + UUID().uuidString
        defer {
            UserDefaults(suiteName: portSuite)?
                .removePersistentDomain(forName: portSuite)
        }
        let links = RotorFSTestFasterLinkFixture(
            trust: peer, peersURL: peersURL)
        let connectionLauncher = RotorFSTestHostedConnectionLauncher(
            mockURL: mockURL)
        let supervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(
                mockURL: mockURL),
            hostedConnectionLauncher: connectionLauncher,
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
            peerCatalogProvider: links,
            connectionInterruptionPublisher: {
                interruption, _, trust, subject in
                interruptions.append(
                    interruption, trust: trust, subject: subject)
            },
            connectionExactMountInspector: { _ in inspection.current },
            automaticReconnectEnabled: { automatic.isEnabled },
            automaticReconnectSchedule: RotorFSAutomaticReconnectSchedule(
                delays: [600], windowSeconds: 3_600,
                settleSeconds: 0.1, notificationHoldSeconds: 30,
                flapWindowSeconds: 600),
            interfaceChangeWatcherFactory: automatic.factory,
            automaticFasterLinkEnabled: { links.isEnabled },
            automaticFasterLinkSchedule: RotorFSAutomaticFasterLinkSchedule(
                lookDelays: [0.05, 0.6]),
            folderPorts: RotorFSFolderPorts(
                ports: {
                    [RotorFSThunderboltPort(
                        receptacle: 1, interfaceName: "en5", isLinked: true)]
                },
                defaults: { UserDefaults(suiteName: portSuite) }))
        defer { supervisor.shutdown() }
        try check(supervisor.activate().success,
                  "activate the faster-link fixture")
        let itemID = connection.id.uuidString.lowercased()
        func moves() throws -> Int {
            try commands(at: logURL).filter { $0 == "reconnect|\(itemID)" }
                .count
        }
        func current() -> RotorFSServiceConnectionStatus {
            supervisor.status().status.connections[0]
        }
        func settled(_ moved: Int, transport: String) -> Bool {
            let status = current()
            return (try? moves()) == moved && status.state == .running &&
                status.interruption == nil && status.connection.mounted &&
                !status.movingToFasterLink &&
                status.connection.runtimeTransport == transport
        }
        // Changes an interface and waits until the change and the looks it
        // schedules have read the switch `reads` times between them: the
        // change reads it once, a look reads it before it scans, and the
        // upgrade that follows the scan reads it again. An upgrade a look
        // started has asked for its handover by the time its read is
        // counted and the status after it is taken, so a look that wrongly
        // started an upgrade shows as upgrading.
        func changeInterface(_ label: String, reads: Int) throws {
            let before = links.switchReads
            try check(automatic.interfaceChanged(),
                      "the running folder started the interface watcher")
            try waitUntil(label) { links.switchReads >= before + reads }
            _ = supervisor.status()
        }

        try check(supervisor.startConnection(id: connection.id).success,
                  "connect the volume to upgrade its connection")
        try waitUntil("the volume is connected over one cable") {
            let status = current()
            return status.state == .running && status.connection.mounted &&
                status.connection.runtimeTransport == "rdma" &&
                status.connection.readLanes == 1
        }

        // The cable reaches the Mac over the one link the folder reads
        // across: nothing is faster, so both looks scan and upgrade nothing.
        // While they are still to come the status says the folder is about
        // to be looked at, and once they are done it stops saying so.
        links.setStandaloneLinks(1)
        links.holdScans(true)
        let readsBeforeLooks = links.switchReads
        try check(automatic.interfaceChanged(),
                  "the running folder started the interface watcher")
        try waitUntil("the first look scans") { links.scanCount == 1 }
        try check(
            current().awaitsFasterLinkLook && !current().movingToFasterLink,
            "while the change's looks are still to come, the status says the folder is about to be looked at")
        links.holdScans(false)
        try waitUntil("the looks find no faster link") {
            links.switchReads >= readsBeforeLooks + 5
        }
        try check(
            links.scanCount == 2 && (try moves()) == 0 &&
                !current().movingToFasterLink &&
                !current().awaitsFasterLinkLook &&
                current().connection.runtimeTransport == "rdma",
            "a scan with no more links upgrades nothing, and the status stops saying a look is coming")

        // A second cable: the folder's connection is upgraded to more links
        // with no press, and the status says so while the volume hands over.
        links.setStandaloneLinks(2)
        try check(automatic.interfaceChanged(),
                  "report the second cable")
        try waitUntil("the upgrade asks the volume to hand over") {
            FileManager.default.fileExists(atPath: handoverHeld.path)
        }
        try check(
            current().movingToFasterLink && current().state == .running,
            "the status says the folder is upgrading its connection while the volume hands over")
        try check(
            FileManager.default.createFile(
                atPath: handoverHold.path, contents: Data()),
            "let the volume hand over")
        try waitUntil("the folder's connection is upgraded to the new links") {
            settled(1, transport: "authenticated_tcp")
        }
        // The look after the upgrade belongs to the same change: the
        // folder's connection is not upgraded again on its own until
        // another one.
        try waitUntil("the second look of the change runs") {
            links.scanCount >= 3 && links.switchReads >= 9
        }
        try check((try moves()) == 1 && !current().movingToFasterLink,
                  "a folder's connection is upgraded once per interface change")

        // Now over Wi-Fi with the cable there: the cable wins, and needs
        // no browse.
        try changeInterface("the looks find the cable", reads: 4)
        try waitUntil("the folder's connection is upgraded to the cable") {
            settled(2, transport: "authenticated_tcp")
        }
        try check(links.browseCount == 0,
                  "a Mac the scan has on the cable is not browsed")

        // No cable, and the browse authenticates Ethernet: the connection
        // of the folder over Wi-Fi is upgraded.
        links.setStandaloneLinks(nil)
        links.setBrowsedLink(.ethernet)
        try changeInterface("the looks find Ethernet", reads: 4)
        try waitUntil("the folder's connection is upgraded to Ethernet") {
            settled(3, transport: "authenticated_tcp")
        }
        try check(links.browseCount >= 1,
                  "the folder over Wi-Fi had its Mac browsed")

        // The upgrade landed on Wi-Fi again: on the same evidence from the
        // same route, the next change does not start it again.
        try changeInterface("the looks find Ethernet again", reads: 5)
        try check((try moves()) == 3 && !current().movingToFasterLink,
                  "an upgrade that landed where it began is not repeated")

        // A browse that answers over Wi-Fi proves nothing faster.
        links.setBrowsedLink(.wifi)
        try changeInterface("the looks find only Wi-Fi", reads: 5)
        try check((try moves()) == 3 && !current().movingToFasterLink,
                  "a browse over Wi-Fi upgrades nothing")

        // With the switch off a look neither scans nor upgrades.
        links.setEnabled(false)
        links.setStandaloneLinks(2)
        let scans = links.scanCount
        try changeInterface("the looks read the switch off", reads: 3)
        try check(
            links.scanCount == scans && (try moves()) == 3 &&
                !current().movingToFasterLink &&
                !current().awaitsFasterLinkLook,
            "with the switch off the Agent neither scans nor upgrades")
        try check(interruptions.snapshot.isEmpty,
                  "a connection upgrade posts no banner")

        // The route goes away and the folder comes back over Wi-Fi: the
        // upgrade that landed where it began says nothing about the route
        // now, so the next change starts it again. A press upgrades the
        // folder's connection, and the session it lands on drops at once,
        // as one whose cable went away does.
        links.setEnabled(true)
        links.setStandaloneLinks(nil)
        links.setBrowsedLink(.ethernet)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL", "true", 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_MOUNT_OUTCOME",
            "exact_present", 1)
        defer {
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
            unsetenv(
                "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_MOUNT_OUTCOME")
        }
        try check(supervisor.upgradeConnection(id: connection.id).success,
                  "a press upgrades the folder's connection")
        try waitUntil("the route the folder landed on goes away") {
            let status = current()
            return status.state == .failed && status.connection.mounted &&
                status.processIdentifier == nil &&
                status.interruption?.cause == .serverEnded &&
                status.interruption?.mountOutcome == .exactPresent &&
                status.interruption?.resumable == true
        }
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
        guard let drop = current().interruption else {
            throw TestFailure(
                description: "the dropped folder exposes its interruption")
        }
        let dropped = try moves()
        try check(
            supervisor.reconnectConnection(
                id: connection.id, eventID: drop.eventID).success,
            "reconnect the folder")
        try waitUntil("the folder is back over Wi-Fi") {
            settled(dropped + 1, transport: "authenticated_tcp")
        }
        try changeInterface("the looks find Ethernet after the drop", reads: 4)
        try waitUntil("the folder's connection is upgraded to Ethernet again") {
            settled(dropped + 2, transport: "authenticated_tcp")
        }

        // A session that ends without a report says the same: the Agent
        // records the interruption from the mount table.
        try check(connectionLauncher.killSession(for: connection.id),
                  "end the session without a report")
        try waitUntil("the folder whose session ended is interrupted") {
            let status = current()
            return status.state == .failed && status.connection.mounted &&
                status.processIdentifier == nil &&
                status.interruption?.mountOutcome == .exactPresent &&
                status.interruption?.resumable == true
        }
        guard let ended = current().interruption else {
            throw TestFailure(
                description: "the folder whose session ended exposes its interruption")
        }
        let killed = try moves()
        try check(
            supervisor.reconnectConnection(
                id: connection.id, eventID: ended.eventID).success,
            "reconnect the folder whose session ended")
        try waitUntil("the folder whose session ended is back over Wi-Fi") {
            settled(killed + 1, transport: "authenticated_tcp")
        }
        try changeInterface(
            "the looks find Ethernet after the session ended", reads: 4)
        try waitUntil("the connection of the folder whose session ended is upgraded to Ethernet") {
            settled(killed + 2, transport: "authenticated_tcp")
        }

        // A link that changes while an upgrade is on its way: the folder
        // lands where that change leaves it, back on Wi-Fi here, so the
        // next change starts the same upgrade again. The cable's first
        // look is held in its scan until its second has looked, so the
        // first starts the upgrade and the second finds it on its way.
        links.setStandaloneLinks(2)
        try? FileManager.default.removeItem(at: handoverHold)
        try? FileManager.default.removeItem(at: handoverHeld)
        let raced = try moves()
        links.holdScans(true)
        let readsBeforeCable = links.switchReads
        let scansBeforeCable = links.scanCount
        try check(automatic.interfaceChanged(), "report the cable")
        try waitUntil("both looks of the cable's change have looked") {
            links.scanCount == scansBeforeCable + 1 &&
                links.switchReads >= readsBeforeCable + 3
        }
        links.holdScans(false)
        try waitUntil("the upgrade to the cable asks the volume to hand over") {
            FileManager.default.fileExists(atPath: handoverHeld.path) &&
                links.switchReads >= readsBeforeCable + 5
        }
        // Both looks of a change made while the volume still hands over
        // find the folder upgrading: they neither scan nor upgrade, and
        // the change forgets the upgrade it interrupted.
        let scansDuringUpgrade = links.scanCount
        try changeInterface(
            "a link changes while the folder's connection is being upgraded",
            reads: 3)
        try check(
            links.scanCount == scansDuringUpgrade &&
                (try moves()) == raced && current().movingToFasterLink &&
                !current().awaitsFasterLinkLook,
            "a look while the upgrade is on its way starts nothing")
        try check(
            FileManager.default.createFile(
                atPath: handoverHold.path, contents: Data()),
            "let the volume hand over")
        // Both looks of that change are done, so nothing starts after the
        // landing and the count of reconnects holds still.
        try waitUntil("the upgrade lands back on Wi-Fi") {
            settled(raced + 1, transport: "authenticated_tcp")
        }
        try check(!current().awaitsFasterLinkLook,
                  "no look of the change made during the upgrade is left to come")
        try changeInterface("the looks find the cable after the upgrade", reads: 4)
        try waitUntil("the folder's connection is upgraded to the cable again") {
            settled(raced + 2, transport: "authenticated_tcp")
        }

        // The other Mac says one of its Thunderbolt ports went off: its
        // links there are about to be retired, so this Mac's folders from
        // it that run over the cable are handed over first. The looks the
        // change starts are switched off, so each move counted is this.
        links.setEnabled(false)
        func listed(_ receptacle: Int, off: Bool) -> RotorFSPeerPort {
            RotorFSPeerPort(
                receptacle: receptacle, face: nil, slot: nil,
                linkLayerAddress: nil, isOff: off)
        }
        func landed(_ moved: Int) -> Bool {
            let status = current()
            return (try? moves()) == moved && status.state == .running &&
                status.interruption == nil && !status.movingToFasterLink
        }
        connectionLauncher.latestHandle?.linkDevices = ["rdma_en6"]
        // The first list says what is off there, and moves nothing.
        RotorFSPeerPortLayouts.shared.record(fingerprint: peer.fingerprint, ports: nil)
        RotorFSPeerPortLayouts.shared.record(
            fingerprint: peer.fingerprint,
            ports: [listed(1, off: false), listed(2, off: true)])
        _ = supervisor.status()
        try check(landed(raced + 2), "a Mac's first list hands nothing over")
        RotorFSPeerPortLayouts.shared.record(
            fingerprint: peer.fingerprint.uppercased(),
            ports: [listed(1, off: true), listed(2, off: true)])
        try waitUntil("the folder is handed over when the other Mac's port goes off") {
            landed(raced + 3)
        }
        // A port that came on there, and a port that went off under a
        // folder that runs over the network, hand nothing over.
        connectionLauncher.latestHandle?.linkDevices = ["rdma_en6"]
        RotorFSPeerPortLayouts.shared.record(
            fingerprint: peer.fingerprint,
            ports: [listed(1, off: false), listed(2, off: true)])
        _ = supervisor.status()
        connectionLauncher.latestHandle?.linkDevices = []
        RotorFSPeerPortLayouts.shared.record(
            fingerprint: peer.fingerprint,
            ports: [listed(1, off: true), listed(2, off: true)])
        _ = supervisor.status()
        try check(landed(raced + 3),
                  "only a port that went off under a folder on the cable hands it over")
        // A port of this Mac that changes is told to each Mac it is paired
        // with, by asking for that Mac's catalog.
        let asked = links.browseCount
        RotorFSPortPreference.setAllowed(
            false, receptacle: 1, in: UserDefaults(suiteName: portSuite))
        try check(supervisor.reload().success, "the App's poll reads the ports")
        try waitUntil("the paired Mac is asked for its catalog when a port goes off") {
            links.browseCount >= asked + 1
        }
        RotorFSPortPreference.setAllowed(
            true, receptacle: 1, in: UserDefaults(suiteName: portSuite))
        try check(supervisor.reload().success, "the App's poll reads the ports again")
        try waitUntil("the paired Mac is asked again when the port comes on") {
            links.browseCount >= asked + 2
        }
        try check(landed(raced + 3), "telling the other Mac moves no folder")
    }

    /// Past its window a ladder starts an attempt only when a link comes
    /// up, which RotorFS cannot promise, so the row and the held banner
    /// name the press again; a link that does come up starts the ladder
    /// over. A window of no length closes the ladder at its first rung.
    private static func verifyAutomaticReconnectNamesThePressPastItsWindow(
        mockURL: URL, connection: RotorFSConnectionRecord,
        connectionsURL: URL, logURL: URL
    ) throws {
        try write([connection], to: connectionsURL)
        try Data().write(to: logURL)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_MOUNT_OUTCOME",
            "exact_present", 1)
        defer {
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
            unsetenv(
                "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_MOUNT_OUTCOME")
        }
        let container = connectionsURL.deletingLastPathComponent()
            .appendingPathComponent("broker-container", isDirectory: true)
        let keptDirectory = container
            .appendingPathComponent("b", isDirectory: true)
            .appendingPathComponent("mockbr", isDirectory: true)
        try? FileManager.default.removeItem(at: container)
        try FileManager.default.createDirectory(
            at: keptDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try check(
            FileManager.default.createFile(
                atPath: keptDirectory.appendingPathComponent("s").path,
                contents: Data(), attributes: [.posixPermissions: 0o600]),
            "stand in for the kept broker socket")
        let savedContainer = ProcessInfo.processInfo
            .environment["ROTORFS_GROUP_CONTAINER"]
        setenv("ROTORFS_GROUP_CONTAINER", container.path, 1)
        defer {
            if let savedContainer {
                setenv("ROTORFS_GROUP_CONTAINER", savedContainer, 1)
            } else {
                unsetenv("ROTORFS_GROUP_CONTAINER")
            }
        }
        let interruptions = RotorFSTestInterruptionCollector()
        let inspection = RotorFSTestExactMountInspectionFixture(
            .present("/Volumes/Test"))
        let automatic = RotorFSTestAutomaticReconnectFixture()
        let connectionLauncher = RotorFSTestHostedConnectionLauncher(
            mockURL: mockURL)
        let supervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(
                mockURL: mockURL),
            hostedConnectionLauncher: connectionLauncher,
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
            connectionInterruptionPublisher: {
                interruption, _, trust, subject in
                interruptions.append(
                    interruption, trust: trust, subject: subject)
            },
            connectionExactMountInspector: { _ in inspection.current },
            automaticReconnectEnabled: { automatic.isEnabled },
            automaticReconnectSchedule: RotorFSAutomaticReconnectSchedule(
                delays: [1], windowSeconds: 0, settleSeconds: 0.1,
                notificationHoldSeconds: 3, flapWindowSeconds: 600),
            interfaceChangeWatcherFactory: automatic.factory)
        defer { supervisor.shutdown() }
        // The test fires the banner's hold and the settle wait itself.
        let timers = RotorFSTestSupervisorTimers { _, itemID in
            itemID == connection.id
        }
        supervisor.timerTestScheduler = timers.scheduler
        try check(supervisor.activate().success,
                  "activate the closed-window fixture")
        let itemID = connection.id.uuidString.lowercased()
        func launches(_ word: String) throws -> Int {
            try commands(at: logURL).filter { $0 == "\(word)|\(itemID)" }
                .count
        }

        setenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL", "true", 1)
        try check(supervisor.startConnection(id: connection.id).success,
                  "connect the closed-window volume")
        try waitUntil("the closed-window interruption can be resumed") {
            let status = supervisor.status().status.connections[0]
            return status.state == .failed && status.connection.mounted &&
                status.processIdentifier == nil &&
                status.interruption?.resumable == true
        }
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
        // The session has ended, so the ladder has met its closed window,
        // and the banner is still held for its deadline.
        try checkDelays(timers, .heldBanner, [3],
                        "the closed-window interruption holds its banner")
        try check(
            interruptions.snapshot.isEmpty &&
                supervisor.status().status.connections[0].interruption?
                    .reconnectsAutomatically == false &&
                timers.delays(.reconnectRung).isEmpty,
            "past the window the row names the press while the banner waits, and no rung is set")
        try fire(timers, .heldBanner, after: 3,
                 "the held banner's deadline")
        try waitUntil("the held banner goes out at its deadline") {
            interruptions.snapshot.count == 1
        }
        try check(
            interruptions.snapshot.first?.reconnectsAutomatically == false &&
                (try launches("reconnect")) == 0,
            "past the window the banner names the press, and nothing was tried")
        try check(automatic.interfaceChanged(),
                  "the closed ladder still watches the interfaces")
        try fire(timers, .reconnectRung, after: 0.1,
                 "the settle wait after the link came up")
        try waitUntil("a link coming up brings the volume back") {
            let status = supervisor.status().status.connections[0]
            return status.state == .running &&
                status.connection.mounted && status.interruption == nil
        }
        try check(
            try launches("reconnect") == 1 &&
                (try launches("connection")) == 1 &&
                interruptions.snapshot.count == 1,
            "the link's attempt resumed the same volume")
        try check(connectionLauncher.ejectSession(for: connection.id),
                  "eject the closed-window volume")
        inspection.set(.absent)
        try waitUntil("the closed-window volume settles ejected") {
            let status = supervisor.status().status.connections[0]
            return status.state == .stopped &&
                !status.connection.mounted &&
                status.processIdentifier == nil
        }
        try write([connection], to: connectionsURL)
        try Data().write(to: logURL)
    }

    /// An interruption published while the trust is gone names the trust
    /// as the way back and no press at all: the Agent refuses Connect and
    /// Reconnect alike on a revoked epoch, and the row reads the same
    /// sentence. The trust is not part of the event — the Agent reads it
    /// where the event lands and hands it to the banner beside the
    /// access — so this proves the plumbing and the sentence together,
    /// on both roads an Agent learns of a volume from the mount table: the
    /// one notice a restart gives every volume it found still mounted, and
    /// the per-folder notice a later reload gives a volume it finds.
    private static func verifyInterruptionBannerNamesTheRemovedTrust(
        mockURL: URL, connection: RotorFSConnectionRecord,
        connectionsURL: URL, peer: RotorFSTrustedPeer, peersURL: URL
    ) throws {
        let savedPeers = try Data(contentsOf: peersURL)
        defer {
            try? savedPeers.write(to: peersURL, options: .atomic)
            try? write([connection], to: connectionsURL)
        }
        let mountedConnection = connection.withLiveState(
            mounted: true, trustState: "verified",
            runtimeTransport: "rdma", routeClass: nil)
        func peerInState(
            _ state: RotorFSTrustedPeerState
        ) -> RotorFSTrustedPeer {
            RotorFSTrustedPeer(
                id: peer.id, displayName: peer.displayName,
                fingerprint: peer.fingerprint, state: state,
                createdAt: peer.createdAt, activatedAt: peer.activatedAt,
                revokedAt: state == .active ? nil : Date(),
                remoteRevocationAcknowledgedAt: nil,
                routeHints: peer.routeHints,
                hardwareModel: peer.hardwareModel, catalog: peer.catalog)
        }
        let expectedSubject = RotorFSConnectionInterruptionSubject(
            folderName: connection.cachedShareName,
            macName: connection.cachedPeerName,
            macTrustID: connection.peerTrustID)
        func makeSupervisor(
            _ interruptions: RotorFSTestInterruptionCollector,
            _ restarts: RotorFSTestRestartCollector
        ) -> RotorFSShareSupervisor {
            RotorFSShareSupervisor(
                hostedShareLauncher: RotorFSTestHostedShareLauncher(
                    mockURL: mockURL),
                hostedConnectionLauncher:
                    RotorFSTestHostedConnectionLauncher(mockURL: mockURL),
                hostedPeerControlLauncher:
                    RotorFSTestHostedPeerControlLauncher(),
                inventoryProvider: RotorFSTestInventoryProvider(),
                connectionInterruptionPublisher: {
                    interruption, _, trust, subject in
                    interruptions.append(
                        interruption, trust: trust, subject: subject)
                },
                connectionRestartPublisher: { restarts.append($0) },
                connectionExactMountInspector: testExactMountIsPresent)
        }
        for (state, expectedTrust, expectedRestartBody, expectedBody, label) in [
            (
                RotorFSTrustedPeerState.revoking,
                RotorFSConnectionInterruptionTrust.removed(
                    peerName: "Studio"),
                "RotorFS restarted and the volume is still mounted. Eject it in Finder; pairing with Studio again makes its folders available. Some in-progress changes might not have been saved.",
                "The connection ended and the volume is still mounted. Eject it in Finder; pairing with Studio again makes its folders available. Some in-progress changes might not have been saved.",
                "a trust on its way out"
            ),
            (
                RotorFSTrustedPeerState.revoked,
                RotorFSConnectionInterruptionTrust.removed(
                    peerName: "Studio"),
                "RotorFS restarted and the volume is still mounted. Eject it in Finder; pairing with Studio again makes its folders available. Some in-progress changes might not have been saved.",
                "The connection ended and the volume is still mounted. Eject it in Finder; pairing with Studio again makes its folders available. Some in-progress changes might not have been saved.",
                "a revoked trust"
            ),
            (
                RotorFSTrustedPeerState.active,
                RotorFSConnectionInterruptionTrust.standing,
                "RotorFS restarted and the volume is still mounted. Eject it in Finder, then connect again. Some in-progress changes might not have been saved.",
                "The connection ended and the volume is still mounted. Eject it in Finder, then connect again. Some in-progress changes might not have been saved.",
                "the trust the folder was reached through"
            ),
        ] {
            try write([peerInState(state)], to: peersURL)

            // The restart: the first inventory this Agent reads finds the
            // volume, and its one notice is the restart's. The trust it
            // names is the one the inventory holds, read for the restart
            // exactly as for any other banner.
            do {
                try write([mountedConnection], to: connectionsURL)
                let restartInterruptions = RotorFSTestInterruptionCollector()
                let restarts = RotorFSTestRestartCollector()
                let restartSupervisor = makeSupervisor(
                    restartInterruptions, restarts)
                defer { restartSupervisor.shutdown() }
                try check(
                    restartSupervisor.activate().success,
                    "activate the restart banner fixture for \(label)")
                let batches = restarts.snapshot
                guard batches.count == 1, batches[0].count == 1 else {
                    throw TestFailure(
                        description: "\(label) restart publishes one batch of one volume")
                }
                let adoption = batches[0][0]
                try check(
                    restartInterruptions.snapshot.isEmpty &&
                        adoption.interruption.cause == .agentRestarted &&
                        adoption.interruption.diagnosticReason ==
                            .mountAdoptedAtAgentStart &&
                        adoption.interruption.mountOutcome == .exactPresent &&
                        !adoption.interruption.resumable &&
                        adoption.subject == expectedSubject,
                    "the restart under \(label) adopts the volume into its one batch")
                // The trust is the peer inventory's, so it has to have
                // been read by the time the first inventory's adoptions
                // are handed over, exactly as for any later banner.
                try check(
                    adoption.trust == expectedTrust &&
                        RotorFSTrustNotificationPublisher.restartDescriptor(
                            for: batches[0])?.body == expectedRestartBody,
                    "the restart notice for \(label) names the trust the inventory holds")
            }

            // A later reload: this Agent has read its first inventory, so
            // a volume it finds now is a session that ended without
            // reporting, and it has a notice of its own.
            try write([RotorFSConnectionRecord](), to: connectionsURL)
            let interruptions = RotorFSTestInterruptionCollector()
            let laterRestarts = RotorFSTestRestartCollector()
            let supervisor = makeSupervisor(interruptions, laterRestarts)
            defer { supervisor.shutdown() }
            try check(
                supervisor.activate().success,
                "activate the banner fixture for \(label)")
            try write([mountedConnection], to: connectionsURL)
            try check(
                supervisor.reload().success,
                "reload the banner fixture onto the mounted volume for \(label)")
            guard interruptions.snapshot.count == 1,
                  let published = interruptions.snapshot.first,
                  let trust = interruptions.trustSnapshot.first,
                  let subject = interruptions.subjectSnapshot.first else {
                throw TestFailure(
                    description: "\(label) publishes one interruption")
            }
            // This Agent found the volume rather than mounting it, so
            // the banner names no Reconnect in any of the three: what
            // changes is whether a Connect follows the eject. The folder
            // and the Mac come from the connection the reading found,
            // which is the one the trust was read from.
            try check(
                laterRestarts.snapshot.isEmpty &&
                    published.cause == .supervisingProcessEnded &&
                    published.diagnosticReason == .sessionEndedWithoutReport &&
                    published.mountOutcome == .exactPresent &&
                    trust == expectedTrust &&
                    subject == expectedSubject &&
                    RotorFSTrustNotificationPublisher.descriptor(
                        for: published, access: .readWrite,
                        trust: trust, subject: subject).body == expectedBody,
                "the banner for \(label) says what the row says")
        }
    }

    /// A volume that mounted under a mount table its own session could
    /// not read is resumable, not stranded.
    ///
    /// The session claims its broker directory at the mount, before the
    /// read that fails, and says which one; the Agent holds the name, its
    /// own reading finds the exact volume still standing, and the press that
    /// row now offers binds the very socket path the module was mounted
    /// with. Nothing else could: the directory has no other name, and a
    /// session that let it go at the throw would leave the volume with
    /// the eject as its only way out.
    private static func verifyMountedUnderAnUnreadableTableStaysResumable(
        mockURL: URL, connection: RotorFSConnectionRecord,
        connectionsURL: URL, logURL: URL
    ) throws {
        try write([connection], to: connectionsURL)
        try Data().write(to: logURL)
        let container = connectionsURL.deletingLastPathComponent()
            .appendingPathComponent(
                "unreadable-table-container", isDirectory: true)
        let keptDirectory = container
            .appendingPathComponent("b", isDirectory: true)
            .appendingPathComponent("mockbr", isDirectory: true)
        try? FileManager.default.removeItem(at: container)
        // The hosted mock binds no real socket, so the directory its
        // session names stands in for the one a broker would have created
        // at the mount. Letting go of it is what the assertions below
        // watch.
        try FileManager.default.createDirectory(
            at: keptDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try check(
            FileManager.default.createFile(
                atPath: keptDirectory.appendingPathComponent("s").path,
                contents: Data(),
                attributes: [.posixPermissions: 0o600]),
            "stand in for the broker socket the mount bound")
        let savedContainer = ProcessInfo.processInfo
            .environment["ROTORFS_GROUP_CONTAINER"]
        let savedRuntimeAccess = ProcessInfo.processInfo
            .environment["ROTORFS_TEST_SERVICE_CONNECTION_RUNTIME_ACCESS"]
        setenv("ROTORFS_GROUP_CONTAINER", container.path, 1)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_RUNTIME_ACCESS", "read_only", 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_MOUNT_TABLE_UNREADABLE",
            "true", 1)
        defer {
            unsetenv(
                "ROTORFS_TEST_SERVICE_CONNECTION_MOUNT_TABLE_UNREADABLE")
            if let savedRuntimeAccess {
                setenv("ROTORFS_TEST_SERVICE_CONNECTION_RUNTIME_ACCESS", savedRuntimeAccess, 1)
            } else {
                unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_RUNTIME_ACCESS")
            }
            if let savedContainer {
                setenv("ROTORFS_GROUP_CONTAINER", savedContainer, 1)
            } else {
                unsetenv("ROTORFS_GROUP_CONTAINER")
            }
            try? write([connection], to: connectionsURL)
            try? Data().write(to: logURL)
        }
        let interruptions = RotorFSTestInterruptionCollector()
        let inspection = RotorFSTestExactMountInspectionFixture(
            .present("/Volumes/Test"))
        let connectionLauncher = RotorFSTestHostedConnectionLauncher(
            mockURL: mockURL)
        let supervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(
                mockURL: mockURL),
            hostedConnectionLauncher: connectionLauncher,
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
            connectionInterruptionPublisher: {
                interruption, _, trust, subject in
                interruptions.append(
                    interruption, trust: trust, subject: subject)
            },
            connectionExactMountInspector: { _ in inspection.current })
        defer { supervisor.shutdown() }
        try check(supervisor.activate().success,
                  "activate the unreadable-table fixture")
        let itemID = connection.id.uuidString.lowercased()
        func launches(_ word: String) throws -> Int {
            try commands(at: logURL).filter { $0 == "\(word)|\(itemID)" }
                .count
        }
        try check(
            supervisor.startConnection(id: connection.id).success,
            "start the session whose mount table cannot be read")
        try waitUntil("the volume outlives the session that mounted it") {
            let status = supervisor.status().status.connections[0]
            return status.state == .failed &&
                status.connection.mounted &&
                status.interruption?.mountOutcome == .exactPresent
        }
        let status = supervisor.status().status.connections[0]
        guard let interruption = status.interruption else {
            throw TestFailure(
                description: "the unreadable-table volume exposes its event")
        }
        try check(interruption.diagnosticReason == .sessionEndedWithoutReport &&
                  interruption.cause == .supervisingProcessEnded &&
                  interruptions.snapshot.count == 1 &&
                  interruptions.snapshot.first?.diagnosticReason == .sessionEndedWithoutReport &&
                  interruptions.snapshot.first?.cause == .supervisingProcessEnded,
                  "the Agent's own reading of the mount table records the unreported session end once, through status and notification")
        try check(
            FileManager.default.fileExists(atPath: keptDirectory.path),
            "the session that could not read the table kept its broker directory")
        try check(
            interruption.resumable &&
                interruptions.snapshot.first?.resumable == true,
            "the row and the banner both offer the press this volume can still take")
        try check(
            status.connection.cachedAccess == .readWrite &&
                status.connection.runtimeAccess == .readOnly &&
                interruption.sessionAccess == .readOnly &&
                interruptions.snapshot.first?.sessionAccess == .readOnly,
            "a read-only mount that fails before ready retains its effective access in the Agent's reading, status and notification")
        try check(
            RotorFSTrustNotificationPublisher.descriptor(
                for: interruptions.snapshot[0], access: .readWrite,
                trust: .standing,
                subject: interruptions.subjectSnapshot[0]).body ==
                "The connection ended and the volume is still mounted. Open RotorFS to reconnect it.",
            "the banner names the press instead of the eject")
        // While attempts are still coming on their own the banner says so
        // and asks for nothing; the answer never outlives `resumable`.
        let trying = RotorFSTrustNotificationPublisher.descriptor(
            for: interruptions.snapshot[0].withResumable(
                true, reconnectsAutomatically: true),
            access: .readOnly, trust: .standing,
            subject: interruptions.subjectSnapshot[0])
        try check(
            trying.title == "Connection Interrupted" &&
                trying.body ==
                "The connection ended and the volume is still mounted. RotorFS keeps trying to reconnect it." &&
                RotorFSReportCode.catalog.first {
                    $0.message == trying.body
                }?.code == "RFS-377" &&
                !interruptions.snapshot[0].withResumable(
                    false, reconnectsAutomatically: true)
                    .reconnectsAutomatically,
            "the banner of a volume RotorFS keeps trying says so, under its own code")
        let source = interruptions.snapshot[0]
        let endedByMac = RotorFSTrustNotificationPublisher.descriptor(
            for: RotorFSConnectionInterruption(
                eventID: source.eventID, connectionID: source.connectionID,
                occurredAt: source.occurredAt,
                previousTransport: source.previousTransport,
                cause: .serverEnded, mountOutcome: source.mountOutcome,
                detail: source.detail, resumable: true,
                sessionAccess: source.sessionAccess,
                diagnosticReason: source.diagnosticReason,
                reconnectsAutomatically: true),
            access: .readOnly, trust: .standing,
            subject: interruptions.subjectSnapshot[0])
        try check(
            endedByMac.body ==
                "\(interruptions.subjectSnapshot[0].macName) ended the connection and the volume is still mounted. RotorFS keeps trying to reconnect it." &&
                RotorFSReportCode.matching(endedByMac.body)?.code ==
                "RFS-378",
            "a Mac that ended the connection is named, under its own code, while RotorFS keeps trying")
        try check(
            supervisor.reconnectConnection(
                id: connection.id, eventID: interruption.eventID).success,
            "the press this volume offers is accepted")
        try waitUntil("the resumed volume is back") {
            let resumed = supervisor.status().status.connections[0]
            return resumed.state == .running &&
                resumed.connection.mounted &&
                resumed.interruption == nil
        }
        try check(
            try launches("connection") == 1 &&
                (try launches("reconnect")) == 1,
            "one session mounted the volume and one resumed it")
        // The way every connection ends, so the fixture leaves nothing
        // behind: the user ejects in Finder and the session reports it.
        try check(connectionLauncher.ejectSession(for: connection.id),
                  "eject the resumed volume")
        inspection.set(.absent)
        try waitUntil("the ejected connection settles") {
            let ejected = supervisor.status().status.connections[0]
            return ejected.state == .stopped &&
                !ejected.connection.mounted &&
                ejected.processIdentifier == nil
        }
        try check(
            !FileManager.default.fileExists(atPath: keptDirectory.path),
            "the proved eject let the claimed broker directory go")
    }

    /// A volume a replacement Agent adopts still names the broker
    /// directory the Agent before it bound, and the startup sweep keeps
    /// that directory for as long as a mount names it. Nothing can resume
    /// through it, so holding it never makes the volume resumable; the
    /// eject that ends the volume takes it, rather than the next start.
    private static func verifyAdoptedVolumeDirectoryGoesWithItsEject(
        mockURL: URL, connection: RotorFSConnectionRecord,
        connectionsURL: URL
    ) throws {
        defer { try? write([connection], to: connectionsURL) }
        let container = connectionsURL.deletingLastPathComponent()
            .appendingPathComponent("adopted-broker-container", isDirectory: true)
        // Two exact mounts of the one connection, each naming its own.
        let adoptedDirectories = ["adopt1", "adopt2"].map {
            container
                .appendingPathComponent("b", isDirectory: true)
                .appendingPathComponent($0, isDirectory: true)
        }
        try? FileManager.default.removeItem(at: container)
        for adoptedDirectory in adoptedDirectories {
            try FileManager.default.createDirectory(
                at: adoptedDirectory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try check(
                FileManager.default.createFile(
                    atPath: adoptedDirectory.appendingPathComponent("s").path,
                    contents: Data(),
                    attributes: [.posixPermissions: 0o600]),
                "stand in for an adopted broker socket")
        }
        let savedContainer = ProcessInfo.processInfo
            .environment["ROTORFS_GROUP_CONTAINER"]
        setenv("ROTORFS_GROUP_CONTAINER", container.path, 1)
        defer {
            if let savedContainer {
                setenv("ROTORFS_GROUP_CONTAINER", savedContainer, 1)
            } else {
                unsetenv("ROTORFS_GROUP_CONTAINER")
            }
            try? FileManager.default.removeItem(at: container)
        }
        let table = RotorFSTestExactMountInspectionFixture(
            .present("/Volumes/Test", brokerDirectories: ["adopt1", "adopt2"]))
        let restarts = RotorFSTestRestartCollector()
        let supervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: mockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: mockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
            connectionRestartPublisher: { restarts.append($0) },
            connectionExactMountInspector: { _ in table.current })
        defer { supervisor.shutdown() }
        try write([connection.withLiveState(
            mounted: true, trustState: "verified",
            runtimeTransport: "rdma", routeClass: nil)], to: connectionsURL)
        try check(supervisor.activate().success,
                  "activate the adopted-directory fixture")

        let adopted = supervisor.status().status.connections.first {
            $0.connection.id == connection.id
        }
        try check(
            adopted?.interruption?.cause == .agentRestarted &&
                adopted?.interruption?.mountOutcome == .exactPresent &&
                adopted?.interruption?.resumable == false &&
                restarts.snapshot.first?.first?.interruption.resumable == false &&
                adoptedDirectories.allSatisfy {
                    FileManager.default.fileExists(atPath: $0.path)
                },
            "an adopted volume keeps its old broker directories while it stands, and offers no resume")

        // The user's eject: the next status reads the table again.
        table.set(.absent)
        try waitUntil("the eject settles the adopted volume") {
            supervisor.status().status.connections.first {
                $0.connection.id == connection.id
            }?.interruption?.mountOutcome == .exactAbsent
        }
        try check(
            adoptedDirectories.allSatisfy {
                !FileManager.default.fileExists(atPath: $0.path)
            },
            "the eject takes every old broker directory the adopted mounts named")
    }

    /// A restart is one event however many volumes it finds. The first
    /// inventory a replacement Agent reads adopts every volume the Agent
    /// before it left mounted, each from one synchronous reading of the
    /// mount table, and hands them to the restart publisher together:
    /// one call, no per-folder notices. Only that first inventory is a
    /// restart; a volume a later reload finds is a session that ended
    /// without reporting, and has a notice of its own.
    private static func verifyRestartAdoptsEveryMountedVolumeAtOnce(
        mockURL: URL, connection: RotorFSConnectionRecord,
        connectionsURL: URL
    ) throws {
        defer { try? write([connection], to: connectionsURL) }
        func sibling(_ name: String) -> RotorFSConnectionRecord {
            RotorFSConnectionRecord(
                id: UUID(), peerTrustID: connection.peerTrustID,
                remoteShareID: UUID(),
                cachedPeerName: connection.cachedPeerName,
                cachedShareName: name, cachedPort: connection.cachedPort,
                mountPath: "/Volumes/\(name)", mounted: true,
                cachedAccess: .readOnly,
                catalogObservedAt: connection.catalogObservedAt,
                trustState: connection.trustState,
                runtimeTransport: nil, routeClass: nil)
        }
        let studioFiles = connection.withLiveState(
            mounted: true, trustState: "verified",
            runtimeTransport: "rdma", routeClass: nil)
        let archive = sibling("Archive")
        // In the inventory, gone from the mount table: the race between
        // the two readings.
        let ejected = sibling("Ejected")
        let renders = sibling("Renders")
        let interruptions = RotorFSTestInterruptionCollector()
        let restarts = RotorFSTestRestartCollector()
        let supervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: mockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: mockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
            connectionInterruptionPublisher: {
                interruption, _, trust, subject in
                interruptions.append(
                    interruption, trust: trust, subject: subject)
            },
            connectionRestartPublisher: { restarts.append($0) },
            // Each adoption reads the table for its own connection, so
            // the one gone from it is the one adopted as gone.
            connectionExactMountInspector: { id in
                id == ejected.id ? .absent : .present("/Volumes/Test")
            })
        defer { supervisor.shutdown() }
        try write([studioFiles, archive, ejected], to: connectionsURL)
        try check(supervisor.activate().success,
                  "activate the multi-volume restart fixture")

        let batches = restarts.snapshot
        guard batches.count == 1 else {
            throw TestFailure(
                description: "a restart publishes its adoptions in one call, not \(batches.count)")
        }
        let adoptions = batches[0]
        let statuses = supervisor.status().status.connections
        func status(_ id: UUID) -> RotorFSServiceConnectionStatus? {
            statuses.first { $0.connection.id == id }
        }
        try check(
            interruptions.snapshot.isEmpty &&
                adoptions.map(\.interruption.connectionID) ==
                    [studioFiles.id, archive.id, ejected.id] &&
                adoptions.allSatisfy {
                    $0.interruption.cause == .agentRestarted &&
                        $0.interruption.diagnosticReason ==
                            .mountAdoptedAtAgentStart &&
                        !$0.interruption.resumable
                } &&
                adoptions.map(\.interruption.mountOutcome) ==
                    [.exactPresent, .exactPresent, .exactAbsent] &&
                adoptions.map(\.subject.folderName) ==
                    ["Studio Files", "Archive", "Ejected"],
            "the first inventory adopts every volume left mounted in one restart batch and publishes none of them per folder")
        try check(
            [studioFiles.id, archive.id].allSatisfy { id in
                guard let adopted = status(id) else { return false }
                return adopted.state == .failed &&
                    adopted.connection.mounted &&
                    adopted.interruption?.cause == .agentRestarted &&
                    adopted.interruption?.mountOutcome == .exactPresent &&
                    adopted.interruption?.eventID == adoptions.first {
                        $0.interruption.connectionID == id
                    }?.interruption.eventID
            } &&
                status(ejected.id)?.state == .stopped &&
                status(ejected.id)?.connection.mounted == false &&
                status(ejected.id)?.interruption?.mountOutcome == .exactAbsent &&
                status(ejected.id)?.interruption?.cause == .agentRestarted &&
                status(ejected.id)?.interruption?.resumable == false &&
                status(ejected.id)?.interruption?.eventID == adoptions.first {
                    $0.interruption.connectionID == ejected.id
                }?.interruption.eventID,
            "each adopted volume's row carries the restart's own record: still mounted and fenced, or gone and stopped")
        let notice = RotorFSTrustNotificationPublisher.restartDescriptor(
            for: adoptions)
        try check(
            notice?.subtitle == "2 folders" &&
                notice?.identifier == "connection-interruption.restart." +
                    adoptions[0].interruption.eventID.uuidString.lowercased() &&
                notice?.body ==
                    "RotorFS restarted and the volumes are still mounted. Eject them in Finder, then connect again. Some in-progress changes might not have been saved.",
            "the restart's one notice counts the volumes still mounted, and warns for the writable one")

        // A later reload: the Agent has read its first inventory, so the
        // volume it finds now is no restart.
        try write([studioFiles, archive, ejected, renders], to: connectionsURL)
        try check(supervisor.reload().success,
                  "reload the multi-volume restart fixture with a new volume")
        let published = interruptions.snapshot
        try check(
            restarts.snapshot.count == 1 &&
                published.count == 1 &&
                published[0].connectionID == renders.id &&
                published[0].cause == .supervisingProcessEnded &&
                published[0].diagnosticReason == .sessionEndedWithoutReport &&
                published[0].mountOutcome == .exactPresent &&
                interruptions.subjectSnapshot.first?.folderName == "Renders",
            "a volume a later reload finds is published on its own as a session that ended without reporting, and the restart is not said again")
        try check(
            supervisor.reload().success &&
                restarts.snapshot.count == 1 &&
                interruptions.snapshot.count == 1,
            "a reload with nothing new reports nothing again")

        // A Dismiss takes the warning and nothing else: the volume is
        // still there and still fenced, and the next reload must not
        // record it again as a fresh event with a second notice.
        let adoptedEventID = adoptions[0].interruption.eventID
        try check(
            supervisor.dismissConnectionInterruption(
                connectionID: studioFiles.id, eventID: adoptedEventID).success &&
                supervisor.dismissConnectionInterruption(
                    connectionID: renders.id,
                    eventID: published[0].eventID).success,
            "dismiss the adopted and the later volume's warnings")
        try check(supervisor.reload().success,
                  "reload after dismissing both warnings")
        let afterDismiss = supervisor.status().status.connections
        try check(
            restarts.snapshot.count == 1 &&
                interruptions.snapshot.count == 1 &&
                [studioFiles.id, renders.id].allSatisfy { id in
                    guard let row = afterDismiss.first(where: {
                        $0.connection.id == id
                    }) else { return false }
                    return row.interruption == nil &&
                        row.state == .failed && row.connection.mounted
                } &&
                !supervisor.startConnection(id: studioFiles.id).success,
            "a dismissed warning stays dismissed across a reload, its volume stays fenced, and nothing is published again")
    }

    /// Only an Agent can say it restarted: a session that claims the
    /// restart as its own cause reports something it cannot know. The
    /// Agent refuses the event, and the session ending without a report
    /// it accepted is read from the mount table like any other.
    private static func verifySessionCannotClaimARestart(
        mockURL: URL, connection: RotorFSConnectionRecord,
        connectionsURL: URL
    ) throws {
        let environmentKeys = [
            "ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL",
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_CAUSE",
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_MOUNT_OUTCOME",
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_READY",
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_RELEASE",
        ]
        let priorEnvironment = ProcessInfo.processInfo.environment
        defer {
            for key in environmentKeys {
                if let value = priorEnvironment[key] {
                    setenv(key, value, 1)
                } else {
                    unsetenv(key)
                }
            }
            try? write([connection], to: connectionsURL)
        }
        for key in environmentKeys { unsetenv(key) }
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL", "true", 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_CAUSE",
            RotorFSConnectionInterruptionCause.agentRestarted.rawValue, 1)
        try write([connection], to: connectionsURL)
        let interruptions = RotorFSTestInterruptionCollector()
        let restarts = RotorFSTestRestartCollector()
        let supervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: mockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: mockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
            connectionInterruptionPublisher: {
                interruption, _, trust, subject in
                interruptions.append(
                    interruption, trust: trust, subject: subject)
            },
            connectionRestartPublisher: { restarts.append($0) },
            // The volume the session reported gone is gone.
            connectionExactMountInspector: { _ in .absent })
        defer { supervisor.shutdown() }
        try check(supervisor.activate().success,
                  "activate the claimed-restart fixture")
        try check(
            supervisor.startConnection(id: connection.id).success,
            "start the session that claims a restart")
        try waitUntil("the claimed-restart session ends and is reported once") {
            let status = supervisor.status().status.connections[0]
            return interruptions.snapshot.count == 1 &&
                status.processIdentifier == nil
        }
        let status = supervisor.status().status.connections[0]
        let published = interruptions.snapshot[0]
        try check(
            published.cause == .supervisingProcessEnded &&
                published.diagnosticReason == .sessionEndedWithoutReport &&
                published.mountOutcome == .exactAbsent &&
                status.interruption?.eventID == published.eventID &&
                status.interruption?.cause == .supervisingProcessEnded &&
                status.state == .stopped &&
                !status.connection.mounted &&
                restarts.snapshot.isEmpty,
            "a session's restart claim is refused, and its end is the Agent's own reading of the mount table")
    }

    /// A Connect that finds the connection held — by a session still
    /// letting go of it, or any other holder of its runtime lease — ends
    /// in the session's first step, refused the lease, having mounted
    /// nothing. The Agent answers with the wait a Reconnect gets during
    /// an unwind, RFS-423, and never reads the mount table for it:
    /// the volume standing there is the lease holder's, and reading it as
    /// this session's would fence a healthy connection and announce an
    /// interruption that never happened.
    private static func verifyBusyConnectionLeaseRefusesConnect(
        mockURL: URL, connection: RotorFSConnectionRecord,
        connectionsURL: URL
    ) throws {
        try write([connection], to: connectionsURL)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_BUSY", "true", 1)
        defer {
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_BUSY")
            try? write([connection], to: connectionsURL)
        }
        // The lease holder's volume is up, so any read would find it.
        let table = RotorFSTestExactMountInspectionFixture(
            .present("/Volumes/Test"))
        let interruptions = RotorFSTestInterruptionCollector()
        let launcher = RotorFSTestHostedConnectionLauncher(mockURL: mockURL)
        let supervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: mockURL),
            hostedConnectionLauncher: launcher,
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
            connectionInterruptionPublisher: {
                interruption, _, trust, subject in
                interruptions.append(
                    interruption, trust: trust, subject: subject)
            },
            connectionExactMountInspector: { _ in table.read() })
        defer { supervisor.shutdown() }
        try check(supervisor.activate().success,
                  "activate the busy-lease fixture")
        let readsBeforeConnect = table.readCount
        // The session runs off the supervisor queue, so the press is
        // accepted before the session can learn the connection is held.
        try check(
            supervisor.startConnection(id: connection.id).success,
            "start the Connect that finds the connection held")
        try waitUntil("the busy session ends") {
            let status = supervisor.status().status.connections[0]
            return status.state == .failed && status.processIdentifier == nil
        }
        let sentence = "The previous session for \u{201C}\(connection.cachedShareName)\u{201D} is still ending. Wait a moment, then reconnect."
        let refused = supervisor.status().status.connections[0]
        try check(
            launcher.exitStatuses == [RotorFSSessionExitStatus.busy] &&
                refused.detail == sentence &&
                RotorFSReportCode.matching(sentence)?.code == "RFS-423",
            "a session refused the runtime lease ends its Connect with RFS-423, not with \(refused.detail ?? "no sentence")")
        try check(
            refused.interruption == nil && !refused.connection.mounted &&
                interruptions.snapshot.isEmpty &&
                table.readCount == readsBeforeConnect,
            "a busy end reads no mount table, records no interruption and publishes no notice")
        // Nothing is fenced: the next press launches a session again, and
        // the answer stays the same until the holder lets go.
        let launchesBeforeRetry = launcher.launchCount
        try check(
            supervisor.startConnection(id: connection.id).success,
            "the Connect after a busy end is not fenced")
        try waitUntil("the retried session ends busy too") {
            let status = supervisor.status().status.connections[0]
            return launcher.launchCount == launchesBeforeRetry + 1 &&
                status.state == .failed && status.processIdentifier == nil
        }
        let retried = supervisor.status().status.connections[0]
        try check(
            retried.detail == sentence && retried.interruption == nil &&
                interruptions.snapshot.isEmpty &&
                table.readCount == readsBeforeConnect,
            "a second busy end is answered the same way, still without a read")
        // The holder's volume comes up, and the App reloads the inventory,
        // as it does every few seconds. The volume is
        // not one this Agent's session left behind, so the reload records
        // nothing either, and a Connect is told to eject it first.
        try write([connection.withLiveState(
            mounted: true, trustState: "verified",
            runtimeTransport: "rdma", routeClass: nil)], to: connectionsURL)
        try check(supervisor.reload().success,
                  "reload the inventory once the holder's volume is up")
        let afterReload = supervisor.status().status.connections[0]
        let launchesBeforeEject = launcher.launchCount
        let refusedOverTheVolume = supervisor.startConnection(
            id: connection.id)
        try check(
            afterReload.interruption == nil && afterReload.connection.mounted &&
                interruptions.snapshot.isEmpty &&
                !refusedOverTheVolume.success &&
                refusedOverTheVolume.message ==
                    "The previous \u{201C}\(connection.cachedShareName)\u{201D} volume is still mounted. Eject it in Finder, then connect again." &&
                launcher.launchCount == launchesBeforeEject,
            "a reload after a busy end does not record the holder's volume as this Agent's, and Connect asks for the eject")
    }

    /// The busy status is believed only from a session that wrote nothing:
    /// the lease is taken before anything is written, so a session that
    /// announced its mount and then claims the connection was busy says
    /// something RotorFS never writes. The Agent reads the mount table for
    /// it like any session that ended without saying where its volume
    /// stands, so the claim cannot hide the volume it mounted.
    private static func verifyMountedSessionCannotEndBusy(
        mockURL: URL, connection: RotorFSConnectionRecord,
        connectionsURL: URL
    ) throws {
        try write([connection], to: connectionsURL)
        // The mounted event names a broker directory the Agent lets go of
        // under the broker root, which must not be the real one.
        let container = connectionsURL.deletingLastPathComponent()
            .appendingPathComponent(
                "busy-after-mount-container", isDirectory: true)
        try? FileManager.default.removeItem(at: container)
        let savedContainer = ProcessInfo.processInfo
            .environment["ROTORFS_GROUP_CONTAINER"]
        setenv("ROTORFS_GROUP_CONTAINER", container.path, 1)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_BUSY", "after_mount", 1)
        defer {
            unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_BUSY")
            if let savedContainer {
                setenv("ROTORFS_GROUP_CONTAINER", savedContainer, 1)
            } else {
                unsetenv("ROTORFS_GROUP_CONTAINER")
            }
            try? FileManager.default.removeItem(at: container)
            try? write([connection], to: connectionsURL)
        }
        let table = RotorFSTestExactMountInspectionFixture(
            .present("/Volumes/Test"))
        let interruptions = RotorFSTestInterruptionCollector()
        let launcher = RotorFSTestHostedConnectionLauncher(mockURL: mockURL)
        let supervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: mockURL),
            hostedConnectionLauncher: launcher,
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
            connectionInterruptionPublisher: {
                interruption, _, trust, subject in
                interruptions.append(
                    interruption, trust: trust, subject: subject)
            },
            connectionExactMountInspector: { _ in table.read() })
        defer { supervisor.shutdown() }
        try check(supervisor.activate().success,
                  "activate the busy-after-mount fixture")
        let readsBeforeConnect = table.readCount
        try check(
            supervisor.startConnection(id: connection.id).success,
            "start the session that claims busy after its mount")
        try waitUntil("the busy-after-mount session ends and is recorded") {
            let status = supervisor.status().status.connections[0]
            return status.processIdentifier == nil &&
                status.interruption != nil
        }
        let status = supervisor.status().status.connections[0]
        try check(
            launcher.exitStatuses == [RotorFSSessionExitStatus.busy],
            "the session that announced its mount ended with the busy status")
        try check(
            status.interruption?.cause == .supervisingProcessEnded &&
                status.interruption?.diagnosticReason ==
                    .sessionEndedWithoutReport &&
                status.interruption?.mountOutcome == .exactPresent &&
                status.state == .failed && status.connection.mounted &&
                RotorFSReportCode.matching(status.detail ?? "")?.code !=
                    "RFS-423" &&
                table.readCount > readsBeforeConnect &&
                interruptions.snapshot.count == 1,
            "a session that announced its mount cannot end busy: the Agent reads the mount table and records the volume it left")
        try check(
            !supervisor.startConnection(id: connection.id).success,
            "the volume the session mounted still fences Connect")
    }

    /// With no session alive, mount removal has no session report. These cover
    /// the Agent noticing it on its own — and, just as important, never
    /// mistaking an unreadable mount table for an absence.
    private static func verifyMountAbsenceResolvesTheReconnectFence(
        mockURL: URL, connection: RotorFSConnectionRecord,
        connectionsURL: URL
    ) throws {
        let mountedConnection = connection.withLiveState(
            mounted: true, trustState: "verified",
            runtimeTransport: "rdma", routeClass: nil, runtimeAccess: .readOnly)
        for (nextInspection, clears, label) in [
            (
                RotorFSExactMountInspection.absent, true,
                "a volume that disappeared after its session ended"
            ),
            (
                RotorFSExactMountInspection.present("/Volumes/Test"), false,
                "a volume still in the mount table"
            ),
            (
                RotorFSExactMountInspection.unavailable("unreadable"), false,
                "an unreadable mount table"
            ),
        ] {
            try write([mountedConnection], to: connectionsURL)
            let interruptions = RotorFSTestInterruptionCollector()
            let restarts = RotorFSTestRestartCollector()
            let inspection = RotorFSTestExactMountInspectionFixture(
                .present("/Volumes/Test"))
            let supervisor = RotorFSShareSupervisor(
                hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: mockURL),
                hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: mockURL),
                hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
                inventoryProvider: RotorFSTestInventoryProvider(),
                connectionInterruptionPublisher: {
                    interruption, _, trust, subject in
                    interruptions.append(
                        interruption, trust: trust, subject: subject)
                },
                connectionRestartPublisher: { restarts.append($0) },
                connectionExactMountInspector: { _ in inspection.current })
            defer { supervisor.shutdown() }
            try check(supervisor.activate().success,
                      "activate the \(label) fixture")
            // The restart's one reading of the mount table found the
            // volume, so the adoption is recorded before activation
            // returns: nothing runs in the background, and nothing waits.
            let adopted = supervisor.status().status.connections[0]
            try check(
                adopted.state == .failed && adopted.connection.mounted &&
                    adopted.processIdentifier == nil &&
                    adopted.interruption?.mountOutcome == .exactPresent &&
                    adopted.interruption?.cause == .agentRestarted &&
                    adopted.interruption?.diagnosticReason ==
                        .mountAdoptedAtAgentStart &&
                    restarts.snapshot.count == 1 &&
                    restarts.snapshot[0].count == 1 &&
                    restarts.snapshot[0][0].interruption.eventID ==
                        adopted.interruption?.eventID &&
                    interruptions.snapshot.isEmpty,
                "\(label) fixture is adopted at restart, fenced, and reported once through the restart publisher")
            guard let prior = adopted.interruption else {
                throw TestFailure(description: "\(label) has an interruption before mount inspection changes")
            }
            inspection.set(nextInspection)
            let status = supervisor.status().status.connections[0]
            try check(status.interruption?.sessionAccess == .readOnly &&
                      restarts.snapshot[0][0].interruption.sessionAccess == .readOnly &&
                      restarts.snapshot[0][0].access == .readOnly,
                      "the restart adoption and later mount loss retain the ended session access")
            try check(status.interruption?.diagnosticReason == .mountAdoptedAtAgentStart &&
                      status.interruption?.cause == .agentRestarted,
                      "later mount loss retains the restart's cause and reason")
            if clears {
                // Same event id, so a Dismiss already on screen still
                // matches, and no second notification is published.
                try check(
                    status.state == .stopped &&
                        !status.connection.mounted &&
                        status.detail == nil &&
                        status.interruption?.mountOutcome == .exactAbsent &&
                        status.interruption?.eventID ==
                            prior.eventID &&
                        status.interruption?.occurredAt == prior.occurredAt &&
                        status.interruption?.cause == prior.cause &&
                        status.interruption?.previousTransport == prior.previousTransport &&
                        interruptions.snapshot.isEmpty &&
                        restarts.snapshot.count == 1,
                    "\(label) settles the connection without republishing its interruption")
                try check(
                    status.interruption?.detail ==
                        "The connection ended. The volume is no longer mounted, so RotorFS can connect again.",
                    "post-session mount loss is reported without attributing it to Finder")
                let repeated = supervisor.status().status.connections[0]
                try check(
                    repeated.interruption == status.interruption &&
                        repeated.processIdentifier == nil &&
                        interruptions.snapshot.isEmpty &&
                        restarts.snapshot.count == 1,
                    "repeated absence observations preserve the event without restarting or reporting the connection again")
                try check(
                    supervisor.startConnection(id: connection.id).success,
                    "\(label) clears the reconnect fence")
            } else {
                try check(
                    status.state == .failed &&
                        status.connection.mounted &&
                        status.interruption?.mountOutcome == .exactPresent,
                    "\(label) must not settle the connection")
                let refused = supervisor.startConnection(id: connection.id)
                try check(
                    !refused.success &&
                        refused.message?.contains("Eject it in Finder") == true,
                    "\(label) keeps the reconnect fence and says to eject")
                // This supervisor adopted the volume rather than mounting
                // it, so it holds no broker session directory for it and
                // a resume is impossible however exact the mount is. The
                // status says so, and the press says the same, because
                // both read the one readiness answer.
                guard let event = status.interruption else {
                    throw TestFailure(
                        description: "\(label) exposes its interruption")
                }
                let refusedResume = supervisor.reconnectConnection(
                    id: connection.id, eventID: event.eventID)
                try check(
                    event.resumable == false &&
                        !refusedResume.success &&
                        refusedResume.message ==
                            "RotorFS cannot resume \u{201C}Studio Files\u{201D} on the volume it left mounted. Eject it in Finder, then connect again.",
                    "\(label) publishes an unresumable interruption and refuses the press with the same answer")
            }
        }
        // Hand the shared fixture back the way it was found.
        try write([connection], to: connectionsURL)
    }

    /// A saved connection can be forgotten while nothing is watching it:
    /// revoking a trust forgets that epoch's connections, and the
    /// revocation maintenance pass does it unattended, so the record can
    /// vanish after the user's eject with no sweep in between — the App's
    /// 5 s poll is a `reload`, and its mount observers only run while the
    /// window is open. One reload must retire the fenced item, or the
    /// Connections view draws a failed row for a record that is gone:
    /// the orphan row forgetting set out to remove.
    private static func verifyForgottenRecordRetiresTheFencedConnection(
        mockURL: URL, connection: RotorFSConnectionRecord,
        connectionsURL: URL
    ) throws {
        try write(
            [connection.withLiveState(
                mounted: true, trustState: "verified",
                runtimeTransport: "rdma", routeClass: nil)],
            to: connectionsURL)
        let inspection = RotorFSTestExactMountInspectionFixture(
            .present("/Volumes/Test"))
        let supervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: mockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: mockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
            connectionExactMountInspector: { _ in inspection.current })
        defer { supervisor.shutdown() }
        try check(supervisor.activate().success,
                  "activate the forgotten-record fixture")
        let fenced = supervisor.status().status.connections[0]
        try check(
            fenced.state == .failed && fenced.connection.mounted,
            "the forgotten-record fixture is fenced by its volume")
        // The eject and the forget, with no status poll between them.
        inspection.set(.absent)
        try write([RotorFSConnectionRecord](), to: connectionsURL)
        let reply = supervisor.reload()
        try check(
            reply.success && reply.status.connections.isEmpty,
            "a reload kept a fenced row for a connection record that was already forgotten")
        // Hand the shared fixture back the way it was found.
        try write([connection], to: connectionsURL)
    }

    private static func verifyUnprovedConnectionMountFailsClosed(
        mockURL: URL, connection: RotorFSConnectionRecord,
        connectionsURL: URL
    ) throws {
        let environmentKeys = [
            "ROTORFS_TEST_SERVICE_CONNECTION_ID",
            "ROTORFS_TEST_SERVICE_CONNECTION_TRUST_ID",
            "ROTORFS_TEST_SERVICE_CONNECTION_REMOTE_SHARE_ID",
            "ROTORFS_TEST_SERVICE_CONNECTION_PEER",
            "ROTORFS_TEST_SERVICE_CONNECTION_SHARE",
            "ROTORFS_TEST_SERVICE_CONNECTION_MOUNT_PATH",
            "ROTORFS_TEST_SERVICE_CONNECTION_ACCESS",
            "ROTORFS_TEST_SERVICE_CONNECTION_RUNTIME_ACCESS",
            "ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL",
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_MOUNT_OUTCOME",
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_READY",
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_RELEASE",
        ]
        let priorEnvironment = ProcessInfo.processInfo.environment
        defer {
            for key in environmentKeys {
                if let value = priorEnvironment[key] {
                    setenv(key, value, 1)
                } else {
                    unsetenv(key)
                }
            }
        }

        let mountedConnection = connection.withLiveState(
            mounted: true, trustState: "verified",
            runtimeTransport: "rdma", routeClass: nil)

        // A replacement Agent that cannot read the mount table adopts the
        // saved volume as unproved: it claims neither that the volume is
        // there nor that it is gone, and holds the reconnect fence on the
        // uncertainty alone.
        do {
            let expectedDetail = "The test mount table is unavailable."
            let label = "an unreadable mount table at restart"
            try write([mountedConnection], to: connectionsURL)
            let interruptions = RotorFSTestInterruptionCollector()
            let restarts = RotorFSTestRestartCollector()
            let supervisor = RotorFSShareSupervisor(
                hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: mockURL),
                hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: mockURL),
                hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
                inventoryProvider: RotorFSTestInventoryProvider(),
                connectionInterruptionPublisher: {
                    interruption, _, trust, subject in
                    interruptions.append(
                        interruption, trust: trust, subject: subject)
                },
                connectionRestartPublisher: { restarts.append($0) },
                connectionExactMountInspector: { _ in
                    .unavailable(expectedDetail)
                })
            let activation = supervisor.activate()
            try check(activation.success,
                      "activate \(label) fixture")
            let status = supervisor.status().status.connections[0]
            try check(
                status.state == .failed &&
                    !status.connection.mounted &&
                    status.connection.runtimeTransport == nil &&
                    status.detail?.contains(
                        "RotorFS Connection Needs Attention") == true &&
                    status.detail?.contains(expectedDetail) == true &&
                    status.interruption?.detail.contains(
                        expectedDetail) == true &&
                    status.interruption?.mountOutcome == .unproved &&
                    status.interruption?.cause == .agentRestarted &&
                    status.interruption?.diagnosticReason ==
                        .mountAdoptedAtAgentStart,
                "\(label) must not claim that the exact RotorFS mount is present")
            // The notice for an unproved volume is its own, not the
            // restart's: the batch carries it, and the restart notice,
            // which speaks only of volumes still mounted, has none.
            let batches = restarts.snapshot
            try check(
                interruptions.snapshot.isEmpty &&
                    batches.count == 1 && batches[0].count == 1 &&
                    batches[0][0].interruption.mountOutcome == .unproved &&
                    batches[0][0].interruption.eventID ==
                        status.interruption?.eventID &&
                    RotorFSTrustNotificationPublisher.restartDescriptor(
                        for: batches[0]) == nil,
                "\(label) reaches the restart publisher once and never the per-folder publisher")
            let refreshed = supervisor.reload().status.connections[0]
            try check(
                refreshed.state == .failed &&
                    !refreshed.connection.mounted &&
                    refreshed.connection.runtimeTransport == nil &&
                    refreshed.detail?.contains(expectedDetail) == true &&
                    refreshed.interruption?.eventID ==
                        status.interruption?.eventID &&
                    restarts.snapshot.count == 1 &&
                    interruptions.snapshot.isEmpty,
                "inventory refresh replaced \(label) with an unproved mounted state or reported it again")
            guard let eventID = refreshed.interruption?.eventID else {
                throw TestFailure(
                    description: "\(label) did not expose its interruption event")
            }
            let dismissal = supervisor.dismissConnectionInterruption(
                connectionID: connection.id, eventID: eventID)
            try write([connection], to: connectionsURL)
            let afterDismissalReload = supervisor.reload()
            let unresolvedAfterDismissal =
                afterDismissalReload.status.connections[0]
            let blockedReconnect = supervisor.startConnection(
                id: connection.id)
            try check(
                dismissal.success && afterDismissalReload.success &&
                    unresolvedAfterDismissal.state == .failed &&
                    !unresolvedAfterDismissal.connection.mounted &&
                    unresolvedAfterDismissal.interruption == nil &&
                    unresolvedAfterDismissal.detail?.contains(
                        "RotorFS Connection Needs Attention") == true &&
                    unresolvedAfterDismissal.detail?.contains(
                        expectedDetail) == true &&
                    !blockedReconnect.success &&
                    // Unmounted and unproved: the refusal names the
                    // uncertainty, not a volume to eject.
                    blockedReconnect.message?.contains(
                        "could not confirm that the previous") == true &&
                    restarts.snapshot.count == 1 &&
                    interruptions.snapshot.isEmpty,
                "dismissing then reloading \(label) cleared its visible Needs Attention state or exact-absence reconnect fence")
            supervisor.shutdown()
        }

        try write([connection], to: connectionsURL)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_ID",
            connection.id.uuidString, 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_TRUST_ID",
            connection.peerTrustID.uuidString, 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_REMOTE_SHARE_ID",
            connection.remoteShareID.uuidString, 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_PEER",
            connection.cachedPeerName, 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_SHARE",
            connection.cachedShareName, 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_MOUNT_PATH",
            connection.mountPath, 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_ACCESS",
            connection.cachedAccess == .readWrite
                ? "read_write" : "read_only", 1)
        try write([connection], to: connectionsURL)
        let interruptionReadyURL = connectionsURL.deletingLastPathComponent()
            .appendingPathComponent("interruption-before-removal-ready")
        let interruptionReleaseURL = connectionsURL.deletingLastPathComponent()
            .appendingPathComponent("interruption-before-removal-release")
        try? FileManager.default.removeItem(at: interruptionReadyURL)
        try? FileManager.default.removeItem(at: interruptionReleaseURL)
        setenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL", "true", 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_MOUNT_OUTCOME",
            RotorFSConnectionInterruptionMountOutcome.unproved.rawValue,
            1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_READY",
            interruptionReadyURL.path, 1)
        setenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_RELEASE",
            interruptionReleaseURL.path, 1)
        let interruptionLauncher = RotorFSTestHostedConnectionLauncher(
            mockURL: mockURL)
        let interruptionSupervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: mockURL),
            hostedConnectionLauncher: interruptionLauncher,
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
                connectionExactMountInspector: testExactMountIsPresent)
        // A failed check must not leave the interrupted session waiting on
        // its release: released and stopped, it ends.
        defer {
            _ = FileManager.default.createFile(
                atPath: interruptionReleaseURL.path, contents: Data())
            interruptionSupervisor.shutdown()
        }
        let interruptionActivation = interruptionSupervisor.activate()
        try check(
            interruptionActivation.success,
            "activate interruption teardown-window fixture")
        try check(
            interruptionSupervisor.startConnection(id: connection.id).success,
            "start connection for interruption teardown-window fixture")
        try waitUntil("interruption arrives before job removal") {
            let status = interruptionSupervisor.status().status.connections[0]
            return FileManager.default.fileExists(
                atPath: interruptionReadyURL.path) &&
                status.state == .failed && !status.connection.mounted &&
                status.interruption?.mountOutcome == .unproved
        }
        let interruptedBeforeStop = interruptionSupervisor.status()
            .status.connections[0]
        let interruptedStop = interruptionSupervisor.stopConnection(
            id: connection.id)
        let interruptedAfterStop = interruptedStop.status.connections[0]
        try check(
            !interruptedStop.success &&
                interruptedStop.message == interruptedBeforeStop.detail &&
                interruptedStop.message?.contains("Needs Attention") == true &&
                interruptedAfterStop.detail == interruptedBeforeStop.detail &&
                interruptedAfterStop.state == .failed &&
                !interruptedAfterStop.connection.mounted &&
                interruptedAfterStop.processIdentifier ==
                    interruptedBeforeStop.processIdentifier &&
                interruptedAfterStop.processIdentifier != nil &&
                interruptedAfterStop.interruption ==
                    interruptedBeforeStop.interruption,
            "Stop preserves an interrupted unknown-mount owner's diagnostic instead of claiming startup")
        let launchesBeforeBlockedStart = interruptionLauncher.launchCount
        let blockedBeforeRemoval = interruptionSupervisor.startConnection(
            id: connection.id)
        guard let teardownInterruption = interruptionSupervisor.status()
                .status.connections[0].interruption else {
            throw TestFailure(
                description:
                    "teardown-window interruption did not expose its event ID")
        }
        // The interrupted session is still unwinding here, so a Reconnect
        // pressed now is the wait-a-moment refusal, not a launch.
        let reconnectWhileEnding = interruptionSupervisor.reconnectConnection(
            id: connection.id, eventID: teardownInterruption.eventID)
        try check(
            !reconnectWhileEnding.success &&
                reconnectWhileEnding.message ==
                    "The previous session for \u{201C}\(connection.cachedShareName)\u{201D} is still ending. Wait a moment, then reconnect." &&
                RotorFSReportCode.matching(
                    reconnectWhileEnding.message ?? "")?.code == "RFS-423" &&
                interruptionLauncher.launchCount == launchesBeforeBlockedStart,
            "a Reconnect pressed while the interrupted session is still ending is refused with RFS-423 and launches nothing")
        let dismissed = interruptionSupervisor
            .dismissConnectionInterruption(
                connectionID: connection.id,
                eventID: teardownInterruption.eventID)
        let blockedAfterDismissal = interruptionSupervisor.startConnection(
            id: connection.id)
        try check(
            !blockedBeforeRemoval.success && dismissed.success &&
                !blockedAfterDismissal.success &&
                interruptionLauncher.launchCount == launchesBeforeBlockedStart,
            "Start before job removal or after warning dismissal bypassed the exact-absence reconnect fence")
        _ = FileManager.default.createFile(
            atPath: interruptionReleaseURL.path, contents: Data())
        interruptionSupervisor.shutdown()
        // Exercise the production hosted-event path with a writable catalog
        // grant and a ready event's effective access, once per mount
        // outcome and both accesses between them. The terminal event omits
        // runtimeAccess, as an unmounted event may do.
        for (outcome, access) in [
            (RotorFSConnectionInterruptionMountOutcome.exactAbsent,
             RotorFSWireAccess.readOnly),
            (.unproved, .readWrite),
            (.exactPresent, .readOnly),
        ] {
            try? FileManager.default.removeItem(at: interruptionReadyURL)
            try? FileManager.default.removeItem(at: interruptionReleaseURL)
            try write([connection], to: connectionsURL)
            setenv("ROTORFS_TEST_SERVICE_CONNECTION_ACCESS", "read_write", 1)
            setenv("ROTORFS_TEST_SERVICE_CONNECTION_RUNTIME_ACCESS", access.rawValue, 1)
            setenv("ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_MOUNT_OUTCOME",
                   outcome.rawValue, 1)
            let notices = RotorFSTestInterruptionCollector()
            let supervisor = RotorFSShareSupervisor(
                hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: mockURL),
                hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: mockURL),
                hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
                inventoryProvider: RotorFSTestInventoryProvider(),
                connectionInterruptionPublisher: {
                    notices.append($0, trust: $2, subject: $3, access: $1)
                },
                connectionExactMountInspector: testExactMountIsPresent)
            defer {
                _ = FileManager.default.createFile(
                    atPath: interruptionReleaseURL.path, contents: Data())
                supervisor.shutdown()
            }
            try check(supervisor.activate().success, "activate ended-session access fixture")
            try check(supervisor.startConnection(id: connection.id).success,
                      "start ended-session access fixture")
            try waitUntil("ended-session notice carries effective access") {
                notices.snapshot.count == 1
            }
            let retained = supervisor.status().status.connections[0]
            let state = retained.connection
            try check(retained.interruption?.sessionAccess == access &&
                      notices.snapshot[0].sessionAccess == access,
                      "hosted interruption retains session access in status and notification")
            try check(notices.accesses == [access] && state.cachedAccess == .readWrite &&
                      state.runtimeAccess == (outcome == .exactPresent ? access : nil),
                      "interruption uses ended session access while absent/unproved state clears it")
            let descriptor = RotorFSTrustNotificationPublisher.descriptor(
                for: notices.snapshot[0], access: notices.accesses[0],
                trust: notices.trustSnapshot[0],
                subject: notices.subjectSnapshot[0])
            try check(descriptor.body.contains("might not have been saved") == (access == .readWrite),
                      "read-only sessions never receive an unsaved-writes warning")
            // The session's own report names the folder and the Mac from
            // the event's connection, and the terminal report is the other
            // Mac ending the connection.
            try check(
                notices.subjectSnapshot == [RotorFSConnectionInterruptionSubject(
                    folderName: connection.cachedShareName,
                    macName: connection.cachedPeerName,
                    macTrustID: connection.peerTrustID)] &&
                    notices.snapshot[0].cause == .serverEnded,
                "the session's interruption names the folder and the Mac it was reached through, and the Mac that ended it")
        }
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL")
        unsetenv(
            "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_MOUNT_OUTCOME")
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_READY")
        unsetenv("ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_RELEASE")
    }

    // MARK: - Retirement after an update

    private struct RetirementFailure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    /// The installed bundles as a replacement test sets them, and every
    /// question the monitor asks of them and of the supervisor, counted.
    private final class RetirementFixture: @unchecked Sendable {
        private let lock = NSLock()
        private var storedInstalled: Result<Data, any Error>
        private var storedValidated: Result<Data, any Error>?
        private var storedApplicationFailure: (any Error)?
        private var storedAdmissions: [RotorFSAgentRetirementAdmission] = []
        private var storedIgnoringOther: [Bool] = []
        private var storedUptime: TimeInterval = 1_000
        private var storedReads = 0
        private var storedValidations = 0
        private var storedFences = 0
        private var storedPublished: [RotorFSAgentRetirementCensus?] = []
        private var storedRetirements = 0
        private var storedGone: @Sendable () -> Bool = { false }
        private var storedGoneLooks = 0

        init(installed: Data) { storedInstalled = .success(installed) }

        /// Whether the app is gone, set by hand, or read from a real path.
        func setGone(_ gone: Bool) {
            lock.withLock { storedGone = { gone } }
        }
        func readGone(at url: URL) {
            lock.withLock {
                storedGone = {
                    RotorFSAgentReplacementProbe.live(RotorFSRunningAgent(
                        code: RotorFSCodeIdentity(
                            uniqueHash: nil, teamIdentifier: nil,
                            signingIdentifier: nil),
                        agentBundleURL: url, applicationBundleURL: url,
                        installedApplicationURL: url,
                        watchedPaths: [])).applicationIsGone()
                }
            }
        }
        /// How many looks found the app gone.
        var goneLooks: Int { lock.withLock { storedGoneLooks } }

        /// What the installed Agent claims; and what full validation
        /// answers, nil for the same hash as claimed.
        func install(
            _ installed: Result<Data, any Error>,
            validated: Result<Data, any Error>? = nil,
            applicationFailure: (any Error)? = nil
        ) {
            lock.withLock {
                storedInstalled = installed
                storedValidated = validated
                storedApplicationFailure = applicationFailure
            }
        }

        /// The supervisor's next answers; the last one repeats.
        func admit(_ admissions: RotorFSAgentRetirementAdmission...) {
            lock.withLock { storedAdmissions = admissions }
        }

        var reads: Int { lock.withLock { storedReads } }
        var validations: Int { lock.withLock { storedValidations } }
        var fences: Int { lock.withLock { storedFences } }
        /// Whether each question to the supervisor asked it to ignore what
        /// the census counts as other.
        var ignoringOther: [Bool] { lock.withLock { storedIgnoringOther } }

        /// The monitor's clock, moved by hand.
        func advance(_ seconds: TimeInterval) {
            lock.withLock { storedUptime += seconds }
        }
        var published: [RotorFSAgentRetirementCensus?] {
            lock.withLock { storedPublished }
        }
        var retirements: Int { lock.withLock { storedRetirements } }

        var probe: RotorFSAgentReplacementProbe {
            RotorFSAgentReplacementProbe(
                applicationIsGone: { [self] in
                    let gone = lock.withLock { storedGone }()
                    if gone { lock.withLock { storedGoneLooks += 1 } }
                    return gone
                },
                installedAgentHash: { [self] in
                    try lock.withLock {
                        storedReads += 1
                        return try storedInstalled.get()
                    }
                },
                validatedAgentHash: { [self] in
                    try lock.withLock {
                        storedValidations += 1
                        return try (storedValidated ?? storedInstalled).get()
                    }
                },
                validateApplication: { [self] in
                    if let failure = lock.withLock({ storedApplicationFailure }) {
                        throw failure
                    }
                })
        }

        func monitor(
            running: RotorFSRunningAgent,
            publish: (@Sendable (RotorFSAgentRetirementCensus?) -> Void)? = nil
        ) -> RotorFSAgentRetirementMonitor {
            RotorFSAgentRetirementMonitor(
                running: running, probe: probe,
                closeIfIdle: { [self] ignoringOther in
                    lock.withLock {
                        storedFences += 1
                        storedIgnoringOther.append(ignoringOther)
                        return storedAdmissions.count > 1
                            ? storedAdmissions.removeFirst()
                            : storedAdmissions.first ?? .closed
                    }
                },
                publish: { [self] census in
                    lock.withLock { storedPublished.append(census) }
                    publish?(census)
                },
                retire: { [self] in lock.withLock { storedRetirements += 1 } },
                uptime: { [self] in lock.withLock { storedUptime } })
        }
    }

    /// An Agent started from `RotorFS.app` in `root`, which is the
    /// installed place unless `installed` names another.
    private static func runningAgent(
        hash: Data?, team: String? = "TEAMID1234", root: URL,
        installed: URL? = nil, watchedPaths: [String] = []
    ) -> RotorFSRunningAgent {
        let application = root.appendingPathComponent(
            "RotorFS.app", isDirectory: true)
        return RotorFSRunningAgent(
            code: RotorFSCodeIdentity(
                uniqueHash: hash, teamIdentifier: team,
                signingIdentifier: rotorFSAgentSigningIdentifier),
            agentBundleURL: application.appendingPathComponent(
                "Contents/Helpers/RotorFSAgent.app", isDirectory: true),
            applicationBundleURL: application,
            installedApplicationURL: installed ?? application,
            watchedPaths: watchedPaths)
    }

    /// Whether a replaced Agent retires, decided from the installed code:
    /// the decision table, the backoff, no retirement loop after the
    /// relaunch, and the waiting state the App's marker carries.
    private static func verifyAgentRetirementMonitor(root: URL) throws {
        let runningHash = Data(repeating: 0xA1, count: 20)
        let newerHash = Data(repeating: 0xB2, count: 20)
        let olderHash = Data(repeating: 0xC3, count: 20)
        let running = runningAgent(hash: runningHash, root: root)
        typealias Census = RotorFSAgentRetirementCensus

        // The same hash on disk is this Agent: nothing else is asked.
        var fixture = RetirementFixture(installed: runningHash)
        var monitor = fixture.monitor(running: running)
        try check(
            monitor.phase == .watching &&
                monitor.check() == RotorFSAgentRetirementMonitor.steadyInterval &&
                monitor.phase == .watching && fixture.validations == 0 &&
                fixture.fences == 0 && fixture.published.isEmpty,
            "the same unique hash keeps the Agent, validating nothing")

        // A different hash with a valid Agent and app is a replacement:
        // the supervisor is asked, and an idle one is retired at once.
        fixture.install(.success(newerHash))
        fixture.admit(.closed)
        try check(
            monitor.check() == nil && monitor.phase == .retired &&
                fixture.validations == 1 && fixture.fences == 1 &&
                fixture.retirements == 1 && fixture.published == [Census()],
            "a valid replacement of an idle Agent retires it, saying the update is finishing")
        try check(
            monitor.check() == nil && monitor.noteFileChange() == nil &&
                fixture.fences == 1 && fixture.retirements == 1,
            "retirement is final and happens once")

        // A downgrade is a replacement like any other.
        fixture = RetirementFixture(installed: olderHash)
        fixture.admit(.closed)
        monitor = fixture.monitor(running: running)
        try check(
            monitor.check() == nil && fixture.retirements == 1,
            "an older valid build dragged over this one retires it too")

        // A candidate that cannot be read inside an app that is there, is
        // invalid, partial, signed by another team or as another
        // identifier, or changing while it is validated, defers, with a
        // backoff from 1 s to 15 s. Its log line shows the status public,
        // the code-signing read's or a fixed one, and the reason private.
        func unavailable(_ detail: String, _ status: OSStatus) -> Error {
            RotorFSCodeSigningError.unavailable(detail, status: status)
        }
        let deferrals: [(String, Int, () -> Void)] = [
            ("unreadable", Int(errSecCSUnsigned), {
                fixture.install(.failure(unavailable(
                    "Could not inspect RotorFSAgent.app (status -67062).",
                    errSecCSUnsigned)))
            }),
            ("invalid", Int(errSecCSSignatureFailed), {
                fixture.install(.success(newerHash), validated: .failure(
                    unavailable("invalid signature", errSecCSSignatureFailed)))
            }),
            ("partial", Int(errSecCSBadResource), {
                fixture.install(.success(newerHash), applicationFailure:
                    unavailable("a sealed resource is missing", errSecCSBadResource))
            }),
            ("wrong team", Int(errSecCSReqFailed), {
                fixture.install(.success(newerHash), validated: .failure(
                    unavailable("does not satisfy the team requirement", errSecCSReqFailed)))
            }),
            ("wrong identifier", Int(errSecCSReqFailed), {
                fixture.install(.success(newerHash), validated: .failure(
                    unavailable("does not satisfy the identifier requirement", errSecCSReqFailed)))
            }),
            ("changed under validation",
             RotorFSAgentRetirementMonitor.changedWhileValidatedStatus, {
                fixture.install(.success(newerHash), validated: .success(olderHash))
            }),
        ]
        // Each deferral hands the monitor's test observer the status and
        // reason its log line carries, once as it enters the deferral.
        let reported = Mutex<[(status: Int, reason: String)]>([])
        for (name, _, install) in deferrals {
            fixture = RetirementFixture(installed: runningHash)
            monitor = fixture.monitor(running: running)
            monitor.deferralTestObserver = { status, reason in
                reported.withLock { $0.append((status, reason)) }
            }
            install()
            let delays = (0..<6).map { _ in monitor.check() }
            try check(
                delays == [1, 2, 4, 8, 15, 15] && monitor.phase == .deferred &&
                    fixture.fences == 0 && fixture.retirements == 0 &&
                    fixture.published.isEmpty,
                "a \(name) candidate defers with a 1 s to 15 s backoff and never closes the supervisor")
        }
        let statuses = reported.withLock { $0.map(\.status) }
        try check(
            statuses == deferrals.map(\.1) &&
                reported.withLock { $0.allSatisfy { !$0.reason.isEmpty } },
            "each deferral reports its status and a reason once: \(statuses)")
        // The line shows the status public and the reason private.
        try check(
            try flattenedSource("Agent/RotorFSAgentRetirement.swift").contains(
                #""RotorFS.app changed on disk and does not validate yet; looking again shortly: status \(status, privacy: .public) \(reason, privacy: .private)")"#),
            "each deferral logs its status public and its reason private")

        // The candidate completes: the next look retires; and a file
        // event starts the backoff over after the settle delay.
        fixture = RetirementFixture(installed: runningHash)
        monitor = fixture.monitor(running: running)
        fixture.install(.success(newerHash), applicationFailure:
            RetirementFailure(detail: "copying"))
        _ = monitor.check()
        _ = monitor.check()
        try check(
            monitor.noteFileChange() == RotorFSAgentRetirementMonitor.settleDelay &&
                monitor.check() == 1,
            "a file event asks again after the settle delay, with the backoff starting over")
        fixture.install(.success(newerHash))
        fixture.admit(.busy(Census(localVolumes: 1)))
        try check(
            monitor.check() == RotorFSAgentRetirementMonitor.idleInterval &&
                monitor.phase == .waiting(Census(localVolumes: 1)) &&
                fixture.published == [Census(localVolumes: 1)],
            "a completed candidate leaves a busy Agent waiting, with its census published")

        // While waiting, an unchanged census is not published again, the
        // validated candidate is not validated again, and a changed
        // census is; a file event validates anew.
        let validationsWhileWaiting = fixture.validations
        fixture.admit(.busy(Census(localVolumes: 1)),
                      .busy(Census(inboundSessions: 2)))
        _ = monitor.check()
        _ = monitor.check()
        try check(
            fixture.published == [Census(localVolumes: 1),
                                  Census(inboundSessions: 2)] &&
                fixture.validations == validationsWhileWaiting &&
                monitor.phase == .waiting(Census(inboundSessions: 2)),
            "the marker changes only when the census does, and a validated candidate is not validated again")
        _ = monitor.noteFileChange()
        _ = monitor.check()
        try check(
            fixture.validations == validationsWhileWaiting + 1,
            "a file event while waiting validates the candidate again")

        // The original build put back: the Agent keeps running and its
        // marker goes.
        fixture.install(.success(runningHash))
        try check(
            monitor.check() == RotorFSAgentRetirementMonitor.steadyInterval &&
                monitor.phase == .watching &&
                fixture.published.last == .some(nil),
            "the running build reinstalled ends the wait and removes the marker")

        // A candidate that stops validating while the Agent waits drops
        // the marker until it validates again.
        fixture.install(.success(newerHash))
        fixture.admit(.busy(Census(other: 1)))
        _ = monitor.check()
        fixture.install(.success(newerHash), applicationFailure:
            RetirementFailure(detail: "copying again"))
        _ = monitor.noteFileChange()
        try check(
            monitor.check() == 1 && monitor.phase == .deferred &&
                fixture.published.suffix(2) == [Census(other: 1), nil],
            "a candidate that stops validating while the Agent waits defers and removes the marker")

        // The relaunched Agent runs what is on disk: the same hash, so
        // it never retires again, however often it looks.
        fixture = RetirementFixture(installed: newerHash)
        fixture.admit(.closed)
        monitor = fixture.monitor(
            running: runningAgent(hash: newerHash, root: root))
        for _ in 0..<5 { _ = monitor.check() }
        _ = monitor.noteFileChange()
        _ = monitor.check()
        try check(
            monitor.phase == .watching && fixture.fences == 0 &&
                fixture.retirements == 0 && fixture.validations == 0,
            "a relaunched Agent matches the installed build and never retires again")

        // An Agent already stopping is left to stop.
        fixture = RetirementFixture(installed: newerHash)
        fixture.admit(.stopping)
        monitor = fixture.monitor(running: running)
        try check(
            monitor.check() == nil && monitor.phase == .retired &&
                fixture.retirements == 0 && fixture.published.isEmpty,
            "an Agent already shutting down does not retire a second time")

        // Volumes here and sessions from other Macs keep a replaced Agent
        // for as long as they last. What the census counts as other keeps
        // it through the grace period, measured from the first count with
        // nothing else in it; then the supervisor is asked to ignore it.
        let grace = RotorFSAgentRetirementMonitor.otherGrace
        fixture = RetirementFixture(installed: newerHash)
        monitor = fixture.monitor(running: running)
        fixture.admit(.busy(Census(localVolumes: 1, other: 1)))
        _ = monitor.check()
        fixture.advance(grace * 2)
        _ = monitor.check()
        try check(
            fixture.ignoringOther == [false, false] &&
                fixture.retirements == 0,
            "a local volume keeps a replaced Agent however long it stays")
        fixture.admit(.busy(Census(other: 2)))
        _ = monitor.check()
        fixture.advance(grace - 1)
        _ = monitor.check()
        fixture.admit(.busy(Census(inboundSessions: 1, other: 2)))
        _ = monitor.check()
        fixture.admit(.busy(Census(other: 1)))
        _ = monitor.check()
        fixture.advance(grace - 1)
        _ = monitor.check()
        try check(
            fixture.ignoringOther.allSatisfy { !$0 } &&
                fixture.retirements == 0 &&
                monitor.phase == .waiting(Census(other: 1)),
            "what the census counts as other keeps the Agent through the grace period, which a session in between starts over")
        fixture.advance(1)
        fixture.admit(.closed)
        try check(
            monitor.check() == nil && fixture.ignoringOther.last == true &&
                fixture.retirements == 1 && monitor.phase == .retired &&
                fixture.published.last == .some(Census()),
            "once only what the census counts as other has held the Agent past the grace period, it retires anyway")
        fixture = RetirementFixture(installed: newerHash)
        monitor = fixture.monitor(running: running)
        fixture.admit(.busy(Census(other: 1)))
        _ = monitor.check()
        fixture.advance(grace)
        fixture.admit(.busy(Census(localVolumes: 1)))
        _ = monitor.check()
        fixture.admit(.busy(Census(other: 1)))
        _ = monitor.check()
        try check(
            fixture.ignoringOther == [false, true, false] &&
                fixture.retirements == 0,
            "a volume mounted at the end of the grace period still keeps the Agent, and the grace starts over")

        // A running image whose file was replaced before its hash could be
        // read has no hash: any installed build that validates replaces
        // it, even one claiming the hash it launched with, and anything
        // else defers as for any Agent.
        let unknown = runningAgent(hash: nil, root: root)
        fixture = RetirementFixture(installed: runningHash)
        fixture.admit(.closed)
        monitor = fixture.monitor(running: unknown)
        try check(
            monitor.phase == .watching && monitor.check() == nil &&
                fixture.validations == 1 && fixture.retirements == 1,
            "an Agent that never knew its own hash retires once a valid build is installed")
        fixture = RetirementFixture(installed: newerHash)
        fixture.install(.success(newerHash), validated: .failure(
            RetirementFailure(detail: "invalid signature")))
        monitor = fixture.monitor(running: unknown)
        try check(
            monitor.check() == 1 && monitor.phase == .deferred &&
                fixture.fences == 0 && fixture.retirements == 0,
            "an Agent that never knew its own hash defers on an invalid candidate")

        // No team identifier at startup: the feature is off.
        fixture = RetirementFixture(installed: newerHash)
        monitor = fixture.monitor(
            running: runningAgent(hash: runningHash, team: nil, root: root))
        try check(
            monitor.phase == .disabled && monitor.check() == nil &&
                monitor.noteFileChange() == nil && fixture.reads == 0 &&
                fixture.fences == 0 && fixture.retirements == 0,
            "an ad hoc or unsigned Agent never retires")
        try check(
            fixture.monitor(running: runningAgent(
                hash: nil, team: nil, root: root)).phase == .disabled,
            "nor does one with neither a hash nor a team")
    }

    /// The marker the waiting Agent leaves for the App: written whole with
    /// mode 0600, rewritten when its census changes, gone when the Agent
    /// exits or the next one starts, and believed only for a live process.
    private static func verifyServiceUpdateMarker(root: URL) throws {
        let directory = root.appendingPathComponent(
            "update-marker", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(
            RotorFSServiceUpdateMarker.fileName)
        try check(
            RotorFSServiceUpdateMarker.fileName ==
                "\(rotorFSAgentLabel).update.json",
            "the marker is named after the Agent's launchd label")
        let clock = RotorFSRetirementClock()
        let publish = RotorFSAgentRetirementMonitor.marker(
            at: url, processIdentifier: getpid(), now: { clock.now })
        let alive: (pid_t) -> Bool = { _ in true }

        publish(RotorFSAgentRetirementCensus(localVolumes: 2, other: 1))
        var information = stat()
        try check(
            lstat(url.path, &information) == 0 &&
                information.st_mode & 0o777 == 0o600 &&
                information.st_mode & S_IFMT == S_IFREG,
            "the marker is a regular file of mode 0600")
        let first = RotorFSServiceUpdateMarker.read(
            at: url, isProcessAlive: alive)
        try check(
            first == RotorFSServiceUpdateMarker(
                pid: getpid(),
                census: RotorFSAgentRetirementCensus(localVolumes: 2, other: 1),
                updatedAt: clock.now),
            "the marker holds the pid, the census and the time")
        let encoded = try String(contentsOf: url, encoding: .utf8)
        try check(
            encoded.contains("\"pid\":\(getpid())") &&
                encoded.contains("\"localVolumes\":2") &&
                encoded.contains("\"inboundSessions\":0") &&
                encoded.contains("\"other\":1") &&
                encoded.contains("\"updatedAt\":\""),
            "the marker is small JSON with the counts by name")
        try check(
            (try FileManager.default.contentsOfDirectory(atPath: directory.path))
                == [RotorFSServiceUpdateMarker.fileName],
            "the write leaves no temporary file behind")

        clock.advance(10)
        publish(RotorFSAgentRetirementCensus(inboundSessions: 1))
        try check(
            RotorFSServiceUpdateMarker.read(at: url, isProcessAlive: alive)
                == RotorFSServiceUpdateMarker(
                    pid: getpid(),
                    census: RotorFSAgentRetirementCensus(inboundSessions: 1),
                    updatedAt: clock.now),
            "a changed census rewrites the marker with its time")

        // The App believes a marker only while its process lives.
        try check(
            RotorFSServiceUpdateMarker.read(
                at: url, isProcessAlive: { _ in false }) == nil &&
                RotorFSServiceUpdateMarker.processIsAlive(getpid()) &&
                !RotorFSServiceUpdateMarker.processIsAlive(0) &&
                RotorFSServiceUpdateMarker.read(at: url) != nil,
            "a marker whose process is gone is ignored")

        // At exit the Agent removes its own marker and nobody else's.
        RotorFSServiceUpdateMarker.removeIfOwned(at: url, by: getpid() + 1)
        try check(FileManager.default.fileExists(atPath: url.path),
                  "an exiting Agent leaves another process's marker")
        publish(nil)
        try check(!FileManager.default.fileExists(atPath: url.path),
                  "an Agent that stops waiting removes its own marker")

        // A marker is believed only in the boot it was written in: pids
        // start over at every boot, so one from an earlier boot that names
        // a live process names someone else.
        let boot = RotorFSServiceUpdateMarker.currentBootSession()
        try check(
            boot != nil && UUID(uuidString: boot ?? "") != nil &&
                RotorFSServiceUpdateMarker.currentBootSession() == boot,
            "this boot's session is read, the same each time")
        try RotorFSServiceUpdateMarker.write(
            RotorFSServiceUpdateMarker(
                pid: getpid(), census: RotorFSAgentRetirementCensus(),
                updatedAt: clock.now, bootSession: UUID().uuidString),
            to: url)
        try check(
            RotorFSServiceUpdateMarker.read(at: url, isProcessAlive: alive) == nil,
            "a marker from another boot is ignored, though its pid is alive")
        try RotorFSServiceUpdateMarker.write(
            RotorFSServiceUpdateMarker(
                pid: getpid(), census: RotorFSAgentRetirementCensus(),
                updatedAt: clock.now, bootSession: nil),
            to: url)
        try check(
            RotorFSServiceUpdateMarker.read(at: url, isProcessAlive: alive) == nil,
            "a marker with no boot is ignored")
        publish(RotorFSAgentRetirementCensus())
        try check(
            RotorFSServiceUpdateMarker.read(at: url, isProcessAlive: alive)?
                .bootSession == boot &&
                RotorFSServiceUpdateMarker.read(
                    at: url, isProcessAlive: alive,
                    bootSession: { nil }) == nil,
            "the waiting Agent writes this boot, and a reader that cannot read its own believes nothing")

        // At startup the Agent removes whatever marker is there: its own
        // pid in one means another boot, and one it cannot read goes too.
        RotorFSServiceUpdateMarker.remove(at: url)
        try check(!FileManager.default.fileExists(atPath: url.path),
                  "a starting Agent removes a marker naming its own pid")
        try RotorFSServiceUpdateMarker.write(
            RotorFSServiceUpdateMarker(
                pid: getpid() + 1, census: RotorFSAgentRetirementCensus(),
                updatedAt: clock.now), to: url)
        RotorFSServiceUpdateMarker.remove(at: url)
        try check(!FileManager.default.fileExists(atPath: url.path),
                  "a starting Agent removes a marker an earlier Agent left")
        try Data("not a marker".utf8).write(to: url)
        RotorFSServiceUpdateMarker.remove(at: url)
        try check(!FileManager.default.fileExists(atPath: url.path),
                  "a starting Agent removes a marker it cannot read")
        try Data(repeating: 0x20, count: 8_192).write(to: url)
        try check(
            RotorFSServiceUpdateMarker.read(at: url, isProcessAlive: alive) == nil,
            "a file too large to be a marker is not read as one")
        try FileManager.default.removeItem(at: directory)
    }

    /// The note an Agent started from a copy that is not installed leaves
    /// for the App: written whole with mode 0600, believed for this boot
    /// only, whether or not its process is alive, and gone once read, so
    /// the App registers the Agent again once per note.
    private static func verifyServiceStrayAgentMarker(root: URL) throws {
        let directory = root.appendingPathComponent(
            "stray-marker", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(
            RotorFSServiceStrayAgentMarker.fileName)
        try check(
            RotorFSServiceStrayAgentMarker.fileName ==
                "\(rotorFSAgentLabel).stray.json" &&
                RotorFSServiceStrayAgentMarker.fileName !=
                RotorFSServiceUpdateMarker.fileName,
            "the note is named after the Agent's launchd label, apart from the update marker")
        let boot = RotorFSServiceUpdateMarker.currentBootSession()
        try check(boot != nil, "this boot's session is read")

        // The Agent that wrote it has exited, as it has by the time the
        // App looks: the note holds all the same.
        let exited = RotorFSServiceStrayAgentMarker(pid: 0)
        try RotorFSServiceStrayAgentMarker.write(exited, to: url)
        var information = stat()
        try check(
            lstat(url.path, &information) == 0 &&
                information.st_mode & 0o777 == 0o600 &&
                information.st_mode & S_IFMT == S_IFREG &&
                (try FileManager.default.contentsOfDirectory(
                    atPath: directory.path)) == [url.lastPathComponent],
            "the note is a regular file of mode 0600, with no temporary file left")
        try check(
            RotorFSServiceStrayAgentMarker.consume(at: url) == exited &&
                !FileManager.default.fileExists(atPath: url.path),
            "a note from this boot is read once its Agent has exited, and goes as it is read")
        try check(RotorFSServiceStrayAgentMarker.consume(at: url) == nil,
                  "with the note gone there is nothing to act on")

        // launchd loads the job afresh at every login: a note from another
        // boot, or one this process cannot place in a boot, goes unread.
        try RotorFSServiceStrayAgentMarker.write(
            RotorFSServiceStrayAgentMarker(bootSession: UUID().uuidString),
            to: url)
        try check(
            RotorFSServiceStrayAgentMarker.consume(at: url) == nil &&
                !FileManager.default.fileExists(atPath: url.path),
            "a note from another boot is removed unread")
        try RotorFSServiceStrayAgentMarker.write(
            RotorFSServiceStrayAgentMarker(), to: url)
        try check(
            RotorFSServiceStrayAgentMarker.consume(
                at: url, bootSession: { nil }) == nil,
            "a reader that cannot read its own boot believes no note")
        try Data("not a note".utf8).write(to: url)
        try check(
            RotorFSServiceStrayAgentMarker.consume(at: url) == nil &&
                !FileManager.default.fileExists(atPath: url.path),
            "a file that is not a note is removed unread")

        // An Agent that starts as the installed copy removes the note.
        try RotorFSServiceStrayAgentMarker.write(
            RotorFSServiceStrayAgentMarker(), to: url)
        RotorFSServiceStrayAgentMarker.remove(at: url)
        try check(!FileManager.default.fileExists(atPath: url.path),
                  "an installed Agent removes the note")
    }

    /// The code-signing reads over a real signature: this test executable,
    /// which the linker signed ad hoc, so it has a unique hash and no team.
    private static func verifyRetirementCodeSigning(root: URL) throws {
        let running = try RotorFSCodeSigning.runningCodeIdentity()
        guard let runningHash = running.uniqueHash else {
            throw TestFailure(description: "Failed: the running code's unique hash is read")
        }
        try check(
            !runningHash.isEmpty && running.teamIdentifier == nil &&
                RotorFSCodeSigning.entitledTeamIdentifier() == nil,
            "the running code's unique hash is read, and an ad hoc build has no team")

        // What validating the running code said decides what it is: valid
        // reads its static code; a file replaced since it started leaves
        // the hash unknown and takes the team from the entitlements; any
        // other failure leaves the Agent without retirement.
        let signed = RotorFSCodeIdentity(
            uniqueHash: Data(repeating: 0xE5, count: 20),
            teamIdentifier: "TEAMID1234",
            signingIdentifier: rotorFSAgentSigningIdentifier)
        let unreadStatic: () throws -> RotorFSCodeIdentity = {
            throw RetirementFailure(detail: "the file is the replacement")
        }
        try check(
            try RotorFSCodeSigning.runningCodeIdentity(
                validityStatus: errSecSuccess, staticIdentity: { signed },
                entitledTeam: { "OTHERTEAM1" }) == signed &&
                (try RotorFSCodeSigning.runningCodeIdentity(
                    validityStatus: errSecCSStaticCodeChanged,
                    staticIdentity: unreadStatic,
                    entitledTeam: { "TEAMID1234" })) ==
                    RotorFSCodeIdentity(
                        uniqueHash: nil, teamIdentifier: "TEAMID1234",
                        signingIdentifier: nil),
            "a running file replaced since launch has no hash and its entitled team")
        // A failed read's error is the status it failed with, in a fixed
        // domain: what a log shows public beside the private description.
        var invalid: NSError?
        do {
            _ = try RotorFSCodeSigning.runningCodeIdentity(
                validityStatus: errSecCSSignatureFailed,
                staticIdentity: { signed }, entitledTeam: { "TEAMID1234" })
        } catch { invalid = error as NSError }
        try check(
            invalid?.domain == "com.dev7a.RotorFS.CodeSigning" &&
                invalid?.code == Int(errSecCSSignatureFailed) &&
                invalid?.localizedDescription ==
                    "The running code does not validate (status \(errSecCSSignatureFailed)).",
            "running code that fails validation for another reason is not read, and says its status: \(String(describing: invalid))")
        guard let executable = Bundle.main.executableURL else {
            throw TestFailure(description: "Failed: the test executable is known")
        }
        try check(
            try RotorFSCodeSigning.claimedUniqueHash(at: executable) ==
                runningHash,
            "the code on disk claims the running code's own hash")
        var refused: NSError?
        do {
            _ = try RotorFSCodeSigning.validatedUniqueHash(
                at: executable, teamIdentifier: "TEAMID1234",
                signingIdentifier: rotorFSAgentSigningIdentifier,
                checkingNestedCode: true)
        } catch { refused = error as NSError }
        try check(
            refused?.domain == "com.dev7a.RotorFS.CodeSigning" &&
                refused?.code == Int(errSecCSReqFailed),
            "code another team did not sign does not validate as the Agent, with Security's status: \(String(describing: refused))")
        var missing = false
        do {
            _ = try RotorFSCodeSigning.claimedUniqueHash(
                at: root.appendingPathComponent("Missing.app"))
        } catch { missing = true }
        try check(missing, "a missing bundle cannot be read")
        let partial = root.appendingPathComponent(
            "Partial.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(
            at: partial, withIntermediateDirectories: true)
        try Data("<plist version=\"1.0\"><dict/></plist>".utf8).write(
            to: partial.appendingPathComponent("Info.plist"))
        var unreadable = false
        do {
            _ = try RotorFSCodeSigning.claimedUniqueHash(
                at: partial.deletingLastPathComponent())
        } catch { unreadable = true }
        try check(unreadable, "a partly copied bundle cannot be read")

        // This process as an Agent: no team, so the feature is off, and
        // the live probe pinned to a team refuses its code.
        let agent = try RotorFSRunningAgent.current(bundle: .main)
        try check(
            agent.code == running &&
                agent.watchedPaths.first == executable.standardizedFileURL.path &&
                agent.watchedPaths.last == agent.applicationBundleURL.path,
            "the running Agent is read with its executable and the app around it among the watched paths")
        let pinned = RotorFSRunningAgent(
            code: RotorFSCodeIdentity(
                uniqueHash: running.uniqueHash, teamIdentifier: "TEAMID1234",
                signingIdentifier: running.signingIdentifier),
            agentBundleURL: executable, applicationBundleURL: executable,
            installedApplicationURL: executable, watchedPaths: [])
        let probe = RotorFSAgentReplacementProbe.live(pinned)
        var probeRefused = false
        do { _ = try probe.validatedAgentHash() } catch { probeRefused = true }
        try check(
            try probe.installedAgentHash() == runningHash && probeRefused,
            "the live probe reads the claimed hash and pins validation to the startup team")
        let fixture = RetirementFixture(installed: runningHash)
        try check(
            fixture.monitor(running: agent).phase == .disabled,
            "this ad hoc build would never retire")
    }

    /// The file watches: an event on the Agent's executable makes the
    /// monitor look within the settle delay, and the watch is armed again
    /// on whatever file stands at the path afterwards.
    private static func verifyRetirementFileWatch(root: URL) throws {
        let directory = root.appendingPathComponent(
            "retirement-watch", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let watched = directory.appendingPathComponent("RotorFSAgent")
        try Data("first".utf8).write(to: watched)
        let hash = Data(repeating: 0xD4, count: 20)
        let fixture = RetirementFixture(installed: hash)
        let monitor = fixture.monitor(running: runningAgent(
            hash: hash, root: directory, watchedPaths: [watched.path]))
        // Each step waits for a watch to report the change it made, and
        // then for a look after that report, which arms the watches again,
        // so the next change meets a watch. A look the steady timer starts
        // is never taken for a reported change.
        let changes = RotorFSTestCounter()
        let looks = RotorFSTestCounter()
        let looksAtChange = RotorFSTestCounter()
        monitor.fileChangeTestObserver = {
            looksAtChange.set(looks.value)
            changes.add(1)
        }
        monitor.lookTestObserver = { looks.add(1) }
        func change(_ label: String, _ make: () throws -> Void) throws {
            let before = changes.value
            try make()
            try waitUntil("a watch reports \(label)") {
                changes.value > before
            }
            try waitUntil("\(label) is looked at and the watch armed again") {
                looks.value > looksAtChange.value
            }
        }
        monitor.start()
        try waitUntil("the monitor's first look") { looks.value >= 1 }

        try change("a write to the executable") {
            let handle = try FileHandle(forWritingTo: watched)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(" write".utf8))
            try handle.close()
        }
        // Replaced by a rename, as a copy that finishes does: the old
        // file goes, and the next event comes from the new one.
        try change("the replaced executable") {
            let replacement = directory.appendingPathComponent(
                ".RotorFSAgent.new")
            try Data("second".utf8).write(to: replacement)
            try check(rename(replacement.path, watched.path) == 0,
                      "the executable is replaced by a rename")
        }
        try change("a write to the new executable") {
            let handle = try FileHandle(forWritingTo: watched)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(" again".utf8))
            try handle.close()
        }
        try check(fixture.fences == 0 && fixture.validations == 0,
                  "file events on an unchanged build validate and retire nothing")
        withExtendedLifetime(monitor) {}
    }

    /// A validated hash is believed again only while the same files stand
    /// at the watched paths. A bundle moved aside and the same build copied
    /// in sends no event to the files watched in it, and the copy claims
    /// its hash before the rest of it has arrived, so a new file under the
    /// validated hash is validated again rather than retiring on a partial
    /// copy.
    private static func verifyRetirementValidatedFiles(root: URL) throws {
        typealias Census = RotorFSAgentRetirementCensus
        let directory = root.appendingPathComponent(
            "retirement-validated", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("RotorFSAgent")
        let information = directory.appendingPathComponent("Info.plist")
        try Data("agent".utf8).write(to: executable)
        try Data("plist".utf8).write(to: information)
        let runningHash = Data(repeating: 0xA1, count: 20)
        let newerHash = Data(repeating: 0xB2, count: 20)
        let fixture = RetirementFixture(installed: newerHash)
        let monitor = fixture.monitor(running: runningAgent(
            hash: runningHash, root: directory,
            watchedPaths: [executable.path, information.path]))
        fixture.admit(.busy(Census(localVolumes: 1)))
        _ = monitor.check()
        _ = monitor.check()
        try check(
            fixture.validations == 1 &&
                monitor.phase == .waiting(Census(localVolumes: 1)),
            "the same files at the watched paths keep the validated hash")

        let copy = directory.appendingPathComponent(".RotorFSAgent.copy")
        try Data("agent".utf8).write(to: copy)
        try check(rename(copy.path, executable.path) == 0,
                  "the executable is replaced by another file")
        fixture.install(.success(newerHash), validated: .failure(
            RetirementFailure(detail: "a sealed resource is missing")))
        fixture.admit(.closed)
        try check(
            monitor.check() == 1 && monitor.phase == .deferred &&
                fixture.validations == 2 && fixture.retirements == 0,
            "a new file under the validated hash is validated again, and a partial copy defers")
        fixture.install(.success(newerHash))
        try check(
            monitor.check() == nil && fixture.validations == 3 &&
                fixture.retirements == 1,
            "the copy validates once complete, and the idle Agent retires")
    }

    /// An app that is gone and stays gone was uninstalled: the Agent stops
    /// after the grace, whatever is in use. One that comes back within the
    /// grace is decided as any app at that place is.
    private static func verifyRetirementUninstall(root: URL) throws {
        typealias Census = RotorFSAgentRetirementCensus
        let runningHash = Data(repeating: 0xA1, count: 20)
        let newerHash = Data(repeating: 0xB2, count: 20)
        let running = runningAgent(hash: runningHash, root: root)
        let grace = RotorFSAgentRetirementMonitor.uninstallGrace
        let interval = RotorFSAgentRetirementMonitor.missingInterval

        // Removed, with nothing in its place: the Agent looks every second
        // without inspecting anything or asking the supervisor, and stops
        // once the grace has passed.
        var fixture = RetirementFixture(installed: runningHash)
        var monitor = fixture.monitor(running: running)
        _ = monitor.check()
        let readsBefore = fixture.reads
        fixture.setGone(true)
        try check(
            monitor.check() == interval && monitor.phase == .missing &&
                fixture.reads == readsBefore && fixture.fences == 0 &&
                fixture.retirements == 0,
            "an app that is gone is looked for every second, inspecting nothing")
        fixture.advance(grace - interval / 2)
        try check(
            monitor.check() == interval / 2 && monitor.phase == .missing &&
                fixture.retirements == 0,
            "the last look is due when the grace ends")
        fixture.advance(interval / 2)
        try check(
            monitor.check() == nil && monitor.phase == .uninstalled &&
                fixture.retirements == 1 && fixture.fences == 0 &&
                fixture.published.isEmpty,
            "an app gone for the whole grace stops the Agent without a census or a marker")
        try check(
            monitor.check() == nil && monitor.noteFileChange() == nil &&
                fixture.retirements == 1,
            "the stop is final and happens once")

        // Something in use does not hold an uninstalled Agent, and a
        // waiting one drops its marker as soon as the app is gone.
        fixture = RetirementFixture(installed: newerHash)
        monitor = fixture.monitor(running: running)
        fixture.admit(.busy(Census(localVolumes: 1, inboundSessions: 2)))
        _ = monitor.check()
        let fencesWhileWaiting = fixture.fences
        fixture.setGone(true)
        _ = monitor.check()
        try check(
            monitor.phase == .missing &&
                fixture.published == [Census(localVolumes: 1, inboundSessions: 2), nil],
            "a replaced Agent whose app then goes removes its marker")
        fixture.advance(grace)
        try check(
            monitor.check() == nil && monitor.phase == .uninstalled &&
                fixture.retirements == 1 && fixture.fences == fencesWhileWaiting,
            "volumes and sessions do not hold an Agent whose app was uninstalled")

        // The same build back within the grace, as a Put Back from the
        // Trash does: the Agent keeps running, and a later absence starts
        // the grace over.
        fixture = RetirementFixture(installed: runningHash)
        monitor = fixture.monitor(running: running)
        _ = monitor.check()
        fixture.setGone(true)
        _ = monitor.check()
        fixture.advance(grace - interval)
        fixture.setGone(false)
        try check(
            monitor.check() == RotorFSAgentRetirementMonitor.steadyInterval &&
                monitor.phase == .watching && fixture.validations == 0,
            "the same build put back within the grace keeps the Agent")
        fixture.advance(grace * 3)
        _ = monitor.check()
        fixture.setGone(true)
        _ = monitor.check()
        fixture.advance(grace - interval)
        try check(
            monitor.check() == interval && monitor.phase == .missing &&
                fixture.retirements == 0,
            "an app gone again gets the whole grace again")

        // A replacement within the grace is a replacement: a busy Agent
        // waits for as long as what it waits for lasts, past the grace,
        // and an idle one retires.
        fixture = RetirementFixture(installed: runningHash)
        monitor = fixture.monitor(running: running)
        _ = monitor.check()
        fixture.setGone(true)
        _ = monitor.check()
        fixture.advance(grace - interval)
        fixture.setGone(false)
        fixture.install(.success(newerHash))
        fixture.admit(.busy(Census(inboundSessions: 1)))
        try check(
            monitor.check() == RotorFSAgentRetirementMonitor.idleInterval &&
                monitor.phase == .waiting(Census(inboundSessions: 1)) &&
                fixture.validations == 1,
            "a valid build in its place within the grace is a replacement")
        fixture.advance(grace * 3)
        _ = monitor.check()
        try check(
            monitor.phase == .waiting(Census(inboundSessions: 1)) &&
                fixture.retirements == 0,
            "a replaced Agent waits past the grace, as any replaced Agent does")
        fixture.admit(.closed)
        try check(
            monitor.check() == nil && monitor.phase == .retired &&
                fixture.retirements == 1 &&
                fixture.published == [Census(inboundSessions: 1), Census()],
            "the replaced Agent retires once nothing is in use")

        // A copy arriving within the grace is a partial candidate: it
        // defers, for as long as it takes, and the grace starts over if it
        // goes again.
        fixture = RetirementFixture(installed: runningHash)
        monitor = fixture.monitor(running: running)
        _ = monitor.check()
        fixture.setGone(true)
        _ = monitor.check()
        fixture.advance(grace - interval)
        fixture.setGone(false)
        fixture.install(.success(newerHash), applicationFailure:
            RetirementFailure(detail: "a sealed resource is missing"))
        try check(
            monitor.check() == RotorFSAgentRetirementMonitor.firstDeferral &&
                monitor.phase == .deferred,
            "a copy arriving within the grace defers")
        fixture.advance(grace * 3)
        _ = monitor.check()
        try check(
            monitor.phase == .deferred && fixture.retirements == 0,
            "a partial copy is not an uninstall, however long it takes")
        fixture.setGone(true)
        _ = monitor.check()
        fixture.advance(grace - interval)
        _ = monitor.check()
        try check(
            monitor.phase == .missing && fixture.retirements == 0,
            "an app gone after a partial copy gets the whole grace")
        fixture.advance(interval)
        try check(monitor.check() == nil && fixture.retirements == 1,
                  "and then stops the Agent")

        // An Agent whose app is not installed when it starts, as one
        // launchd started from the Trash, shares nothing; and stops after
        // the grace like any other.
        fixture = RetirementFixture(installed: runningHash)
        monitor = fixture.monitor(running: running)
        try check(monitor.sharesAtStartup() && monitor.check() ==
                    RotorFSAgentRetirementMonitor.steadyInterval,
                  "an Agent whose app is installed shares, and keeps watching")
        fixture = RetirementFixture(installed: runningHash)
        monitor = fixture.monitor(running: running)
        fixture.setGone(true)
        try check(
            !monitor.sharesAtStartup() &&
                monitor.check() == interval && monitor.phase == .missing,
            "an Agent whose app is not installed at startup shares nothing, and waits out the grace")
        fixture.advance(grace)
        try check(monitor.check() == nil && fixture.retirements == 1,
                  "then it stops")

        // One that did not share and finds the installed app in place, by
        // its first look or once a copy completes, exits so launchd starts
        // it afresh, rather than going on without sharing.
        fixture = RetirementFixture(installed: runningHash)
        monitor = fixture.monitor(running: running)
        fixture.setGone(true)
        _ = monitor.sharesAtStartup()
        fixture.setGone(false)
        try check(
            monitor.check() == nil && monitor.phase == .retired &&
                fixture.retirements == 1 && fixture.fences == 0,
            "an Agent that did not share exits when the installed app is back by its first look")
        fixture = RetirementFixture(installed: runningHash)
        monitor = fixture.monitor(running: running)
        fixture.setGone(true)
        _ = monitor.sharesAtStartup()
        _ = monitor.check()
        fixture.setGone(false)
        fixture.install(.success(newerHash), applicationFailure:
            RetirementFailure(detail: "a sealed resource is missing"))
        try check(monitor.check() == RotorFSAgentRetirementMonitor.firstDeferral &&
                    fixture.retirements == 0,
                  "a copy still arriving defers")
        fixture.install(.success(runningHash))
        try check(
            monitor.check() == nil && monitor.phase == .retired &&
                fixture.retirements == 1,
            "and once it is the installed app, the Agent that did not share exits")

        // An Agent with no team never acts on its own, an uninstall
        // included.
        fixture = RetirementFixture(installed: runningHash)
        fixture.setGone(true)
        monitor = fixture.monitor(
            running: runningAgent(hash: runningHash, team: nil, root: root))
        fixture.advance(grace * 2)
        try check(
            monitor.sharesAtStartup() && monitor.check() == nil &&
                monitor.phase == .disabled && fixture.goneLooks == 0 &&
                fixture.retirements == 0,
            "an ad hoc or unsigned Agent shares and does not stop when its app is gone")
    }

    /// The live probe over real folders: an app moved to the Trash is
    /// gone before the Trash is emptied, and after; one put back is there;
    /// a copy the Agent started from in the Trash is not installed; and a
    /// path that cannot be read is not taken for gone.
    private static func verifyRetirementUninstallProbe(root: URL) throws {
        let directory = root.appendingPathComponent(
            "retirement-uninstall", isDirectory: true)
        let applications = directory.appendingPathComponent(
            "Applications", isDirectory: true)
        let trash = directory.appendingPathComponent(".Trash", isDirectory: true)
        let application = applications.appendingPathComponent(
            "RotorFS.app", isDirectory: true)
        let trashed = trash.appendingPathComponent("RotorFS.app", isDirectory: true)
        try FileManager.default.createDirectory(
            at: application.appendingPathComponent(
                "Contents/Helpers/RotorFSAgent.app/Contents/MacOS"),
            withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: trash, withIntermediateDirectories: true)
        defer {
            _ = chmod(applications.path, 0o755)
            try? FileManager.default.removeItem(at: directory)
        }
        let probe = RotorFSAgentReplacementProbe.live(runningAgent(
            hash: Data(repeating: 0xA1, count: 20), root: applications))
        try check(!probe.applicationIsGone(), "an installed app is there")
        try check(rename(application.path, trashed.path) == 0,
                  "the app is moved to the Trash")
        try check(probe.applicationIsGone(),
                  "an app in the Trash is gone, before the Trash is emptied")
        try check(rename(trashed.path, application.path) == 0,
                  "the app is put back")
        try check(!probe.applicationIsGone(), "an app put back is there")
        try check(rename(application.path, trashed.path) == 0,
                  "the app is moved to the Trash again")
        try FileManager.default.removeItem(at: trashed)
        try check(probe.applicationIsGone(),
                  "an app emptied from the Trash is gone")
        try FileManager.default.createDirectory(
            at: application, withIntermediateDirectories: true)

        // An Agent launchd started from a copy in the Trash, as it has at
        // login: that copy is not the installed app, whether or not one is
        // installed. A path that reaches the installed app another way, as
        // a firmlink does, is that app.
        let hash = Data(repeating: 0xA1, count: 20)
        try FileManager.default.createDirectory(
            at: trashed, withIntermediateDirectories: true)
        let fromTrash = RotorFSAgentReplacementProbe.live(runningAgent(
            hash: hash, root: trash, installed: application))
        try check(fromTrash.applicationIsGone(),
                  "a copy in the Trash is not installed, though the app is")
        try FileManager.default.removeItem(at: application)
        try check(fromTrash.applicationIsGone(),
                  "nor is it with no app installed")
        try FileManager.default.createDirectory(
            at: application, withIntermediateDirectories: true)
        let alias = directory.appendingPathComponent("Alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(
            at: alias, withDestinationURL: applications)
        let throughAlias = RotorFSAgentReplacementProbe.live(runningAgent(
            hash: hash, root: alias, installed: application))
        try check(!throughAlias.applicationIsGone(),
                  "the installed app reached through another path is installed")

        try check(chmod(applications.path, 0) == 0,
                  "the folder around the app is made unreadable")
        try check(!probe.applicationIsGone(),
                  "an app whose place cannot be read is not taken for gone")
    }

    /// The watch on the app itself: a drag to the Trash moves the app
    /// without touching the files inside it, and the monitor looks within
    /// the settle delay rather than at the next steady poll, then stops
    /// the Agent once the grace has passed.
    private static func verifyRetirementUninstallWatch(root: URL) throws {
        let directory = root.appendingPathComponent(
            "retirement-uninstall-watch", isDirectory: true)
        let application = directory.appendingPathComponent(
            "Applications/RotorFS.app", isDirectory: true)
        let agent = application.appendingPathComponent(
            "Contents/Helpers/RotorFSAgent.app", isDirectory: true)
        let executable = agent.appendingPathComponent("Contents/MacOS/RotorFSAgent")
        let information = agent.appendingPathComponent("Contents/Info.plist")
        let trash = directory.appendingPathComponent(".Trash", isDirectory: true)
        try FileManager.default.createDirectory(
            at: executable.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: trash, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("agent".utf8).write(to: executable)
        try Data("plist".utf8).write(to: information)
        let hash = Data(repeating: 0xD4, count: 20)
        let fixture = RetirementFixture(installed: hash)
        fixture.readGone(at: application)
        let monitor = fixture.monitor(running: RotorFSRunningAgent(
            code: RotorFSCodeIdentity(
                uniqueHash: hash, teamIdentifier: "TEAMID1234",
                signingIdentifier: rotorFSAgentSigningIdentifier),
            agentBundleURL: agent, applicationBundleURL: application,
            installedApplicationURL: application,
            watchedPaths: [executable.path, information.path, application.path]))
        monitor.start()
        try waitUntil("the monitor's first look") { fixture.reads == 1 }
        try check(
            rename(application.path,
                   trash.appendingPathComponent("RotorFS.app").path) == 0,
            "the app is moved to the Trash")
        try waitUntil("the move is looked at before the steady poll") {
            fixture.goneLooks >= 1
        }
        try check(fixture.retirements == 0,
                  "the Agent keeps running through the grace")
        fixture.advance(RotorFSAgentRetirementMonitor.uninstallGrace)
        try waitUntil("the Agent stops once the grace has passed") {
            fixture.retirements == 1
        }
        try check(fixture.fences == 0 && fixture.validations == 0,
                  "an uninstall asks the supervisor nothing and validates nothing")
        withExtendedLifetime(monitor) {}
    }

    /// The supervisor's census and its fence, in one step on its queue: an
    /// unreadable mount table, a local volume, a launch in flight and a
    /// session from another Mac each keep a replaced Agent; a share that
    /// only listens does not; and a start racing the fence finds it shut.
    private static func verifyRetirementCensus(
        root: URL, sharesURL: URL, connectionsURL: URL, bundledMockURL: URL
    ) throws {
        typealias Census = RotorFSAgentRetirementCensus
        let listening = RotorFSShareRecord(
            id: UUID(), name: "Retirement listener", path: root.path,
            port: 19_830, access: .readOnly, desiredState: .stopped)
        let racing = RotorFSShareRecord(
            id: UUID(), name: "Retirement race", path: root.path,
            port: 19_831, access: .readOnly, desiredState: .stopped)
        try write([listening, racing], to: sharesURL)
        try write([RotorFSConnectionRecord](), to: connectionsURL)
        let session = RotorFSServiceRuntimeSession(
            shareID: listening.id, trustID: UUID(),
            clientFingerprint: String(repeating: "d", count: 64),
            access: .readOnly, runtimeTransport: "rdma")
        setenv("ROTORFS_TEST_SERVICE_RUNTIME_SESSIONS",
               String(decoding: try JSONEncoder().encode([session]),
                      as: UTF8.self), 1)
        let savedSessions = ProcessInfo.processInfo.environment[
            "ROTORFS_TEST_SERVICE_RUNTIME_SESSIONS"]
        defer {
            if let savedSessions {
                setenv("ROTORFS_TEST_SERVICE_RUNTIME_SESSIONS", savedSessions, 1)
            } else {
                unsetenv("ROTORFS_TEST_SERVICE_RUNTIME_SESSIONS")
            }
        }
        let launchHold = RotorFSTestLaunchHold()
        let supervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(
                mockURL: bundledMockURL, launchHold: launchHold),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: bundledMockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
            connectionExactMountInspector: { _ in .absent })
        defer { supervisor.shutdown() }
        defer { launchHold.release() }
        // The reload below waits for its share to start again, which is
        // sure to come.
        supervisor.shareTransitionTimeoutOverride =
            TimeInterval(testEventGuardSeconds)
        let changes = RotorFSRetirementCounter()
        supervisor.retirementInputsChanged = { changes.increment() }

        try check(
            supervisor.closeForRetirementIfIdle(
                mountTable: { .unavailable("fixture") }) ==
                .busy(Census(other: 1)),
            "a mount table that cannot be read keeps the Agent")
        try check(supervisor.activate().success,
                  "the retirement fixture activates")
        let mine = UUID()
        let theirs = UUID()
        let volume = { (connection: UUID, point: String) in
            TLMountRecord(
                source: "rotorfs://connection/\(connection.uuidString)",
                fileSystemType: "rotorfs", mountPoint: point)
        }
        try check(
            supervisor.closeForRetirementIfIdle(
                mountTable: { .records([volume(mine, "/Volumes/A"),
                                        volume(mine, "/Volumes/A 1")]) }) ==
                .busy(Census(localVolumes: 1)),
            "this user's RotorFS volume keeps the Agent, counted once per connection")
        try check(
            supervisor.closeForRetirementIfIdle(
                ignoringOther: true,
                mountTable: { .records([volume(mine, "/Volumes/A")]) }) ==
                .busy(Census(localVolumes: 1)),
            "a volume keeps the Agent past the grace period too")
        try check(
            supervisor.closeForRetirementIfIdle(
                mountTable: { .records([
                    volume(mine, "/Volumes/A"),
                    volume(theirs, "/Volumes/Theirs"),
                    TLMountRecord(
                        source: "/dev/disk3s1", fileSystemType: "apfs",
                        mountPoint: "/"),
                ]) },
                isThisUsersVolume: {
                    $0.isRotorFS && $0.mountPoint != "/Volumes/Theirs"
                }) == .busy(Census(localVolumes: 1)),
            "another user's RotorFS volume and other file systems do not count")

        // The launch is held before it starts its server, so the census
        // reads it in flight however fast the server would be ready.
        launchHold.arm()
        _ = supervisor.startShare(id: listening.id)
        try check(launchHold.waitForEntry(),
                  "the listener's launch reaches its hold")
        guard case .busy(let launching) = supervisor.closeForRetirementIfIdle(
            mountTable: { .unavailable("fixture") }) else {
            throw TestFailure(description: "Failed: a launch in flight keeps the Agent")
        }
        try check(launching.other >= 2,
                  "a launch in flight keeps the Agent")
        launchHold.release()
        try waitUntil("the listener reports its session") {
            let status = supervisor.status().status.shares.first {
                $0.share.id == listening.id
            }
            return status?.state == .running &&
                status?.runtimeSessions == [session]
        }
        try check(
            supervisor.closeForRetirementIfIdle(
                mountTable: { .unavailable("fixture") }) ==
                .busy(Census(inboundSessions: 1, other: 1)) &&
                supervisor.closeForRetirementIfIdle(
                    ignoringOther: true,
                    mountTable: { .unavailable("fixture") }) ==
                    .busy(Census(inboundSessions: 1, other: 1)),
            "a session from another Mac keeps the Agent, past the grace period too")

        setenv("ROTORFS_TEST_SERVICE_RUNTIME_SESSIONS", "[]", 1)
        let changesBeforeRestart = changes.count
        try check(supervisor.reloadShare(id: listening.id).success,
                  "the listener restarts without its session")
        try waitUntil("the listener only listens") {
            let status = supervisor.status().status.shares.first {
                $0.share.id == listening.id
            }
            return status?.state == .running && status?.runtimeSessions == []
        }
        try check(changes.count > changesBeforeRestart,
                  "the supervisor reports a share's runtime and sessions changing")
        try check(
            supervisor.closeForRetirementIfIdle(
                mountTable: { .unavailable("fixture") }) ==
                .busy(Census(other: 1)),
            "a share that only listens is not in use")

        // A configuration verb of the App's keeps the Agent until it has
        // really ended on the inventory queue, past the deadline its reply
        // gave up at, and its end is news to the monitor. The Agent's own
        // reads, as in the share reload above, end before their caller
        // returns and leave nothing counted.
        let verbStarted = root.appendingPathComponent(
            "retirement-verb-started")
        let verbRelease = root.appendingPathComponent(
            "retirement-verb-release")
        try check(mkfifo(verbRelease.path, 0o600) == 0,
                  "create the configuration verb gate")
        setenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND", "connection remove", 1)
        setenv("ROTORFS_TEST_HOSTED_BLOCK_STARTED", verbStarted.path, 1)
        setenv("ROTORFS_TEST_HOSTED_BLOCK_RELEASE", verbRelease.path, 1)
        defer {
            releaseTestFIFO(verbRelease, timeout: .nanoseconds(0))
            unsetenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND")
            unsetenv("ROTORFS_TEST_HOSTED_BLOCK_STARTED")
            unsetenv("ROTORFS_TEST_HOSTED_BLOCK_RELEASE")
        }
        supervisor.inventoryTimeoutOverride = .milliseconds(200)
        let verbAnswered = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = supervisor.removeConnection(id: UUID())
            verbAnswered.signal()
        }
        try waitUntil("the configuration verb reaches its gate") {
            FileManager.default.fileExists(atPath: verbStarted.path)
        }
        try check(
            supervisor.closeForRetirementIfIdle(
                mountTable: { .records([]) }) == .busy(Census(other: 1)),
            "a configuration verb in flight keeps the Agent")
        try check(
            verbAnswered.wait(timeout: .now() + testEventGuard) == .success,
            "the held configuration verb answers at its deadline")
        supervisor.inventoryTimeoutOverride = nil
        try check(
            supervisor.closeForRetirementIfIdle(
                mountTable: { .records([]) }) == .busy(Census(other: 1)),
            "a configuration verb abandoned at its deadline keeps the Agent until it ends")
        let changesBeforeVerbEnds = changes.count
        try check(releaseTestFIFO(verbRelease),
                  "release the configuration verb")
        unsetenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND")
        try waitUntil("the configuration verb ends") {
            supervisor.closeForRetirementIfIdle(
                mountTable: { .unavailable("fixture") }) ==
                .busy(Census(other: 1))
        }
        // The count drops just before the news goes out.
        try waitUntil("the supervisor reports a configuration verb ending") {
            changes.count > changesBeforeVerbEnds
        }

        // A share access change reads and writes the configuration through
        // the provider, not the inventory queue, so it is counted as a
        // whole: held at its first read, before it pauses the share, it
        // alone keeps the Agent.
        let accessStarted = root.appendingPathComponent(
            "retirement-access-started")
        let accessRelease = root.appendingPathComponent(
            "retirement-access-release")
        try check(mkfifo(accessRelease.path, 0o600) == 0,
                  "create the share access change gate")
        setenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND", "share list", 1)
        setenv("ROTORFS_TEST_HOSTED_BLOCK_STARTED", accessStarted.path, 1)
        setenv("ROTORFS_TEST_HOSTED_BLOCK_RELEASE", accessRelease.path, 1)
        defer {
            unsetenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND")
            releaseTestFIFO(accessRelease, timeout: .nanoseconds(0))
        }
        let accessAnswered = DispatchSemaphore(value: 0)
        let accessSaved = Mutex<RotorFSWireAccess?>(nil)
        DispatchQueue.global().async {
            let access = supervisor.changeShareAccess(
                id: listening.id, access: .readWrite).value?.access
            accessSaved.withLock { $0 = access }
            accessAnswered.signal()
        }
        try waitUntil("the share access change reaches its gate") {
            FileManager.default.fileExists(atPath: accessStarted.path)
        }
        try check(
            supervisor.closeForRetirementIfIdle(
                mountTable: { .records([]) }) == .busy(Census(other: 1)),
            "a share access change in flight keeps the Agent")
        unsetenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND")
        try check(releaseTestFIFO(accessRelease),
                  "release the share access change")
        try check(
            accessAnswered.wait(timeout: .now() + testEventGuard) == .success &&
                accessSaved.withLock { $0 } == .readWrite,
            "the held share access change commits and answers")
        try waitUntil("the listener only listens again") {
            let status = supervisor.status().status.shares.first {
                $0.share.id == listening.id
            }
            return status?.state == .running && status?.runtimeSessions == []
        }

        // The fence and a start racing it: the start waits for the
        // census's step on the queue and finds the Agent closed.
        let racingStartFinished = DispatchSemaphore(value: 0)
        let admission = supervisor.closeForRetirementIfIdle(mountTable: {
            DispatchQueue.global().async {
                _ = supervisor.startShare(id: racing.id)
                racingStartFinished.signal()
            }
            return .records([])
        })
        try check(admission == .closed,
                  "an Agent with nothing in use closes for retirement")
        try check(
            racingStartFinished.wait(timeout: .now() + testEventGuard) == .success,
            "the racing start finishes after the fence")
        try check(
            supervisor.status().status.shares.first {
                $0.share.id == racing.id
            }?.processIdentifier == nil,
            "a start racing the fence cannot launch a runtime")
        try check(
            supervisor.closeForRetirementIfIdle(mountTable: { .records([]) }) ==
                .stopping,
            "a closed Agent answers that it is stopping")
        try check(
            supervisor.trustPeer(
                discoveryID: UUID(), expectation: .named("en7")
            ).error?.code == "service_shutting_down",
            "a trust verb after the fence is refused")
        try check(
            supervisor.removeConnection(id: UUID()).error?.code ==
                "service_shutting_down" &&
                supervisor.readiness().error?.code == "service_shutting_down",
            "a configuration verb after the fence is refused")
        try check(
            supervisor.changeShareAccess(
                id: listening.id, access: .readOnly).error?.code ==
                "service_shutting_down",
            "a share access change after the fence is refused")
        try waitUntil("the listener was asked to stop at the fence") {
            supervisor.status().status.shares.first {
                $0.share.id == listening.id
            }?.processIdentifier == nil
        }
        try check(
            supervisor.reload().success,
            "the Agent's own configuration reads still run after the fence")

        // Past the grace period, what the census counts as other no
        // longer keeps the Agent, here a mount table it cannot read,
        // except an operation whose caller still waits for it: a
        // configuration verb admitted just before the grace ran out keeps
        // the Agent until it answers, so the exit cannot cut it short. One
        // whose caller gave up at its deadline no longer does.
        try write([RotorFSShareRecord](), to: sharesURL)
        let lingering = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: bundledMockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: bundledMockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(),
            connectionExactMountInspector: { _ in .absent })
        defer { lingering.shutdown() }
        try check(lingering.activate().success,
                  "the lingering fixture activates")
        lingering.inventoryTimeoutOverride = heldInventoryDeadline
        let lingeringStarted = root.appendingPathComponent(
            "lingering-verb-started")
        let lingeringRelease = root.appendingPathComponent(
            "lingering-verb-release")
        try check(mkfifo(lingeringRelease.path, 0o600) == 0,
                  "create the lingering verb gate")
        setenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND", "connection remove", 1)
        setenv("ROTORFS_TEST_HOSTED_BLOCK_STARTED", lingeringStarted.path, 1)
        setenv("ROTORFS_TEST_HOSTED_BLOCK_RELEASE", lingeringRelease.path, 1)
        defer {
            unsetenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND")
            releaseTestFIFO(lingeringRelease, timeout: .nanoseconds(0))
        }
        let waitedAnswered = DispatchSemaphore(value: 0)
        let waitedCode = Mutex<String?>(nil)
        DispatchQueue.global().async {
            let code = lingering.removeConnection(id: UUID()).error?.code
            waitedCode.withLock { $0 = code }
            waitedAnswered.signal()
        }
        try waitUntil("the waited-for verb reaches its gate") {
            FileManager.default.fileExists(atPath: lingeringStarted.path)
        }
        try check(
            lingering.closeForRetirementIfIdle(
                mountTable: { .unavailable("fixture") }) ==
                .busy(Census(other: 2)) &&
                lingering.closeForRetirementIfIdle(
                    ignoringOther: true,
                    mountTable: { .unavailable("fixture") }) ==
                    .busy(Census(other: 2)),
            "a configuration verb whose caller still waits keeps the Agent past the grace period")
        // A second verb queues behind the held one, and its caller gives
        // up at its deadline while the verb waits to run.
        lingering.inventoryTimeoutOverride = .milliseconds(200)
        let abandonedAnswered = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = lingering.removeConnection(id: UUID())
            abandonedAnswered.signal()
        }
        try check(
            abandonedAnswered.wait(timeout: .now() + testEventGuard) == .success,
            "the queued verb answers at its deadline")
        try check(
            lingering.closeForRetirementIfIdle(
                ignoringOther: true,
                mountTable: { .unavailable("fixture") }) ==
                .busy(Census(other: 3)),
            "the verb whose caller still waits keeps the Agent beside one whose caller gave up")
        try FileManager.default.removeItem(at: lingeringStarted)
        try check(releaseTestFIFO(lingeringRelease),
                  "release the waited-for verb")
        try check(
            waitedAnswered.wait(timeout: .now() + testEventGuard) == .success &&
                waitedCode.withLock { $0 } == "not_found",
            "a configuration verb whose caller waited answers before the close")
        try waitUntil("the abandoned verb reaches its gate") {
            FileManager.default.fileExists(atPath: lingeringStarted.path)
        }
        try check(
            lingering.closeForRetirementIfIdle(
                ignoringOther: true,
                mountTable: { .unavailable("fixture") }) == .closed &&
                lingering.closeForRetirementIfIdle(
                    mountTable: { .records([]) }) == .stopping,
            "past the grace period a verb whose caller gave up no longer keeps the Agent, and the step still closes it")
        unsetenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND")
        try check(releaseTestFIFO(lingeringRelease),
                  "release the abandoned verb")
        try check(
            lingering.removeConnection(id: UUID()).error?.code ==
                "service_shutting_down",
            "a configuration verb after the close is refused")
    }

    private static func makeHostedMockBundle(
        root: URL, helperURL: URL
    ) throws -> URL {
        let fileManager = FileManager.default
        let executableDirectory = root.appendingPathComponent(
            "RotorFSSessionMock.app/Contents/MacOS", isDirectory: true)
        let resources = root.appendingPathComponent(
            "RotorFSSessionMock.app/Contents/Resources", isDirectory: true)
        try fileManager.createDirectory(
            at: executableDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(
            at: resources, withIntermediateDirectories: true)
        let mockURL = executableDirectory.appendingPathComponent("rotorfs")
        try fileManager.copyItem(at: helperURL, to: mockURL)
        try fileManager.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: mockURL.path)
        return mockURL
    }

    private static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    private static func telemetryPage(
        sessionID: UUID, read: UInt64, written: UInt64
    ) -> Data {
        var bytes = [UInt8](repeating: 0, count: 64)
        store(UInt64(0x5250_4654), width: 4, in: &bytes, at: 0)
        store(1, width: 4, in: &bytes, at: 4)
        store(64, width: 4, in: &bytes, at: 8)
        withUnsafeBytes(of: sessionID.uuid) { source in
            bytes.replaceSubrange(16..<32, with: source)
        }
        store(read, width: 8, in: &bytes, at: 32)
        store(written, width: 8, in: &bytes, at: 40)
        return Data(bytes)
    }

    private static func store(
        _ value: UInt64, width: Int, in bytes: inout [UInt8], at offset: Int
    ) {
        for index in 0..<width {
            bytes[offset + index] = UInt8(
                truncatingIfNeeded: value >> (index * 8))
        }
    }

    private static func commands(at url: URL) throws -> [String] {
        try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n").map(String.init)
    }

    private static func controlRequests(
        at url: URL
    ) throws -> [[String: Any]] {
        try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n").map { line in
                guard let value = try JSONSerialization.jsonObject(
                    with: Data(line.utf8)) as? [String: Any] else {
                    throw TestFailure(
                        description: "Invalid control request log entry")
                }
                return value
            }
    }

    /// A repository source with every run of whitespace folded to one
    /// space, so a pin on its text survives a reindent.
    private static func flattenedSource(
        _ relativePath: String
    ) throws -> String {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        return try String(
            contentsOf: repository.appendingPathComponent(relativePath),
            encoding: .utf8
        ).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func sourceSlice(
        _ value: String, from start: String, through end: String
    ) -> String {
        guard let startRange = value.range(of: start),
              let endRange = value.range(
                of: end, range: startRange.upperBound..<value.endIndex)
        else { return "" }
        return String(value[startRange.lowerBound..<endRange.lowerBound])
    }

    /// The in-process inventory hook is released by its writer's open(2),
    /// never by the end of file of the writer's close. On macOS a FIFO is
    /// an AF_UNIX socket pair, and a reader that enters read(2) while the
    /// last writer closes can sleep through that end of file. A writer held
    /// open makes the dependence deterministic: a hook that waits for end
    /// of file never returns while the writer is held.
    private static func verifyInventoryHookReleasesOnOpen(root: URL) throws {
        let started = root.appendingPathComponent("inventory-hook-started")
        let release = root.appendingPathComponent("inventory-hook-release")
        try check(mkfifo(release.path, 0o600) == 0,
                  "create the inventory hook gate")
        setenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND", "share list", 1)
        setenv("ROTORFS_TEST_HOSTED_BLOCK_STARTED", started.path, 1)
        setenv("ROTORFS_TEST_HOSTED_BLOCK_RELEASE", release.path, 1)
        var writer: Int32 = -1
        let returned = DispatchSemaphore(value: 0)
        defer {
            unsetenv("ROTORFS_TEST_HOSTED_BLOCK_COMMAND")
            unsetenv("ROTORFS_TEST_HOSTED_BLOCK_STARTED")
            unsetenv("ROTORFS_TEST_HOSTED_BLOCK_RELEASE")
            if writer >= 0 { Darwin.close(writer) }
            try? FileManager.default.removeItem(at: started)
            try? FileManager.default.removeItem(at: release)
        }
        DispatchQueue.global().async {
            // The call fails after its gate, since no fixture is set here;
            // only its return matters.
            _ = try? RotorFSTestInventoryProvider().listShares()
            returned.signal()
        }
        // The write-only open succeeds once the hook's reader is in open(2).
        try waitUntil("the inventory hook reaches its gate") {
            writer = Darwin.open(
                release.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
            return writer >= 0
        }
        try check(
            returned.wait(timeout: .now() + testEventGuard) == .success,
            "the inventory hook returns on its writer's open while the writer stays open")
    }

    private static func verifyFIFOGateRelease(root: URL) throws {
        let fifo = root.appendingPathComponent("late-reader-gate")
        try check(mkfifo(fifo.path, 0o600) == 0, "create late-reader gate")
        defer { try? FileManager.default.removeItem(at: fifo) }
        let refused = DispatchSemaphore(value: 0)
        let refusedOnce = RotorFSTestOneShot()
        let finished = DispatchGroup()
        let released = Mutex(false)
        finished.enter()
        DispatchQueue.global().async {
            let result = releaseTestFIFO(fifo) {
                if refusedOnce.claim() { refused.signal() }
            }
            released.withLock { $0 = result }
            finished.leave()
        }
        // The release has tried its open and found no reader, so it can
        // only still be waiting.
        try check(refused.wait(timeout: .now() + testEventGuard) == .success,
                  "the FIFO release finds no reader before the reader opens")
        try check(finished.wait(timeout: .now()) == .timedOut,
                  "a FIFO release cannot succeed without a reader")
        let descriptor = Darwin.open(fifo.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        try check(descriptor >= 0, "the delayed reader pairs with its release")
        defer { Darwin.close(descriptor) }
        try check(finished.wait(timeout: .now() + testEventGuard) == .success &&
                    released.withLock { $0 },
                  "the FIFO release waits for its delayed reader")
        var byte: UInt8 = 0
        try check(Darwin.read(descriptor, &byte, 1) == 0,
                  "the paired release reaches the reader as EOF")
    }

    /// Reset RotorFS…, as the Agent answers it. An inventory that fails
    /// because the configuration itself cannot be read says so in its own
    /// status field and in the catalog's words, and only then; the reset
    /// acts only in that state and only while nothing runs, and the store's
    /// own refusals come back as the catalog says them. A reset that went
    /// through answers with the empty inventory the reload after it read.
    private static func verifyConfigurationReset(
        share: RotorFSShareRecord, sharesURL: URL, connectionsURL: URL,
        bundledMockURL: URL
    ) throws {
        let savedShares = try Data(contentsOf: sharesURL)
        let savedConnections = try Data(contentsOf: connectionsURL)
        defer {
            try? savedShares.write(to: sharesURL)
            try? savedConnections.write(to: connectionsURL)
        }
        try write([RotorFSShareRecord](), to: sharesURL)
        try write([RotorFSConnectionRecord](), to: connectionsURL)
        let unreadable = RotorFSReportCode.rfs367
        let newer = RotorFSReportCode.rfs368
        let state = RotorFSTestConfigurationState()
        state.problem = .unreadable
        let supervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: bundledMockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: bundledMockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(configuration: state),
            connectionExactMountInspector: testExactMountIsPresent)
        var reply = supervisor.activate()
        try check(
            !reply.success &&
                reply.status.configurationProblem == .unreadable &&
                reply.status.inventoryError ==
                    "\(unreadable.message) \(unreadable.recovery)" &&
                reply.message == reply.status.inventoryError &&
                RotorFSReportCode.matching(
                    reply.status.inventoryError ?? "")?.code == "RFS-367",
            "an unreadable configuration is reported as one, in the catalog's words")
        let decoded = try RotorFSServiceCoding.decodeReply(
            RotorFSServiceCoding.encode(reply))
        try check(
            decoded.status.configurationProblem == .unreadable,
            "the configuration problem crosses XPC in the status")
        state.problem = .newerVersion
        reply = supervisor.reload()
        try check(
            reply.status.configurationProblem == .newerVersion &&
                reply.status.inventoryError ==
                    "\(newer.message) \(newer.recovery)",
            "a configuration from a newer RotorFS is reported as one")

        // A configuration nothing can read refuses every verb that needs
        // the inventory in the same words, with the reset as its remedy.
        state.problem = .unreadable
        reply = supervisor.reload()
        let gated = supervisor.readiness().error
        try check(
            gated?.code == "inventory_unavailable" &&
                gated?.message == unreadable.message &&
                gated?.recovery == unreadable.recovery,
            "a verb refused over an unreadable configuration does not name the reset")

        // A failure the file does not explain may pass, so it keeps its
        // own words and offers no reset — the file is not even asked
        // about, though it would answer that it cannot be read — and a
        // reset asked for anyway leaves the configuration alone. A verb
        // refused meanwhile asks for the moment the App takes to read the
        // Agent again.
        state.problem = nil
        state.answer = .unreadable
        for transient in [
            TLProductError.system(
                "The test configuration could not be read just now."),
            TLProductError.busy("The test configuration is busy just now."),
        ] {
            state.transientError = transient
            let queries = state.queries
            reply = supervisor.reload()
            try check(
                !reply.success && reply.status.configurationProblem == nil &&
                    reply.status.inventoryError ==
                        transient.localizedDescription &&
                    state.queries == queries,
                "a passing inventory failure asked about the file, or was reported as a configuration problem")
        }
        let waited = supervisor.readiness().error
        try check(
            waited?.code == "inventory_unavailable" &&
                waited?.message == RotorFSReportCode.rfs374.message &&
                waited?.recovery == RotorFSReportCode.rfs374.recovery,
            "a verb refused over a passing inventory failure does not ask for a moment's wait")
        reply = supervisor.resetUnreadableConfiguration()
        try check(
            !reply.success &&
                reply.message == RotorFSReportCode.rfs370.message &&
                reply.recovery == nil && state.resets == 0,
            "a reset with nothing unreadable reached the configuration")

        // The store asks the file again under its lock: a file that became
        // readable, a lease this Agent did not see, or a RotorFS volume
        // still mounted refuses there. Any other failure is said in the
        // catalog's words, not the store's.
        state.transientError = nil
        state.answer = nil
        state.problem = .unreadable
        reply = supervisor.reload()
        try check(reply.status.configurationProblem == .unreadable,
                  "the configuration problem is reported again")
        state.resetError = TLConfigurationResetRefusal.configurationReadable
        reply = supervisor.resetUnreadableConfiguration()
        try check(
            !reply.success &&
                reply.message == RotorFSReportCode.rfs370.message &&
                state.resets == 1,
            "a configuration the store found readable is not said as the catalog says it")
        state.resetError = TLProductError.staleState("a lease is held")
        reply = supervisor.resetUnreadableConfiguration()
        try check(
            !reply.success &&
                reply.message == RotorFSReportCode.rfs369.message &&
                reply.recovery == RotorFSReportCode.rfs369.recovery &&
                state.resets == 2,
            "a held lease is not said as the catalog says it")
        state.resetError = TLConfigurationResetRefusal.volumesMounted
        reply = supervisor.resetUnreadableConfiguration()
        try check(
            !reply.success &&
                reply.message == RotorFSReportCode.rfs371.message &&
                reply.recovery == RotorFSReportCode.rfs371.recovery &&
                state.resets == 3,
            "a mounted volume is not said as the catalog says it")
        state.resetError = TLProductError.system(
            "Could not protect the configuration directory: Operation not permitted")
        reply = supervisor.resetUnreadableConfiguration()
        try check(
            !reply.success &&
                reply.message == RotorFSReportCode.rfs373.message &&
                reply.recovery == RotorFSReportCode.rfs373.recovery &&
                state.resets == 4 &&
                reply.status.configurationProblem == .unreadable,
            "a reset that failed said the store's own words, or forgot the problem")

        state.resetError = nil
        reply = supervisor.resetUnreadableConfiguration()
        try check(
            reply.success && state.resets == 5 &&
                reply.message == RotorFSShareSupervisor.configurationResetMessage &&
                reply.status.inventoryError == nil &&
                reply.status.configurationProblem == nil &&
                reply.status.shares.isEmpty &&
                reply.status.connections.isEmpty,
            "a reset did not answer with the empty inventory after it")
        reply = supervisor.resetUnreadableConfiguration()
        try check(
            !reply.success &&
                reply.message == RotorFSReportCode.rfs370.message &&
                state.resets == 5,
            "a second reset reached a configuration that reads")

        // A reset in flight keeps a replaced Agent, counted once as the
        // reset, though it runs on the inventory queue. Its end lets the
        // Agent close.
        state.problem = .unreadable
        reply = supervisor.reload()
        try check(reply.status.configurationProblem == .unreadable,
                  "the configuration problem is reported for the held reset")
        let resetStarted = DispatchSemaphore(value: 0)
        let resetRelease = DispatchSemaphore(value: 0)
        state.resetHold = {
            resetStarted.signal()
            resetRelease.wait()
        }
        let heldReset = RotorFSServiceReplyCollector()
        let heldResetFinished = DispatchGroup()
        heldResetFinished.enter()
        DispatchQueue.global().async {
            heldReset.append(supervisor.resetUnreadableConfiguration())
            heldResetFinished.leave()
        }
        try check(resetStarted.wait(timeout: .now() + testEventGuard) == .success,
                  "the held reset reaches the configuration")
        state.resetHold = nil
        let census = supervisor.closeForRetirementIfIdle(
            mountTable: { .records([]) })
        resetRelease.signal()
        try check(census == .busy(RotorFSAgentRetirementCensus(other: 1)),
                  "a reset in flight keeps a replaced Agent, counted once")
        try check(
            heldResetFinished.wait(timeout: .now() + testEventGuard) == .success &&
                heldReset.snapshot.first?.success == true &&
                state.resets == 6,
            "the held reset finishes")
        try check(
            supervisor.closeForRetirementIfIdle(
                mountTable: { .records([]) }) == .closed,
            "an Agent closes for retirement once its reset has ended")
        supervisor.shutdown()

        // A configuration that goes bad under a running share is not reset
        // under it: the Agent refuses before it asks the store.
        try write([share], to: sharesURL)
        let runningState = RotorFSTestConfigurationState()
        let runningSupervisor = RotorFSShareSupervisor(
            hostedShareLauncher: RotorFSTestHostedShareLauncher(mockURL: bundledMockURL),
            hostedConnectionLauncher: RotorFSTestHostedConnectionLauncher(mockURL: bundledMockURL),
            hostedPeerControlLauncher: RotorFSTestHostedPeerControlLauncher(),
            inventoryProvider: RotorFSTestInventoryProvider(
                configuration: runningState),
            connectionExactMountInspector: testExactMountIsPresent)
        try check(runningSupervisor.activate().success,
                  "the running-share reset fixture activates")
        try waitUntil("the reset fixture's share runs") {
            runningSupervisor.status().status.shares.first {
                $0.share.id == share.id
            }?.state == .running
        }
        runningState.problem = .unreadable
        reply = runningSupervisor.reload()
        try check(reply.status.configurationProblem == .unreadable,
                  "a configuration that went bad under a share is reported")
        reply = runningSupervisor.resetUnreadableConfiguration()
        try check(
            !reply.success &&
                reply.message == RotorFSReportCode.rfs369.message &&
                reply.recovery == RotorFSReportCode.rfs369.recovery &&
                runningState.resets == 0,
            "a reset reached the configuration under a running share")
        runningState.problem = nil
        runningSupervisor.shutdown()
        try waitUntil("the running-share reset fixture shuts down") {
            runningSupervisor.status().status.shares.allSatisfy {
                $0.state == .stopped
            }
        }
    }

    /// Cancels a held verb as a client that goes away does: from another
    /// thread, once the verb is in `hold`, so the stop cannot arrive
    /// before the operation it stops has started. The counter is 1 when
    /// the verb entered the hold first, and 0 when the hold was never
    /// reached and the guard cancelled the verb instead.
    private static func cancelInHold(
        _ hold: RotorFSTestVerbHold, _ cancellation: RotorFSAbandonedFlag
    ) -> RotorFSTestCounter {
        let enteredFirst = RotorFSTestCounter()
        DispatchQueue.global().async {
            if hold.waitForEntry() { enteredFirst.set(1) }
            cancellation.set()
        }
        return enteredFirst
    }

    /// Polls `condition` every 20 ms until it holds. A condition that
    /// holds returns at the next poll, so the guard is only ever spent by
    /// a failure, and a loaded host, or a retry on the supervisor's real
    /// backoff, does not reach it.
    private static func waitUntil(
        _ label: String, condition: () -> Bool
    ) throws {
        let deadline = DispatchTime.now() + testEventGuard
        while true {
            if condition() { return }
            guard DispatchTime.now() < deadline else { break }
            usleep(20_000)
        }
        throw TestFailure(
            description: "Timed out after \(testEventGuardSeconds) seconds waiting for \(label)")
    }

    private static func check(
        _ condition: @autoclosure () throws -> Bool, _ label: String
    ) throws {
        guard try condition() else {
            throw TestFailure(description: "Failed: \(label)")
        }
    }

    /// Fires the timer of `kind` the supervisor set `delay` seconds out,
    /// once it has.
    private static func fire(
        _ timers: RotorFSTestSupervisorTimers,
        _ kind: RotorFSShareSupervisor.TimerKind, after delay: TimeInterval,
        _ label: String
    ) throws {
        guard timers.fire(kind, after: delay) else {
            throw TestFailure(
                description: "Timed out after \(testEventGuardSeconds) seconds waiting for \(label), \(delay) s out, to be scheduled; scheduled: \(timers.delays(kind))")
        }
    }

    /// Waits until the supervisor took no less than `count` timers of
    /// `kind`, and checks their delays.
    private static func checkDelays(
        _ timers: RotorFSTestSupervisorTimers,
        _ kind: RotorFSShareSupervisor.TimerKind, _ delays: [TimeInterval],
        _ label: String
    ) throws {
        guard let scheduled = timers.delays(kind, count: delays.count) else {
            throw TestFailure(
                description: "Timed out after \(testEventGuardSeconds) seconds waiting for \(label): \(timers.delays(kind))")
        }
        try check(scheduled == delays, "\(label): \(scheduled)")
    }
}
