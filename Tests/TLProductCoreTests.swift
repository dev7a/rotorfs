import Foundation
import Network
import Security
import Darwin
import RotorFSCore

/// Counts calls from any thread.
final class RotorFSTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// Records values from any thread, in the order they arrived. The raced
/// route probes run on threads of their own, so what they saw is read
/// back through a lock rather than from a captured array.
final class RotorFSTestJournal: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func record(_ entry: String) { lock.withLock { entries.append(entry) } }
    var recorded: [String] { lock.withLock { entries } }
}

/// How long a test waits for an event that is sure to come before it
/// fails: a bound on a hang, never a budget the code under test is held to.
private let testHangGuardSeconds = 60

/// A clock that stands still at `instant`, so a budget read on it cannot
/// run out while the test waits for what it holds. Past the hang guard it
/// jumps to the end of time, and the wait gives up.
private func stoppedClock(
    at instant: UInt64 = DispatchTime.now().uptimeNanoseconds
) -> () -> UInt64 {
    let guardEnds = instant +
        UInt64(testHangGuardSeconds) * TLMonotonicTimePolicy.nanosecondsPerSecond
    return {
        DispatchTime.now().uptimeNanoseconds < guardEnds ? instant : .max
    }
}

/// The PID a test probe script wrote to `url`, once the whole number is
/// there.
private func probePID(_ url: URL) -> Int32? {
    (try? String(contentsOf: url, encoding: .utf8)).flatMap { Int32($0) }
}

/// The PID a test probe script wrote to `url`, waited for up to the hang
/// guard; nil if it never came.
private func awaitProbePID(_ url: URL) -> Int32? {
    let deadline = DispatchTime.now() + .seconds(testHangGuardSeconds)
    while true {
        if let reported = probePID(url) { return reported }
        guard DispatchTime.now() < deadline else { return nil }
        _ = Darwin.poll(nil, 0, 1)
    }
}

/// Whether the process `pid` is gone and reaped, waited for up to the
/// hang guard. Nothing announces a reap, so it is asked again every few
/// milliseconds.
private func awaitReaped(_ pid: Int32) -> Bool {
    let deadline = DispatchTime.now() + .seconds(testHangGuardSeconds)
    while true {
        errno = 0
        if Darwin.kill(pid, 0) == -1 { return errno == ESRCH }
        guard DispatchTime.now() < deadline else { return false }
        _ = Darwin.poll(nil, 0, 5)
    }
}

private final class RotorFSEnumerationDiagnosticJournal: @unchecked Sendable {
    private let lock = NSCondition()
    private var entries: [TLRDMADeviceEnumeration.Diagnostic] = []
    func record(_ event: TLRDMADeviceEnumeration.Diagnostic) {
        lock.withLock { entries.append(event); lock.broadcast() }
    }
    var recorded: [TLRDMADeviceEnumeration.Diagnostic] { lock.withLock { entries } }
    var count: Int { lock.withLock { entries.count } }

    /// What callers recorded from `mark` on, in order: each one's request
    /// and how its wait ended. A worker's own events land whenever its
    /// thread runs, so they are left out.
    func callerEvents(since mark: Int) -> [TLRDMADeviceEnumeration.Diagnostic] {
        lock.withLock {
            entries[mark...].filter {
                $0.kind != .workerStarted && $0.kind != .workerCompleted
            }
        }
    }

    func waitForCompletion(_ identifier: UUID) -> Bool {
        waitForCompletion(of: [identifier])
    }

    /// Waits until every enumeration requested from `mark` on has
    /// completed. A worker publishes its result before it lets go of the
    /// slot and reports its completion after, so only then does the next
    /// caller start an enumeration of its own rather than join this one.
    func waitForWorkers(since mark: Int) -> Bool {
        let requested = Set(callerEvents(since: mark).map(\.enumerationID))
        return !requested.isEmpty && waitForCompletion(of: requested)
    }

    private func waitForCompletion(of identifiers: Set<UUID>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let deadline = Date().addingTimeInterval(
            TimeInterval(testHangGuardSeconds))
        while !identifiers.isSubset(of: Set(entries.filter {
            $0.kind == .workerCompleted
        }.map(\.enumerationID))) {
            if !lock.wait(until: deadline) { return false }
        }
        return true
    }
}

private func check(
    _ condition: @autoclosure () throws -> Bool, _ message: String
) rethrows {
    guard try condition() else { fatalError(message) }
}

private func fingerprint(_ prefix: Character) throws -> TLSPKIFingerprint {
    try TLSPKIFingerprint(String(repeating: String(prefix), count: 64))
}

private func fingerprint(_ value: UInt64) throws -> TLSPKIFingerprint {
    let suffix = String(value, radix: 16)
    return try TLSPKIFingerprint(
        String(repeating: "0", count: 64 - suffix.count) + suffix)
}

private func uuid(_ value: UInt64) -> UUID {
    UUID(uuidString: String(
        format: "00000000-0000-0000-0000-%012llx", value))!
}

private func trustTransaction(
    for trust: TLPeerTrust, transactionID: UUID,
    localFingerprint: TLSPKIFingerprint, proofSeed: UInt64,
    complete: Bool, lifetime: TimeInterval =
        TLProductStore.maximumPeerTrustTransactionLifetime
) -> TLPeerTrustTransaction {
    let directRoute = trust.routeHints.first {
        $0.directAddress != nil && $0.rdmaDevice != nil
    }
    let rdmaDevice = directRoute?.rdmaDevice ?? "rdma_en9"
    let bridgeMember = rdmaDevice.hasPrefix("rdma_")
        ? String(rdmaDevice.dropFirst("rdma_".count)) : "en9"
    return TLPeerTrustTransaction(
        transactionID: transactionID, trustID: trust.id,
        localFingerprint: localFingerprint, localName: "Local Mac",
        peerFingerprint: trust.fingerprint, peerName: trust.displayName,
        physicalAddress: directRoute?.directAddress ?? "10.0.20.9",
        peerLinkLayerAddress: "36:a0:02:0c:0d:40",
        bridgeMember: bridgeMember, rdmaDevice: rdmaDevice,
        peerRDMACertificateFingerprint: trust.fingerprint,
        physicalProofChallenge: String(repeating: "c", count: 64),
        localPreparationReceipt: complete ? uuid(proofSeed) : nil,
        remotePreparationReceipt: complete ? uuid(proofSeed + 1) : nil,
        localActivationCommitment: complete ? uuid(proofSeed + 2) : nil,
        remoteActivationCommitment: complete ? uuid(proofSeed + 3) : nil,
        createdAt: trust.createdAt,
        expiresAt: trust.createdAt.addingTimeInterval(lifetime))
}

/// A trust request between this Mac ("Studio") and its peer ("MacBook"),
/// proved as far as `receipt` and no further. The approval, arbitration,
/// decline and retire checks all build their requests here, each in a
/// store of its own.
private func trustRequest(
    _ transactionID: UUID, trustID: UUID, receipt: UUID? = nil,
    createdAt: Date
) throws -> TLPeerTrustTransaction {
    TLPeerTrustTransaction(
        transactionID: transactionID, trustID: trustID,
        localFingerprint: try fingerprint("a"), localName: "Studio",
        peerFingerprint: try fingerprint("b"), peerName: "MacBook",
        physicalAddress: "10.0.96.1",
        peerLinkLayerAddress: "36:a0:02:0c:0d:40",
        bridgeMember: "en9", rdmaDevice: "rdma_en9",
        peerRDMACertificateFingerprint: try fingerprint("b"),
        physicalProofChallenge: String(repeating: "c", count: 64),
        localPreparationReceipt: receipt, remotePreparationReceipt: nil,
        localActivationCommitment: nil, remoteActivationCommitment: nil,
        createdAt: createdAt,
        expiresAt: createdAt.addingTimeInterval(300))
}

private func writeProtectedConfiguration(
    _ configuration: TLProductConfiguration, to url: URL
) throws {
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    try JSONEncoder().encode(configuration).write(to: url)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: url.path)
}

private func checkRejectedConfiguration(
    _ configuration: TLProductConfiguration, at url: URL,
    _ message: String
) throws {
    try writeProtectedConfiguration(configuration, to: url)
    do {
        _ = try TLProductStore(configurationURL: url).load()
        fatalError(message)
    } catch TLProductError.invalidConfiguration { }
}

private func checkShareLifecycleFenceRejected(
    by store: TLProductStore, id: UUID, _ message: String
) throws {
    do {
        _ = try store.acquireShareLifecycleFence(id: id)
        fatalError(message)
    } catch TLProductError.busy(let detail) {
        check(
            detail.contains("foreground start or access change"),
            "share lifecycle contention reports its exact fence")
    }
}

private func makeKey() throws -> SecKey {
    var error: Unmanaged<CFError>?
    guard let key = SecKeyCreateRandomKey([
        kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
        kSecAttrKeySizeInBits: 256,
    ] as CFDictionary, &error) else {
        throw error!.takeRetainedValue()
    }
    return key
}

private func trust(for certificate: SecCertificate) throws -> SecTrust {
    var trust: SecTrust?
    let status = SecTrustCreateWithCertificates(
        certificate, SecPolicyCreateBasicX509(), &trust)
    guard status == errSecSuccess, let trust else {
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
    return trust
}

private enum RemoteMountCommitCancellation: Error {
    case requested
}

private enum StoreCommitCancellation: Error {
    case requested
}

private func storeTestWriteSignal(_ descriptor: Int32, _ byte: UInt8) {
    var value = byte
    var result: Int = -1
    repeat {
        result = Darwin.write(descriptor, &value, 1)
    } while result < 0 && errno == EINTR
    guard result == 1 else { fatalError("store test could not write a signal") }
}

private func storeTestReadSignal(_ descriptor: Int32) {
    var value: UInt8 = 0
    var result: Int = -1
    repeat {
        result = Darwin.read(descriptor, &value, 1)
    } while result < 0 && errno == EINTR
    guard result == 1 else { fatalError("store test could not read a signal") }
}

/// Waits up to the hang guard for the signal byte `expected`, which a
/// store test helper sends to say `event` happened.
private func storeTestAwaitSignal(
    _ descriptor: Int32, _ expected: UInt8, _ event: String
) {
    var readiness = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
    var ready: Int32
    repeat {
        ready = Darwin.poll(&readiness, 1, Int32(testHangGuardSeconds * 1_000))
    } while ready < 0 && errno == EINTR
    var value: UInt8 = 0
    var result = -1
    if ready == 1 {
        repeat {
            result = Darwin.read(descriptor, &value, 1)
        } while result < 0 && errno == EINTR
    }
    guard result == 1, value == expected else {
        fatalError("a store test helper never signalled: \(event)")
    }
}

func runStoreTestHelperIfRequested() throws -> Bool {
    let arguments = CommandLine.arguments
    guard arguments.count > 1 else { return false }
    switch arguments[1] {
    case "--store-test-hold-config-lock":
        guard arguments.count == 3 else { fatalError("invalid lock helper") }
        let configurationURL = URL(fileURLWithPath: arguments[2])
        let directory = configurationURL.deletingLastPathComponent()
        let lockURL = directory.appendingPathComponent(".config.lock")
        let descriptor = open(
            lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
            mode_t(0o600))
        guard descriptor >= 0, fchmod(descriptor, 0o600) == 0,
              flock(descriptor, LOCK_EX) == 0 else {
            fatalError("store test could not hold the configuration lock")
        }
        storeTestWriteSignal(STDOUT_FILENO, 0x4c)
        storeTestReadSignal(STDIN_FILENO)
        flock(descriptor, LOCK_UN)
        close(descriptor)
        return true
    case "--store-test-blocked-add":
        guard arguments.count == 6, let port = UInt16(arguments[5]) else {
            fatalError("invalid blocked writer helper")
        }
        let configurationURL = URL(fileURLWithPath: arguments[2])
        let sharedPath = arguments[3]
        let name = arguments[4]
        // Standard error says the writer found the lock held and waits
        // for it; standard output says it has reached the save inside it.
        let store = TLProductStore(
            configurationURL: configurationURL,
            saveFault: { stage in
                guard stage == .temporaryWrite else { return nil }
                storeTestWriteSignal(STDOUT_FILENO, 0x4c)
                storeTestReadSignal(STDIN_FILENO)
                return nil
            },
            lockContended: { storeTestWriteSignal(STDERR_FILENO, 0x53) })
        _ = try store.addShare(
            name: name, path: sharedPath, port: port, readOnly: true)
        return true
    case "--store-test-crash-save":
        guard arguments.count == 5,
              let stage = TLConfigurationSaveStage(rawValue: arguments[3]),
              let shareID = UUID(uuidString: arguments[4]) else {
            fatalError("invalid crash-save helper")
        }
        let store = TLProductStore(
            configurationURL: URL(fileURLWithPath: arguments[2]),
            saveFault: { candidate in
                if candidate == stage { _exit(91) }
                return nil
            })
        _ = try store.setShareDesiredState(id: shareID, desiredState: .stopped)
        fatalError("crash-save helper did not terminate at its save stage")
    case "--store-test-cancel-upsert":
        guard arguments.count == 5 else {
            fatalError("invalid cancellation helper")
        }
        let transaction = try JSONDecoder().decode(
            TLPeerTrustTransaction.self,
            from: Data(contentsOf: URL(fileURLWithPath: arguments[3])))
        let cancellationMarker = arguments[4]
        do {
            _ = try TLProductStore(
                configurationURL: URL(fileURLWithPath: arguments[2]),
                lockContended: { storeTestWriteSignal(STDOUT_FILENO, 0x53) })
                .upsertPeerTrustTransaction(
                    transaction, at: transaction.createdAt,
                    beforeCommit: {
                        guard FileManager.default.fileExists(
                            atPath: cancellationMarker) else {
                            fatalError("blocked cancellation was not visible under the lock")
                        }
                        throw StoreCommitCancellation.requested
                    })
            fatalError("cancelled trust evidence was committed")
        } catch StoreCommitCancellation.requested { }
        return true
    case "--store-test-upsert":
        guard arguments.count == 4 else {
            fatalError("invalid trust upsert helper")
        }
        let transaction = try JSONDecoder().decode(
            TLPeerTrustTransaction.self,
            from: Data(contentsOf: URL(fileURLWithPath: arguments[3])))
        _ = try TLProductStore(
            configurationURL: URL(fileURLWithPath: arguments[2]),
            lockContended: { storeTestWriteSignal(STDOUT_FILENO, 0x53) })
            .upsertPeerTrustTransaction(
                transaction, at: transaction.createdAt,
                beforeCommit: { })
        return true
    default:
        return false
    }
}

private func storeTestProcess(
    arguments: [String], standardInput: Pipe? = nil,
    standardOutput: Pipe? = nil, standardError: Pipe? = nil
) throws -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    process.arguments = arguments
    process.standardInput = standardInput
    process.standardOutput = standardOutput
    process.standardError = standardError
    try process.run()
    return process
}

private func checkResumeTimingPolicy() {
    let second = TLMonotonicTimePolicy.nanosecondsPerSecond
    let startedAt = 100 * second
    let requestDeadline = TLConnectionResumeTimingPolicy
        .credentialRequestDeadline(startingAt: startedAt)
    check(requestDeadline == startedAt + 10 * second,
          "the module's first credential request retains its ten-second window")
    check(TLMonotonicTimePolicy.seconds(
            until: requestDeadline, from: requestDeadline - 1) > 0 &&
          TLMonotonicTimePolicy.seconds(
            until: requestDeadline, from: requestDeadline) == 0,
          "the monotonic credential request deadline expires at its boundary")

    // Drive a serial software handshake schedule with a controlled clock.
    // The native family test separately holds an actual auxiliary config
    // receipt and proves that the reader emits no resume report before it.
    // Here each near-limit hello/config/proof consumes 29 seconds, and an
    // auxiliary's local credential exchange consumes 19 more. All four
    // family sizes are valid; a fixed fifteen-second wait would kill them.
    let handoff = startedAt + 2 * second
    for (laneCount, expectedSeconds) in [1: 35, 2: 85, 3: 135, 4: 185] {
        let policy = TLConnectionResumeTimingPolicy(laneCount: laneCount)
        let deadline = policy.reportDeadline(startingAt: handoff)
        check(policy.reportWaitSeconds == TimeInterval(expectedSeconds) &&
                deadline == handoff + UInt64(expectedSeconds) * second,
              "the report budget covers every selected lane's control and proof stages")
        let metadataPolicy = TLConnectionResumeTimingPolicy(laneCount: laneCount,
            metadataControl: true)
        check(metadataPolicy.reportWaitSeconds == TimeInterval(expectedSeconds + 40),
              "one metadata credential and hello/config add a bounded wait without changing data-lane count")
        var now = handoff
        for lane in 0..<laneCount {
            if lane > 0 { now += 19 * second }
            now += 20 * second // hello write and config read
            check(now < deadline,
                  "a slow auxiliary credential/config does not spend another lane's proof window")
            now += 9 * second // shared peer/GID/challenge phase
            check(now < deadline,
                  "a slow valid proof remains inside the complete family allowance")
        }
        check(now > handoff + 15 * second && now + second < deadline,
              "the final module report remains admissible after the old deadline")
        check(TLMonotonicTimePolicy.seconds(
                until: deadline, from: deadline - 1) > 0 &&
              TLMonotonicTimePolicy.seconds(
                until: deadline, from: deadline) == 0 &&
              TLMonotonicTimePolicy.seconds(
                until: deadline, from: deadline + second) == 0,
              "missing final reports exhaust a finite family budget without renewing it")
    }
    check(TLConnectionResumeTimingPolicy(laneCount: 0).reportWaitSeconds == 35 &&
          TLConnectionResumeTimingPolicy(laneCount: Int.min).reportWaitSeconds == 35 &&
          TLConnectionResumeTimingPolicy(laneCount: 5).reportWaitSeconds == 185 &&
          TLConnectionResumeTimingPolicy(laneCount: Int.max).reportWaitSeconds == 185,
          "an invalid family count cannot overflow or create an unbounded wait")
    // A write lane has a credential exchange, a hello, a config and the
    // attach's wait of its own, as an auxiliary read lane has.
    check(TLConnectionResumeTimingPolicy(laneCount: 1, writeLaneCount: 1).reportWaitSeconds == 85 &&
          TLConnectionResumeTimingPolicy(laneCount: 4, metadataControl: true,
                                         writeLaneCount: 4).reportWaitSeconds == 425 &&
          TLConnectionResumeTimingPolicy(laneCount: 2, writeLaneCount: Int.min).reportWaitSeconds == 85 &&
          TLConnectionResumeTimingPolicy(laneCount: 2, writeLaneCount: Int.max).reportWaitSeconds == 285,
          "each write lane adds a bounded wait, and an invalid count adds none past four lanes'")
    check(TLConnectionResumeTimingPolicy.credentialRequestDeadline(
            startingAt: UInt64.max - second) == UInt64.max &&
          TLConnectionResumeTimingPolicy(laneCount: 4).reportDeadline(
            startingAt: UInt64.max - second) == UInt64.max,
          "monotonic deadlines saturate instead of wrapping into immediate expiry")
}

/// The broker a connection keeps across an interruption. Nothing here
/// needs a credential to travel: what is proved is that no credential can
/// until a resuming session arms the broker, that one arm buys one session,
/// that the module's answer for that credential is taken only while the
/// handoff it belongs to is waiting for one, and that a kept directory is
/// proved to be the broker's own again before anything is bound inside it.
private func checkResumableCredentialBroker(in temporary: URL) throws {
    checkResumeTimingPolicy()
    var fresh = TLCredentialBrokerRequestLifecycle()
    check(fresh.isArmed, "a broker for a new connection is armed by its session")
    check(fresh.begin(.credential) == .acquireCredential,
          "an armed broker hands over one credential")
    check(fresh.begin(.credential) == .rejectCredential,
          "a credential in flight is not handed over twice")
    check(!fresh.rearmForResume(),
          "a handoff in flight cannot be re-armed under itself")
    fresh.finishCredentialHandoff(succeeded: true)
    check(fresh.begin(.credential) == .rejectCredential,
          "a live session's broker hands over nothing more")
    // A resume report answers for a resume's credential. A connection that
    // mounted has no failed session behind it and answers for nothing, so
    // its broker refuses the message outright rather than exposing an
    // outcome no session is waiting on.
    check(!fresh.servedResumeCredential,
          "a session that mounted served a resume credential")
    check(fresh.begin(.resumeReport(.resumed)) == .rejectResumeReport,
          "a broker that never served a resume took an answer for one")

    // The module reports the ended session terminal to whatever is bound
    // on the socket path, which can be a broker a resume has just adopted.
    // The report is taken, and it takes that broker out of reach of an
    // arm: one press buys one broker, and this one is spent.
    var reported = TLCredentialBrokerRequestLifecycle(armed: false)
    check(reported.begin(.terminal) == .acceptTerminal &&
          reported.begin(.terminal) == .acceptTerminal,
          "an unarmed broker still takes the module's terminal report, as often as it is sent")
    check(!reported.rearmForResume(),
          "a broker the module reported terminal cannot be armed")

    var kept = TLCredentialBrokerRequestLifecycle(armed: false)
    check(!kept.isArmed, "a broker kept across an interruption starts unarmed")
    for _ in 0..<4 {
        check(kept.begin(.credential) == .rejectCredential,
              "an unarmed broker refuses every credential request")
    }
    check(kept.rearmForResume(), "the resuming session arms the broker once")
    check(!kept.rearmForResume(), "the arm is one-shot: a second press adds nothing")
    check(kept.begin(.resumeReport(.resumed)) == .rejectResumeReport,
          "an armed broker took an answer before it handed anything over")
    check(kept.begin(.credential) == .acquireCredential,
          "the armed broker hands the resuming session its one credential")
    check(kept.begin(.resumeReport(.resumed)) == .rejectResumeReport,
          "a handoff still in flight took an answer for itself")
    check(!kept.servedResumeCredential,
          "a handoff still in flight counted as served")
    kept.finishCredentialHandoff(succeeded: true)
    check(kept.servedResumeCredential,
          "the served resume credential left nothing for the session to wait on")
    check(kept.begin(.credential) == .rejectCredential,
          "the arm is spent by the credential it served")
    check(!kept.rearmForResume(),
          "a broker that served a credential cannot be armed for a second one")
    // The handoff proves the credential reached the module, not that the
    // rebind on it took. The one answer is taken here, and only here.
    check(kept.begin(.resumeReport(.readOnlyDowngrade)) == .acceptResumeReport,
          "the waiting handoff refused the module's answer")
    check(kept.begin(.resumeReport(.resumed)) == .rejectResumeReport,
          "a second answer overwrote the one the session is acting on")
    check(kept.begin(.credential) == .rejectCredential,
          "an answered broker handed over another credential")
    check(kept.servedResumeCredential,
          "the answered broker forgot it had served the resume's credential")
    // A handoff that never completed leaves the arm where it was, so the
    // session that holds the lease can serve the request the module retries.
    var retried = TLCredentialBrokerRequestLifecycle(armed: false)
    check(retried.rearmForResume() &&
          retried.begin(.credential) == .acquireCredential,
          "a resuming broker serves the request its arm was for")
    retried.finishCredentialHandoff(succeeded: false)
    check(retried.begin(.resumeReport(.resumed)) == .rejectResumeReport,
          "a handoff that never completed took an answer for itself")
    check(retried.begin(.credential) == .acquireCredential,
          "a handoff that failed leaves the session's arm to try again")
    // The module reporting its session terminal is the same answer as a
    // refusal — the folder is not back — and it takes the broker out of
    // reach of the resume report the session was waiting for, so the
    // session fails on the terminal rather than spending its whole window.
    var ended = TLCredentialBrokerRequestLifecycle(armed: false)
    check(ended.rearmForResume() &&
          ended.begin(.credential) == .acquireCredential,
          "a resuming broker serves the request its arm was for")
    ended.finishCredentialHandoff(succeeded: true)
    check(ended.begin(.terminal) == .acceptTerminal,
          "a waiting handoff refused the module's terminal report")
    check(ended.begin(.resumeReport(.resumed)) == .rejectResumeReport,
          "a broker the module reported terminal still took a resume answer")

    // Every refusal carries a sentence and the one success carries none,
    // so the resuming session has something to say wherever it fails.
    check(TLCredentialBrokerResumeOutcome.resumed.refusalDetail == nil,
          "a resumed session was described as a refusal")
    for refusal in [
        TLCredentialBrokerResumeOutcome.identityMismatch,
        .readOnlyDowngrade, .transportFailure,
    ] {
        check(refusal.refusalDetail?.hasSuffix(".") == true,
              "a resume refusal reaches the row without a sentence")
    }
    // The raw values are literals, as a raw value has to be, and each is
    // the wire value the module sends for it, as the header names it; a
    // value no module sends is not a resume outcome at all.
    for (outcome, wire) in [
        (TLCredentialBrokerResumeOutcome.resumed,
         TLConnectionBrokerResumeOutcomeResumed),
        (.identityMismatch, TLConnectionBrokerResumeOutcomeIdentityMismatch),
        (.readOnlyDowngrade, TLConnectionBrokerResumeOutcomeReadOnlyDowngrade),
        (.transportFailure, TLConnectionBrokerResumeOutcomeTransportFailure),
    ] {
        check(outcome.rawValue == UInt32(wire),
              "the resume outcome \(outcome) is not the module's wire value")
    }
    check(TLCredentialBrokerResumeOutcome(rawValue: 4) == nil,
          "a value no module sends was read as a resume outcome")
    // The sizes are the imported packed structs'; these are the bytes the
    // module writes and reads.
    check(TLCredentialBroker.requestBytes == 24 &&
          TLCredentialBroker.resumeReportBytes == 28 &&
          TLCredentialBroker.responseBytes == 1440,
          "a broker message size is not the module's")

    let root = temporary.appendingPathComponent(
        "credential-broker-root", isDirectory: true).path
    try FileManager.default.createDirectory(
        atPath: root, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    let kept6 = root + "/AbC123"
    try FileManager.default.createDirectory(
        atPath: kept6, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    try check(TLCredentialBroker.adoptedSessionDirectory(
        named: "AbC123", inRoot: root) == kept6,
          "a kept session directory of this user is adopted by its name")

    func checkRefusedSessionDirectory(_ name: String, _ message: String) {
        do {
            _ = try TLCredentialBroker.adoptedSessionDirectory(
                named: name, inRoot: root)
            fatalError(message)
        } catch { }
    }
    checkRefusedSessionDirectory(
        "AbC12", "a name shorter than a broker's was adopted")
    checkRefusedSessionDirectory(
        "AbC1234", "a name longer than a broker's was adopted")
    checkRefusedSessionDirectory(
        "../b/AbC123", "a name that leaves the broker root was adopted")
    checkRefusedSessionDirectory(
        "Ab.123", "a name no broker creates was adopted")
    checkRefusedSessionDirectory(
        "AbCdéf", "a name outside the broker's alphabet was adopted")
    checkRefusedSessionDirectory(
        "ZZZZZZ", "a session directory that does not exist was adopted")
    let readable = root + "/BbC123"
    try FileManager.default.createDirectory(
        atPath: readable, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o755])
    checkRefusedSessionDirectory(
        "BbC123", "a session directory others can read was adopted")
    let file = root + "/CbC123"
    check(FileManager.default.createFile(
        atPath: file, contents: Data(),
        attributes: [.posixPermissions: 0o700]),
          "the test could not create a file where a directory is expected")
    checkRefusedSessionDirectory(
        "CbC123", "a session path that is not a directory was adopted")
    let link = root + "/DbC123"
    try FileManager.default.createSymbolicLink(
        atPath: link, withDestinationPath: kept6)
    checkRefusedSessionDirectory(
        "DbC123", "a link standing in for a session directory was adopted")

    // A connection that stops for good takes its kept directory with it,
    // whether or not a broker object is left to do it.
    let container = temporary.appendingPathComponent(
        "credential-broker-container", isDirectory: true)
    try FileManager.default.createDirectory(
        at: container.appendingPathComponent("b", isDirectory: true),
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    let retiredRoot = container.appendingPathComponent(
        "b", isDirectory: true).path
    let retired = retiredRoot + "/EbC123"
    try FileManager.default.createDirectory(
        atPath: retired, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    check(FileManager.default.createFile(
        atPath: retired + "/s", contents: Data(),
        attributes: [.posixPermissions: 0o600]),
          "the test could not stand in for a kept broker socket")
    let previousContainer = ProcessInfo.processInfo
        .environment["ROTORFS_GROUP_CONTAINER"]
    setenv("ROTORFS_GROUP_CONTAINER", container.path, 1)
    defer {
        if let previousContainer {
            setenv("ROTORFS_GROUP_CONTAINER", previousContainer, 1)
        } else {
            unsetenv("ROTORFS_GROUP_CONTAINER")
        }
    }
    TLCredentialBroker.removeRetainedSessionDirectory(named: "ZZZZZZ")
    check(FileManager.default.fileExists(atPath: retired),
          "retiring a directory no connection kept took another one")
    TLCredentialBroker.removeRetainedSessionDirectory(named: "EbC123")
    check(!FileManager.default.fileExists(atPath: retired),
          "a connection that stopped for good left its session directory behind")

    // An Agent that was killed released nothing, and the names of the
    // directories its connections kept went with the process. The sweep
    // finds them by what is mounted instead: a directory no volume stands
    // on is one nothing can reach again.
    let sweepRoot = temporary.appendingPathComponent(
        "credential-broker-sweep", isDirectory: true).path
    try FileManager.default.createDirectory(
        atPath: sweepRoot, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    for name in ["AaA111", "BbB222"] {
        try FileManager.default.createDirectory(
            atPath: sweepRoot + "/" + name,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        check(FileManager.default.createFile(
            atPath: sweepRoot + "/" + name + "/s", contents: Data(),
            attributes: [.posixPermissions: 0o600]),
              "the test could not stand in for a kept broker socket")
    }
    // A name no broker of this build could have created is swept too:
    // nothing will ever come back for it. It is taken only as this user's
    // own directory holding nothing but a broker's socket and telemetry
    // page.
    let stranded = sweepRoot + "/s.aB12cD"
    try FileManager.default.createDirectory(
        atPath: stranded, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    for page in ["s", "t"] {
        check(FileManager.default.createFile(
            atPath: stranded + "/" + page, contents: Data(),
            attributes: [.posixPermissions: 0o600]),
              "the test could not stand in for a stranded session directory")
    }
    // A name of that shape a mounted volume still stands on is kept, like
    // any other.
    let strandedMounted = sweepRoot + "/s.ZZ99zz"
    try FileManager.default.createDirectory(
        atPath: strandedMounted, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    check(FileManager.default.createFile(
        atPath: strandedMounted + "/s", contents: Data(),
        attributes: [.posixPermissions: 0o600]),
          "the test could not stand in for a mounted volume's session directory")
    // Whatever is mounted, the sweep takes away nothing it cannot account
    // for: a directory holding something no broker puts there, and a link
    // standing in for one, both stay.
    let foreign = sweepRoot + "/not-a-broker"
    try FileManager.default.createDirectory(
        atPath: foreign, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    check(FileManager.default.createFile(
        atPath: foreign + "/keys", contents: Data(),
        attributes: [.posixPermissions: 0o600]),
          "the test could not stand in for a directory no broker created")
    let strandedLink = sweepRoot + "/s.lnk001"
    try FileManager.default.createSymbolicLink(
        atPath: strandedLink, withDestinationPath: kept6)
    // A mode no broker's `mkdtemp` produces is refused for the same
    // reason a foreign name is: what the sweep takes away it takes on
    // proof that a broker of this user left it, and a directory anyone
    // in the group could have written to proves nothing of the kind.
    let strandedOpen = sweepRoot + "/s.oP3n55"
    try FileManager.default.createDirectory(
        atPath: strandedOpen, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o755])
    check(FileManager.default.createFile(
        atPath: strandedOpen + "/s", contents: Data(),
        attributes: [.posixPermissions: 0o600]),
          "the test could not stand in for a session directory of an open mode")
    // A directory the sweep cannot empty is not one it cleared: the
    // telemetry page's name here is a directory, so the unlink leaves it
    // and the `rmdir` refuses. Reporting it removed would put a name in
    // the Agent's notice, and in the list a configuration reset answers,
    // that is still on disk and will be found again on the next run.
    let strandedHeld = sweepRoot + "/s.hEld01"
    try FileManager.default.createDirectory(
        atPath: strandedHeld + "/t", withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    check(TLCredentialBroker.sweepOrphanedSessionDirectories(
        inRoot: sweepRoot,
        volumeStands: { $0 == "BbB222" || $0 == "s.ZZ99zz" }) ==
            ["AaA111", "s.aB12cD"],
          "the sweep reported something other than the orphans it took")
    check(!FileManager.default.fileExists(atPath: sweepRoot + "/AaA111"),
          "a session directory no mounted volume stands on outlived the sweep")
    check(!FileManager.default.fileExists(atPath: stranded),
          "a stranded session directory of that name shape outlived the sweep")
    check(FileManager.default.fileExists(atPath: sweepRoot + "/BbB222/s"),
          "the sweep took the directory a mounted volume still stands on")
    check(FileManager.default.fileExists(atPath: strandedMounted + "/s"),
          "the sweep took a directory a mounted volume stands on for the shape of its name")
    check(FileManager.default.fileExists(atPath: foreign + "/keys"),
          "the sweep took a directory holding something no broker put there")
    check((try? FileManager.default.attributesOfItem(
        atPath: strandedLink))?[.type] as? FileAttributeType ==
            .typeSymbolicLink &&
          FileManager.default.fileExists(atPath: kept6),
          "the sweep followed a link standing in for a session directory")
    check(FileManager.default.fileExists(atPath: strandedOpen + "/s"),
          "the sweep took a directory whose mode no broker creates")
    check(FileManager.default.fileExists(atPath: strandedHeld + "/t"),
          "the sweep emptied a directory holding something it does not name")
    check(TLCredentialBroker.sweepOrphanedSessionDirectories(
        inRoot: sweepRoot, volumeStands: { _ in false }) ==
            ["BbB222", "s.ZZ99zz"],
          "the sweep did not take the last orphans once their volumes went away")
    check(FileManager.default.fileExists(atPath: strandedOpen + "/s") &&
            FileManager.default.fileExists(atPath: strandedHeld + "/t"),
          "a second sweep took what the first proved it could not")

    // The mount table answers for a volume that stands, and for nothing
    // else. A `connection` command runs in a process of its own and can be
    // between binding its broker and publishing its mount at the moment
    // the Agent starts, so a directory the table does not name is asked of
    // its own socket before it is taken: a listener there is a live broker
    // whose module was mounted with that path. The socket has to live
    // somewhere short enough for `sun_path`, which the test's own
    // temporary directory is not.
    var liveRootTemplate = Array(
        "/private/tmp/rotorfs-broker-sweep.XXXXXX".utf8CString)
    guard liveRootTemplate.withUnsafeMutableBufferPointer({ buffer in
        mkdtemp(buffer.baseAddress)
    }) != nil else {
        fatalError("the test could not make a short broker sweep root")
    }
    let liveRoot = String(cString: liveRootTemplate)
    defer { try? FileManager.default.removeItem(atPath: liveRoot) }
    for name in ["LiVe11", "DeAd22", "KePt33"] {
        try FileManager.default.createDirectory(
            atPath: liveRoot + "/" + name,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
    }
    let livePath = liveRoot + "/LiVe11/s"
    var liveAddress = sockaddr_un()
    liveAddress.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    liveAddress.sun_family = sa_family_t(AF_UNIX)
    let livePathBytes = Array(livePath.utf8CString)
    check(livePathBytes.count <=
            MemoryLayout.size(ofValue: liveAddress.sun_path),
          "the test's broker socket path does not fit a Unix socket")
    withUnsafeMutableBytes(of: &liveAddress.sun_path) { destination in
        livePathBytes.withUnsafeBytes { source in
            destination.copyBytes(from: source)
        }
    }
    let listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    check(listener >= 0, "the test could not make a broker listener")
    defer { Darwin.close(listener) }
    let liveBound = withUnsafePointer(to: &liveAddress) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(
                listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    check(liveBound == 0 && Darwin.listen(listener, 4) == 0,
          "the test could not stand in for a live broker")
    // A socket bound and let go: the shape an Agent that was killed leaves
    // behind, and the one a connect refuses rather than fails on.
    for dead in ["DeAd22", "KePt33"] {
        let deadPath = liveRoot + "/" + dead + "/s"
        var deadAddress = sockaddr_un()
        deadAddress.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        deadAddress.sun_family = sa_family_t(AF_UNIX)
        let deadPathBytes = Array(deadPath.utf8CString)
        withUnsafeMutableBytes(of: &deadAddress.sun_path) { destination in
            deadPathBytes.withUnsafeBytes { source in
                destination.copyBytes(from: source)
            }
        }
        let abandoned = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        check(abandoned >= 0, "the test could not make a kept broker socket")
        let deadBound = withUnsafePointer(to: &deadAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(
                    abandoned, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        check(deadBound == 0, "the test could not stand in for a kept broker socket")
        Darwin.close(abandoned)
    }
    check(FileManager.default.createFile(
        atPath: liveRoot + "/LiVe11/t", contents: Data(),
        attributes: [.posixPermissions: 0o600]),
          "the test could not stand in for a broker telemetry page")
    check(TLCredentialBroker.sessionSocketHasListener(atPath: livePath),
          "a socket with a listener on it did not answer the probe")
    check(!TLCredentialBroker.sessionSocketHasListener(
            atPath: liveRoot + "/DeAd22/s"),
          "a socket nobody listens on answered the probe")
    check(!TLCredentialBroker.sessionSocketHasListener(
            atPath: liveRoot + "/LiVe11/absent"),
          "a socket path that does not exist answered the probe")
    check(!TLCredentialBroker.sessionSocketHasListener(
            atPath: liveRoot + "/LiVe11/t"),
          "a path that is not a socket answered the probe")
    check(TLCredentialBroker.sweepOrphanedSessionDirectories(
        inRoot: liveRoot, volumeStands: { $0 == "KePt33" }) == ["DeAd22"],
          "the sweep took something other than the one directory it proved dead")
    check(FileManager.default.fileExists(atPath: livePath),
          "the sweep took the socket a live broker is listening on")
    check(FileManager.default.fileExists(atPath: liveRoot + "/KePt33/s"),
          "the sweep took the directory a mounted volume still stands on")
    check(!FileManager.default.fileExists(atPath: liveRoot + "/DeAd22"),
          "a session directory with a dead socket and no mount outlived the sweep")
    // The probe left the listener able to accept, and what it left in the
    // backlog is a connection that sends nothing and closes.
    var acceptedReadiness = pollfd(
        fd: listener, events: Int16(POLLIN), revents: 0)
    check(Darwin.poll(
            &acceptedReadiness, 1, Int32(testHangGuardSeconds * 1_000)) == 1,
          "the probe did not reach the listener it proved live")
    let probed = Darwin.accept(listener, nil, nil)
    check(probed >= 0, "the listener could not accept the sweep's probe")
    var probeUID: uid_t = 0
    var probeGID: gid_t = 0
    check(getpeereid(probed, &probeUID, &probeGID) == 0 &&
            probeUID == geteuid(),
          "a probe the sweep closed lost the peer credentials the broker checks")
    var probeByte: UInt8 = 0
    check(Darwin.read(probed, &probeByte, 1) == 0,
          "the sweep's probe sent something instead of closing")
    Darwin.close(probed)
}

/// Creates an empty shared memory object of this user's alone, as the
/// Agent creates a lane's region. `shm_open` is variadic, so Swift cannot
/// import it: the Rust core calls it for these tests
/// (`RotorFSSharedMemoryOpen`).
private func makeTestSharedMemoryObject(_ name: String) {
    let descriptor = name.withCString {
        RotorFSSharedMemoryOpen($0, O_RDWR | O_CREAT | O_EXCL, 0o600)
    }
    check(descriptor >= 0,
          "the test could not create a shared memory object: errno \(errno)")
    Darwin.close(descriptor)
}

/// Whether a shared memory object is linked under `name`.
private func testSharedMemoryObjectExists(_ name: String) -> Bool {
    let descriptor = name.withCString {
        RotorFSSharedMemoryOpen($0, O_RDONLY, 0)
    }
    guard descriptor < 0 else {
        Darwin.close(descriptor)
        return true
    }
    let failure = errno
    check(failure == ENOENT,
          "the test could not tell whether a shared memory object exists: errno \(failure)")
    return false
}

/// The names of the Agent's shared regions. A build with no shared-memory
/// group names a region `/rotorfs-` and 22 random characters; a build with
/// one names it the group, a slash, and random characters to 31 bytes.
private func checkLinkRegionNames() {
    let alphabet = Set("abcdefghijklmnopqrstuvwxyz0123456789")
    check(TLLinkRegionName.maximumBytes == 31 &&
            TLLinkRegionName.unsandboxedPrefix == "/rotorfs-" &&
            TLLinkRegionName.minimumRandomCharacters == 8,
          "the region name bounds are not the ones a shared memory name holds")
    guard let plain = TLLinkRegionName.make(group: nil),
          let another = TLLinkRegionName.make(group: nil) else {
        fatalError("a build with no group made no region name")
    }
    let plainRandom = plain.dropFirst("/rotorfs-".count)
    check(plain.hasPrefix("/rotorfs-") && plain.utf8.count == 31 &&
            plainRandom.count == 22 && plainRandom.allSatisfy(alphabet.contains),
          "a region name with no group is not /rotorfs- and 22 random characters")
    check(plain != another, "two region names were the same")
    let group = "ABCDE12345.rotorfs"
    check(TLLinkRegionName.prefix(group: group) == group + "/" &&
            TLLinkRegionName.prefix(group: nil) == "/rotorfs-",
          "a region name's prefix is not its group's")
    check(TLLinkRegionName.isName(plain, group: nil) &&
            !TLLinkRegionName.isName(plain, group: group),
          "a region name with no group was not told from a group's")
    guard let grouped = TLLinkRegionName.make(group: group) else {
        fatalError("a build with a group made no region name")
    }
    let groupedRandom = grouped.dropFirst(group.count + 1)
    check(grouped.hasPrefix(group + "/") && grouped.utf8.count == 31 &&
            groupedRandom.count == 12 &&
            groupedRandom.allSatisfy(alphabet.contains),
          "a group's region name is not the group, a slash and 12 random characters")
    check(TLLinkRegionName.isName(grouped, group: group) &&
            !TLLinkRegionName.isName(grouped, group: nil) &&
            !TLLinkRegionName.isName(grouped, group: "VWXYZ67890.rotorfs"),
          "a group's region name was taken for another build's")
    // A group of 22 bytes leaves the 8 random characters a name needs; one
    // of 23 leaves 7, and names no region.
    let roomiest = String(repeating: "g", count: 22)
    check(TLLinkRegionName.make(group: roomiest).map {
              $0.utf8.count == 31 && TLLinkRegionName.isName($0, group: roomiest)
          } == true,
          "a group that leaves 8 random characters named no region")
    check(TLLinkRegionName.make(
            group: String(repeating: "g", count: 23)) == nil &&
          TLLinkRegionName.make(
            group: String(repeating: "g", count: 30)) == nil,
          "a group that leaves fewer than 8 random characters named a region")
    check(!TLLinkRegionName.isName(
            String(plain.dropLast()) + "A", group: nil),
          "a region name with an upper-case letter was accepted")
    check(!TLLinkRegionName.isName(plain + "a", group: nil) &&
            !TLLinkRegionName.isName(String(plain.dropLast()), group: nil),
          "a region name of the wrong length was accepted")
    check(!TLLinkRegionName.isName(
            "/rotorfs-" + String(plainRandom.dropLast()) + "/", group: nil) &&
          !TLLinkRegionName.isName(
            group + "/" + String(groupedRandom.dropFirst()) + "/",
            group: group),
          "a region name with a slash in its random part was accepted")
}

/// The record of a session directory's region names: one name a line in
/// its file `r`, each recorded once, and gone with its last name.
private func checkLinkRegionRecord(in temporary: URL) throws {
    let directory = temporary.appendingPathComponent(
        "link-region-record", isDirectory: true).path
    try FileManager.default.createDirectory(
        atPath: directory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    let record = TLLinkRegionRecord.path(inDirectory: directory)
    check(record == directory + "/r",
          "the region record is not the file r of its session directory")
    guard let first = TLLinkRegionName.make(group: nil),
          let second = TLLinkRegionName.make(group: nil) else {
        fatalError("the test could not make region names")
    }
    check(TLLinkRegionRecord.names(inDirectory: directory, group: nil).isEmpty,
          "a directory with no record answered region names")
    try TLLinkRegionRecord.add(first, inDirectory: directory)
    try TLLinkRegionRecord.add(second, inDirectory: directory)
    try TLLinkRegionRecord.add(first, inDirectory: directory)
    check(TLLinkRegionRecord.names(inDirectory: directory, group: nil) ==
            [first, second],
          "the record did not answer the names it was given, in order")
    check(FileManager.default.contents(atPath: record) ==
            Data((first + "\n" + second + "\n").utf8),
          "a name recorded twice was written twice")
    TLLinkRegionRecord.remove(first, inDirectory: directory)
    check(TLLinkRegionRecord.names(inDirectory: directory, group: nil) ==
            [second],
          "taking one name off the record took another with it")
    TLLinkRegionRecord.remove(second, inDirectory: directory)
    check(!FileManager.default.fileExists(atPath: record),
          "a record kept its file once its last name was taken off")
    let absent = directory + "/absent"
    TLLinkRegionRecord.remove(first, inDirectory: absent)
    check(!FileManager.default.fileExists(atPath: absent),
          "taking a name off a directory that is gone made something there")

    // A line no build of this group could have written is not a name.
    check(FileManager.default.createFile(
        atPath: record,
        contents: Data(([first, "not-a-region", first.uppercased(),
                         "/tmp/elsewhere", second].joined(separator: "\n") +
                        "\n").utf8),
        attributes: [.posixPermissions: 0o600]),
          "the test could not write a region record")
    check(TLLinkRegionRecord.names(inDirectory: directory, group: nil) ==
            [first, second],
          "the record answered a line that is not a region name")
    check(TLLinkRegionRecord.names(
            inDirectory: directory, group: "ABCDE12345.rotorfs").isEmpty,
          "the record answered names another build's group could not have written")
    try FileManager.default.removeItem(atPath: record)

    // Unlinking the recorded names takes away their shared memory objects
    // and the record.
    makeTestSharedMemoryObject(first)
    makeTestSharedMemoryObject(second)
    defer {
        _ = first.withCString { shm_unlink($0) }
        _ = second.withCString { shm_unlink($0) }
    }
    try TLLinkRegionRecord.add(first, inDirectory: directory)
    try TLLinkRegionRecord.add(second, inDirectory: directory)
    check(testSharedMemoryObjectExists(first) &&
            testSharedMemoryObjectExists(second),
          "the test's shared memory objects are not there")
    check(TLLinkRegionRecord.unlinkRecordedNames(
            inDirectory: directory, group: nil) == [first, second],
          "unlinking the record did not answer the names it held")
    check(!testSharedMemoryObjectExists(first) &&
            !testSharedMemoryObjectExists(second),
          "a recorded region outlived the unlink of its record")
    check(!FileManager.default.fileExists(atPath: record),
          "the record outlived the unlink of its names")
    check(TLLinkRegionRecord.unlinkRecordedNames(
            inDirectory: directory, group: nil).isEmpty,
          "a directory with no record answered names to unlink")
}

/// Binds a Unix socket at `path` and listens on it, as a live broker does,
/// and answers its descriptor.
private func listenAsBroker(atPath path: String) -> Int32 {
    var address = sockaddr_un()
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    address.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(path.utf8CString)
    check(pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path),
          "the test's broker socket path does not fit a Unix socket")
    withUnsafeMutableBytes(of: &address.sun_path) { destination in
        pathBytes.withUnsafeBytes { source in
            destination.copyBytes(from: source)
        }
    }
    let listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    check(listener >= 0, "the test could not make a broker listener")
    let bound = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    check(bound == 0 && Darwin.listen(listener, 4) == 0,
          "the test could not stand in for a live broker")
    return listener
}

/// The sweep unlinks the region names a session directory records whenever
/// no broker listens on its socket: with the directory when it takes it,
/// and on their own when a volume still stands on it. A live broker's
/// record and regions stay. An Agent that ended in the middle of writing a
/// record left the file it was writing beside it: the sweep takes that
/// file with the directory, whether the record is there or not, and it
/// does not make a stranded directory one the sweep leaves.
private func checkLinkRegionSweep() {
    var rootTemplate = Array(
        "/private/tmp/rotorfs-region-sweep.XXXXXX".utf8CString)
    guard rootTemplate.withUnsafeMutableBufferPointer({ buffer in
        mkdtemp(buffer.baseAddress)
    }) != nil else {
        fatalError("the test could not make a short broker sweep root")
    }
    let root = String(cString: rootTemplate)
    defer { try? FileManager.default.removeItem(atPath: root) }
    let directories = [
        "OrPh11", "StAn22", "LiVe33", "s.rEg001", "CrSh44", "s.cRsh002",
    ]
    // The directories of an Agent that ended while it wrote the record: one
    // with the record it was replacing, and one with none yet.
    let interrupted = ["CrSh44": true, "s.cRsh002": false]
    var regions: [String: String] = [:]
    for name in directories {
        do {
            try FileManager.default.createDirectory(
                atPath: root + "/" + name, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        } catch {
            fatalError("the test could not make a session directory: \(error)")
        }
        guard let region = TLLinkRegionName.make(group: nil) else {
            fatalError("the test could not make a region name")
        }
        regions[name] = region
        makeTestSharedMemoryObject(region)
        if interrupted[name] != false {
            do {
                try TLLinkRegionRecord.add(
                    region, inDirectory: root + "/" + name)
            } catch {
                fatalError("the test could not record a region name: \(error)")
            }
        }
        if interrupted[name] != nil {
            check(FileManager.default.createFile(
                    atPath: root + "/" + name + "/" +
                        TLLinkRegionRecord.temporaryFileName,
                    contents: Data((region + "\n").utf8),
                    attributes: [.posixPermissions: 0o600]),
                  "the test could not stand in for a record cut short")
        }
    }
    check(TLLinkRegionRecord.temporaryFileName == "r.new",
          "a record is written to another file than the one a sweep takes")
    defer {
        for region in regions.values { _ = region.withCString { shm_unlink($0) } }
    }
    let listener = listenAsBroker(atPath: root + "/LiVe33/s")
    defer { Darwin.close(listener) }

    check(TLCredentialBroker.sweepOrphanedSessionDirectories(
            inRoot: root, volumeStands: { $0 == "StAn22" }) ==
            ["CrSh44", "OrPh11", "s.cRsh002", "s.rEg001"],
          "the sweep took something other than the directories no broker or volume holds")
    check(!FileManager.default.fileExists(atPath: root + "/CrSh44") &&
            !testSharedMemoryObjectExists(regions["CrSh44"]!),
          "a session directory with a record cut short, or its region, outlived the sweep")
    // The file that was being written is never read: the record beside it
    // is whole, and here there was none.
    check(!FileManager.default.fileExists(atPath: root + "/s.cRsh002") &&
            testSharedMemoryObjectExists(regions["s.cRsh002"]!),
          "a stranded directory holding only a record cut short outlived the sweep, or the sweep read that file")
    check(!FileManager.default.fileExists(atPath: root + "/OrPh11") &&
            !testSharedMemoryObjectExists(regions["OrPh11"]!),
          "an orphaned session directory or the region it recorded outlived the sweep")
    check(!FileManager.default.fileExists(atPath: root + "/s.rEg001") &&
            !testSharedMemoryObjectExists(regions["s.rEg001"]!),
          "a stranded directory holding a region record, or its region, outlived the sweep")
    check(FileManager.default.fileExists(atPath: root + "/StAn22"),
          "the sweep took the directory a mounted volume still stands on")
    check(!testSharedMemoryObjectExists(regions["StAn22"]!) &&
            !FileManager.default.fileExists(
                atPath: TLLinkRegionRecord.path(inDirectory: root + "/StAn22")),
          "a region recorded where a volume stands with no broker outlived the sweep")
    check(testSharedMemoryObjectExists(regions["LiVe33"]!) &&
            TLLinkRegionRecord.names(
                inDirectory: root + "/LiVe33", group: nil) ==
            [regions["LiVe33"]!],
          "the sweep unlinked a region a live broker answers for")
}

/// The relay a broker holds for its session records a loss once: a stop
/// detaches it without calling that a loss, and the completion of a relay
/// that has been replaced touches nothing of its replacement.
private func checkBrokerRelayLossRecording() {
    func pair() -> [Int32] {
        var fds = [Int32](repeating: -1, count: 2)
        check(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0, "create broker ownership sockets")
        return fds
    }
    func relay() -> (TLBrokerRelayJob, Int32) {
        let fds = pair()
        var io = RotorFSRelayIO(
            writeRemote: { _, _, _ in false }, readRemote: { _, _, _ in 0 },
            cancelRemote: { _ in }, releaseRemote: { _ in })
        // The dummy opaque context is never dereferenced by this transport.
        return (TLBrokerRelayJob(RotorFSRelayCreate(fds[0], UnsafeMutableRawPointer(bitPattern: 1), &io)!), fds[1])
    }
    let (first, firstPeer) = relay()
    let (second, secondPeer) = relay()
    defer { close(firstPeer); close(secondPeer) }
    var state = TLBrokerRelayState()
    state.install(first)
    let detached = state.stop()
    check(detached === first && state.current == nil && state.lossObservedAtNanoseconds == nil,
          "explicit stop detaches without reporting peer loss")
    detached?.cancel()
    state.install(second)
    state.completed(first, at: 10)
    check(state.current === second && state.lossObservedAtNanoseconds == nil,
          "old relay completion cannot detach or mark loss on its replacement")
    state.completed(second, at: 20)
    state.completed(second, at: 30)
    check(state.current == nil && state.lossObservedAtNanoseconds == 20,
          "only the first matching pump completion records loss")
    second.cancel()
}

/// The broker reads what a client sent before it protects the socket for
/// an answer. The module writes its two reports and closes at once, and the
/// sweep's probe closes without a byte; a client that has closed leaves a
/// socket the kernel has shut down both ways and refuses every option on,
/// so protecting first rejected every report. Only a credential request is
/// answered on its socket, so only it is protected, and one whose sender
/// left before it was reached is forgotten rather than answered or
/// rejected.
private func checkBrokerReadsDepartedClients() throws {
    // The socket has to live somewhere short enough for `sun_path`, which
    // the test's own temporary directory is not.
    var rootTemplate = Array(
        "/private/tmp/rotorfs-broker-departed.XXXXXX".utf8CString)
    guard rootTemplate.withUnsafeMutableBufferPointer({ buffer in
        mkdtemp(buffer.baseAddress)
    }) != nil else {
        fatalError("the test could not make a short broker root")
    }
    let root = String(cString: rootTemplate)
    defer { try? FileManager.default.removeItem(atPath: root) }
    let path = root + "/s"
    var address = sockaddr_un()
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    address.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(path.utf8CString)
    check(pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path),
          "the test socket path does not fit a Unix socket address")
    withUnsafeMutableBytes(of: &address.sun_path) { destination in
        pathBytes.withUnsafeBytes { source in
            destination.copyBytes(from: source)
        }
    }
    let listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    check(listener >= 0, "the test could not make a broker socket")
    defer {
        Darwin.close(listener)
        Darwin.unlink(path)
    }
    let bound = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    check(bound == 0 && Darwin.listen(listener, 4) == 0,
          "the test could not stand in for a broker")
    let connectionID = uuid(0x4d)

    func message(
        _ magic: UInt32, connection: UUID = connectionID,
        version: UInt32 = TLCredentialBroker.protocolVersion, outcome: UInt32? = nil
    ) -> [UInt8] {
        var bytes: [UInt8] = []
        for word in [magic, version] {
            var encoded = word.bigEndian
            bytes += withUnsafeBytes(of: &encoded) { Array($0) }
        }
        var identifier = connection.uuid
        bytes += withUnsafeBytes(of: &identifier) { Array($0) }
        if let outcome {
            var encoded = outcome.bigEndian
            bytes += withUnsafeBytes(of: &encoded) { Array($0) }
        }
        return bytes
    }

    /// A client that connects, sends `bytes`, and closes at once — or
    /// stays, answering its descriptor, when `waits`.
    func client(sending bytes: [UInt8], waits: Bool = false) -> Int32 {
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        check(descriptor >= 0, "the test could not make a client socket")
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(
                    descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        check(connected == 0, "the test client could not reach the broker socket")
        if !bytes.isEmpty {
            let sent = bytes.withUnsafeBytes {
                Darwin.write(descriptor, $0.baseAddress!, $0.count)
            }
            check(sent == bytes.count, "the test client could not send its message")
        }
        if waits { return descriptor }
        Darwin.close(descriptor)
        return -1
    }

    // Every message is sent before it is read, so the exchange's bound is
    // a hang guard only.
    let exchangeTimeoutMilliseconds = Int32(testHangGuardSeconds * 1_000)

    func accepted() -> Int32 {
        var readiness = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        check(Darwin.poll(&readiness, 1, exchangeTimeoutMilliseconds) == 1,
              "the client did not reach the broker's listener")
        let descriptor = Darwin.accept(listener, nil, nil)
        check(descriptor >= 0, "the broker could not accept the test client")
        return descriptor
    }

    func validated(_ descriptor: Int32) throws
        -> TLCredentialBrokerRequestLifecycle.Request
    {
        defer { Darwin.close(descriptor) }
        return try TLCredentialBroker.validatedRequest(
            from: descriptor, connectionID: connectionID,
            exchangeTimeoutMilliseconds: exchangeTimeoutMilliseconds)
    }

    // The retired experimental opcode must be rejected at its header,
    // without waiting for a payload or admitting a credential request.
    let retiredRefresh = client(sending: message(0x544c434e), waits: true)
    do {
        _ = try validated(accepted())
        check(false, "the retired name-refresh opcode was accepted")
    } catch {
        check(error.localizedDescription == "The credential request was rejected.",
              "the retired name-refresh opcode was not rejected at its header")
    }
    Darwin.close(retiredRefresh)

    // The sweep's probe: connected and closed without a byte.
    _ = client(sending: [])
    do {
        _ = try validated(accepted())
        check(false, "a probe was read as a request")
    } catch is TLCredentialBrokerDepartedClient {}

    // The module's terminal report, written and closed at once.
    _ = client(sending: message(TLCredentialBroker.terminalMagic))
    try check(try validated(accepted()) == .terminal,
              "a terminal report the module closed behind was not read")

    // The module's resume report, the same way.
    _ = client(sending: message(
        TLCredentialBroker.resumeReportMagic,
        outcome: TLCredentialBrokerResumeOutcome.readOnlyDowngrade.rawValue))
    try check(try validated(accepted()) == .resumeReport(.readOnlyDowngrade),
              "a resume report the module closed behind was not read")

    // A credential request from a module still waiting: read, and its
    // socket protected for the answer.
    let waiting = client(sending: message(TLCredentialBroker.requestMagic),
                         waits: true)
    let served = accepted()
    try check(TLCredentialBroker.validatedRequest(
        from: served, connectionID: connectionID,
        exchangeTimeoutMilliseconds: exchangeTimeoutMilliseconds) == .credential,
              "a credential request from a waiting module was not read")
    var sendTimeout = timeval()
    var sendTimeoutBytes = socklen_t(MemoryLayout<timeval>.size)
    check(getsockopt(served, SOL_SOCKET, SO_SNDTIMEO,
                     &sendTimeout, &sendTimeoutBytes) == 0 &&
          sendTimeout.tv_sec == testHangGuardSeconds,
          "the answer to a credential request is not bounded by the exchange timeout")
    var noSignal: Int32 = 0
    var noSignalBytes = socklen_t(MemoryLayout<Int32>.size)
    check(getsockopt(served, SOL_SOCKET, SO_NOSIGPIPE,
                     &noSignal, &noSignalBytes) == 0 && noSignal != 0,
          "the answer to a credential request could raise SIGPIPE")
    // A revalidation stuck on the configuration lock gives up once the
    // module has: a module still waiting reads as present, its closed end
    // as gone.
    check(!TLCredentialBroker.clientHasLeft(served),
          "a module waiting for its answer read as gone")
    Darwin.close(waiting)
    check(TLCredentialBroker.clientHasLeft(served),
          "a module that closed its request read as still waiting")
    Darwin.close(served)

    // Both explicit mounted intents use the same authenticated, bounded exchange.
    for (magic, access) in [(TLCredentialBroker.readOnlyIntentMagic, TLShareAccess.readOnly),
                            (TLCredentialBroker.readWriteIntentMagic, TLShareAccess.readWrite)] {
        let descriptor = client(sending: message(magic), waits: true)
        defer { Darwin.close(descriptor) }
        let request = try validated(accepted())
        check(request == .mountedCredential(access), "mounted access intent survives the local wire")
        var lifecycle = TLCredentialBrokerRequestLifecycle(armed: false)
        check(lifecycle.begin(request) == .rejectCredential,
              "mounted intent cannot arm a disconnected session")
        check(lifecycle.rearmForResume() && lifecycle.begin(request) == .acquireCredential,
              "an explicitly armed resume accepts mounted intent")
        lifecycle.finishCredentialHandoff(succeeded: true)
        check(lifecycle.begin(request) == .rejectCredential && lifecycle.servedResumeCredential,
              "mounted intent cannot acquire a second credential per reconnect")
    }
    for malformed in [message(0x544c4941),
                      message(TLCredentialBroker.readWriteIntentMagic, version: 11),
                      message(TLCredentialBroker.readOnlyIntentMagic, connection: uuid(0x4e)),
                      Array(message(TLCredentialBroker.readWriteIntentMagic).prefix(23))] {
        _ = client(sending: malformed)
        do {
            _ = try validated(accepted())
            check(false, "unknown, stale, misdirected or truncated mounted intent was accepted")
        } catch is TLCredentialBrokerDepartedClient {
            check(false, "malformed mounted intent was treated as an empty probe")
        } catch {}
    }

    // A credential request whose module gave up before it was reached.
    _ = client(sending: message(TLCredentialBroker.requestMagic))
    do {
        _ = try validated(accepted())
        check(false, "a request from a module that left was taken as one to answer")
    } catch is TLCredentialBrokerDepartedClient {}

    // Another connection's report is a rejection, closed behind or not.
    _ = client(sending: message(
        TLCredentialBroker.terminalMagic, connection: uuid(0x4e)))
    do {
        _ = try validated(accepted())
        check(false, "another connection's report was taken")
    } catch is TLCredentialBrokerDepartedClient {
        check(false, "another connection's report was forgotten rather than rejected")
    } catch {
        check(error.localizedDescription == "The credential request was rejected.",
              "another connection's report was not rejected as a request")
    }
}

/// A command the Agent builds is refused before the helper host runs it:
/// identifiers that are zero or equal, a challenge that is not 64
/// hexadecimal digits, a port only a proof server may leave to the kernel,
/// a probe's pin or device the registry would refuse, and text C would read
/// cut short. The commands it does build pass.
private func checkHelperCommandValidation() throws {
    typealias Failure = RotorFSHelperCommand.Failure
    let challenge = "000102030405060708090a0b0c0d0e0f" +
        "101112131415161718191a1b1c1d1e1f"
    let zero = "00000000-0000-0000-0000-000000000000"
    let pin = String(repeating: "0123456789abcdef", count: 4)
    let client = RotorFSPeerProofHelperCommand(
        mode: .client, address: "10.0.0.2", rdmaDevice: "rotrdma0",
        port: 49_152,
        transactionID: UUID(uuidString: "aaaaaaaa-1111-4111-8111-11111111111f")!,
        trustID: UUID(uuidString: "bbbbbbbb-2222-4222-8222-22222222222e")!,
        challenge: challenge)
    let ephemeral = RotorFSPeerProofHelperCommand(
        mode: .server, address: "10.0.0.1", rdmaDevice: "rotrdma0", port: 0,
        transactionID: client.transactionID, trustID: client.trustID,
        challenge: challenge)
    check(ephemeral.challengeBytes == Array(0..<UInt8(32)) &&
            RotorFSPeerProofHelperCommand(
                mode: .client, address: "10.0.0.2", rdmaDevice: "rotrdma0",
                port: 49_152, transactionID: client.transactionID,
                trustID: client.trustID, challenge: challenge.uppercased())
                .challengeBytes == Array(0..<UInt8(32)),
          "a challenge reads in either case")
    let probe = TLShareRouteProbeCommand(
        address: "10.0.0.2", port: 19_820, rdmaDevice: "rdma_en7",
        peerFingerprint: pin, trustID: client.transactionID,
        shareID: client.trustID)
    let proofRefusals: [(RotorFSPeerProofHelperCommand, String)] = [
        (RotorFSPeerProofHelperCommand(
            mode: .client, address: "10.0.0.2", rdmaDevice: "rotrdma0",
            port: 49_152, transactionID: UUID(uuidString: zero)!,
            trustID: client.trustID, challenge: challenge),
         "transaction-id must be a nonzero UUID"),
        (RotorFSPeerProofHelperCommand(
            mode: .server, address: "10.0.0.1", rdmaDevice: "rotrdma0",
            port: 0, transactionID: client.transactionID,
            trustID: UUID(uuidString: zero)!, challenge: challenge),
         "trust-id must be a nonzero UUID"),
        (RotorFSPeerProofHelperCommand(
            mode: .client, address: "10.0.0.2", rdmaDevice: "rotrdma0",
            port: 49_152, transactionID: client.transactionID,
            trustID: client.transactionID, challenge: challenge),
         "transaction-id and trust-id must be distinct"),
        (RotorFSPeerProofHelperCommand(
            mode: .server, address: "10.0.0.1", rdmaDevice: "rotrdma0",
            port: 0, transactionID: client.transactionID,
            trustID: client.trustID, challenge: String(challenge.dropLast(2))),
         "challenge must contain exactly 64 hexadecimal digits"),
        (RotorFSPeerProofHelperCommand(
            mode: .client, address: "10.0.0.2", rdmaDevice: "rotrdma0",
            port: 0, transactionID: client.transactionID,
            trustID: client.trustID, challenge: challenge),
         "requested dimensions exceed safety limits"),
        (RotorFSPeerProofHelperCommand(
            mode: .client, address: "10.0.0.2\u{0}1", rdmaDevice: "rotrdma0",
            port: 49_152, transactionID: client.transactionID,
            trustID: client.trustID, challenge: challenge),
         "the address and device must be text without NUL"),
        (RotorFSPeerProofHelperCommand(
            mode: .server, address: "10.0.0.1", rdmaDevice: "rot\u{0}rdma0",
            port: 0, transactionID: client.transactionID,
            trustID: client.trustID, challenge: challenge),
         "the address and device must be text without NUL"),
    ]
    let probeRefusals: [(TLShareRouteProbeCommand, String)] = [
        (TLShareRouteProbeCommand(
            address: "10.0.0.2", port: 19_820, rdmaDevice: "rdma_en7",
            peerFingerprint: String(pin.dropLast()), trustID: probe.trustID,
            shareID: probe.shareID),
         "peer-fingerprint must contain exactly 64 hexadecimal digits"),
        (TLShareRouteProbeCommand(
            address: "10.0.0.2", port: 19_820, rdmaDevice: "rdma\u{0}en7",
            peerFingerprint: pin, trustID: probe.trustID,
            shareID: probe.shareID),
         TLShareRouteProbeCommand.identitiesRefusal),
        (TLShareRouteProbeCommand(
            address: "10.0.0.2", port: 19_820, rdmaDevice: "rdma_en7",
            peerFingerprint: pin, trustID: probe.trustID,
            shareID: UUID(uuidString: zero)!),
         TLShareRouteProbeCommand.identitiesRefusal),
        (TLShareRouteProbeCommand(
            address: "10.0.0.2", port: 19_820, rdmaDevice: "rdma_en7",
            peerFingerprint: pin, trustID: UUID(uuidString: zero)!,
            shareID: probe.shareID),
         TLShareRouteProbeCommand.identitiesRefusal),
        (TLShareRouteProbeCommand(
            address: "10.0.0.2", port: 0, rdmaDevice: "rdma_en7",
            peerFingerprint: pin, trustID: probe.trustID,
            shareID: probe.shareID),
         "requested dimensions exceed safety limits"),
        (TLShareRouteProbeCommand(
            address: "10.0.0.2\u{0}", port: 19_820, rdmaDevice: "rdma_en7",
            peerFingerprint: pin, trustID: probe.trustID,
            shareID: probe.shareID),
         "the address and device must be text without NUL"),
    ]
    let commands = proofRefusals.map { (RotorFSHelperCommand.peerProof($0.0), $0.1) } +
        probeRefusals.map { (RotorFSHelperCommand.routeProbe($0.0), $0.1) }
    for (command, expected) in commands {
        do {
            try command.validate()
            fatalError("the helper accepted \(command)")
        } catch let failure as Failure {
            check(failure == .invalid(expected),
                  "the helper refuses \(command) as \(expected), not \(failure)")
        }
    }
    try RotorFSHelperCommand.peerProof(client).validate()
    try RotorFSHelperCommand.peerProof(ephemeral).validate()
    try RotorFSHelperCommand.routeProbe(probe).validate()

    try RotorFSHelperCommand.routeProbe(TLShareRouteProbeCommand(
        address: probe.address, port: probe.port, rdmaDevice: probe.rdmaDevice,
        peerFingerprint: pin.uppercased(), trustID: probe.trustID,
        shareID: probe.shareID)).validate()
}

/// A share server the Agent hosts is refused before it serves as the one
/// value that is wrong: an empty name, a name over 64 bytes, port 0, or a
/// peer the registry would refuse. The configuration it does build passes.
private func checkShareServerConfigurationValidation() throws {
    let pin = String(repeating: "0123456789abcdef", count: 4)
    let peer = RotorFSShareServerConfiguration.Peer(
        trustID: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!,
        fingerprint: pin, rdmaDevice: "rdma_en3")
    let valid = RotorFSShareServerConfiguration(
        bindAddress: "0.0.0.0", port: 19_820, root: "/tmp",
        shareID: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
        name: "Cold Start", readOnly: false, telemetryPath: nil,
        peers: [peer, .init(trustID: peer.trustID, fingerprint: pin,
                            rdmaDevice: "")])
    try valid.validate()
    func with(
        _ change: (inout RotorFSShareServerConfiguration) -> Void
    ) -> RotorFSShareServerConfiguration {
        var configuration = valid
        change(&configuration)
        return configuration
    }
    func withPeer(_ peer: RotorFSShareServerConfiguration.Peer)
        -> RotorFSShareServerConfiguration {
        with { $0.peers = [peer] }
    }
    let peerFormat = RotorFSShareServerConfiguration.Failure.invalid(
        "authorized-peer must be TRUST_UUID:SPKI_FINGERPRINT:RDMA_DEVICE")
    let refused: [(RotorFSShareServerConfiguration,
                   RotorFSShareServerConfiguration.Failure)] = [
        (with { $0.port = 0 }, .invalid("port must not be 0")),
        (with { $0.name = String(repeating: "n", count: 65) },
         .invalid("share-name must be at most 64 bytes")),
        (with { $0.name = "" },
         .invalid("the address, paths and share name must be nonempty text")),
        (with { $0.root = "/tmp\u{0}" },
         .invalid("the address, paths and share name must be nonempty text")),
        (withPeer(.init(trustID: UUID(uuidString:
            "00000000-0000-0000-0000-000000000000")!,
            fingerprint: pin, rdmaDevice: "rdma_en3")), peerFormat),
        (withPeer(.init(trustID: peer.trustID,
            fingerprint: String(pin.dropLast()) + "g", rdmaDevice: "rdma_en3")),
         peerFormat),
        (withPeer(.init(trustID: peer.trustID, fingerprint: pin,
            rdmaDevice: "rdma-en3")), peerFormat),
        (withPeer(.init(trustID: peer.trustID, fingerprint: pin,
            rdmaDevice: String(repeating: "d", count: 64))), peerFormat),
    ]
    for (configuration, expected) in refused {
        do {
            try configuration.validate()
            fatalError("the share server accepted \(configuration)")
        } catch let failure as RotorFSShareServerConfiguration.Failure {
            check(failure == expected,
                  "the share server refuses \(configuration) as \(expected), not \(failure)")
        }
    }
}

/// A connected socket's local address names the one interface it is
/// bound to. The loopback addresses are the two every Mac holds.
private func checkLocalInterfaceByAddress() {
    let enumerations = RotorFSTestCounter()
    TLRDMADeviceEnumeration.install {
        enumerations.increment()
        return nil
    }
    defer { TLRDMADeviceEnumeration.install(nil) }
    check(TLRDMADeviceEnumeration.identifiedThunderboltDevices().isEmpty,
          "the classifier regression did not start with a cold RDMA identity cache")
    // Classifying lo0 reads the same interface types a port is read from,
    // so the enumeration count after the loop means something on a Mac
    // with no Thunderbolt port too; a port this Mac has must read as one.
    _ = RotorFSLocalLinkClassifier.classify(interfaceName: "lo0")
    for name in RotorFSLocalLinkClassifier.registeredThunderboltInterfaces() {
        check(RotorFSLocalLinkClassifier.classify(interfaceName: name) == .thunderbolt,
              "registered Thunderbolt hardware was classified as Ethernet before its first probe")
    }
    check(enumerations.value == 0,
          "cold link classification opened RDMA devices")
    check(RotorFSLocalLinkClassifier.interfaceName(
            holdingAddress: [127, 0, 0, 1]) == "lo0",
          "the IPv4 loopback address was not found on lo0")
    check(RotorFSLocalLinkClassifier.interfaceName(
            holdingAddress: [UInt8](repeating: 0, count: 15) + [1]) == "lo0",
          "the IPv6 loopback address was not found on lo0")
    check(RotorFSLocalLinkClassifier.interfaceName(
            holdingAddress: [192, 0, 2, 1]) == nil,
          "an address this Mac does not hold named an interface")
    check(RotorFSLocalLinkClassifier.interfaceName(
            holdingAddress: [127, 0, 0]) == nil,
          "an address of no address family named an interface")
    check(RotorFSLocalLinkClassifier.classify(
            interfaceName: "en7", activeRDMADevices: ["rdma_en7"],
            interfaceTypes: ["en7": .ethernet]) == .thunderbolt,
          "positive RDMA mapping identifies an independent Thunderbolt port")
    check(RotorFSLocalLinkClassifier.classify(
            interfaceName: "en8", activeRDMADevices: ["rdma_en7"],
            interfaceTypes: ["en8": .ethernet]) == .ethernet,
          "an en prefix alone cannot identify Thunderbolt")
}

private func checkConnectionLifecyclePolicies(in temporary: URL) throws {
    let root = temporary.appendingPathComponent(
        "connection-lifecycle-policies", isDirectory: true)
    try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: true)
    let ownedPath = root.appendingPathComponent("owned").path
    let preexistingPath = root.appendingPathComponent("preexisting").path

    let connectionID = uuid(7_001)
    let exactMount = TLMountRecord(
        source: "rotorfs://connection/\(connectionID.uuidString.lowercased())",
        fileSystemType: "rotorfs", mountPoint: ownedPath)
    let otherMount = TLMountRecord(
        source: "rotorfs://connection/\(uuid(7_002).uuidString.lowercased())",
        fileSystemType: "rotorfs", mountPoint: ownedPath)
    let ambiguousMount = TLMountRecord(
        source: "rotorfs://other/prefix/\(connectionID.uuidString.lowercased())",
        fileSystemType: "rotorfs", mountPoint: ownedPath)
    check(
        exactMount.connectionID == connectionID &&
            otherMount.connectionID != connectionID &&
            ambiguousMount.connectionID == nil,
        "mount identity uses the exact RotorFS connection UUID")
    check(
        TLMountSafety.inspect(
            at: ownedPath, records: [exactMount]) == .present(exactMount) &&
            TLMountSafety.inspect(
                at: preexistingPath, records: [exactMount]) == .absent,
        "mount inspection distinguishes an exact mount from proved absence")
    guard case .unavailable = TLMountSafety.inspect(
        at: ownedPath, records: nil) else {
        fatalError("mount inspection treated an unavailable table as absence")
    }
    // A mount point is compared by its spelling and its parent, with no
    // question to the file system about the mount point itself: the volume
    // mounted there answers that question, and one that is being handed
    // over answers only after the session that asks has resumed. No test
    // can make an `lstat` wait, so the answers are checked here and the
    // hint that keeps `URL` from asking is pinned by text.
    let real = root.appendingPathComponent("real", isDirectory: true)
    try FileManager.default.createDirectory(
        at: real.appendingPathComponent("folder", isDirectory: true),
        withIntermediateDirectories: true)
    try Data().write(to: real.appendingPathComponent("file"))
    let link = root.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(
        at: link, withDestinationURL: real)
    let realForm = TLMountSafety.comparisonPath(real.path)
    check(
        ["folder", "file", "missing"].allSatisfy { leaf in
            let form = TLMountSafety.comparisonPath(
                real.appendingPathComponent(leaf).path)
            return form == realForm + "/" + leaf &&
                form == TLMountSafety.comparisonPath(
                    link.appendingPathComponent(leaf).path) &&
                form == TLMountSafety.comparisonPath(
                    real.path + "/./" + leaf + "/")
        },
        "a mount point compares by its resolved parent and its own name, whatever stands there")
    let productCore = try String(
        contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Product/TLProductCore.swift"),
        encoding: .utf8)
    check(
        productCore.contains(
            "let requested = URL(fileURLWithPath: path, isDirectory: true)"),
        "the mount point comparison asks the mounted volume whether it is a directory")
    check(
        TLConnectionMountMonitoringPolicy.decide(
            inspection: .present(exactMount),
            connectionID: connectionID) == .exactMountPresent &&
            TLConnectionMountMonitoringPolicy.decide(
                inspection: .present(otherMount),
                connectionID: connectionID) == .mountDisappeared &&
            TLConnectionMountMonitoringPolicy.decide(
                inspection: .absent,
                connectionID: connectionID) == .mountDisappeared &&
            TLConnectionMountMonitoringPolicy.decide(
                inspection: .unavailable("test mount-table failure"),
                connectionID: connectionID) ==
                .inspectionUnavailable("test mount-table failure"),
        "mount monitoring preserves an unavailable inspection as unknown")
    check(
        TLConnectionFinalMountOutcomePolicy.outcome(
            inspection: .present(exactMount),
            connectionID: connectionID) == .exactPresent &&
            TLConnectionFinalMountOutcomePolicy.outcome(
                inspection: .absent,
                connectionID: connectionID) == .exactAbsent &&
            TLConnectionFinalMountOutcomePolicy.outcome(
                inspection: .present(otherMount),
                connectionID: connectionID) == .unproved &&
            TLConnectionFinalMountOutcomePolicy.outcome(
                inspection: .unavailable("test mount-table failure"),
                connectionID: connectionID) == .unproved,
        "final interruption inspection distinguishes exact present, exact absent, and unproved")
    // A resume adopts the directory its volume was mounted through before
    // it reads any mount table, so both reads it then makes can only take
    // that claim back, and only on proof. The table read that finds no
    // exact mount and the inspection that finds nothing — or another
    // volume — where the mount stood are the proofs; a table neither read
    // could see is not one, and leaves a standing volume's socket path
    // exactly where the module expects it.
    check(
        TLSessionDirectoryClaimPolicy.retainsClaimedDirectory(
            exactMounts: .records([exactMount])) &&
            !TLSessionDirectoryClaimPolicy.retainsClaimedDirectory(
                exactMounts: .records([])) &&
            TLSessionDirectoryClaimPolicy.retainsClaimedDirectory(
                exactMounts: .unavailable("test mount-table failure")),
        "a resume keeps its adopted directory unless the mount table proves the exact volume gone")
    check(
        TLSessionDirectoryClaimPolicy.retainsClaimedDirectory(
            inspection: .present(exactMount),
            connectionID: connectionID) &&
            !TLSessionDirectoryClaimPolicy.retainsClaimedDirectory(
                inspection: .absent, connectionID: connectionID) &&
            !TLSessionDirectoryClaimPolicy.retainsClaimedDirectory(
                inspection: .present(otherMount),
                connectionID: connectionID) &&
            TLSessionDirectoryClaimPolicy.retainsClaimedDirectory(
                inspection: .unavailable("test mount-table failure"),
                connectionID: connectionID),
        "an unreadable second mount inspection keeps the adopted directory, and a replaced mount releases it")
    check(
        (try? TLMountSafety.requireRotorFSMount(
            inspection: .present(exactMount),
            connectionID: connectionID)) == exactMount &&
            (try? TLMountSafety.requireRotorFSMount(
                inspection: .present(otherMount),
                connectionID: connectionID)) == nil &&
            (try? TLMountSafety.requireRotorFSMount(
                inspection: .unavailable("test mount-table failure"),
                connectionID: connectionID)) == nil,
        "the exact-mount proof is made from the inspection the retention decision was made from")
    var drainedBrokerQueue = TLCredentialBrokerDrainState()
    drainedBrokerQueue.record(.rejectedRequest)
    drainedBrokerQueue.record(.handledRequest)
    drainedBrokerQueue.record(.idle)
    check(
        drainedBrokerQueue.completedBoundedPass &&
            drainedBrokerQueue.reachedIdle &&
            drainedBrokerQueue.attemptedRequestCount == 2 &&
            drainedBrokerQueue.rejectedRequestCount == 1,
        "broker drain consumes rejected and handled requests through idle")
    var cappedBrokerQueue = TLCredentialBrokerDrainState()
    for _ in 0..<TLCredentialBrokerDrainLimits.maximumImmediateRequests {
        cappedBrokerQueue.record(.handledRequest)
    }
    check(
        cappedBrokerQueue.completedBoundedPass &&
            !cappedBrokerQueue.mayAttemptRequest &&
            !cappedBrokerQueue.reachedIdle,
        "broker drain bounds an always-readable request queue")
    let incompleteBrokerQueue = TLCredentialBrokerDrainState()
    var failedBrokerQueue = TLCredentialBrokerDrainState()
    failedBrokerQueue.record(.infrastructureFailure)
    check(
        TLConnectionRelayInterruptionPolicy.cause(
            terminalReportReceived: true, transportIsDead: true,
            brokerDrainState: incompleteBrokerQueue,
            relayLossGraceExpired: false,
            brokerDrainCompletedAfterLoss: false) == .serverEnded &&
            TLConnectionRelayInterruptionPolicy.cause(
                terminalReportReceived: false, transportIsDead: true,
                brokerDrainState: incompleteBrokerQueue,
                relayLossGraceExpired: true,
                brokerDrainCompletedAfterLoss: true) == nil &&
            TLConnectionRelayInterruptionPolicy.cause(
                terminalReportReceived: false, transportIsDead: true,
                brokerDrainState: drainedBrokerQueue,
                relayLossGraceExpired: false,
                brokerDrainCompletedAfterLoss: true) == nil &&
            TLConnectionRelayInterruptionPolicy.cause(
                terminalReportReceived: false, transportIsDead: true,
                brokerDrainState: drainedBrokerQueue,
                relayLossGraceExpired: true,
                brokerDrainCompletedAfterLoss: false) == nil &&
            TLConnectionRelayInterruptionPolicy.cause(
                terminalReportReceived: false, transportIsDead: true,
                brokerDrainState: drainedBrokerQueue,
                relayLossGraceExpired: true,
                brokerDrainCompletedAfterLoss: true) == .transportLost &&
            TLConnectionRelayInterruptionPolicy.cause(
                terminalReportReceived: false, transportIsDead: false,
                brokerDrainState: cappedBrokerQueue,
                relayLossGraceExpired: true,
                brokerDrainCompletedAfterLoss: true) == nil &&
            TLConnectionRelayInterruptionPolicy
                .brokerInfrastructureFailureCause(
                    transportIsDead: false,
                    brokerDrainState: failedBrokerQueue) ==
                .transportHealthUnproved &&
            TLConnectionRelayInterruptionPolicy
                .brokerInfrastructureFailureCause(
                    transportIsDead: true,
                    brokerDrainState: failedBrokerQueue) == nil,
        "terminal report wins and relay loss requires grace plus a bounded drain completed after loss")
    check(
        TLConnectionRelayInterruptionPolicy.cause(
            terminalReportReceived: true, transportIsDead: false,
            brokerDrainState: drainedBrokerQueue,
            relayLossGraceExpired: false,
            brokerDrainCompletedAfterLoss: false) == .serverEnded,
        "a terminal report before relay EOF names the server's end")
    check(
        TLConnectionRelayInterruptionPolicy.laneLost(links: 2, lost: 1) &&
            TLConnectionRelayInterruptionPolicy.laneLost(links: 4, lost: 3) &&
            !TLConnectionRelayInterruptionPolicy.laneLost(links: 2, lost: 0) &&
            !TLConnectionRelayInterruptionPolicy.laneLost(links: 2, lost: 2) &&
            !TLConnectionRelayInterruptionPolicy.laneLost(links: 1, lost: 1),
        "a lost lane is one link or more gone while another stays up")
    let monotonicStart: UInt64 = 10_000_000_000
    let oneSecond = TLMonotonicTimePolicy.nanoseconds(for: 1)
    check(
        !TLMonotonicTimePolicy.hasElapsed(
            1, since: monotonicStart,
            at: monotonicStart + oneSecond - 1) &&
            TLMonotonicTimePolicy.hasElapsed(
                1, since: monotonicStart,
                at: monotonicStart + oneSecond) &&
            !TLMonotonicTimePolicy.hasElapsed(
                1, since: monotonicStart, at: monotonicStart - 1),
        "monotonic elapsed policy uses uptime deltas and rejects a backward sample")
    check(
        TLConnectionRelayInterruptionPolicy.shouldProbeRDMA(
            transportIsDead: false,
            lastStartedAtNanoseconds: nil,
            sampledAtNanoseconds: monotonicStart) &&
            !TLConnectionRelayInterruptionPolicy.shouldProbeRDMA(
                transportIsDead: false,
                lastStartedAtNanoseconds: monotonicStart,
                sampledAtNanoseconds: monotonicStart + oneSecond - 1) &&
            TLConnectionRelayInterruptionPolicy.shouldProbeRDMA(
                transportIsDead: false,
                lastStartedAtNanoseconds: monotonicStart,
                sampledAtNanoseconds: monotonicStart + oneSecond) &&
            !TLConnectionRelayInterruptionPolicy.shouldProbeRDMA(
                transportIsDead: true,
                lastStartedAtNanoseconds: monotonicStart,
                sampledAtNanoseconds: monotonicStart + 10 * oneSecond),
        "RDMA cadence starts from the monotonic probe sample and skips probes after loss")
    let relayPhysicalLossAt = monotonicStart
    let relayLossSignaledAt = relayPhysicalLossAt +
        TLMonotonicTimePolicy.nanoseconds(
            for: TimeInterval(
                TLPinnedTLSKeepalivePolicy.cable.failureDetectionBoundSeconds))
    let slowProbeCompleted = relayLossSignaledAt +
        TLMonotonicTimePolicy.nanoseconds(
            for: TLConnectionRelayInterruptionPolicy
                .maximumSynchronousRDMAProbeSeconds)
    let postLossDrainCompleted = slowProbeCompleted +
        TLMonotonicTimePolicy.nanoseconds(
            for: TLCredentialBrokerDrainLimits.maximumPassSeconds)
    let deadAfterProbe =
        TLConnectionRelayInterruptionPolicy.transportIsDead(
            relayIsActiveAfterProbe: false,
            directTransportIsDead: false)
    check(
        deadAfterProbe &&
            TLConnectionRelayInterruptionPolicy.relayLossGraceExpired(
                observedAtNanoseconds: relayLossSignaledAt,
                sampledAtNanoseconds: postLossDrainCompleted) &&
            !TLConnectionRelayInterruptionPolicy
                .brokerDrainCompletedAfterLoss(
                    observedAtNanoseconds: relayLossSignaledAt,
                    completedAtNanoseconds: relayLossSignaledAt - 1) &&
            TLConnectionRelayInterruptionPolicy
                .brokerDrainCompletedAfterLoss(
                    observedAtNanoseconds: relayLossSignaledAt,
                    completedAtNanoseconds: postLossDrainCompleted) &&
            TLConnectionRelayInterruptionPolicy.cause(
                terminalReportReceived: false,
                transportIsDead: deadAfterProbe,
                brokerDrainState: drainedBrokerQueue,
                relayLossGraceExpired: true,
                brokerDrainCompletedAfterLoss: true) == .transportLost &&
            !TLConnectionRelayInterruptionPolicy.shouldProbeRDMA(
                transportIsDead: deadAfterProbe,
                lastStartedAtNanoseconds: relayLossSignaledAt,
                sampledAtNanoseconds: slowProbeCompleted + oneSecond) &&
            TimeInterval(
                TLPinnedTLSKeepalivePolicy.cable.failureDetectionBoundSeconds) +
                TLConnectionRelayInterruptionPolicy
                    .worstCaseRelayClassificationAfterSignalSeconds <=
                TLConnectionRelayInterruptionPolicy
                    .maximumLossDetectionSeconds,
        "TCP keepalive loss during a worst-case RDMA probe is classified after a post-loss drain within five seconds")

    let staleProbeStartedAt = monotonicStart + 10 * oneSecond
    let directPhysicalLossAt = staleProbeStartedAt + 1
    let staleProbeCompletedAt = staleProbeStartedAt +
        TLMonotonicTimePolicy.nanoseconds(
            for: TLConnectionRelayInterruptionPolicy
                .maximumSuccessfulRDMAProbeSeconds)
    let freshProbeStartedAt = staleProbeCompletedAt +
        TLMonotonicTimePolicy.nanoseconds(
            for: TLCredentialBrokerDrainLimits.maximumPassSeconds)
    let freshProbeCompletedAt = freshProbeStartedAt +
        TLMonotonicTimePolicy.nanoseconds(
            for: TLConnectionRelayInterruptionPolicy
                .maximumSuccessfulRDMAProbeSeconds)
    let directObservedAt = freshProbeCompletedAt
    let directClassificationAt = directObservedAt +
        TLMonotonicTimePolicy.nanoseconds(
            for: max(
                TLConnectionRelayInterruptionPolicy.relayLossGraceSeconds,
                TLCredentialBrokerDrainLimits.maximumPassSeconds))
    let staleActiveProbe =
        TLDirectRDMADeviceProbeResult.available(["rdma_en3"])
    let successfulDirectAbsenceProbe =
        TLDirectRDMADeviceProbeResult.available([])
    let directTransportIsDead = successfulDirectAbsenceProbe
        .provesSelectedDeviceAbsent("rdma_en3")
    let directDetectionElapsedNanoseconds =
        directClassificationAt - directPhysicalLossAt
    check(
        !staleActiveProbe.provesSelectedDeviceAbsent("rdma_en3") &&
            TLConnectionRelayInterruptionPolicy
                .successfulRDMAProbeIsFresh(
                    startedAtNanoseconds: staleProbeStartedAt,
                    observedAtNanoseconds: staleProbeCompletedAt) &&
            !TLConnectionRelayInterruptionPolicy
                .successfulRDMAProbeIsFresh(
                    startedAtNanoseconds: staleProbeStartedAt,
                    observedAtNanoseconds: staleProbeCompletedAt + 1) &&
            TLConnectionRelayInterruptionPolicy.shouldProbeRDMA(
                transportIsDead: false,
                lastStartedAtNanoseconds: staleProbeStartedAt,
                sampledAtNanoseconds: freshProbeStartedAt) &&
            directTransportIsDead &&
            TLConnectionRelayInterruptionPolicy.relayLossGraceExpired(
            observedAtNanoseconds: directObservedAt,
            sampledAtNanoseconds: directClassificationAt) &&
            TLConnectionRelayInterruptionPolicy
                .brokerDrainCompletedAfterLoss(
                    observedAtNanoseconds: directObservedAt,
                    completedAtNanoseconds: directClassificationAt) &&
            TLConnectionRelayInterruptionPolicy.cause(
                terminalReportReceived: false,
                transportIsDead: directTransportIsDead,
                brokerDrainState: drainedBrokerQueue,
                relayLossGraceExpired: true,
                brokerDrainCompletedAfterLoss: true) == .transportLost &&
            directDetectionElapsedNanoseconds <=
                TLMonotonicTimePolicy.nanoseconds(
                    for: TLConnectionRelayInterruptionPolicy
                        .maximumLossDetectionSeconds) &&
            TLConnectionRelayInterruptionPolicy
                .worstCaseDirectDeviceLossDetectionSeconds <=
                TLConnectionRelayInterruptionPolicy
                    .maximumLossDetectionSeconds - 0.5,
        "elapsed loss detection after an early sample in a near-deadline successful RDMA probe stays within four and a half seconds and reserves half a second of loop margin")

    let unavailableAfterStaleStartedAt = staleProbeCompletedAt +
        TLMonotonicTimePolicy.nanoseconds(
            for: TLCredentialBrokerDrainLimits.maximumPassSeconds)
    let unavailableAfterStaleCompletedAt =
        unavailableAfterStaleStartedAt +
        TLMonotonicTimePolicy.nanoseconds(
            for: TLConnectionRelayInterruptionPolicy
                .maximumSynchronousRDMAProbeSeconds)
    let unavailableMonitoringClassificationAt =
        unavailableAfterStaleCompletedAt +
        TLMonotonicTimePolicy.nanoseconds(
            for: TLCredentialBrokerDrainLimits.maximumPassSeconds)
    let unavailableAfterStaleProbe =
        TLDirectRDMADeviceProbeResult.unavailable
    check(
        !unavailableAfterStaleProbe.provesSelectedDeviceAbsent("rdma_en3") &&
            !TLConnectionRelayInterruptionPolicy
                .directDeviceMonitoringSilenceExpired(
                    monitoringWindowStartedAtNanoseconds:
                        staleProbeStartedAt,
                    hostStallExtensionNanoseconds: nil,
                    sampledAtNanoseconds:
                        unavailableAfterStaleStartedAt) &&
            TLConnectionRelayInterruptionPolicy
                .directDeviceMonitoringSilenceExpired(
                    monitoringWindowStartedAtNanoseconds:
                        staleProbeStartedAt,
                    hostStallExtensionNanoseconds: nil,
                    sampledAtNanoseconds:
                        unavailableAfterStaleCompletedAt) &&
            TLConnectionRelayInterruptionPolicy
                .brokerDrainCompletedAfterLoss(
                    observedAtNanoseconds:
                        unavailableAfterStaleCompletedAt,
                    completedAtNanoseconds:
                        unavailableMonitoringClassificationAt) &&
            unavailableMonitoringClassificationAt - directPhysicalLossAt <=
                TLMonotonicTimePolicy.nanoseconds(
                    for: TLConnectionRelayInterruptionPolicy
                        .maximumLossDetectionSeconds) &&
            TLConnectionRelayInterruptionPolicy
                .worstCaseDirectDeviceLossDetectionSeconds <=
                TLConnectionRelayInterruptionPolicy
                    .maximumLossDetectionSeconds - 0.5,
        "a stale active sample composed with a full unavailable sample stops direct monitoring after one final drain within five seconds")

    // The silence deadline itself: closed exactly four seconds after the
    // window opened, and still open at a probe started three seconds in.
    // What the connection loop does with a probe still running then is
    // driven through `TLDirectDeviceMonitor` below.
    let repeatedUnavailableProbeStart = staleProbeStartedAt +
        TLMonotonicTimePolicy.nanoseconds(for: 3)
    let staleWindowDeadline = staleProbeStartedAt +
        TLMonotonicTimePolicy.nanoseconds(
            for: TLConnectionRelayInterruptionPolicy
                .maximumDirectDeviceMonitoringSilenceSeconds)
    check(
        !TLConnectionRelayInterruptionPolicy
            .directDeviceMonitoringSilenceExpired(
                monitoringWindowStartedAtNanoseconds: staleProbeStartedAt,
                hostStallExtensionNanoseconds: nil,
                sampledAtNanoseconds: repeatedUnavailableProbeStart) &&
            !TLConnectionRelayInterruptionPolicy
                .directDeviceMonitoringSilenceExpired(
                    monitoringWindowStartedAtNanoseconds:
                        staleProbeStartedAt,
                    hostStallExtensionNanoseconds: nil,
                    sampledAtNanoseconds: staleWindowDeadline - 1) &&
            TLConnectionRelayInterruptionPolicy
                .directDeviceMonitoringSilenceExpired(
                    monitoringWindowStartedAtNanoseconds:
                        staleProbeStartedAt,
                    hostStallExtensionNanoseconds: nil,
                    sampledAtNanoseconds: staleWindowDeadline) &&
            TLConnectionRelayInterruptionPolicy.cause(
                terminalReportReceived: true,
                transportIsDead: false,
                brokerDrainState: drainedBrokerQueue,
                relayLossGraceExpired: false,
                brokerDrainCompletedAfterLoss: true) == .serverEnded &&
            TLCredentialBrokerDrainLimits.maximumPassSeconds +
                TLConnectionRelayInterruptionPolicy
                    .worstCaseDirectDeviceLossDetectionSeconds <=
                TLConnectionRelayInterruptionPolicy
                    .maximumLossDetectionSeconds,
        "the silence deadline is exactly four seconds after the window opened, and a terminal report in the final drain wins within the bound")
    checkDirectDeviceMonitoringHostStalls(drainedBrokerQueue: drainedBrokerQueue)

    check(
        TLConnectionTimingPolicy.agentTimeoutsAreSafe,
        "the Agent outwaits a session's wait for a mount, and the service's Stop reply outwaits the Agent")
}

/// A host stall and the monitoring rules for it. Every time is synthetic,
/// in milliseconds of uptime: `TLDirectDeviceMonitor` is fed the checks
/// the connection loop makes, in the loop's order, with what its probe
/// did by then, so nothing here sleeps or depends on how loaded the
/// machine running it is.
private func checkDirectDeviceMonitoringHostStalls(
    drainedBrokerQueue: TLCredentialBrokerDrainState
) {
    typealias Policy = TLConnectionRelayInterruptionPolicy
    typealias Monitor = TLDirectDeviceMonitor
    func ms(_ milliseconds: UInt64) -> UInt64 { milliseconds * 1_000_000 }
    func seconds(_ value: TimeInterval) -> UInt64 {
        TLMonotonicTimePolicy.nanoseconds(for: value)
    }
    let silence = seconds(Policy.maximumDirectDeviceMonitoringSilenceSeconds)
    let drain = seconds(TLCredentialBrokerDrainLimits.maximumPassSeconds)
    let lossBound = seconds(Policy.maximumLossDetectionSeconds - 0.5)
    let cap = seconds(Policy.maximumHostStallExtensionSeconds)
    func expired(_ window: UInt64?, _ stall: UInt64?, _ at: UInt64) -> Bool {
        Policy.directDeviceMonitoringSilenceExpired(
            monitoringWindowStartedAtNanoseconds: window,
            hostStallExtensionNanoseconds: stall,
            sampledAtNanoseconds: at)
    }
    func extended(_ window: UInt64?, _ current: UInt64?, gap: UInt64) -> UInt64? {
        Policy.monitoringWindowExtension(
            monitoringWindowStartedAtNanoseconds: window,
            currentExtensionNanoseconds: current,
            measuredGapNanoseconds: gap)
    }
    func sample(
        _ outcome: TLDirectDeviceSample.Outcome,
        _ requested: UInt64, _ completed: UInt64, hostGap: UInt64 = 0
    ) -> Monitor.Probe {
        .completed(TLDirectDeviceSample(
            outcome: outcome, requestedAtNanoseconds: requested,
            completedAtNanoseconds: completed, hostGapNanoseconds: hostGap))
    }
    // One check of the loop, after an idle broker pass unless told
    // otherwise.
    func loopCheck(
        _ monitor: inout Monitor, _ at: UInt64, _ probe: Monitor.Probe = .idle,
        idlePass: Bool = true, transportIsDead: Bool = false
    ) -> Monitor.Step {
        monitor.check(
            atNanoseconds: at, brokerPassWasIdle: idlePass,
            transportIsDead: transportIsDead, probe: probe)
    }
    // A check every 100 ms, the idle broker pass, from `from` up to but not
    // including `until`, each with the same probe state. The times a probe
    // started come back.
    func loopChecks(
        _ monitor: inout Monitor, from: UInt64, until: UInt64,
        _ probe: Monitor.Probe, transportIsDead: Bool = false
    ) -> [UInt64] {
        var started: [UInt64] = []
        var at = from
        while at < until {
            if loopCheck(&monitor, at, probe,
                         transportIsDead: transportIsDead).startProbe {
                started.append(at)
            }
            at += ms(100)
        }
        return started
    }

    // A host stall's offsets. The fresh sample before the stale one
    // starts a cadence earlier, at 26.584. The stale one is requested at
    // 27.584; the host stands still until 30.38; librdma then runs from
    // 30.390 to 30.393, and the loop reads the sample at 30.406.
    let window = ms(26_584)
    let staleRequested = ms(27_584)
    let enumerationStarted = ms(30_390)
    let staleCompleted = ms(30_394)
    let staleObserved = ms(30_406)
    check(
        !Policy.successfulRDMAProbeIsFresh(
            startedAtNanoseconds: staleRequested,
            observedAtNanoseconds: staleCompleted) &&
            staleObserved + seconds(Policy.maximumSynchronousRDMAProbeSeconds) >
                window + silence,
        "the stalled sample is stale, and a retry held to the two-second worst case could not have started")
    // The loop up to the stale sample, then the retry it starts, which
    // lists the device in 3 ms as the stale sample's own enumeration did.
    // `stallMeasured` false hides the stall from every measure: the pass
    // before the late check served a credential request, and the wait
    // reports no gap. The window then has no extension, so what keeps the
    // session is the retry alone.
    func replayStall(
        staleReadAt: UInt64, stallMeasured: Bool, retryReadAt: UInt64
    ) -> (cadenceHeld: Bool, staleStep: Monitor.Step, afterStale: Monitor,
          afterRetry: Monitor) {
        var monitor = Monitor()
        var cadenceHeld = loopCheck(&monitor, window).startProbe
        cadenceHeld = !loopCheck(
            &monitor, window + ms(100),
            sample(.present, window, window + ms(3))).startProbe &&
            cadenceHeld
        cadenceHeld = loopChecks(
            &monitor, from: window + ms(200), until: staleRequested,
            .idle).isEmpty && cadenceHeld
        cadenceHeld = loopCheck(&monitor, staleRequested).startProbe && cadenceHeld
        let staleStep = loopCheck(
            &monitor, staleReadAt,
            sample(.unanswered, staleRequested, staleCompleted,
                   hostGap: stallMeasured
                       ? enumerationStarted - staleRequested : ms(10)),
            idlePass: stallMeasured)
        let afterStale = monitor
        _ = loopCheck(
            &monitor, retryReadAt,
            sample(.present, staleReadAt, staleReadAt + ms(3)))
        return (cadenceHeld, staleStep, afterStale, monitor)
    }
    // With no stall measured, the retry still starts at 30.406, because the
    // window (closing at 30.584) is open, and its fresh answer opens the
    // window again even when the loop reads it after 30.584.
    let unmeasured = replayStall(
        staleReadAt: staleObserved, stallMeasured: false,
        retryReadAt: ms(30_620))
    check(
        unmeasured.cadenceHeld && unmeasured.staleStep.startProbe &&
            unmeasured.staleStep.checkGapNanoseconds == 0 &&
            unmeasured.staleStep.extendedForGapNanoseconds == nil &&
            unmeasured.afterStale.failureObservedAtNanoseconds == nil &&
            unmeasured.afterStale.hostStallExtensionNanoseconds == nil &&
            expired(window, nil, ms(30_620)) &&
            unmeasured.afterRetry.failureObservedAtNanoseconds == nil &&
            unmeasured.afterRetry.windowStartedAtNanoseconds == staleObserved,
        "the stale sample is followed by a fresh retry before the deadline, and nothing is interrupted")
    // When the stall is measured, the late check and the stale sample
    // each see it, so the window is extended too, and the fresh retry
    // then opens a new window with no extension.
    let measured = replayStall(
        staleReadAt: staleObserved, stallMeasured: true,
        retryReadAt: staleObserved + ms(100))
    check(
        measured.cadenceHeld && measured.staleStep.startProbe &&
            measured.staleStep.checkGapNanoseconds == ms(2_822) &&
            measured.staleStep.extendedForGapNanoseconds == ms(2_822) &&
            measured.afterStale.hostStallExtensionNanoseconds == ms(2_822) &&
            measured.afterStale.failureObservedAtNanoseconds == nil &&
            measured.afterRetry.failureObservedAtNanoseconds == nil &&
            measured.afterRetry.windowStartedAtNanoseconds == staleObserved &&
            measured.afterRetry.hostStallExtensionNanoseconds == nil,
        "the measured stall extends the window once, and the fresh retry opens a new one")
    // Had the host stood still past the deadline, the measured stall would
    // still keep the session: the check that wakes at 31.5 finds the
    // window extended by the time it lost, and its retry is fresh.
    let pastDeadline = replayStall(
        staleReadAt: ms(31_500), stallMeasured: true,
        retryReadAt: ms(31_600))
    check(
        expired(window, nil, ms(31_500)) &&
            pastDeadline.staleStep.startProbe &&
            pastDeadline.afterStale.hostStallExtensionNanoseconds == ms(3_916) &&
            pastDeadline.afterStale.failureObservedAtNanoseconds == nil &&
            pastDeadline.afterRetry.failureObservedAtNanoseconds == nil &&
            pastDeadline.afterRetry.windowStartedAtNanoseconds == ms(31_500),
        "a measured stall that runs past the deadline extends the window by the stall, and the retry after it keeps the session")
    // The same stall measured three ways, each past the threshold: the
    // monitor's own late check, the enumeration thread's late start, and
    // a wait whose polls stopped. Any one extends the window, once.
    let checkGap = staleObserved - staleRequested
    let threadGap = TLRDMADeviceEnumeration.longestHostGapNanoseconds(
        requestedAtNanoseconds: staleRequested,
        queuedAtNanoseconds: staleRequested,
        workerStartedAtNanoseconds: enumerationStarted,
        longestPollGapNanoseconds: ms(10),
        observedAtNanoseconds: staleObserved)
    let pollGap = TLRDMADeviceEnumeration.longestHostGapNanoseconds(
        requestedAtNanoseconds: staleRequested,
        queuedAtNanoseconds: staleRequested,
        workerStartedAtNanoseconds: staleRequested + ms(1),
        longestPollGapNanoseconds: ms(2_796),
        observedAtNanoseconds: staleObserved)
    check(
        checkGap == ms(2_822) && threadGap == ms(2_806) &&
            pollGap == ms(2_796) &&
            extended(window, nil, gap: checkGap) == ms(2_822) &&
            extended(window, nil, gap: threadGap) == ms(2_806) &&
            extended(window, nil, gap: pollGap) == ms(2_796),
        "a late monitor check, a late enumeration thread and a stopped wait each measure the stall")

    // A wedged device holds a thread that started on time while the wait
    // keeps polling, so it measures no stall and gets no extension. A
    // thread that never ran during the wait is the host's doing, and so is
    // nothing an enumeration already running did before this caller came.
    let requested = ms(100_000)
    let wedgedGap = TLRDMADeviceEnumeration.longestHostGapNanoseconds(
        requestedAtNanoseconds: requested, queuedAtNanoseconds: requested,
        workerStartedAtNanoseconds: requested + ms(1),
        longestPollGapNanoseconds: ms(10),
        observedAtNanoseconds: requested + ms(2_000))
    let unscheduledGap = TLRDMADeviceEnumeration.longestHostGapNanoseconds(
        requestedAtNanoseconds: requested, queuedAtNanoseconds: requested,
        workerStartedAtNanoseconds: nil,
        longestPollGapNanoseconds: ms(10),
        observedAtNanoseconds: requested + ms(2_000))
    let joinedGap = TLRDMADeviceEnumeration.longestHostGapNanoseconds(
        requestedAtNanoseconds: requested,
        queuedAtNanoseconds: requested - ms(1_500),
        workerStartedAtNanoseconds: requested - ms(1_499),
        longestPollGapNanoseconds: ms(10),
        observedAtNanoseconds: requested + ms(2_000))
    check(
        wedgedGap == ms(10) && extended(window, nil, gap: wedgedGap) == nil &&
            unscheduledGap == ms(2_000) &&
            extended(window, nil, gap: unscheduledGap) == ms(2_000) &&
            joinedGap == ms(10) && extended(window, nil, gap: joinedGap) == nil,
        "a wedged device measures no host stall, a thread the host never ran does, and a joined enumeration's past does not")

    // A probe still running at the deadline does not hold the decision
    // back. The window opens at 200.0 with a fresh sample; the device then
    // stops answering. The probe at 201.0 times out at 203.0, the retry
    // started then is still running at 204.0 when the window closes, and
    // its answer, which comes after the deadline, does not move the
    // decision.
    let quietWindow = ms(200_000)
    let quietDeadline = quietWindow + silence
    var inFlight = Monitor()
    let opened = loopCheck(&inFlight, quietWindow).startProbe
    _ = loopCheck(&inFlight, quietWindow + ms(100),
                  sample(.present, quietWindow, quietWindow + ms(3)))
    let cadenceStarts = loopChecks(
        &inFlight, from: quietWindow + ms(200), until: quietWindow + ms(1_100),
        .idle)
    let whileWaiting = loopChecks(
        &inFlight, from: quietWindow + ms(1_100),
        until: quietWindow + ms(3_000), .running)
    let timedOut = loopCheck(
        &inFlight, quietWindow + ms(3_000),
        sample(.unanswered, quietWindow + ms(1_000), quietWindow + ms(3_000),
               hostGap: ms(10)))
    let beforeDeadline = loopChecks(
        &inFlight, from: quietWindow + ms(3_100), until: quietDeadline,
        .running)
    let failedBeforeDeadline = inFlight.failureObservedAtNanoseconds
    let atDeadline = loopCheck(&inFlight, quietDeadline, .running)
    let failedAtDeadline = inFlight.failureObservedAtNanoseconds
    _ = loopCheck(
        &inFlight, quietDeadline + ms(100),
        sample(.present, quietWindow + ms(3_000), quietDeadline + ms(50)))
    let decided = quietDeadline + drain
    check(
        opened && cadenceStarts == [quietWindow + ms(1_000)] &&
            whileWaiting.isEmpty && timedOut.startProbe &&
            timedOut.extendedForGapNanoseconds == nil &&
            beforeDeadline.isEmpty && failedBeforeDeadline == nil &&
            !atDeadline.startProbe && failedAtDeadline == quietDeadline &&
            inFlight.failureObservedAtNanoseconds == quietDeadline &&
            Policy.brokerDrainCompletedAfterLoss(
                observedAtNanoseconds: quietDeadline,
                completedAtNanoseconds: decided) &&
            decided - (quietWindow + 1) <= lossBound,
        "a probe in flight at the deadline does not delay the decision, which stays within four and a half seconds of the loss")

    // A fresh answer is judged against the window it was requested in. The
    // window opens at 250.0. The probe started at 251.0 answers nothing by
    // 252.9, the one started then finds the inventory unavailable at once,
    // and the next starts on the cadence at 253.9, a tenth of a second
    // before the deadline. `staleHostGap` is what the probe of 251.0
    // measured of the host.
    let lateWindow = ms(250_000)
    let lateDeadline = lateWindow + silence
    let lastStart = lateWindow + ms(3_900)
    func startLastProbe(staleHostGap: UInt64 = ms(10)) -> (Bool, Monitor) {
        var monitor = Monitor()
        var started = loopCheck(&monitor, lateWindow).startProbe
        _ = loopCheck(&monitor, lateWindow + ms(100),
                      sample(.present, lateWindow, lateWindow + ms(3)))
        started = loopChecks(
            &monitor, from: lateWindow + ms(200),
            until: lateWindow + ms(1_100), .idle) ==
            [lateWindow + ms(1_000)] && started
        _ = loopChecks(&monitor, from: lateWindow + ms(1_100),
                       until: lateWindow + ms(2_900), .running)
        started = loopCheck(
            &monitor, lateWindow + ms(2_900),
            sample(.unanswered, lateWindow + ms(1_000),
                   lateWindow + ms(2_900), hostGap: staleHostGap))
            .startProbe && started
        _ = loopCheck(
            &monitor, lateWindow + ms(3_000),
            sample(.unanswered, lateWindow + ms(2_900),
                   lateWindow + ms(2_950)))
        started = loopChecks(
            &monitor, from: lateWindow + ms(3_100),
            until: lastStart + ms(100), .idle) == [lastStart] && started
        return (started && monitor.failureObservedAtNanoseconds == nil,
                monitor)
    }
    // The check that reads the answer of the probe started at 253.9: it
    // is the first check after that start unless told otherwise.
    func readLastProbe(
        _ monitor: Monitor, at: UInt64, completed: UInt64,
        hostGap: UInt64 = 0, idlePass: Bool = true
    ) -> (Monitor.Step, Monitor) {
        var monitor = monitor
        let step = loopCheck(
            &monitor, at,
            sample(.present, lastStart, completed, hostGap: hostGap),
            idlePass: idlePass)
        return (step, monitor)
    }
    let (lastStarted, beforeAnswer) = startLastProbe()

    // The answer completes at 254.1, after the deadline. Whether the loop
    // reads it then or at 254.3, the window was seen closed at that
    // completion, the earliest sighting, and no new window opens.
    let answeredLate = lateWindow + ms(4_100)
    let (readAtAnswer, afterReadAtAnswer) = readLastProbe(
        beforeAnswer, at: answeredLate, completed: answeredLate)
    let (readLater, afterReadLater) = readLastProbe(
        beforeAnswer, at: lateWindow + ms(4_300), completed: answeredLate)
    check(
        lastStarted && beforeAnswer.windowStartedAtNanoseconds == lateWindow &&
            !readAtAnswer.startProbe &&
            afterReadAtAnswer.failureObservedAtNanoseconds == answeredLate &&
            afterReadAtAnswer.windowStartedAtNanoseconds == lateWindow &&
            !readLater.startProbe &&
            afterReadLater.failureObservedAtNanoseconds == answeredLate &&
            afterReadLater.windowStartedAtNanoseconds == lateWindow,
        "a fresh answer that completes after the deadline opens no new window, and the window is seen closed at its completion")
    // The decision does not depend on whether the loop looked between the
    // deadline and the answer: a check at 254.0 sees the window closed
    // there, and the answer read after it changes nothing. An answer that
    // completes exactly at the deadline is late too. The gap after a
    // broker pass that served a credential request is not a host stall,
    // so it saves no late answer.
    var lookedAtDeadline = beforeAnswer
    _ = loopCheck(&lookedAtDeadline, lateDeadline, .running)
    _ = loopCheck(&lookedAtDeadline, answeredLate,
                  sample(.present, lastStart, answeredLate))
    let (_, afterAnswerAtDeadline) = readLastProbe(
        beforeAnswer, at: answeredLate, completed: lateDeadline)
    let (_, afterServedPass) = readLastProbe(
        beforeAnswer, at: lateWindow + ms(5_000), completed: answeredLate,
        idlePass: false)
    check(
        lookedAtDeadline.failureObservedAtNanoseconds == lateDeadline &&
            lookedAtDeadline.windowStartedAtNanoseconds == lateWindow &&
            afterAnswerAtDeadline.failureObservedAtNanoseconds ==
                lateDeadline &&
            afterAnswerAtDeadline.windowStartedAtNanoseconds == lateWindow &&
            afterServedPass.hostStallExtensionNanoseconds == nil &&
            afterServedPass.failureObservedAtNanoseconds == answeredLate &&
            afterServedPass.windowStartedAtNanoseconds == lateWindow,
        "a late fresh answer is late whether or not the loop looked at the deadline, and a served broker pass does not excuse it")

    // An answer that completed before the deadline opens a new window at
    // its request, even when the loop reads it after the deadline.
    let (readEarly, afterReadEarly) = readLastProbe(
        beforeAnswer, at: lateWindow + ms(4_300),
        completed: lateWindow + ms(3_950))
    let (_, afterAnswerJustBefore) = readLastProbe(
        beforeAnswer, at: lateWindow + ms(4_300), completed: lateDeadline - 1)
    check(
        readEarly.extendedForGapNanoseconds == nil &&
            afterReadEarly.failureObservedAtNanoseconds == nil &&
            afterReadEarly.windowStartedAtNanoseconds == lastStart &&
            afterReadEarly.hostStallExtensionNanoseconds == nil &&
            afterAnswerJustBefore.failureObservedAtNanoseconds == nil &&
            afterAnswerJustBefore.windowStartedAtNanoseconds == lastStart,
        "a fresh answer that completed before the deadline opens a new window however late it is read")

    // A host stall measured in the old window extends it before the
    // answer is judged, so the answer of 254.1 opens a new window. The
    // stall is one an earlier probe measured, which the new window does
    // not take, since it came before the answer was requested. Or it is
    // one measured after the request, which the new window takes too: the
    // stall that held the check reading the answer, or the answer's own
    // host gap, read after a broker pass that served a credential request.
    let (stalledStarted, beforeStalledAnswer) = startLastProbe(
        staleHostGap: ms(1_500))
    let (_, afterEarlierStall) = readLastProbe(
        beforeStalledAnswer, at: answeredLate, completed: answeredLate)
    let (stalledRead, afterStalledRead) = readLastProbe(
        beforeAnswer, at: lateWindow + ms(5_000), completed: answeredLate)
    let (heldAnswer, afterHeldAnswer) = readLastProbe(
        beforeAnswer, at: lateWindow + ms(5_100),
        completed: lateWindow + ms(5_003), hostGap: ms(1_100),
        idlePass: false)
    check(
        stalledStarted &&
            beforeStalledAnswer.hostStallExtensionNanoseconds == ms(1_500) &&
            afterEarlierStall.failureObservedAtNanoseconds == nil &&
            afterEarlierStall.windowStartedAtNanoseconds == lastStart &&
            afterEarlierStall.hostStallExtensionNanoseconds == nil &&
            stalledRead.checkGapNanoseconds == ms(1_100) &&
            stalledRead.extendedForGapNanoseconds == ms(1_100) &&
            afterStalledRead.failureObservedAtNanoseconds == nil &&
            afterStalledRead.windowStartedAtNanoseconds == lastStart &&
            afterStalledRead.hostStallExtensionNanoseconds == ms(1_100) &&
            heldAnswer.checkGapNanoseconds == 0 &&
            heldAnswer.extendedForGapNanoseconds == ms(1_100) &&
            afterHeldAnswer.failureObservedAtNanoseconds == nil &&
            afterHeldAnswer.windowStartedAtNanoseconds == lastStart &&
            afterHeldAnswer.hostStallExtensionNanoseconds == ms(1_100),
        "a host stall measured in the old window extends it before a fresh answer is judged against it")

    // A failure a check recorded stands only if the window, as the
    // evidence read after it leaves it, had closed by then. The loop acts
    // on a failure once a broker pass has completed after it, here 50 ms
    // before each check, so the check after the one that recorded it comes
    // first. The host stands still from just after the probe of 253.9
    // started until 255.1, across the deadline. The check it held follows
    // a broker pass that served a credential request, so its gap does not
    // count, and the probe's worker, which the host ran only at 255.1, has
    // not published its answer yet: that check sees the window closed. The
    // next check reads the answer, after an idle pass or a served one. It
    // lists the device at 255.103 and measured the 1.2 s its worker
    // waited, which extends the old window to 255.2: the answer came
    // inside it, so it opens a new window, the failure is withdrawn before
    // the loop acts on it, and probes start again.
    let heldUntil = lateWindow + ms(5_100)
    let heldWorker = ms(1_200)
    func withdrawnForHeldProbe(readAfterIdlePass: Bool) -> Bool {
        var monitor = beforeAnswer
        _ = loopCheck(&monitor, heldUntil, .running, idlePass: false)
        let failedAt = monitor.failureObservedAtNanoseconds
        let read = loopCheck(
            &monitor, heldUntil + ms(100),
            sample(.present, lastStart, heldUntil + ms(3),
                   hostGap: heldWorker),
            idlePass: readAfterIdlePass)
        return failedAt == heldUntil &&
            !Policy.brokerDrainCompletedAfterLoss(
                observedAtNanoseconds: failedAt,
                completedAtNanoseconds: heldUntil - ms(50)) &&
            read.extendedForGapNanoseconds == heldWorker && read.startProbe &&
            monitor.failureObservedAtNanoseconds == nil &&
            monitor.windowStartedAtNanoseconds == lastStart &&
            monitor.hostStallExtensionNanoseconds == heldWorker &&
            !Policy.brokerDrainCompletedAfterLoss(
                observedAtNanoseconds: monitor.failureObservedAtNanoseconds,
                completedAtNanoseconds: heldUntil + ms(50))
    }
    check(
        withdrawnForHeldProbe(readAfterIdlePass: true) &&
            withdrawnForHeldProbe(readAfterIdlePass: false),
        "a stall a running probe measured, hidden from the check that saw the deadline pass, withdraws that failure when the probe is read")

    // So does a fresh answer that completed before the deadline but was
    // published after a check saw the window closed: its worker stamped
    // 253.95, the check at 254.2 still found it running, and the check
    // after reads it. It opens a new window at its request, and the next
    // probe starts on the cadence.
    var publishedLate = beforeAnswer
    _ = loopCheck(&publishedLate, lateWindow + ms(4_200), .running)
    let failedBeforePublished = publishedLate.failureObservedAtNanoseconds
    let readPublished = loopCheck(
        &publishedLate, lateWindow + ms(4_300),
        sample(.present, lastStart, lateWindow + ms(3_950)))
    let afterPublished = publishedLate
    let startsAfterPublished = loopChecks(
        &publishedLate, from: lateWindow + ms(4_400),
        until: lateWindow + ms(5_000), .idle)
    check(
        failedBeforePublished == lateWindow + ms(4_200) &&
            readPublished.extendedForGapNanoseconds == nil &&
            !readPublished.startProbe &&
            afterPublished.failureObservedAtNanoseconds == nil &&
            afterPublished.windowStartedAtNanoseconds == lastStart &&
            afterPublished.hostStallExtensionNanoseconds == nil &&
            startsAfterPublished == [lastStart + ms(1_000)],
        "a fresh answer that completed before the deadline withdraws a failure a check recorded before it was published")

    // With no evidence that moves the deadline the earliest sighting
    // stands: an unanswered sample with no host gap, or a fresh one that
    // completed after the deadline, read after the check that saw the
    // window closed at the deadline, moves nothing, and no probe starts.
    func readAfterDeadline(_ outcome: TLDirectDeviceSample.Outcome) -> Bool {
        var monitor = beforeAnswer
        _ = loopCheck(&monitor, lateDeadline, .running)
        let read = loopCheck(
            &monitor, lateDeadline + ms(100),
            sample(outcome, lastStart, lateDeadline + ms(50)))
        let later = loopChecks(
            &monitor, from: lateDeadline + ms(200),
            until: lateDeadline + ms(1_500), .idle)
        return !read.startProbe && later.isEmpty &&
            monitor.failureObservedAtNanoseconds == lateDeadline &&
            monitor.windowStartedAtNanoseconds == lateWindow &&
            monitor.hostStallExtensionNanoseconds == nil
    }
    check(
        readAfterDeadline(.unanswered) && readAfterDeadline(.present),
        "a sample read after the window was seen closed, with no stall in it, leaves the earliest sighting standing")

    // A window that took its extension before it was seen closed is not
    // saved by more stall evidence. The probe of 251.0 measured 1.5 s,
    // which moved the deadline to 255.5, and the check then, after a
    // served pass, sees the window closed. The host then stands still for
    // 1.3 s, and the check after that reads a timed-out answer that
    // measured the same stall: the window extends no further.
    let extendedDeadline = lateDeadline + ms(1_500)
    var extendedOnce = beforeStalledAnswer
    _ = loopCheck(&extendedOnce, extendedDeadline, .running, idlePass: false)
    let secondStallRead = loopCheck(
        &extendedOnce, extendedDeadline + ms(1_300),
        sample(.unanswered, lastStart, extendedDeadline + ms(1_250),
               hostGap: ms(1_300)))
    check(
        secondStallRead.checkGapNanoseconds == ms(1_300) &&
            secondStallRead.extendedForGapNanoseconds == nil &&
            !secondStallRead.startProbe &&
            extendedOnce.hostStallExtensionNanoseconds == ms(1_500) &&
            extendedOnce.failureObservedAtNanoseconds == extendedDeadline,
        "a window extended before it was seen closed is not saved by a second stall")

    // A stall shorter than the time the window had been closed when a
    // check saw it leaves the failure standing: the check at 255.6 follows
    // a served pass, and the answer read next measured 1.2 s, which
    // extends the window to 255.2 only.
    let overshotAt = lateWindow + ms(5_600)
    var overshot = beforeAnswer
    _ = loopCheck(&overshot, overshotAt, .running, idlePass: false)
    let shortStallRead = loopCheck(
        &overshot, overshotAt + ms(100),
        sample(.unanswered, lastStart, overshotAt + ms(50),
               hostGap: ms(1_200)))
    check(
        shortStallRead.extendedForGapNanoseconds == ms(1_200) &&
            !shortStallRead.startProbe &&
            overshot.hostStallExtensionNanoseconds == ms(1_200) &&
            overshot.failureObservedAtNanoseconds == overshotAt,
        "a stall shorter than the window's overshoot leaves the failure standing")

    // A stall the loop measures after the check that saw the window closed
    // extends a window not yet extended, as it would have had the loop
    // looked a moment before the deadline. With nothing fresh to show, the
    // window is closed again at the check that measured the stall: the
    // decision moves by that stall and by nothing else.
    var stalledAfterFailure = beforeAnswer
    _ = loopCheck(&stalledAfterFailure, lateDeadline, .running)
    let stallAfterFailure = loopCheck(
        &stalledAfterFailure, lateDeadline + ms(1_300), .running)
    check(
        stallAfterFailure.extendedForGapNanoseconds == ms(1_300) &&
            !stallAfterFailure.startProbe &&
            stalledAfterFailure.failureObservedAtNanoseconds ==
                lateDeadline + ms(1_300),
        "a stall measured after the window was seen closed moves the decision by that stall only")

    // The same stall saves an answer that completed inside the window it
    // extends. The check at 254.0 sees the window closed with the probe of
    // 253.9 running; the probe lists the device at 254.1, after the
    // deadline; the host then stands still until 255.3, and the check then
    // reads the answer after an idle pass. The stall extends the old window
    // to 255.3, so the answer opens a new window at 253.9 that takes the
    // same stall, and the failure is withdrawn: the outcome the loop gets
    // when it did not look at 254.0.
    var savedByLaterStall = beforeAnswer
    _ = loopCheck(&savedByLaterStall, lateDeadline, .running)
    let failedBeforeLaterStall =
        savedByLaterStall.failureObservedAtNanoseconds
    let readAfterLaterStall = loopCheck(
        &savedByLaterStall, lateWindow + ms(5_300),
        sample(.present, lastStart, answeredLate))
    let (_, notLookedAtDeadline) = readLastProbe(
        beforeAnswer, at: lateWindow + ms(5_300), completed: answeredLate)
    check(
        failedBeforeLaterStall == lateDeadline &&
            readAfterLaterStall.checkGapNanoseconds == ms(1_300) &&
            readAfterLaterStall.extendedForGapNanoseconds == ms(1_300) &&
            readAfterLaterStall.startProbe &&
            savedByLaterStall.failureObservedAtNanoseconds == nil &&
            savedByLaterStall.windowStartedAtNanoseconds == lastStart &&
            savedByLaterStall.hostStallExtensionNanoseconds == ms(1_300) &&
            notLookedAtDeadline.failureObservedAtNanoseconds == nil &&
            notLookedAtDeadline.windowStartedAtNanoseconds == lastStart,
        "a stall measured after the window was seen closed saves an answer that completed inside the window it extends, as if the loop had not looked")

    // The window a fresh answer opens takes the stall measured since that
    // answer was requested, whichever check measured it. The window opens
    // at 260.0 and a probe starts at 261.0. The host then stands still
    // for 0.96 s. The probe's wait measures that, under the threshold, and
    // the check after the stall, at 262.05, measures 1.05 s, since it
    // also counts the broker pass before the stall. The answer lists the
    // device either at 262.04, and that check reads it, or at 262.06,
    // after that check found the probe running, and the next check reads
    // it. Either way the new window takes the 1.05 s. The device then goes
    // quiet: the probe started at the read times out two seconds later,
    // and the next one answers at 265.3, after the new window's own four
    // seconds but inside the stall it took.
    let carriedWindow = ms(260_000)
    let carriedRequest = carriedWindow + ms(1_000)
    let carriedStallCheck = carriedWindow + ms(2_050)
    let quietAnswer = carriedWindow + ms(5_300)
    func carryStall(
        checkedWhileRunning: Bool
    ) -> (read: Monitor.Step, afterRead: Monitor, readAt: UInt64,
          afterQuiet: Monitor) {
        var monitor = Monitor()
        _ = loopCheck(&monitor, carriedWindow)
        _ = loopCheck(&monitor, carriedWindow + ms(100),
                      sample(.present, carriedWindow, carriedWindow + ms(3)))
        _ = loopChecks(&monitor, from: carriedWindow + ms(200),
                       until: carriedRequest + ms(100), .idle)
        var readAt = carriedStallCheck
        var answered = carriedWindow + ms(2_040)
        if checkedWhileRunning {
            _ = loopCheck(&monitor, carriedStallCheck, .running)
            readAt = carriedStallCheck + ms(100)
            answered = carriedWindow + ms(2_060)
        }
        let read = loopCheck(
            &monitor, readAt,
            sample(.present, carriedRequest, answered, hostGap: ms(960)))
        let afterRead = monitor
        _ = loopChecks(&monitor, from: readAt + ms(100),
                       until: readAt + ms(2_000), .running)
        _ = loopCheck(&monitor, readAt + ms(2_000),
                      sample(.unanswered, readAt, readAt + ms(2_000),
                             hostGap: ms(10)))
        _ = loopChecks(&monitor, from: readAt + ms(2_100),
                       until: quietAnswer, .running)
        _ = loopCheck(&monitor, quietAnswer,
                      sample(.present, readAt + ms(2_000), quietAnswer))
        return (read, afterRead, readAt, monitor)
    }
    func tookStall(checkedWhileRunning: Bool) -> Bool {
        let run = carryStall(checkedWhileRunning: checkedWhileRunning)
        let readGap = checkedWhileRunning ? ms(100) : ms(1_050)
        return run.read.checkGapNanoseconds == readGap &&
            run.read.startProbe &&
            run.read.extendedForGapNanoseconds == ms(1_050) &&
            run.afterRead.windowStartedAtNanoseconds == carriedRequest &&
            run.afterRead.hostStallExtensionNanoseconds == ms(1_050) &&
            run.afterQuiet.failureObservedAtNanoseconds == nil &&
            run.afterQuiet.windowStartedAtNanoseconds ==
                run.readAt + ms(2_000)
    }
    check(
        expired(carriedRequest, nil, quietAnswer) &&
            tookStall(checkedWhileRunning: false) &&
            tookStall(checkedWhileRunning: true),
        "a window a fresh answer opens takes the stall measured while that answer ran, whether or not a check landed before the answer")

    // One extension per window: the first stall measured, never a second.
    // A gap under the threshold is ordinary scheduling, and a window not
    // yet open has nothing to extend.
    let stalledWindow = ms(300_000)
    let threshold = seconds(Policy.hostStallThresholdSeconds)
    let firstStall = extended(stalledWindow, nil, gap: ms(1_500))
    check(
        Policy.hostStallThresholdSeconds >=
            2 * TLCredentialBrokerDrainLimits.maximumPassSeconds &&
            extended(stalledWindow, nil, gap: threshold - 1) == nil &&
            extended(stalledWindow, nil, gap: threshold) == threshold &&
            extended(nil, nil, gap: ms(3_000)) == nil &&
            firstStall == ms(1_500) &&
            extended(stalledWindow, firstStall, gap: ms(3_000)) == ms(1_500) &&
            extended(stalledWindow, firstStall, gap: threshold - 1) == ms(1_500) &&
            !expired(stalledWindow, firstStall, stalledWindow + ms(5_499)) &&
            expired(stalledWindow, firstStall, stalledWindow + ms(5_500)),
        "a host-stall gap past twice a broker pass extends the window exactly once, by the gap")
    // Through the loop: a probe wedges at 310.0, the host stands still
    // twice, and only the first stall extends the window.
    let repeatedWindow = ms(310_000)
    var repeated = Monitor()
    _ = loopCheck(&repeated, repeatedWindow)
    _ = loopCheck(&repeated, repeatedWindow + ms(500), .running)
    let firstStallStep = loopCheck(&repeated, repeatedWindow + ms(3_000), .running)
    let secondStallStep = loopCheck(&repeated, repeatedWindow + ms(6_000), .running)
    let failedBeforeExtendedDeadline = repeated.failureObservedAtNanoseconds
    _ = loopCheck(&repeated, repeatedWindow + ms(6_500), .running)
    check(
        firstStallStep.extendedForGapNanoseconds == ms(2_500) &&
            secondStallStep.checkGapNanoseconds == ms(3_000) &&
            secondStallStep.extendedForGapNanoseconds == nil &&
            repeated.hostStallExtensionNanoseconds == ms(2_500) &&
            failedBeforeExtendedDeadline == nil &&
            repeated.failureObservedAtNanoseconds ==
                repeatedWindow + ms(6_500),
        "a second host stall in the same window extends nothing")
    // A stall longer than the cap extends the window by the cap only.
    let cappedWindow = ms(320_000)
    var capped = Monitor()
    _ = loopCheck(&capped, cappedWindow)
    _ = loopCheck(&capped, cappedWindow + ms(500), .running)
    let longStallStep = loopCheck(&capped, cappedWindow + ms(7_500), .running)
    let beforeCappedDeadline = loopChecks(
        &capped, from: cappedWindow + ms(7_600),
        until: cappedWindow + silence + cap, .running)
    let failedBeforeCappedDeadline = capped.failureObservedAtNanoseconds
    _ = loopCheck(&capped, cappedWindow + silence + cap, .running)
    check(
        longStallStep.extendedForGapNanoseconds == ms(7_000) &&
            capped.hostStallExtensionNanoseconds == cap &&
            beforeCappedDeadline.isEmpty &&
            failedBeforeCappedDeadline == nil &&
            capped.failureObservedAtNanoseconds ==
                cappedWindow + silence + cap,
        "repeated host stalls hold to the five-second cap")

    // A fresh sample opens a new window with no extension, however long
    // the last one was extended: here the host stood still from 330.1 to
    // 332.6, the probe started then lists the device in 3 ms, and the
    // device then goes quiet. The new window closes four seconds after
    // that probe started.
    let rearmWindow = ms(330_000)
    var rearmed = Monitor()
    _ = loopCheck(&rearmed, rearmWindow)
    _ = loopCheck(&rearmed, rearmWindow + ms(100),
                  sample(.present, rearmWindow, rearmWindow + ms(3)))
    let stalledCheck = loopCheck(&rearmed, rearmWindow + ms(2_600))
    let extensionBeforeFresh = rearmed.hostStallExtensionNanoseconds
    let freshAfterStall = loopCheck(
        &rearmed, rearmWindow + ms(2_700),
        sample(.present, rearmWindow + ms(2_600), rearmWindow + ms(2_603)))
    let extensionAfterFresh = rearmed.hostStallExtensionNanoseconds
    let quietAfterFresh = loopChecks(
        &rearmed, from: rearmWindow + ms(2_800),
        until: rearmWindow + ms(3_600), .idle)
    let restarted = loopCheck(&rearmed, rearmWindow + ms(3_600)).startProbe
    let beforeNewDeadline = loopChecks(
        &rearmed, from: rearmWindow + ms(3_700),
        until: rearmWindow + ms(2_600) + silence, .running)
    let failedBeforeNewDeadline = rearmed.failureObservedAtNanoseconds
    _ = loopCheck(&rearmed, rearmWindow + ms(2_600) + silence, .running)
    check(
        stalledCheck.startProbe &&
            stalledCheck.checkGapNanoseconds == ms(2_500) &&
            stalledCheck.extendedForGapNanoseconds == ms(2_500) &&
            extensionBeforeFresh == ms(2_500) &&
            freshAfterStall.extendedForGapNanoseconds == nil &&
            extensionAfterFresh == nil &&
            quietAfterFresh.isEmpty && restarted &&
            beforeNewDeadline.isEmpty && failedBeforeNewDeadline == nil &&
            rearmed.windowStartedAtNanoseconds == rearmWindow + ms(2_600) &&
            rearmed.failureObservedAtNanoseconds ==
                rearmWindow + ms(2_600) + silence,
        "a fresh sample after a host stall opens a window with no extension, which closes four seconds after that sample started")
    // A stall that held the loop before it read a fresh sample extends the
    // window that sample opened, since the monitor could not look during it.
    let heldWindow = ms(340_000)
    var heldRead = Monitor()
    _ = loopCheck(&heldRead, heldWindow)
    let lateRead = loopCheck(
        &heldRead, heldWindow + ms(2_500),
        sample(.present, heldWindow, heldWindow + ms(3)))
    check(
        lateRead.extendedForGapNanoseconds == ms(2_500) &&
            heldRead.windowStartedAtNanoseconds == heldWindow &&
            heldRead.hostStallExtensionNanoseconds == ms(2_500),
        "the stall that held a fresh sample's read extends the window that sample opened")

    // A broker pass that served a credential request can wait on the
    // configuration lock and on a connect. That is RotorFS's own work, not
    // a host stall, so the gap after it does not extend the window, and a
    // wedged device still ends the session at the deadline. The same gap
    // after an idle pass is the host's, and extends it.
    let handoffWindow = ms(350_000)
    func handoffReplay(passWasIdle: Bool) -> (Monitor.Step, Monitor) {
        var monitor = Monitor()
        _ = loopCheck(&monitor, handoffWindow)
        _ = loopCheck(&monitor, handoffWindow + ms(100),
                      sample(.present, handoffWindow, handoffWindow + ms(3)))
        _ = loopChecks(
            &monitor, from: handoffWindow + ms(200),
            until: handoffWindow + ms(600), .idle)
        let held = loopCheck(
            &monitor, handoffWindow + ms(3_500), idlePass: passWasIdle)
        _ = loopChecks(
            &monitor, from: handoffWindow + ms(3_600),
            until: handoffWindow + silence + ms(100), .running)
        return (held, monitor)
    }
    let (handoffStep, afterHandoff) = handoffReplay(passWasIdle: false)
    let (stallStep, afterStall) = handoffReplay(passWasIdle: true)
    check(
        handoffStep.startProbe && handoffStep.checkGapNanoseconds == 0 &&
            afterHandoff.hostStallExtensionNanoseconds == nil &&
            afterHandoff.failureObservedAtNanoseconds ==
                handoffWindow + silence &&
            stallStep.checkGapNanoseconds == ms(3_000) &&
            afterStall.hostStallExtensionNanoseconds == ms(3_000) &&
            afterStall.failureObservedAtNanoseconds == nil,
        "the gap after a broker pass that served a credential request is not a host stall")

    // Real absence: the device lists itself in a sample that only just
    // counts as fresh and is lost right after its inventory was read, and
    // every probe after that times out. With no stall the window closes
    // four seconds after that sample started, inside the pinned bound with
    // its final drain; a stall that coincides with the loss delays the
    // decision by the stall measured, and by nothing else.
    let lossWindow = ms(400_000)
    let lostAt = lossWindow + 1
    func lossReplay(stall: UInt64) -> Monitor {
        var monitor = Monitor()
        _ = loopCheck(&monitor, lossWindow)
        _ = loopChecks(&monitor, from: lossWindow + ms(100),
                       until: lossWindow + ms(1_500), .running)
        _ = loopCheck(&monitor, lossWindow + ms(1_500),
                      sample(.present, lossWindow, lossWindow + ms(1_500)))
        _ = loopChecks(&monitor, from: lossWindow + ms(1_600),
                       until: lossWindow + ms(2_000), .running)
        // The host stands still after the check at 401.9 for `stall`;
        // the probe started at 401.5 times out meanwhile.
        let resumed = lossWindow + ms(1_900) + max(stall, ms(100))
        let timedOutAt = max(resumed, lossWindow + ms(3_500))
        _ = loopChecks(&monitor, from: resumed, until: timedOutAt, .running)
        _ = loopCheck(&monitor, timedOutAt,
                      sample(.unanswered, lossWindow + ms(1_500), timedOutAt,
                             hostGap: stall))
        _ = loopChecks(&monitor, from: timedOutAt + ms(100),
                       until: lossWindow + silence + stall + ms(200), .running)
        return monitor
    }
    let unstalledLoss = lossReplay(stall: 0)
    let unstalledDecision = TLMonotonicTimePolicy.addingSaturated(
        drain, to: unstalledLoss.failureObservedAtNanoseconds ?? .max)
    let stalledLoss = lossReplay(stall: ms(2_000))
    let stalledDecision = TLMonotonicTimePolicy.addingSaturated(
        drain, to: stalledLoss.failureObservedAtNanoseconds ?? .max)
    check(
        unstalledLoss.windowStartedAtNanoseconds == lossWindow &&
            unstalledLoss.hostStallExtensionNanoseconds == nil &&
            unstalledLoss.failureObservedAtNanoseconds ==
                lossWindow + silence &&
            unstalledDecision - lostAt <= lossBound &&
            Policy.worstCaseDirectDeviceLossDetectionSeconds <=
                Policy.maximumLossDetectionSeconds - 0.5 &&
            stalledLoss.hostStallExtensionNanoseconds == ms(2_000) &&
            stalledLoss.failureObservedAtNanoseconds ==
                lossWindow + silence + ms(2_000) &&
            stalledDecision - lostAt - ms(2_000) <= lossBound,
        "real absence is still interrupted within the bound, and a coincident stall adds only the stall it measured")

    // A sample proving the device absent is transport loss at its own
    // completion, whatever stall it measured, and no probe starts after
    // it; nor does one start once the relay is lost. Both then take the
    // loss path: grace and one drain after the observation.
    let absenceWindow = ms(500_000)
    var absence = Monitor()
    _ = loopCheck(&absence, absenceWindow)
    _ = loopCheck(&absence, absenceWindow + ms(100),
                  sample(.present, absenceWindow, absenceWindow + ms(3)))
    _ = loopChecks(&absence, from: absenceWindow + ms(200),
                   until: absenceWindow + ms(1_100), .idle)
    let absenceRead = loopCheck(
        &absence, absenceWindow + ms(1_100),
        sample(.selectedDeviceAbsent, absenceWindow + ms(1_000),
               absenceWindow + ms(1_003), hostGap: ms(3_000)))
    let afterAbsence = loopChecks(
        &absence, from: absenceWindow + ms(1_200),
        until: absenceWindow + ms(3_000), .idle, transportIsDead: true)
    var relayLoss = Monitor()
    _ = loopCheck(&relayLoss, absenceWindow)
    _ = loopCheck(&relayLoss, absenceWindow + ms(100),
                  sample(.present, absenceWindow, absenceWindow + ms(3)))
    let afterRelayLoss = loopChecks(
        &relayLoss, from: absenceWindow + ms(200),
        until: absenceWindow + ms(3_000), .idle, transportIsDead: true)
    let absenceObserved = absenceWindow + ms(1_003)
    let absenceClassified = absenceObserved + seconds(
        max(Policy.relayLossGraceSeconds,
            TLCredentialBrokerDrainLimits.maximumPassSeconds))
    check(
        absenceRead.selectedDeviceAbsentAtNanoseconds == absenceObserved &&
            absenceRead.extendedForGapNanoseconds == nil &&
            !absenceRead.startProbe &&
            absence.hostStallExtensionNanoseconds == nil &&
            afterAbsence.isEmpty && afterRelayLoss.isEmpty,
        "a device-absent sample is loss at its completion with no extension, and no probe starts after it or after relay loss")
    let absent = TLDirectRDMADeviceProbeResult.available(["rdma_en4"])
    for transportIsDead in [
        Policy.transportIsDead(
            relayIsActiveAfterProbe: true,
            directTransportIsDead: absent.provesSelectedDeviceAbsent("rdma_en3")),
        Policy.transportIsDead(
            relayIsActiveAfterProbe: false, directTransportIsDead: false),
    ] {
        check(
            transportIsDead &&
                Policy.relayLossGraceExpired(
                    observedAtNanoseconds: absenceObserved,
                    sampledAtNanoseconds: absenceClassified) &&
                Policy.cause(
                    terminalReportReceived: false,
                    transportIsDead: transportIsDead,
                    brokerDrainState: drainedBrokerQueue,
                    relayLossGraceExpired: true,
                    brokerDrainCompletedAfterLoss: Policy
                        .brokerDrainCompletedAfterLoss(
                            observedAtNanoseconds: absenceObserved,
                            completedAtNanoseconds: absenceClassified)) ==
                    .transportLost &&
                absenceClassified - absenceObserved <= lossBound,
            "relay loss and a device-absent sample are classified after the grace and one drain")
    }
}

private func checkStoreLockHeld(_ configurationURL: URL) {
    let lockURL = configurationURL.deletingLastPathComponent()
        .appendingPathComponent(".config.lock")
    let descriptor = open(
        lockURL.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { fatalError("could not inspect store lock") }
    defer { close(descriptor) }
    errno = 0
    check(
        flock(descriptor, LOCK_EX | LOCK_NB) != 0 &&
            (errno == EWOULDBLOCK || errno == EAGAIN),
        "trust cancellation callback did not run under the configuration lock")
}

private func grantResponse(
    shareID: UUID, trustID: UUID, access: TLShareAccess,
    status: UInt32 = 0
) -> Data {
    var response = Data(repeating: 0, count: TLAuthenticatedShareGrantProbe.configBytes)
    func write(_ value: UInt32, at offset: Int) {
        response.replaceSubrange(offset..<(offset + 4), with: [
            UInt8(truncatingIfNeeded: value >> 24),
            UInt8(truncatingIfNeeded: value >> 16),
            UInt8(truncatingIfNeeded: value >> 8),
            UInt8(truncatingIfNeeded: value),
        ])
    }
    write(TLAuthenticatedShareGrantProbe.configMagic, at: 0)
    write(TLAuthenticatedShareGrantProbe.protocolVersion, at: 4)
    write(status, at: 8)
    write(access == .readWrite ? 1 : 0, at: 12)
    write(4, at: 32)
    response.replaceSubrange(52..<56, with: Data("Test".utf8))
    var identifier = shareID.uuid
    response.replaceSubrange(
        124..<140,
        with: Swift.withUnsafeBytes(of: &identifier) { Data($0) })
    var trustIdentifier = trustID.uuid
    response.replaceSubrange(
        140..<156,
        with: Swift.withUnsafeBytes(of: &trustIdentifier) { Data($0) })
    return response
}

// A stored trust transaction without `peerLinkLayerAddress` fails to
// decode and is refused untouched.
private func checkMissingLinkLayerAddressIsRefused(
    in temporary: URL
) throws {
    let url = temporary.appendingPathComponent(
        "missing-link-layer-address/config.json")
    let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
    let prepared = TLPeerTrust(
        id: uuid(81), fingerprint: try fingerprint("a"),
        displayName: "Prepared", state: .prepared,
        createdAt: createdAt, routeHints: [TLPeerRouteHint(
            host: "prepared.local", controlPort: 19_819,
            directAddress: "10.0.88.1", rdmaDevice: "rdma_en1",
            authenticatedAt: createdAt)])
    var configuration = TLProductConfiguration()
    configuration.peerTrusts = [prepared]
    configuration.peerTrustTransactions = [
        trustTransaction(
            for: prepared, transactionID: uuid(91),
            localFingerprint: try fingerprint("e"), proofSeed: 910,
            complete: false),
    ]
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    let intact = try JSONEncoder().encode(configuration)
    try intact.write(to: url)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: url.path)
    try check(
        try TLProductStore(configurationURL: url).load() == configuration,
        "a transaction with its link-layer address loads")
    guard var object = try JSONSerialization.jsonObject(with: intact)
            as? [String: Any],
          var transactions = object["peerTrustTransactions"]
            as? [[String: Any]] else {
        fatalError("the fixture did not round-trip through JSON")
    }
    transactions[0].removeValue(forKey: "peerLinkLayerAddress")
    object["peerTrustTransactions"] = transactions
    let stripped = try JSONSerialization.data(
        withJSONObject: object, options: [.sortedKeys])
    try stripped.write(to: url)
    do {
        _ = try TLProductStore(configurationURL: url).load()
        fatalError("a transaction without a link-layer address loaded")
    } catch TLProductError.invalidConfiguration(let detail) {
        check(detail.contains("could not be decoded") &&
                  !detail.contains("rotorfs ") &&
                  detail.range(of: #"\b[a-z]+-reset\b"#,
                               options: .regularExpression) == nil,
              "a missing link-layer address is refused without a command to run")
    }
    try check(try Data(contentsOf: url) == stripped,
              "the refused configuration remains untouched")
}

// A transaction carrying a durable activation commitment never expires;
// a pending epoch can be aborted explicitly while an active epoch cannot.
private func checkCommittedTransactionRetentionAndAbort(
    in temporary: URL
) throws {
    let url = temporary.appendingPathComponent(
        "committed-retention/config.json")
    let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
    func hint(_ index: Int) -> TLPeerRouteHint {
        TLPeerRouteHint(
            host: "retention-\(index).local", controlPort: 19_819,
            directAddress: "10.0.99.\(index)", rdmaDevice: "rdma_en\(index)",
            authenticatedAt: createdAt)
    }
    let prepared = TLPeerTrust(
        id: uuid(85), fingerprint: try fingerprint("a"),
        displayName: "Committed Prepared", state: .prepared,
        createdAt: createdAt, routeHints: [hint(1)])
    let pending = TLPeerTrust(
        id: uuid(86), fingerprint: try fingerprint("b"),
        displayName: "Committed Pending",
        state: .activePendingConfirmation,
        createdAt: createdAt, routeHints: [hint(2)])
    let active = TLPeerTrust(
        id: uuid(87), fingerprint: try fingerprint("c"),
        displayName: "Committed Active", state: .active,
        createdAt: createdAt,
        activatedAt: createdAt.addingTimeInterval(10),
        routeHints: [hint(3)])
    var committed = trustTransaction(
        for: prepared, transactionID: uuid(96),
        localFingerprint: try fingerprint("e"), proofSeed: 960,
        complete: false)
    committed.localPreparationReceipt = uuid(961)
    committed.remotePreparationReceipt = uuid(962)
    committed.localActivationCommitment = uuid(963)
    let pendingExpired = TLPeerTrust(
        id: uuid(88), fingerprint: try fingerprint("d"),
        displayName: "Expired Complete Pending",
        state: .activePendingConfirmation,
        createdAt: createdAt, routeHints: [hint(4)])
    var configuration = TLProductConfiguration()
    configuration.peerTrusts = [prepared, pending, active, pendingExpired]
    configuration.peerTrustTransactions = [
        committed,
        trustTransaction(
            for: pending, transactionID: uuid(97),
            localFingerprint: try fingerprint("e"), proofSeed: 970,
            complete: true),
        trustTransaction(
            for: active, transactionID: uuid(98),
            localFingerprint: try fingerprint("e"), proofSeed: 980,
            complete: true),
        trustTransaction(
            for: pendingExpired, transactionID: uuid(99),
            localFingerprint: try fingerprint("e"), proofSeed: 990,
            complete: true),
    ]
    try writeProtectedConfiguration(configuration, to: url)
    let store = TLProductStore(configurationURL: url)
    let afterExpiry = committed.expiresAt.addingTimeInterval(3_600)
    try check(
        try store.expirePeerTrustTransactions(at: afterExpiry).isEmpty,
        "expiry removed a transaction carrying an activation commitment")
    try check(
        try store.load().peerTrustTransactions.count == 4,
        "a committed transaction did not survive its expiry deadline")
    do {
        _ = try store.expirePeerTrustTransaction(
            transactionID: committed.transactionID,
            trustID: prepared.id, at: afterExpiry)
        fatalError("targeted expiry removed a committed transaction")
    } catch TLProductError.invalidConfiguration { }
    // A complete transcript is not expired by its retry deadline; the
    // pending epoch still activates.
    let promoted = try store.transitionPeerTrust(
        id: pendingExpired.id, from: .activePendingConfirmation,
        to: .active)
    check(promoted.state == .active,
          "an expired complete transcript blocked activation")
    _ = try store.abortPendingPeerTrustActivation(
        transactionID: committed.transactionID, trustID: prepared.id)
    _ = try store.abortPendingPeerTrustActivation(
        transactionID: uuid(97), trustID: pending.id)
    do {
        _ = try store.abortPendingPeerTrustActivation(
            transactionID: uuid(98), trustID: active.id)
        fatalError("an active trust epoch was aborted")
    } catch TLProductError.invalidConfiguration { }
    let remaining = try store.load()
    check(
        remaining.peerTrusts.map(\.id) == [active.id, pendingExpired.id] &&
            remaining.peerTrustTransactions.map(\.transactionID) ==
                [uuid(98), uuid(99)],
        "abort removed the wrong epochs or transactions")
}

/// Trust is a confirmation: the responder's prepared epoch carries the
/// unanswered question, the commit that would activate it is refused
/// while the question stands, and the refusal writes nothing — so the
/// ordinary five-minute expiry still sweeps a request nobody answered.
private func checkPeerTrustApprovalGate(in temporary: URL) throws {
    let url = temporary.appendingPathComponent("approval-gate/config.json")
    let store = TLProductStore(configurationURL: url)
    let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
    let trustID = uuid(120)
    let route = TLPeerRouteHint(
        host: "macbook.local", controlPort: 19_819,
        directAddress: "10.0.96.1", rdmaDevice: "rdma_en9",
        authenticatedAt: createdAt)
    let requested = try trustRequest(
        uuid(121), trustID: trustID, createdAt: createdAt)
    // The responder's prepare marks the epoch it just created.
    let prepared = try store.preparePeerTrustTransaction(
        requested, routeHint: route, at: createdAt,
        approval: .awaitingLocalApproval, beforeCommit: {})
    check(
        prepared.peer.approval == .awaitingLocalApproval &&
            prepared.peer.state == .prepared,
        "the responder's prepare did not mark its epoch unanswered")
    // A prepare retry asks the same question once: an epoch that exists
    // keeps the mark it has, whatever the retry passes. A retry that
    // wrote its own argument over the epoch would clear the question
    // here and let the commit below through unanswered.
    let retried = try store.preparePeerTrustTransaction(
        requested, routeHint: route, at: createdAt,
        approval: nil, beforeCommit: {})
    check(
        retried.peer.approval == .awaitingLocalApproval &&
            retried.peer.state == .prepared,
        "a prepare retry cleared the question the epoch was carrying")
    try check(
        try store.load().peerTrusts.first?.approval ==
            .awaitingLocalApproval,
        "the retried epoch was saved without its question")
    var proved = prepared.transaction
    proved.localPreparationReceipt = uuid(122)
    proved.remotePreparationReceipt = uuid(123)
    proved.localActivationCommitment = uuid(124)
    proved.remoteActivationCommitment = uuid(125)
    do {
        _ = try store.commitPeerTrustActivation(
            proved, at: createdAt, beforeCommit: {})
        fatalError("an unanswered trust request was committed")
    } catch let awaiting as TLPeerTrustAwaitingApproval {
        check(awaiting.trustID == trustID, "the refusal named another epoch")
    }
    let refused = try store.load()
    check(
        refused.peerTrustTransactions.first?
            .hasActivationCommitment == false &&
            refused.peerTrusts.first?.state == .prepared,
        "a refused commit wrote an activation commitment")
    let answered = try store.approvePeerTrust(id: trustID, at: createdAt)
    check(answered.approval == nil, "the answer did not clear the mark")
    try check(
        try store.approvePeerTrust(id: trustID, at: createdAt)
            .approval == nil,
        "answering a second time was not idempotent")
    // And the other direction of the same rule: a retry that arrives
    // after the answer does not ask again. The requester resumes its
    // transaction whenever a poll or a reconnection makes it, so a
    // re-marked epoch would put the sheet back up over an answer the
    // person here has already given.
    let retriedAfterAnswer = try store.preparePeerTrustTransaction(
        requested, routeHint: route, at: createdAt,
        approval: .awaitingLocalApproval, beforeCommit: {})
    check(
        retriedAfterAnswer.peer.approval == nil,
        "a prepare retry asked an answered request a second time")
    // The requester's own half of the wait. Its epoch is the one it
    // started, so it never carries the other Mac's question, and Trust
    // here answers nothing: the person who answers that request is at the
    // other Mac. Approving this trust through the store would otherwise
    // clear the wait and report a success nobody's answer stands behind.
    let waiting = try store.markPeerTrustAwaitingRemoteApproval(
        id: trustID, at: createdAt)
    check(
        waiting.approval == .awaitingRemoteApproval,
        "the requester's epoch did not say the other Mac is deciding")
    var refusedOwnRequest: String?
    do {
        _ = try store.approvePeerTrust(id: trustID, at: createdAt)
    } catch {
        refusedOwnRequest = error.localizedDescription
    }
    try check(
        refusedOwnRequest ==
            "This Mac started that trust request, so the other Mac is the one that answers it." &&
            store.peerTrust(id: trustID).approval ==
                .awaitingRemoteApproval,
        "Pair answered this Mac's own request, or moved the wait it refused")
    // Cancel during that wait stops this Mac waiting without throwing the
    // transaction away: the prepared epoch stays, marked by nobody, which
    // is the unfinished first step a retry resumes rather than a second
    // transaction that would have to arbitrate against the responder's
    // copy of this one.
    let cancelled = try store.clearPeerTrustAwaitingRemoteApproval(
        id: trustID, at: createdAt)
    try check(
        cancelled.approval == nil && cancelled.state == .prepared &&
            store.load().peerTrustTransactions.contains {
                $0.transactionID == requested.transactionID
            },
        "Cancel did not leave the prepared transaction for a retry")
    try check(
        try store.clearPeerTrustAwaitingRemoteApproval(
            id: trustID, at: createdAt).approval == nil,
        "cancelling a wait that had already ended was not idempotent")
    _ = try store.markPeerTrustAwaitingRemoteApproval(
        id: trustID, at: createdAt)
    // The answer arrives from the other Mac, and what it ends here is
    // this Mac's wait, not a question this Mac was asked.
    _ = try store.clearPeerTrustAwaitingRemoteApproval(
        id: trustID, at: createdAt)
    let committed = try store.commitPeerTrustActivation(
        proved, at: createdAt, beforeCommit: {})
    check(
        committed.peer.state == .activePendingConfirmation &&
            committed.peer.approval == nil,
        "the answered request did not commit")
    // An epoch the commit has taken carries no mark at all, so Trust
    // pressed once more over it is the same no-op an answered request is:
    // nothing is left to approve, which is not a failure to approve.
    try check(
        try store.approvePeerTrust(id: trustID, at: createdAt).state ==
            .activePendingConfirmation,
        "Pair over a committed epoch was not the no-op an answered request is")

    // An unanswered request is swept by the ordinary expiry, with the
    // epoch it marked.
    let secondURL = temporary.appendingPathComponent(
        "approval-expiry/config.json")
    let expiring = TLProductStore(configurationURL: secondURL)
    let unanswered = try expiring.preparePeerTrustTransaction(
        requested, routeHint: route, at: createdAt,
        approval: .awaitingLocalApproval, beforeCommit: {})
    check(
        unanswered.peer.approval == .awaitingLocalApproval,
        "the second store did not record the question")
    // The mark on the Mac being asked is the commit gate, and a cancel is
    // never an answer to it: the mutation that ends this Mac's own wait
    // leaves a question this Mac owes exactly where it was.
    try check(
        try expiring.clearPeerTrustAwaitingRemoteApproval(
            id: trustID, at: createdAt).approval == .awaitingLocalApproval,
        "ending a wait cleared the question this Mac owed")
    _ = try expiring.expirePeerTrustTransactions(
        at: requested.expiresAt.addingTimeInterval(1))
    let swept = try expiring.load()
    check(
        swept.peerTrusts.isEmpty && swept.peerTrustTransactions.isEmpty,
        "the five-minute expiry did not sweep an unanswered request")

    // Only a prepared epoch waits: validation refuses a mark anywhere else.
    var invalid = TLProductConfiguration()
    invalid.peerTrusts = [TLPeerTrust(
        id: uuid(126), fingerprint: try fingerprint("d"),
        displayName: "Answered Active", state: .active,
        createdAt: createdAt,
        activatedAt: createdAt.addingTimeInterval(1),
        routeHints: [route], approval: .awaitingLocalApproval)]
    try checkRejectedConfiguration(
        invalid,
        at: temporary.appendingPathComponent("approval-state/config.json"),
        "an active peer trust kept an unanswered question")
}

/// Two people pressing Trust at the same moment still converge on one
/// epoch, and the surviving epoch keeps the question it was carrying: the
/// Mac whose own request loses the arbitration is left holding the other
/// Mac's request to answer, and the Mac whose request wins keeps waiting
/// on the answer it is owed.
private func checkPeerTrustApprovalArbitration(in temporary: URL) throws {
    let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
    let route = TLPeerRouteHint(
        host: "macbook.local", controlPort: 19_819,
        directAddress: "10.0.96.1", rdmaDevice: "rdma_en9",
        authenticatedAt: createdAt)
    // The local request always exists first; the arriving one either
    // loses to it or supersedes it, by canonical transaction ID.
    for arrivingWins in [false, true] {
        let store = TLProductStore(
            configurationURL: temporary.appendingPathComponent(
                "approval-arbitration-\(arrivingWins)/config.json"))
        let mine = try trustRequest(
            uuid(140), trustID: uuid(141), createdAt: createdAt)
        let theirs = try trustRequest(
            uuid(arrivingWins ? 139 : 142), trustID: uuid(143),
            createdAt: createdAt)
        _ = try store.preparePeerTrustTransaction(
            mine, routeHint: route, at: createdAt, beforeCommit: {})
        _ = try store.markPeerTrustAwaitingRemoteApproval(
            id: mine.trustID, at: createdAt)
        let arbitrated = try store.preparePeerTrustTransaction(
            theirs, routeHint: route, at: createdAt,
            approval: .awaitingLocalApproval, beforeCommit: {})
        let winner = arrivingWins ? theirs : mine
        if arrivingWins {
            check(
                arbitrated.transaction == theirs &&
                    arbitrated.peer.id == theirs.trustID &&
                    arbitrated.peer.approval == .awaitingLocalApproval &&
                    arbitrated.supersededTransaction == mine,
                "the surviving epoch did not carry the arriving request")
        } else {
            check(
                arbitrated.transaction == mine &&
                    arbitrated.peer.id == mine.trustID &&
                    arbitrated.peer.approval == .awaitingRemoteApproval &&
                    arbitrated.supersededTransaction == nil,
                "the surviving epoch lost the wait it was already in")
        }
        let saved = try store.load()
        check(
            saved.peerTrusts.map(\.id) == [winner.trustID] &&
                saved.peerTrustTransactions == [winner],
            "simultaneous Pair presses left two epochs, or kept the other one")
    }
}

/// Don't Trust reads the mark and removes the rows in one mutation, so an
/// approval that lands beside it cannot lose the epoch it freed. The
/// predicate lives with the removal here rather than in its callers — the
/// responder's XPC verb among them — which read it in one store operation
/// and aborted in another, leaving room between them for the answer and
/// the other Mac's commit.
private func checkPeerTrustDeclineIsOneMutation(in temporary: URL) throws {
    let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
    let route = TLPeerRouteHint(
        host: "macbook.local", controlPort: 19_819,
        directAddress: "10.0.96.1", rdmaDevice: "rdma_en9",
        authenticatedAt: createdAt)
    func store(_ name: String) -> TLProductStore {
        TLProductStore(
            configurationURL: temporary.appendingPathComponent(
                "decline-\(name)/config.json"))
    }

    // The request still being asked is the one the refusal answers.
    let asking = store("asking")
    let asked = try trustRequest(
        uuid(150), trustID: uuid(151), receipt: uuid(152),
        createdAt: createdAt)
    _ = try asking.preparePeerTrustTransaction(
        asked, routeHint: route, at: createdAt,
        approval: .awaitingLocalApproval, beforeCommit: {})
    try check(
        try asking.declineAwaitingPeerTrust(trustID: asked.trustID)?
            .transactionID == asked.transactionID,
        "Decline did not report the request it declined")
    try check(
        try asking.load().peerTrusts.isEmpty &&
            asking.load().peerTrustTransactions.isEmpty,
        "Decline left the refused Mac's epoch or transaction behind")
    try check(
        try asking.declineAwaitingPeerTrust(trustID: asked.trustID) == nil,
        "declining a request that is already gone was not a no-op")

    // An epoch Trust has answered keeps everything it holds, whether the
    // requester has committed yet or not: the refusal reports a request
    // that is gone and takes nothing.
    let answered = store("answered")
    _ = try answered.preparePeerTrustTransaction(
        asked, routeHint: route, at: createdAt,
        approval: .awaitingLocalApproval, beforeCommit: {})
    _ = try answered.approvePeerTrust(id: asked.trustID, at: createdAt)
    try check(
        try answered.declineAwaitingPeerTrust(trustID: asked.trustID) ==
            nil &&
            answered.peerTrust(id: asked.trustID).state == .prepared &&
            answered.load().peerTrustTransactions.contains {
                $0.trustID == asked.trustID
            },
        "Decline after Pair aborted the answered epoch")
    var committing = asked
    committing.remotePreparationReceipt = uuid(153)
    committing.localActivationCommitment = uuid(154)
    committing.remoteActivationCommitment = uuid(155)
    _ = try answered.commitPeerTrustActivation(
        committing, at: createdAt.addingTimeInterval(1), beforeCommit: {})
    try check(
        try answered.declineAwaitingPeerTrust(trustID: asked.trustID) ==
            nil &&
            answered.peerTrust(id: asked.trustID).state ==
                .activePendingConfirmation,
        "Decline took an epoch the other Mac's commit already holds")

    // The requester's own half of a wait is nobody's to decline here:
    // the question it carries is being asked of the other Mac.
    let waiting = store("waiting")
    let mine = try trustRequest(
        uuid(156), trustID: uuid(157), receipt: uuid(152),
        createdAt: createdAt)
    _ = try waiting.preparePeerTrustTransaction(
        mine, routeHint: route, at: createdAt, beforeCommit: {})
    _ = try waiting.markPeerTrustAwaitingRemoteApproval(
        id: mine.trustID, at: createdAt)
    try check(
        try waiting.declineAwaitingPeerTrust(trustID: mine.trustID) ==
            nil &&
            waiting.peerTrust(id: mine.trustID).approval ==
                .awaitingRemoteApproval,
        "Decline answered a question the other Mac is being asked")
}

/// A prepare whose proof helper never started reads the rows and removes
/// them in one mutation, so a retry that has taken the same request over
/// keeps it. The failed invocation holds the transaction it saved on the
/// way in, which says nothing about what the retry has done with the rows
/// since: the decision belongs to the rows as they are.
private func checkPeerTrustUnprovedRetireIsOneMutation(
    in temporary: URL
) throws {
    let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
    let route = TLPeerRouteHint(
        host: "macbook.local", controlPort: 19_819,
        directAddress: "10.0.96.1", rdmaDevice: "rdma_en9",
        authenticatedAt: createdAt)
    func store(_ name: String) -> TLProductStore {
        TLProductStore(
            configurationURL: temporary.appendingPathComponent(
                "unproved-\(name)/config.json"))
    }
    let asked = try trustRequest(
        uuid(158), trustID: uuid(159), createdAt: createdAt)

    // The unproved request this prepare wrote is the one it takes back,
    // and taking it back twice removes nothing the second time.
    let unproved = store("unproved")
    _ = try unproved.preparePeerTrustTransaction(
        asked, routeHint: route, at: createdAt,
        approval: .awaitingLocalApproval, beforeCommit: {})
    try check(
        try unproved.retireUnprovedPeerTrustPreparation(
            transactionID: asked.transactionID, trustID: asked.trustID,
            approval: .awaitingLocalApproval)?.transactionID ==
            asked.transactionID &&
            unproved.load().peerTrusts.isEmpty &&
            unproved.load().peerTrustTransactions.isEmpty,
        "a prepare whose proof never started left its own rows behind")
    try check(
        try unproved.retireUnprovedPeerTrustPreparation(
            transactionID: asked.transactionID, trustID: asked.trustID,
            approval: .awaitingLocalApproval) == nil,
        "retiring a request that is already gone was not a no-op")

    // A retry that carried the same request as far as a durable proof
    // receipt keeps it: that transcript can still commit, and the person
    // here is being asked about it.
    let proved = store("proved")
    let provedRequest = try trustRequest(
        asked.transactionID, trustID: asked.trustID, receipt: uuid(160),
        createdAt: createdAt)
    _ = try proved.preparePeerTrustTransaction(
        provedRequest, routeHint: route, at: createdAt,
        approval: .awaitingLocalApproval, beforeCommit: {})
    try check(
        try proved.retireUnprovedPeerTrustPreparation(
            transactionID: asked.transactionID, trustID: asked.trustID,
            approval: .awaitingLocalApproval) == nil &&
            proved.load().peerTrustTransactions.count == 1 &&
            proved.peerTrust(id: asked.trustID).approval ==
                .awaitingLocalApproval,
        "the failed prepare took back a request its retry had proved")

    // An epoch under another transaction, and one that has stopped
    // carrying this prepare's own mark, are both somebody else's.
    let arbitrated = store("arbitrated")
    let winner = try trustRequest(
        uuid(161), trustID: asked.trustID, createdAt: createdAt)
    _ = try arbitrated.preparePeerTrustTransaction(
        winner, routeHint: route, at: createdAt,
        approval: .awaitingLocalApproval, beforeCommit: {})
    try check(
        try arbitrated.retireUnprovedPeerTrustPreparation(
            transactionID: asked.transactionID, trustID: asked.trustID,
            approval: .awaitingLocalApproval) == nil &&
            arbitrated.load().peerTrustTransactions.count == 1,
        "the failed prepare took back the attempt that won the arbitration")
    let answered = store("answered")
    _ = try answered.preparePeerTrustTransaction(
        asked, routeHint: route, at: createdAt,
        approval: .awaitingLocalApproval, beforeCommit: {})
    _ = try answered.approvePeerTrust(id: asked.trustID, at: createdAt)
    try check(
        try answered.retireUnprovedPeerTrustPreparation(
            transactionID: asked.transactionID, trustID: asked.trustID,
            approval: .awaitingLocalApproval) == nil &&
            answered.peerTrust(id: asked.trustID).state == .prepared,
        "the failed prepare took back a request the person had answered")

    // A responder that holds nothing for a person — one that approves
    // on its own — writes no mark, and takes back the rows it did write.
    let unmarked = store("unmarked")
    _ = try unmarked.preparePeerTrustTransaction(
        asked, routeHint: route, at: createdAt, beforeCommit: {})
    try check(
        try unmarked.retireUnprovedPeerTrustPreparation(
            transactionID: asked.transactionID, trustID: asked.trustID,
            approval: nil)?.transactionID == asked.transactionID &&
            unmarked.load().peerTrusts.isEmpty,
        "an unmarked responder kept the request whose proof never started")
}

// The configuration as the first public release writes it, frozen here.
// Schema 7 is the first released format: a change to the format raises
// `TLProductStore.currentVersion` and migrates this file, in the same
// pull request, so this file keeps loading with every field it holds.
// Every value a stored enum can take appears in it — each trust state, each
// approval, each link class, each access and desired state — so renaming
// one is a format change this file catches.
// Reset RotorFS… is the way out of a file that cannot be read, never the
// way past a format change.
private let releasedSchemaSevenConfiguration = #"""
{
  "connections" : [
    {
      "cachedAccess" : "read_only",
      "cachedPeerName" : "Studio",
      "cachedPort" : 29101,
      "cachedShareName" : "Archive",
      "catalogObservedAt" : 811692810,
      "id" : "00000000-0000-4000-8000-000000000015",
      "peerTrustID" : "00000000-0000-4000-8000-00000000000A",
      "remoteShareID" : "00000000-0000-4000-8000-00000000001F"
    },
    {
      "cachedAccess" : "read_write",
      "cachedPeerName" : "Studio",
      "cachedPort" : 29100,
      "cachedShareName" : "Media",
      "catalogObservedAt" : 811692810,
      "id" : "00000000-0000-4000-8000-000000000014",
      "peerTrustID" : "00000000-0000-4000-8000-00000000000A",
      "remoteShareID" : "00000000-0000-4000-8000-00000000001E"
    }
  ],
  "peerTrustTransactions" : [
    {
      "bridgeMember" : "en5",
      "createdAt" : 811692800,
      "expiresAt" : 811693100,
      "localActivationCommitment" : "00000000-0000-4000-8000-00000000002B",
      "localFingerprint" : "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
      "localName" : "Local Mac",
      "localPreparationReceipt" : "00000000-0000-4000-8000-000000000029",
      "peerFingerprint" : "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      "peerLinkLayerAddress" : "36:a0:02:0c:0d:40",
      "peerName" : "Studio",
      "peerRDMACertificateFingerprint" : "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      "physicalAddress" : "fe80::1%en5",
      "physicalProofChallenge" : "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
      "rdmaDevice" : "rdma_en5",
      "remoteActivationCommitment" : "00000000-0000-4000-8000-00000000002C",
      "remotePreparationReceipt" : "00000000-0000-4000-8000-00000000002A",
      "transactionID" : "00000000-0000-4000-8000-000000000028",
      "trustID" : "00000000-0000-4000-8000-00000000000A"
    },
    {
      "bridgeMember" : "en6",
      "createdAt" : 811692830,
      "expiresAt" : 811693130,
      "localFingerprint" : "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
      "localName" : "Local Mac",
      "localPreparationReceipt" : "00000000-0000-4000-8000-000000000033",
      "peerFingerprint" : "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
      "peerLinkLayerAddress" : "36:a0:02:0c:0d:41",
      "peerName" : "Mac mini",
      "peerRDMACertificateFingerprint" : "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
      "physicalAddress" : "fe80::3%en6",
      "physicalProofChallenge" : "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd",
      "rdmaDevice" : "rdma_en6",
      "transactionID" : "00000000-0000-4000-8000-000000000032",
      "trustID" : "00000000-0000-4000-8000-00000000000C"
    },
    {
      "bridgeMember" : "en7",
      "createdAt" : 811692840,
      "expiresAt" : 811693140,
      "localActivationCommitment" : "00000000-0000-4000-8000-00000000003F",
      "localFingerprint" : "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
      "localName" : "Local Mac",
      "localPreparationReceipt" : "00000000-0000-4000-8000-00000000003D",
      "peerFingerprint" : "1111111111111111111111111111111111111111111111111111111111111111",
      "peerLinkLayerAddress" : "36:a0:02:0c:0d:42",
      "peerName" : "iMac",
      "peerRDMACertificateFingerprint" : "1111111111111111111111111111111111111111111111111111111111111111",
      "physicalAddress" : "fe80::4%en7",
      "physicalProofChallenge" : "abababababababababababababababababababababababababababababababab",
      "rdmaDevice" : "rdma_en7",
      "remoteActivationCommitment" : "00000000-0000-4000-8000-000000000040",
      "remotePreparationReceipt" : "00000000-0000-4000-8000-00000000003E",
      "transactionID" : "00000000-0000-4000-8000-00000000003C",
      "trustID" : "00000000-0000-4000-8000-00000000000D"
    },
    {
      "bridgeMember" : "en8",
      "createdAt" : 811692850,
      "expiresAt" : 811693150,
      "localFingerprint" : "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
      "localName" : "Local Mac",
      "localPreparationReceipt" : "00000000-0000-4000-8000-000000000047",
      "peerFingerprint" : "3333333333333333333333333333333333333333333333333333333333333333",
      "peerLinkLayerAddress" : "36:a0:02:0c:0d:43",
      "peerName" : "MacBook Air",
      "peerRDMACertificateFingerprint" : "3333333333333333333333333333333333333333333333333333333333333333",
      "physicalAddress" : "fe80::5%en8",
      "physicalProofChallenge" : "cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd",
      "rdmaDevice" : "rdma_en8",
      "transactionID" : "00000000-0000-4000-8000-000000000046",
      "trustID" : "00000000-0000-4000-8000-00000000000F"
    }
  ],
  "peerTrusts" : [
    {
      "activatedAt" : 811692802,
      "createdAt" : 811692800,
      "displayName" : "Studio",
      "fingerprint" : "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      "hardwareModel" : "Mac Studio (2025)",
      "id" : "00000000-0000-4000-8000-00000000000A",
      "lastCatalog" : {
        "observedAt" : 811692810,
        "shares" : [
          {
            "access" : "read_write",
            "available" : true,
            "desiredState" : "running",
            "id" : "00000000-0000-4000-8000-00000000001E",
            "name" : "Media",
            "port" : 29100
          },
          {
            "access" : "read_only",
            "available" : false,
            "desiredState" : "stopped",
            "id" : "00000000-0000-4000-8000-00000000001F",
            "name" : "Archive",
            "port" : 29101,
            "unavailableReason" : "The other Mac isn't sharing it right now."
          }
        ]
      },
      "routeHints" : [
        {
          "authenticatedAt" : 811692800,
          "controlPort" : 19819,
          "directAddress" : "fe80::1%en5",
          "host" : "fe80::1%en5",
          "linkClass" : "thunderbolt",
          "rdmaDevice" : "rdma_en5"
        },
        {
          "authenticatedAt" : 811692805,
          "controlPort" : 19819,
          "host" : "peer-a.local",
          "linkClass" : "ethernet"
        }
      ],
      "state" : "active"
    },
    {
      "activatedAt" : 811692801,
      "createdAt" : 811692800,
      "displayName" : "MacBook",
      "fingerprint" : "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
      "id" : "00000000-0000-4000-8000-00000000000B",
      "remoteRevocationAcknowledgedAt" : 811692821,
      "revokedAt" : 811692820,
      "routeHints" : [

      ],
      "state" : "revoked"
    },
    {
      "approval" : "awaiting_local_approval",
      "createdAt" : 811692830,
      "displayName" : "Mac mini",
      "fingerprint" : "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
      "id" : "00000000-0000-4000-8000-00000000000C",
      "routeHints" : [
        {
          "authenticatedAt" : 811692800,
          "controlPort" : 19819,
          "directAddress" : "fe80::3%en6",
          "host" : "fe80::3%en6",
          "linkClass" : "thunderbolt",
          "rdmaDevice" : "rdma_en6"
        }
      ],
      "state" : "prepared"
    },
    {
      "createdAt" : 811692840,
      "displayName" : "iMac",
      "fingerprint" : "1111111111111111111111111111111111111111111111111111111111111111",
      "id" : "00000000-0000-4000-8000-00000000000D",
      "routeHints" : [
        {
          "authenticatedAt" : 811692840,
          "controlPort" : 19819,
          "directAddress" : "fe80::4%en7",
          "host" : "fe80::4%en7",
          "linkClass" : "thunderbolt",
          "rdmaDevice" : "rdma_en7"
        },
        {
          "authenticatedAt" : 811692841,
          "controlPort" : 19819,
          "host" : "imac.local",
          "linkClass" : "wifi"
        }
      ],
      "state" : "activePendingConfirmation"
    },
    {
      "activatedAt" : 811692701,
      "createdAt" : 811692700,
      "displayName" : "Mac Pro",
      "fingerprint" : "2222222222222222222222222222222222222222222222222222222222222222",
      "id" : "00000000-0000-4000-8000-00000000000E",
      "routeHints" : [
        {
          "authenticatedAt" : 811692700,
          "controlPort" : 19819,
          "host" : "mac-pro.local",
          "linkClass" : "unknown"
        }
      ],
      "state" : "revoking"
    },
    {
      "approval" : "awaiting_remote_approval",
      "createdAt" : 811692850,
      "displayName" : "MacBook Air",
      "fingerprint" : "3333333333333333333333333333333333333333333333333333333333333333",
      "id" : "00000000-0000-4000-8000-00000000000F",
      "routeHints" : [
        {
          "authenticatedAt" : 811692850,
          "controlPort" : 19819,
          "directAddress" : "fe80::5%en8",
          "host" : "fe80::5%en8",
          "linkClass" : "thunderbolt",
          "rdmaDevice" : "rdma_en8"
        }
      ],
      "state" : "prepared"
    }
  ],
  "shares" : [
    {
      "agentBookmark" : "Ym9vaw==",
      "desiredState" : "running",
      "id" : "00000000-0000-4000-8000-000000000001",
      "name" : "Projects",
      "path" : "/Users/tester/Projects",
      "port" : 29000,
      "readOnly" : false
    },
    {
      "desiredState" : "stopped",
      "id" : "00000000-0000-4000-8000-000000000002",
      "name" : "Archive",
      "path" : "/Users/tester/Archive",
      "port" : 29001,
      "readOnly" : true
    }
  ],
  "version" : 7
}
"""#

private func checkReleasedSchemaSevenLoads(in temporary: URL) throws {
    let url = temporary.appendingPathComponent("released-schema-7/config.json")
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    let released = Data(releasedSchemaSevenConfiguration.utf8)
    try released.write(to: url)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: url.path)
    let store = TLProductStore(configurationURL: url)
    let loaded = try store.load()
    try check(
        try store.configurationProblem() == nil,
        "the released schema-7 configuration is reported as a problem")
    check(
        loaded.version == 7 && loaded.shares.count == 2 &&
            loaded.shares[0].agentBookmark == Data("book".utf8) &&
            loaded.connections.map(\.cachedAccess) == [.readOnly, .readWrite] &&
            loaded.peerTrusts.map(\.state) == [
                .active, .revoked, .prepared, .activePendingConfirmation,
                .revoking, .prepared,
            ] &&
            loaded.peerTrusts[0].lastCatalog?.shares.count == 2 &&
            loaded.peerTrusts[0].routeHints.map(\.linkClass) ==
                [.thunderbolt, .ethernet] &&
            Set(loaded.peerTrusts.flatMap { $0.routeHints.map(\.linkClass) }) ==
                Set(RotorFSLinkClass.allCases) &&
            loaded.peerTrusts[2].approval == .awaitingLocalApproval &&
            loaded.peerTrusts[5].approval == .awaitingRemoteApproval &&
            loaded.peerTrustTransactions.map(
                \.hasCompleteActivationTranscript) == [true, false, true, false],
        "the released schema-7 configuration lost a record")
    // Written back, it is the same document: no field of the released
    // format was dropped or renamed on the way in.
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let written = try JSONSerialization.jsonObject(
        with: encoder.encode(loaded)) as? NSDictionary
    let original = try JSONSerialization.jsonObject(
        with: released) as? NSDictionary
    check(written != nil && written == original,
          "the released schema-7 configuration does not round-trip")
}

// Reset RotorFS… is offered only for a configuration nothing can read, and
// the store answers that from the file alone, leaving it as it found it.
// The reset repairs a mode that is all that is wrong and keeps what that
// makes readable; erases the rest — the file, a link in its place, a
// directory or anything else standing where the store's own entries
// belong — and refuses one it can read, one a live session still owns, or
// one a mounted RotorFS volume was mounted from. Whatever it is offered
// for, it can finish: the App never offers a reset that loops.
private func checkConfigurationProblemAndReset(in temporary: URL) throws {
    let root = temporary.appendingPathComponent(
        "configuration-problem", isDirectory: true)
    try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: true)
    let container = root.appendingPathComponent("container", isDirectory: true)
    try FileManager.default.createDirectory(
        at: container.appendingPathComponent("b", isDirectory: true),
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    let previousContainer = ProcessInfo.processInfo
        .environment["ROTORFS_GROUP_CONTAINER"]
    setenv("ROTORFS_GROUP_CONTAINER", container.path, 1)
    defer {
        if let previousContainer {
            setenv("ROTORFS_GROUP_CONTAINER", previousContainer, 1)
        } else {
            unsetenv("ROTORFS_GROUP_CONTAINER")
        }
    }
    let share = TLShareDefinition(
        id: uuid(9_200), name: "Problem Share", path: root.path,
        port: 29_200, readOnly: true, desiredState: .running)
    let valid = try JSONEncoder().encode(
        TLProductConfiguration(version: 7, shares: [share]))
    func object(_ data: Data) throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(with: data)
                as? [String: Any] else {
            fatalError("the valid fixture is not a JSON object")
        }
        return value
    }
    func data(_ value: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }
    var newer = try object(valid)
    newer["version"] = TLProductStore.currentVersion + 1
    var older = try object(valid)
    older["version"] = TLProductStore.currentVersion - 1
    var unversioned = try object(valid)
    unversioned.removeValue(forKey: "version")
    var misversioned = try object(valid)
    misversioned["version"] = "seven"
    var duplicatePort = try object(valid)
    if var shares = duplicatePort["shares"] as? [[String: Any]] {
        var twin = shares[0]
        twin["id"] = uuid(9_201).uuidString
        twin["name"] = "Problem Twin"
        shares.append(twin)
        duplicatePort["shares"] = shares
    }

    struct Fixture {
        let name: String
        let contents: Data
        var fileMode: Int = 0o600
        var directoryMode: Int = 0o700
        var linked = false
        /// A mode the reset puts back, after which the configuration
        /// reads and is kept.
        var keptByRepair = false
        let expected: RotorFSConfigurationProblem?
    }
    // No test reads this Mac's own mount table: a RotorFS volume mounted
    // on the Mac running the tests would refuse every reset.
    let noMounts: () -> TLMountTable = { .records([]) }
    let fixtures = [
        Fixture(name: "valid", contents: valid, expected: nil),
        Fixture(name: "newer", contents: try data(newer),
                expected: .newerVersion),
        Fixture(name: "older", contents: try data(older),
                expected: .unreadable),
        Fixture(name: "unversioned", contents: try data(unversioned),
                expected: .unreadable),
        Fixture(name: "misversioned", contents: try data(misversioned),
                expected: .unreadable),
        Fixture(name: "undecodable", contents: Data("{ not json".utf8),
                expected: .unreadable),
        Fixture(name: "invalid", contents: try data(duplicatePort),
                expected: .unreadable),
        Fixture(name: "world-readable", contents: valid, fileMode: 0o644,
                keptByRepair: true, expected: .unreadable),
        Fixture(name: "owner-read-only", contents: valid, fileMode: 0o400,
                keptByRepair: true, expected: .unreadable),
        // Contents another user could have written are nobody's to vouch
        // for, so the mode is not put back and they go with the reset.
        Fixture(name: "world-writable", contents: valid, fileMode: 0o666,
                expected: .unreadable),
        Fixture(name: "linked", contents: valid, linked: true,
                expected: .unreadable),
        Fixture(name: "open-directory", contents: valid,
                directoryMode: 0o755, keptByRepair: true,
                expected: .unreadable),
        // A directory others could write to may hold a file someone else
        // put there, whatever its own mode, so it goes with the reset too.
        Fixture(name: "world-writable-directory", contents: valid,
                directoryMode: 0o777, expected: .unreadable),
        Fixture(name: "group-writable-directory", contents: valid,
                directoryMode: 0o770, expected: .unreadable),
    ]
    let missing = TLProductStore(configurationURL: root
        .appendingPathComponent("missing/config.json"))
    try check(try missing.configurationProblem() == nil,
              "no configuration at all was reported as a problem")
    do {
        _ = try missing.resetConfiguration(
            requiringUnreadable: true, mountTable: noMounts)
        fatalError("a reset erased a configuration that was never there")
    } catch TLConfigurationResetRefusal.configurationReadable { }

    for fixture in fixtures {
        let directory = root.appendingPathComponent(
            fixture.name, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("config.json")
        let target = root.appendingPathComponent("\(fixture.name)-target.json")
        if fixture.linked {
            try fixture.contents.write(to: target)
            chmod(target.path, 0o600)
            try FileManager.default.createSymbolicLink(
                at: url, withDestinationURL: target)
        } else {
            try fixture.contents.write(to: url)
            chmod(url.path, mode_t(fixture.fileMode))
        }
        chmod(directory.path, mode_t(fixture.directoryMode))
        let store = TLProductStore(configurationURL: url)
        try check(
            try store.configurationProblem() == fixture.expected,
            "the \(fixture.name) configuration is not reported as \(String(describing: fixture.expected))")
        let readBack = fixture.linked ? target : url
        try check(
            try Data(contentsOf: readBack) == fixture.contents &&
                (try FileManager.default.attributesOfItem(
                    atPath: directory.path)[.posixPermissions] as? Int) ==
                    fixture.directoryMode &&
                (try FileManager.default.attributesOfItem(
                    atPath: readBack.path)[.posixPermissions] as? Int) ==
                    (fixture.linked ? 0o600 : fixture.fileMode),
            "asking about the \(fixture.name) configuration changed it")
        if fixture.keptByRepair {
            // A directory or a file whose mode was all that was wrong is
            // made private again, and then the configuration can be read:
            // the reset keeps it and says so rather than erase it.
            do {
                _ = try store.resetConfiguration(
                    requiringUnreadable: true, mountTable: noMounts)
                fatalError("a reset erased a configuration a private mode made readable")
            } catch TLConfigurationResetRefusal.configurationReadable { }
            try check(
                try store.load().shares == [share] &&
                    store.configurationProblem() == nil &&
                    (try FileManager.default.attributesOfItem(
                        atPath: directory.path)[.posixPermissions] as? Int) ==
                        0o700 &&
                    (try FileManager.default.attributesOfItem(
                        atPath: url.path)[.posixPermissions] as? Int) ==
                        0o600,
                "the reset did not make the \(fixture.name) configuration private and keep it")
            continue
        }
        guard fixture.expected != nil else {
            do {
                _ = try store.resetConfiguration(
                    requiringUnreadable: true, mountTable: noMounts)
                fatalError("a reset erased the readable \(fixture.name) configuration")
            } catch TLConfigurationResetRefusal.configurationReadable { }
            try check(
                try Data(contentsOf: url) == fixture.contents &&
                    store.load().shares == [share],
                "a refused reset changed the \(fixture.name) configuration")
            continue
        }
        try check(
            try store.resetConfiguration(
                requiringUnreadable: true, mountTable: noMounts) == [],
            "the \(fixture.name) reset swept a session directory nothing made")
        var fileMetadata = stat()
        try check(
            try store.load() == TLProductConfiguration() &&
                store.configurationProblem() == nil &&
                lstat(url.path, &fileMetadata) == 0 &&
                (fileMetadata.st_mode & S_IFMT) == S_IFREG &&
                (fileMetadata.st_mode & 0o777) == 0o600 &&
                (try FileManager.default.attributesOfItem(
                    atPath: directory.path)[.posixPermissions] as? Int) ==
                    0o700,
            "the \(fixture.name) reset did not leave an empty private configuration")
        if fixture.linked {
            check(
                (try? Data(contentsOf: target)) == fixture.contents,
                "the reset wrote through the link in place of the configuration")
        }
    }

    // A file someone else left in a directory others could write to may
    // not even be readable by this user: the reset replaces it unread.
    let writableDirectory = root.appendingPathComponent(
        "writable-directory-unreadable-file", isDirectory: true)
    try FileManager.default.createDirectory(
        at: writableDirectory, withIntermediateDirectories: true)
    let writableURL = writableDirectory.appendingPathComponent("config.json")
    try valid.write(to: writableURL)
    chmod(writableURL.path, 0o020)
    chmod(writableDirectory.path, 0o777)
    let writableStore = TLProductStore(configurationURL: writableURL)
    try check(
        try writableStore.configurationProblem() == .unreadable,
        "an unreadable file in a writable directory is not reported as unreadable")
    try check(
        try writableStore.resetConfiguration(
            requiringUnreadable: true, mountTable: noMounts) == [] &&
            writableStore.load() == TLProductConfiguration() &&
            (try FileManager.default.attributesOfItem(
                atPath: writableDirectory.path)[.posixPermissions] as? Int) ==
                0o700 &&
            (try FileManager.default.attributesOfItem(
                atPath: writableURL.path)[.posixPermissions] as? Int) ==
                0o600,
        "the reset did not replace an unreadable file in a writable directory")

    // What stands where only the store's own entries belong makes the
    // configuration unreadable, and the reset clears it: something under a
    // leftover temporary file's name that is not a regular file of this
    // user's, or something in place of the file or of its directory. A
    // configuration that reads once the entry is gone is kept. A link goes,
    // never what it points at; a directory goes with what is in it, and a
    // link inside it is not followed.
    let outside = root.appendingPathComponent("outside.txt")
    let outsideContents = Data("outside".utf8)
    try outsideContents.write(to: outside)
    let undecodable = Data("{ not json".utf8)
    func strayStore(
        _ name: String, contents: Data?
    ) throws -> (TLProductStore, URL) {
        let directory = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        chmod(directory.path, 0o700)
        let url = directory.appendingPathComponent("config.json")
        if let contents {
            try contents.write(to: url)
            chmod(url.path, 0o600)
        }
        return (TLProductStore(configurationURL: url), url)
    }
    func checkReset(
        _ store: TLProductStore, at url: URL, _ name: String
    ) throws {
        try check(
            try store.configurationProblem() == .unreadable,
            "the \(name) configuration is not reported as unreadable")
        try check(
            try store.resetConfiguration(
                requiringUnreadable: true, mountTable: noMounts) == [],
            "the \(name) reset swept a session directory nothing made")
        var metadata = stat()
        try check(
            try store.load() == TLProductConfiguration() &&
                store.configurationProblem() == nil &&
                lstat(url.path, &metadata) == 0 &&
                (metadata.st_mode & S_IFMT) == S_IFREG &&
                (metadata.st_mode & 0o777) == 0o600 &&
                (try FileManager.default.attributesOfItem(
                    atPath: url.deletingLastPathComponent().path)[
                        .posixPermissions] as? Int) == 0o700,
            "the \(name) reset did not leave an empty private configuration")
        check((try? Data(contentsOf: outside)) == outsideContents,
              "the \(name) reset reached what a link pointed at")
    }
    let leftover = ".config-\(uuid(9_203).uuidString.lowercased()).tmp"

    let (strayDirectoryStore, strayDirectoryURL) = try strayStore(
        "stray-leftover-directory", contents: undecodable)
    let strayDirectory = strayDirectoryURL.deletingLastPathComponent()
        .appendingPathComponent(leftover, isDirectory: true)
    try FileManager.default.createDirectory(
        at: strayDirectory, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(
        at: strayDirectory.appendingPathComponent("link"),
        withDestinationURL: outside)
    try checkReset(
        strayDirectoryStore, at: strayDirectoryURL, "stray-leftover-directory")
    check(!FileManager.default.fileExists(atPath: strayDirectory.path),
          "the reset left a directory under a leftover's name")

    let (strayLinkStore, strayLinkURL) = try strayStore(
        "stray-leftover-link", contents: valid)
    let strayLink = strayLinkURL.deletingLastPathComponent()
        .appendingPathComponent(leftover)
    try FileManager.default.createSymbolicLink(
        at: strayLink, withDestinationURL: outside)
    try check(
        try strayLinkStore.configurationProblem() == .unreadable,
        "a link under a leftover's name is not reported as a problem")
    do {
        _ = try strayLinkStore.resetConfiguration(
            requiringUnreadable: true, mountTable: noMounts)
        fatalError("a reset erased a configuration that reads once a stray link is gone")
    } catch TLConfigurationResetRefusal.configurationReadable { }
    var strayLinkMetadata = stat()
    try check(
        try lstat(strayLink.path, &strayLinkMetadata) != 0 &&
            strayLinkStore.load().shares == [share] &&
            (try? Data(contentsOf: outside)) == outsideContents,
        "the reset did not remove the stray link and keep the configuration")

    for (name, populated) in [
        ("directory-in-place", true), ("empty-directory-in-place", false),
    ] {
        let (store, url) = try strayStore(name, contents: nil)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false)
        if populated {
            try Data("inside".utf8).write(
                to: url.appendingPathComponent("inside.txt"))
            try FileManager.default.createSymbolicLink(
                at: url.appendingPathComponent("link"),
                withDestinationURL: outside)
        }
        try checkReset(store, at: url, name)
    }

    // A link where the directory belongs goes, and the directory it
    // points at keeps the configuration in it: the reset starts this Mac
    // over in a directory of its own.
    let linkedTarget = root.appendingPathComponent(
        "linked-directory-target", isDirectory: true)
    try FileManager.default.createDirectory(
        at: linkedTarget, withIntermediateDirectories: true)
    chmod(linkedTarget.path, 0o700)
    let linkedTargetFile = linkedTarget.appendingPathComponent("config.json")
    try valid.write(to: linkedTargetFile)
    chmod(linkedTargetFile.path, 0o600)
    let linkedDirectory = root.appendingPathComponent(
        "linked-directory", isDirectory: true)
    try FileManager.default.createSymbolicLink(
        at: linkedDirectory, withDestinationURL: linkedTarget)
    let linkedURL = linkedDirectory.appendingPathComponent("config.json")
    try checkReset(
        TLProductStore(configurationURL: linkedURL), at: linkedURL,
        "linked-directory")
    var linkedMetadata = stat()
    try check(
        try lstat(linkedDirectory.path, &linkedMetadata) == 0 &&
            (linkedMetadata.st_mode & S_IFMT) == S_IFDIR &&
            Data(contentsOf: linkedTargetFile) == valid,
        "the reset did not replace the link with a directory, or reached the one it pointed at")

    // A RotorFS volume of this user's still mounted was mounted from a
    // saved connection the reset would erase, and that record is what
    // fences its eject: the reset refuses until the volume is ejected. A
    // volume that names no broker socket counts, since nothing proves it
    // is not this user's, and a mount table that cannot be read proves
    // nothing, so it refuses too. Another user's RotorFS volume, and any
    // other volume, are none of its business.
    let volumeScheme = "rotorfs"
    func volume(_ id: UInt64, socket: String?) -> TLMountRecord {
        var components = URLComponents()
        components.scheme = volumeScheme
        components.host = "connection"
        components.path = "/\(uuid(id).uuidString.lowercased())"
        if let socket {
            components.queryItems = [
                URLQueryItem(name: "brokerSocket", value: socket),
                URLQueryItem(name: "brokerPID", value: "1"),
            ]
        }
        return TLMountRecord(
            source: components.url?.absoluteString ?? "",
            fileSystemType: volumeScheme,
            mountPoint: "/Volumes/Problem Share \(id)")
    }
    let unnamedVolume = volume(9_204, socket: nil)
    let ownVolume = volume(
        9_205,
        socket: container.appendingPathComponent("b/Own123/s").path)
    let otherUsersVolume = volume(
        9_206,
        socket: "/Users/another/Library/Group Containers/group/b/Other1/s")
    let otherVolume = TLMountRecord(
        source: "/dev/disk3s1", fileSystemType: "apfs", mountPoint: "/")
    check(unnamedVolume.isRotorFS && ownVolume.isRotorFS &&
            otherUsersVolume.isRotorFS && !otherVolume.isRotorFS &&
            unnamedVolume.brokerSocketPath == nil &&
            ownVolume.brokerSessionDirectoryName == "Own123" &&
            otherUsersVolume.brokerSessionDirectoryName == "Other1",
          "the test's volumes are three RotorFS volumes and one other")
    let (mountedStore, mountedURL) = try strayStore(
        "mounted", contents: undecodable)
    for mounted in [unnamedVolume, ownVolume] {
        do {
            _ = try mountedStore.resetConfiguration(
                requiringUnreadable: true,
                mountTable: { .records([otherVolume, mounted]) })
            fatalError("a reset erased the configuration a mounted RotorFS volume came from")
        } catch TLConfigurationResetRefusal.volumesMounted { }
    }
    do {
        _ = try mountedStore.resetConfiguration(
            requiringUnreadable: true,
            mountTable: { .unavailable("Could not inspect mounted folders: test") })
        fatalError("a reset erased a configuration without reading the mount table")
    } catch TLProductError.system { }
    try check(
        try Data(contentsOf: mountedURL) == undecodable,
        "a reset refused over the mount table changed the configuration")
    try check(
        try mountedStore.resetConfiguration(
            requiringUnreadable: true,
            mountTable: { .records([otherVolume, otherUsersVolume]) }) == [] &&
            mountedStore.load() == TLProductConfiguration(),
        "another user's volume, or one that is not RotorFS's, refused the reset")

    // The mount table is read before the reset repairs anything, so a
    // refusal leaves what stands in place of the directory, and a
    // directory's mode, as they were.
    let inPlace = Data("in place".utf8)
    let mountedFileInPlace = root.appendingPathComponent("mounted-file-in-place")
    try inPlace.write(to: mountedFileInPlace)
    let mountedOpenDirectory = root.appendingPathComponent(
        "mounted-open-directory", isDirectory: true)
    try FileManager.default.createDirectory(
        at: mountedOpenDirectory, withIntermediateDirectories: true)
    let mountedOpenURL = mountedOpenDirectory.appendingPathComponent("config.json")
    try valid.write(to: mountedOpenURL)
    chmod(mountedOpenURL.path, 0o600)
    chmod(mountedOpenDirectory.path, 0o755)
    for url in [
        mountedFileInPlace.appendingPathComponent("config.json"), mountedOpenURL,
    ] {
        do {
            _ = try TLProductStore(configurationURL: url).resetConfiguration(
                requiringUnreadable: true,
                mountTable: { .records([ownVolume]) })
            fatalError("a reset went ahead under a mounted RotorFS volume")
        } catch TLConfigurationResetRefusal.volumesMounted { }
    }
    try check(
        try Data(contentsOf: mountedFileInPlace) == inPlace &&
            (try FileManager.default.attributesOfItem(
                atPath: mountedOpenDirectory.path)[.posixPermissions] as? Int) ==
                0o755 &&
            Data(contentsOf: mountedOpenURL) == valid,
        "a reset refused over a mounted volume repaired the configuration first")

    // The reset is how this Mac starts over, so it sweeps the broker
    // session directories nothing can name again, under the sweep's own
    // proof, as the reset without `requiringUnreadable` does: a directory
    // holding anything but a broker's socket and telemetry page stays.
    let brokerRoot = container.appendingPathComponent("b", isDirectory: true)
    for name in ["FbC456", "s.aB12cD"] {
        let directory = brokerRoot.appendingPathComponent(
            name, isDirectory: true).path
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        check(FileManager.default.createFile(
            atPath: directory + "/s", contents: Data(),
            attributes: [.posixPermissions: 0o600]),
              "the test could not stand in for a kept broker socket")
    }
    let unswept = brokerRoot.appendingPathComponent(
        "not-a-broker", isDirectory: true).path
    try FileManager.default.createDirectory(
        atPath: unswept, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    check(FileManager.default.createFile(
        atPath: unswept + "/keys", contents: Data(),
        attributes: [.posixPermissions: 0o600]),
          "the test could not stand in for a directory no broker created")
    let (sweptStore, _) = try strayStore("swept", contents: undecodable)
    try check(
        try sweptStore.resetConfiguration(
            requiringUnreadable: true, mountTable: noMounts) ==
            ["FbC456", "s.aB12cD"],
        "Reset RotorFS reported something other than the session directories it took")
    check(
        !FileManager.default.fileExists(
            atPath: brokerRoot.appendingPathComponent("FbC456").path) &&
            !FileManager.default.fileExists(
                atPath: brokerRoot.appendingPathComponent("s.aB12cD").path) &&
            FileManager.default.fileExists(atPath: unswept + "/keys"),
        "Reset RotorFS did not sweep exactly the session directories nothing names")

    // A session that still owns its lease keeps the configuration it was
    // started from, readable or not.
    let leased = root.appendingPathComponent("leased/config.json")
    try writeProtectedConfiguration(
        TLProductConfiguration(version: 7, shares: [share]), to: leased)
    let leasedStore = TLProductStore(configurationURL: leased)
    let lease = try leasedStore.acquireShareRuntimeLease(id: share.id)
    let corrupt = Data("{ not json".utf8)
    try corrupt.write(to: leased)
    chmod(leased.path, 0o600)
    do {
        _ = try leasedStore.resetConfiguration(
            requiringUnreadable: true, mountTable: noMounts)
        fatalError("a reset erased a configuration a live session owns")
    } catch TLProductError.staleState { }
    try check(try Data(contentsOf: leased) == corrupt,
              "a reset refused for a live session changed the configuration")
    withExtendedLifetime(lease) {}
}

// The full reset, `requiringUnreadable: false`, removes every share,
// connection, and trust epoch from a configuration it can read or not,
// so it must prove no runtime owner remains before any durable change.
private func checkFullResetContainment(in temporary: URL) throws {
    let url = temporary.appendingPathComponent(
        "full-reset-containment/config.json")
    let folder = temporary.appendingPathComponent(
        "full-reset-share", isDirectory: true)
    try FileManager.default.createDirectory(
        at: folder, withIntermediateDirectories: true)
    let share = TLShareDefinition(
        id: uuid(9_100), name: "Reset Containment Share",
        path: folder.path, port: 29_100, readOnly: true,
        desiredState: .running)
    try writeProtectedConfiguration(
        TLProductConfiguration(version: 7, shares: [share]), to: url)
    let store = TLProductStore(configurationURL: url)
    do {
        let lease = try store.acquireShareRuntimeLease(id: share.id)
        do {
            try store.resetConfiguration(requiringUnreadable: false)
            fatalError("a full reset wiped a configuration with a live runtime owner")
        } catch TLProductError.staleState { }
        try check(
            try store.load().shares == [share],
            "a refused full reset changed the configuration")
        // The containment holds even when the configuration itself is
        // undecodable - exactly the state the reset exists to recover -
        // because the lease files are enumerated from the directory,
        // never from the configuration.
        try Data("{ not valid json".utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
        do {
            try store.resetConfiguration(requiringUnreadable: false)
            fatalError("a full reset wiped an unreadable configuration with a live runtime owner")
        } catch TLProductError.staleState { }
        withExtendedLifetime(lease) {}
    }
    // A reset is how this Mac starts clean, and the broker root is part
    // of what that means: the name of a kept session directory lives on a
    // connection the wipe has just erased, so what it leaves under the
    // root is what nothing can name again. The sweep's own proof decides
    // there too — a directory a mounted volume still names stays, and one
    // holding anything but a broker's socket and telemetry page stays.
    let container = temporary.appendingPathComponent(
        "full-reset-container", isDirectory: true)
    let brokerRoot = container.appendingPathComponent("b", isDirectory: true)
    try FileManager.default.createDirectory(
        at: brokerRoot, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    for name in ["FbC456", "s.aB12cD"] {
        let directory = brokerRoot.appendingPathComponent(
            name, isDirectory: true).path
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        check(FileManager.default.createFile(
            atPath: directory + "/s", contents: Data(),
            attributes: [.posixPermissions: 0o600]),
              "the test could not stand in for a kept broker socket")
    }
    let unswept = brokerRoot.appendingPathComponent(
        "not-a-broker", isDirectory: true).path
    try FileManager.default.createDirectory(
        atPath: unswept, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    check(FileManager.default.createFile(
        atPath: unswept + "/keys", contents: Data(),
        attributes: [.posixPermissions: 0o600]),
          "the test could not stand in for a directory no broker created")
    let previousContainer = ProcessInfo.processInfo
        .environment["ROTORFS_GROUP_CONTAINER"]
    setenv("ROTORFS_GROUP_CONTAINER", container.path, 1)
    defer {
        if let previousContainer {
            setenv("ROTORFS_GROUP_CONTAINER", previousContainer, 1)
        } else {
            unsetenv("ROTORFS_GROUP_CONTAINER")
        }
    }
    // With no live owner, an unreadable configuration still resets.
    try check(
        try store.resetConfiguration(requiringUnreadable: false) == ["FbC456", "s.aB12cD"],
        "a full reset reported something other than the session directories it took")
    try check(
        try store.load() == TLProductConfiguration(),
        "a full reset did not produce the empty configuration")
    check(
        !FileManager.default.fileExists(
            atPath: brokerRoot.appendingPathComponent("FbC456").path) &&
            !FileManager.default.fileExists(
                atPath: brokerRoot.appendingPathComponent("s.aB12cD").path),
        "a full reset left a session directory no mounted volume names")
    check(
        FileManager.default.fileExists(atPath: unswept + "/keys"),
        "a full reset took a directory no broker created")
}

/// A child this process is spawning carries the parent's descriptors
/// until it execs, so a runtime lease released during a spawn stays
/// locked for the length of that exec. The recheck in `TLRuntimeLease`
/// has to absorb that window, or a Connect right after a session ended is
/// refused as already active. Measured on macOS 27 with a thread spawning
/// `/usr/bin/true` in a loop, a lease that did not ask again found the
/// lock held in about one try in fifty. Here the child's copy is a
/// descriptor of the test's own that holds the lock, and the lease's clock
/// and pause are the test's: the copy closes in a pause, as the exec
/// would, and the clock moves only when the test moves it.
private func checkRuntimeLeaseReleasedDuringSpawn(in temporary: URL) throws {
    let lockURL = temporary.appendingPathComponent(
        ".connection-\(uuid(9_200).uuidString.lowercased()).lock")
    let unavailable = "This connection is already active or changing."
    func heldCopy() -> Int32 {
        let copy = open(
            lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
            mode_t(0o600))
        check(copy >= 0 && flock(copy, LOCK_EX | LOCK_NB) == 0,
              "the test could not hold the runtime lock")
        return copy
    }

    // The copy closes in the first pause, while the clock stands still,
    // so the lease takes the lock on the next ask.
    let spawning = heldCopy()
    var pauses = 0
    let taken: TLRuntimeLease
    do {
        taken = try TLRuntimeLease(
            lockURL: lockURL, unavailableMessage: unavailable,
            inheritedByExec: false, now: stoppedClock(),
            recheckPause: {
                pauses += 1
                if pauses == 1 { Darwin.close(spawning) }
            })
    } catch {
        fatalError("a runtime lease held by a spawning child's copy was refused: \(error)")
    }
    check(pauses == 1,
          "a runtime lease held by a spawning child's copy was not asked again once the copy closed")
    taken.release()

    // A lock that stays held is asked again while the clock reads inside
    // the recheck bound, and is busy once the clock reaches it. Each pause
    // moves the clock: to a nanosecond short of the bound, then onto it.
    let stillHeld = heldCopy()
    let bound = TLRuntimeLease.busyRecheckNanoseconds
    let requestedAt: UInt64 = 1_000_000_000
    var heldPauses = 0
    do {
        _ = try TLRuntimeLease(
            lockURL: lockURL, unavailableMessage: unavailable,
            inheritedByExec: false,
            now: {
                requestedAt + (heldPauses == 0 ? 0
                    : heldPauses == 1 ? bound - 1 : bound)
            },
            recheckPause: {
                heldPauses += 1
                check(heldPauses <= 2,
                      "a runtime lease asked a held lock again past its recheck bound")
            })
        fatalError("a runtime lease whose lock stayed held was taken")
    } catch TLProductError.busy(let detail) {
        check(detail == unavailable && heldPauses == 2,
              "a runtime lease did not ask a held lock again for exactly its recheck bound")
    }
    Darwin.close(stillHeld)
}

// One route hint of a trusted Mac, reachable only over the network.
private func networkRouteHint(
    _ host: String, _ linkClass: RotorFSLinkClass, _ authenticatedAt: Date
) -> TLPeerRouteHint {
    TLPeerRouteHint(
        host: host, controlPort: 19_819, directAddress: nil,
        rdmaDevice: nil, authenticatedAt: authenticatedAt,
        linkClass: linkClass)
}

// A trusted Mac reachable over the network by every route given, all
// authenticated at the same moment, so the link decides the order.
private func networkRoutedTrust(
    _ routes: [(host: String, linkClass: RotorFSLinkClass)],
    seed: UInt64 = 320
) throws -> TLPeerTrust {
    let authenticatedAt = Date(timeIntervalSince1970: 50_000)
    return TLPeerTrust(
        id: uuid(seed), fingerprint: try fingerprint(seed),
        displayName: "Raced Mac", state: .active,
        createdAt: authenticatedAt, activatedAt: authenticatedAt,
        routeHints: routes.map {
            networkRouteHint($0.host, $0.linkClass, authenticatedAt)
        })
}

// The link a route runs over orders the routes of one Connect: the cable
// first, then wired Ethernet, then Wi-Fi, and a route whose link nothing
// named last. Recency and the stable endpoint key decide only inside one
// class.
private func checkLinkClassOrdering() throws {
    let base = Date(timeIntervalSince1970: 40_000)
    let mixed = TLPeerTrust(
        id: uuid(310), fingerprint: try fingerprint(310),
        displayName: "Mixed Mac", state: .active,
        createdAt: base, activatedAt: base,
        routeHints: [
            networkRouteHint(
                "unnamed.local", .unknown, base.addingTimeInterval(40)),
            networkRouteHint(
                "wifi.local", .wifi, base.addingTimeInterval(30)),
            networkRouteHint(
                "ethernet.local", .ethernet, base.addingTimeInterval(20)),
            networkRouteHint(
                "bridge.local", .thunderbolt, base.addingTimeInterval(10)),
        ])
    check(
        TLConnectionTransportSelector.orderedCandidates(
            peerTrust: mixed, activeRDMADevices: [], livePorts: [])
            .map(\.host) == [
                "bridge.local", "ethernet.local", "wifi.local",
                "unnamed.local",
            ],
        "the link a route runs over orders it before its recency: the cable, then wired, then Wi-Fi, then a link nothing named")

    let cabled = TLPeerTrust(
        id: uuid(313), fingerprint: try fingerprint(313),
        displayName: "Cabled Mac", state: .active,
        createdAt: base, activatedAt: base,
        routeHints: [
            TLPeerRouteHint(
                host: "cable.local", controlPort: 19_819,
                directAddress: "10.0.20.1", rdmaDevice: "rdma_en7",
                authenticatedAt: base.addingTimeInterval(60),
                linkClass: .thunderbolt),
            networkRouteHint("wired.local", .ethernet, base),
        ])
    let cabledCandidates = TLConnectionTransportSelector.orderedCandidates(
        peerTrust: cabled, activeRDMADevices: [], livePorts: [])
    check(
        cabledCandidates.map(\.host) == ["wired.local", "cable.local"] &&
            cabledCandidates.last?.linkClass == .unknown,
        "a hint that recorded a cable names the link to its address and not the one its host resolves over, so that route waits behind a wired one")
}

// The link a route runs over is a property of the route, never part of
// its identity: two hints that differ only by link are one endpoint
// twice, and a route that changes link updates in place rather than
// filling the hint budget with itself.
private func checkStoredHintIdentityIgnoresLinkClass(
    in temporary: URL
) throws {
    let authenticatedAt = Date(timeIntervalSince1970: 1_700_100_000)
    let trust = TLPeerTrust(
        id: uuid(330), fingerprint: try fingerprint(330),
        displayName: "Classed Mac", state: .active,
        createdAt: authenticatedAt, activatedAt: authenticatedAt,
        routeHints: [
            networkRouteHint("classed.local", .ethernet, authenticatedAt),
        ])
    let activation = trustTransaction(
        for: trust, transactionID: uuid(331),
        localFingerprint: try fingerprint("e"), proofSeed: 3_310,
        complete: true)
    var duplicated = trust
    duplicated.routeHints.append(
        networkRouteHint("classed.local", .wifi, authenticatedAt))
    let duplicateURL = temporary.appendingPathComponent(
        "LinkClassIdentity/config.json")
    try writeProtectedConfiguration(
        TLProductConfiguration(
            peerTrusts: [duplicated], peerTrustTransactions: [activation]),
        to: duplicateURL)
    do {
        _ = try TLProductStore(configurationURL: duplicateURL).load()
        fatalError("two hints that differ only by link loaded as two routes")
    } catch TLProductError.invalidConfiguration(let detail) {
        check(detail.contains("duplicate saved peer route hint"),
              "a link class never makes a second route out of one endpoint")
    }

    let mergeURL = temporary.appendingPathComponent(
        "LinkClassMerge/config.json")
    try writeProtectedConfiguration(
        TLProductConfiguration(
            peerTrusts: [trust], peerTrustTransactions: [activation]),
        to: mergeURL)
    let reclassified = try TLProductStore(configurationURL: mergeURL)
        .recordAuthenticatedPeerContact(
            id: trust.id, displayName: trust.displayName,
            routeHint: networkRouteHint(
                "classed.local", .wifi,
                authenticatedAt.addingTimeInterval(60)))
    check(
        reclassified.routeHints.count == 1 &&
            reclassified.routeHints[0].linkClass == .wifi &&
            reclassified.routeHints[0].authenticatedAt ==
                authenticatedAt.addingTimeInterval(60),
        "a route that changes link updates in place rather than becoming a second hint")
}

private func checkScopedRouteCache(in temporary: URL) throws {
    let base = Date(timeIntervalSince1970: 1_700_200_000)
    let ethernet = networkRouteHint("wired.local", .ethernet, base)
    let trust = TLPeerTrust(
        id: uuid(340), fingerprint: try fingerprint(340),
        displayName: "Scoped Mac", state: .active,
        createdAt: base, activatedAt: base, routeHints: [ethernet])
    let url = temporary.appendingPathComponent("ScopedRouteCache/config.json")
    try writeProtectedConfiguration(TLProductConfiguration(
        peerTrusts: [trust], peerTrustTransactions: [trustTransaction(
            for: trust, transactionID: uuid(341),
            localFingerprint: try fingerprint("e"), proofSeed: 3_410,
            complete: true)]), to: url)
    let store = TLProductStore(configurationURL: url)
    let proof = TLProbedRDMARoute(
        clientGID: Data(repeating: 0x11, count: 16),
        serverGID: Data(repeating: 0x22, count: 16))
    for index in 0..<10 {
        let observedAt = base.addingTimeInterval(Double(index + 1) * 10)
        let host = "fe80::1%en\(index + 7)"
        let contact = TLPeerRouteHint(
            host: host, controlPort: 19_819, directAddress: nil,
            rdmaDevice: nil, authenticatedAt: observedAt, linkClass: .thunderbolt)
        let beforeProof = try store.recordAuthenticatedPeerContact(
            id: trust.id, displayName: trust.displayName, routeHint: contact)
        let selection = TLConnectionTransportSelection(
            kind: .rdma, host: host, rdmaDevice: "rdma_en\(index + 7)",
            authenticatedAt: observedAt, rdmaRoute: proof)
        _ = try store.recordProbedDirectRoute(
            peerTrust: beforeProof, selection: selection,
            at: observedAt.addingTimeInterval(1))
        let admitted = try store.peerTrust(id: trust.id)
        let direct = admitted.routeHints.first { $0.host == host }!
        check(admitted.routeHints.count == min(index + 2, 8) &&
              admitted.routeHints.filter { $0.host == host }.count == 1 &&
              direct.directAddress == host && direct.rdmaDevice == selection.rdmaDevice &&
              admitted.routeHints.contains(ethernet),
              "catalog contact and physical proof consume one slot while retaining the saved Ethernet fallback")
        var refreshedContact = contact
        refreshedContact.authenticatedAt = observedAt.addingTimeInterval(2)
        refreshedContact.linkClass = .unknown
        let refreshed = try store.recordAuthenticatedPeerContact(
            id: trust.id, displayName: trust.displayName, routeHint: refreshedContact)
        check(refreshed.routeHints == admitted.routeHints,
              "host-only catalog refresh cannot erase or re-timestamp authenticated RDMA proof")
        let candidates = TLConnectionTransportSelector.orderedCandidates(
            peerTrust: refreshed, activeRDMADevices: [selection.rdmaDevice!],
            livePorts: ["en\(index + 7)"])
        check(candidates.filter { $0.kind == .authenticatedTCP }.map(\.host) ==
              [ethernet.host], "admitted scoped hints never manufacture a bulk TCP fallback")
    }

    let afterProof = try store.peerTrust(id: trust.id)
    let beforeFallback = try Data(contentsOf: url)
    let attempts = RotorFSTestJournal()
    let fallback = try TLConnectionTransportSelector.select(
        peerTrust: afterProof, activeRDMADevices: ["rdma_en16"],
        livePorts: ["en16"]
    ) { candidate, _ in
        attempts.record(candidate.endpointKey)
        if candidate.kind == .rdma { throw TLProductError.system("previously proved RDMA failed") }
        check(candidate.host == ethernet.host,
              "failed saved IPv6 proof must not try bulk TCP over the scoped contact")
        return TLConnectionTransportProbeResult(access: .readOnly)
    }
    try check(fallback.selection.host == ethernet.host && attempts.recorded.count == 2 &&
              Data(contentsOf: url) == beforeFallback,
              "a later failed proof uses saved Ethernet and leaves all route hints untouched")

    let host = "fe80::2%en20"
    let contact = TLPeerRouteHint(
        host: host, controlPort: 19_819, directAddress: nil, rdmaDevice: nil,
        authenticatedAt: base.addingTimeInterval(200), linkClass: .thunderbolt)
    let snapshot = try store.recordAuthenticatedPeerContact(
        id: trust.id, displayName: trust.displayName, routeHint: contact)
    let selection = TLConnectionTransportSelection(
        kind: .rdma, host: host, rdmaDevice: "rdma_en20",
        authenticatedAt: contact.authenticatedAt, rdmaRoute: proof)
    // A later contact over the same address re-stamps the contact, and may
    // name another link; neither is part of its binding, so the proof
    // taken from the earlier snapshot still coalesces it.
    var changed = contact
    changed.authenticatedAt = base.addingTimeInterval(201)
    changed.linkClass = .unknown
    _ = try store.recordAuthenticatedPeerContact(
        id: trust.id, displayName: trust.displayName, routeHint: changed)
    let coalesced = try store.recordProbedDirectRoute(
        peerTrust: snapshot, selection: selection,
        at: base.addingTimeInterval(202))
    try check(coalesced.authenticatedAt == base.addingTimeInterval(202) &&
              store.peerTrust(id: trust.id).routeHints.filter { $0.host == host } == [
                TLPeerRouteHint(
                    host: host, controlPort: 19_819, directAddress: host,
                    rdmaDevice: "rdma_en20",
                    authenticatedAt: base.addingTimeInterval(202),
                    linkClass: .thunderbolt),
              ],
              "a proof coalesces a host-only contact that a later contact re-stamped, which changed no binding")

    let appearedHost = "fe80::4%en22"
    let appearedSnapshot = try store.peerTrust(id: trust.id)
    _ = try store.recordAuthenticatedPeerContact(
        id: trust.id, displayName: trust.displayName,
        routeHint: TLPeerRouteHint(
            host: appearedHost, controlPort: 19_819, directAddress: nil,
            rdmaDevice: nil, authenticatedAt: base.addingTimeInterval(300),
            linkClass: .thunderbolt))
    let beforeAppearedRefusal = try Data(contentsOf: url)
    do {
        _ = try store.recordProbedDirectRoute(
            peerTrust: appearedSnapshot,
            selection: TLConnectionTransportSelection(
                kind: .rdma, host: appearedHost, rdmaDevice: "rdma_en22",
                authenticatedAt: base.addingTimeInterval(300), rdmaRoute: proof))
        fatalError("proof coalesced a host-only contact its snapshot never held")
    } catch TLProductError.invalidConfiguration { }
    try check(Data(contentsOf: url) == beforeAppearedRefusal,
              "refusing a contact that appeared after the snapshot leaves the configuration byte-identical")

    let removedHost = "fe80::3%en21"
    let removedContact = TLPeerRouteHint(
        host: removedHost, controlPort: 19_819, directAddress: nil,
        rdmaDevice: nil, authenticatedAt: base.addingTimeInterval(400),
        linkClass: .thunderbolt)
    let removalSnapshot = try store.recordAuthenticatedPeerContact(
        id: trust.id, displayName: trust.displayName, routeHint: removedContact)
    var removed = try store.load()
    removed.peerTrusts[0].routeHints.removeAll { $0.host == removedHost }
    try writeProtectedConfiguration(removed, to: url)
    let beforeRemovedRefusal = try Data(contentsOf: url)
    do {
        _ = try store.recordProbedDirectRoute(
            peerTrust: removalSnapshot,
            selection: TLConnectionTransportSelection(
                kind: .rdma, host: removedHost, rdmaDevice: "rdma_en21",
                authenticatedAt: removedContact.authenticatedAt, rdmaRoute: proof))
        fatalError("proof resurrected a removed host-only contact")
    } catch TLProductError.invalidConfiguration { }
    try check(Data(contentsOf: url) == beforeRemovedRefusal,
              "removed contact fencing leaves the configuration byte-identical")
}

// Two Connects to one Mac each read its trust before either commits, and
// each proves the same cable routes. Each commit and every credential the
// broker serves afterwards compare a route by its binding, so the second
// Connect's commit and the first Connect's later credentials both accept
// the other's re-stamp, while a route that changed or left, and a trust
// that was revoked, are still refused.
private func checkConcurrentRouteReproof(in temporary: URL) throws {
    let base = Date(timeIntervalSince1970: 1_700_400_000)
    let cableA = TLPeerRouteHint(
        host: "fe80::a%en1", controlPort: 19_819,
        directAddress: "fe80::a%en1", rdmaDevice: "rdma_en1",
        authenticatedAt: base)
    let cableB = TLPeerRouteHint(
        host: "fe80::b%en6", controlPort: 19_819,
        directAddress: "fe80::b%en6", rdmaDevice: "rdma_en6",
        authenticatedAt: base.addingTimeInterval(1), linkClass: .thunderbolt)
    let trust = TLPeerTrust(
        id: uuid(370), fingerprint: try fingerprint(370),
        displayName: "Overlapped Mac", state: .active,
        createdAt: base, activatedAt: base, routeHints: [cableB, cableA])
    let url = temporary.appendingPathComponent(
        "ConcurrentRouteReproof/config.json")
    try writeProtectedConfiguration(TLProductConfiguration(
        peerTrusts: [trust], peerTrustTransactions: [trustTransaction(
            for: trust, transactionID: uuid(371),
            localFingerprint: try fingerprint("e"), proofSeed: 3_710,
            complete: true)]), to: url)
    let store = TLProductStore(configurationURL: url)
    let mount = TLRemoteMountDefinition(
        peerTrustID: trust.id, remoteShareID: uuid(372),
        cachedPeerName: trust.displayName, cachedShareName: "Projects",
        cachedPort: 19_820, cachedAccess: .readWrite,
        catalogObservedAt: base)
    // The lanes one Connect proves from its own reading of the trust.
    func provedLanes(
        _ snapshot: TLPeerTrust
    ) -> [TLConnectionTransportSelection] {
        TLConnectionTransportSelector.orderedCandidates(
            peerTrust: snapshot, activeRDMADevices: ["rdma_en1", "rdma_en6"],
            livePorts: ["en1", "en6"]
        ).map { candidate in
            var proved = candidate
            let lane: UInt8 = candidate.rdmaDevice == "rdma_en1" ? 1 : 6
            proved.rdmaRoute = TLProbedRDMARoute(
                clientGID: Data(repeating: lane, count: 16),
                serverGID: Data(repeating: lane + 0x10, count: 16))
            return proved
        }
    }

    let firstSnapshot = try store.peerTrust(id: trust.id)
    let secondSnapshot = try store.peerTrust(id: trust.id)
    let firstLanes = provedLanes(firstSnapshot)
    let secondLanes = provedLanes(secondSnapshot)
    check(firstLanes.count == 2 && firstLanes == secondLanes,
          "both Connects prove the same two cable routes")
    let firstCommit = try store.recordProbedDirectRoutes(
        peerTrust: firstSnapshot, selections: firstLanes,
        at: base.addingTimeInterval(20))
    // The second Connect took its time before the first one's commit
    // landed, so its own time is the earlier of the two.
    let secondCommit = try store.recordProbedDirectRoutes(
        peerTrust: secondSnapshot, selections: secondLanes,
        at: base.addingTimeInterval(10))
    let afterBoth = try store.peerTrust(id: trust.id)
    check((firstCommit + secondCommit).allSatisfy {
              $0.authenticatedAt == base.addingTimeInterval(20)
          } &&
          Set(afterBoth.routeHints.map(\.binding)) ==
            Set([cableA.binding, cableB.binding]) &&
          afterBoth.routeHints.allSatisfy {
              $0.authenticatedAt == base.addingTimeInterval(20) &&
                  $0.linkClass == .thunderbolt
          },
          "a second Connect commits the routes the first one re-stamped since its snapshot, and no route's time moves back")
    for lane in firstCommit + secondCommit {
        _ = try TLCredentialBroker.response(
            for: mount, peerTrust: afterBoth, selection: lane)
    }

    // A third proof of the same routes re-stamps them once more. The
    // first Connect's broker reads the trust again for every credential
    // and still serves its own lanes.
    _ = try store.recordProbedDirectRoutes(
        peerTrust: firstSnapshot, selections: firstLanes,
        at: base.addingTimeInterval(30))
    let restamped = try store.peerTrust(id: trust.id)
    check(restamped.routeHints.allSatisfy {
              $0.authenticatedAt == base.addingTimeInterval(30)
          }, "a later proof re-stamps the routes again")
    for lane in firstCommit {
        let response = try TLCredentialBroker.response(
            for: mount, peerTrust: restamped, selection: lane)
        check(response[512..<528] == lane.rdmaRoute!.clientGID &&
              response[528..<544] == lane.rdmaRoute!.serverGID,
              "the broker serves a lane whose route another Connect re-stamped since this one selected it")
    }
    let servedLane = firstCommit[0]
    let brokerRefusals: [(String, (inout TLPeerTrust) -> Void)] = [
        ("a route whose address moved", { trust in
            let index = trust.routeHints.firstIndex {
                $0.rdmaDevice == servedLane.rdmaDevice
            }!
            let moved = "fe80::c%" + servedLane.rdmaDevice!.dropFirst(5)
            trust.routeHints[index].host = moved
            trust.routeHints[index].directAddress = moved
        }),
        ("a route whose device changed", { trust in
            let index = trust.routeHints.firstIndex {
                $0.rdmaDevice == servedLane.rdmaDevice
            }!
            trust.routeHints[index].rdmaDevice = "rdma_en7"
        }),
        ("a route whose time moved back", { trust in
            let index = trust.routeHints.firstIndex {
                $0.rdmaDevice == servedLane.rdmaDevice
            }!
            trust.routeHints[index].authenticatedAt =
                servedLane.authenticatedAt.addingTimeInterval(-1)
        }),
        ("a revoked trust", { trust in trust.state = .revoked }),
    ]
    for (change, edit) in brokerRefusals {
        var changed = restamped
        edit(&changed)
        do {
            _ = try TLCredentialBroker.response(
                for: mount, peerTrust: changed, selection: servedLane)
            fatalError("the broker served a lane over \(change)")
        } catch TLProductError.invalidConfiguration { }
    }

    // A route that changed or left between a Connect's snapshot and its
    // commit refuses the whole proved set, and the trust is unchanged.
    let settled = try store.load()
    let snapshot = try store.peerTrust(id: trust.id)
    let lanes = provedLanes(snapshot)
    let commitRefusals: [(String, (inout [TLPeerRouteHint]) -> Void)] = [
        ("an address that moved", { hints in
            let index = hints.firstIndex { $0.rdmaDevice == "rdma_en1" }!
            hints[index].host = "fe80::c%en1"
            hints[index].directAddress = "fe80::c%en1"
        }),
        ("a device that changed", { hints in
            let index = hints.firstIndex { $0.rdmaDevice == "rdma_en1" }!
            hints[index].rdmaDevice = "rdma_en7"
        }),
        ("a route that left the trust", { hints in
            hints.removeAll { $0.rdmaDevice == "rdma_en1" }
        }),
    ]
    for (change, edit) in commitRefusals {
        var changed = settled
        edit(&changed.peerTrusts[0].routeHints)
        try writeProtectedConfiguration(changed, to: url)
        let before = try Data(contentsOf: url)
        do {
            _ = try store.recordProbedDirectRoutes(
                peerTrust: snapshot, selections: lanes)
            fatalError("a route commit accepted \(change) since its snapshot")
        } catch TLProductError.invalidConfiguration { }
        try check(Data(contentsOf: url) == before,
                  "a route commit refuses \(change) since its snapshot and writes nothing")
    }
    try writeProtectedConfiguration(settled, to: url)
    try store.transitionPeerTrust(id: trust.id, from: .active, to: .revoking)
    let beforeRevokedRefusal = try Data(contentsOf: url)
    do {
        _ = try store.recordProbedDirectRoutes(
            peerTrust: snapshot, selections: lanes)
        fatalError("a route commit accepted a trust revoked since its snapshot")
    } catch TLProductError.invalidConfiguration { }
    try check(Data(contentsOf: url) == beforeRevokedRefusal,
              "a route commit refuses a trust revoked since its snapshot and writes nothing")
}

// A Connect or a browse reads the trust, fetches the catalog over a cable
// and then records that contact, which carries the direct route as its
// own reading held it. Another Connect's proof of the route can land in
// between. The contact leaves the route as that proof left it, so the
// proving Connect's broker still serves its lanes, and a Connect that read
// the trust after that proof still commits.
private func checkStaleContactKeepsReproof(in temporary: URL) throws {
    let base = Date(timeIntervalSince1970: 1_700_500_000)
    let cableA = TLPeerRouteHint(
        host: "fe80::a%en1", controlPort: 19_819,
        directAddress: "fe80::a%en1", rdmaDevice: "rdma_en1",
        authenticatedAt: base)
    let cableB = TLPeerRouteHint(
        host: "fe80::b%en6", controlPort: 19_819,
        directAddress: "fe80::b%en6", rdmaDevice: "rdma_en6",
        authenticatedAt: base, linkClass: .thunderbolt)
    let trust = TLPeerTrust(
        id: uuid(380), fingerprint: try fingerprint(380),
        displayName: "Browsed Mac", state: .active,
        createdAt: base, activatedAt: base, routeHints: [cableA, cableB])
    let url = temporary.appendingPathComponent(
        "StaleContactKeepsReproof/config.json")
    try writeProtectedConfiguration(TLProductConfiguration(
        peerTrusts: [trust], peerTrustTransactions: [trustTransaction(
            for: trust, transactionID: uuid(381),
            localFingerprint: try fingerprint("e"), proofSeed: 3_810,
            complete: true)]), to: url)
    let store = TLProductStore(configurationURL: url)
    let mount = TLRemoteMountDefinition(
        peerTrustID: trust.id, remoteShareID: uuid(382),
        cachedPeerName: trust.displayName, cachedShareName: "Projects",
        cachedPort: 19_820, cachedAccess: .readWrite,
        catalogObservedAt: base)
    func provedLanes(
        _ snapshot: TLPeerTrust
    ) -> [TLConnectionTransportSelection] {
        TLConnectionTransportSelector.orderedCandidates(
            peerTrust: snapshot, activeRDMADevices: ["rdma_en1", "rdma_en6"],
            livePorts: ["en1", "en6"]
        ).map { candidate in
            var proved = candidate
            let lane: UInt8 = candidate.rdmaDevice == "rdma_en1" ? 1 : 6
            proved.rdmaRoute = TLProbedRDMARoute(
                clientGID: Data(repeating: lane, count: 16),
                serverGID: Data(repeating: lane + 0x10, count: 16))
            return proved
        }
    }
    // The contact a catalog fetch over a cable records: the direct route
    // on that cable as the caller's reading of the trust held it.
    func cableContact(
        _ snapshot: TLPeerTrust, _ device: String
    ) -> TLPeerRouteHint {
        snapshot.routeHints.first { $0.rdmaDevice == device }!
    }
    func recordContacts(from snapshot: TLPeerTrust) throws {
        for device in ["rdma_en1", "rdma_en6"] {
            _ = try store.recordAuthenticatedPeerContact(
                id: trust.id, displayName: trust.displayName,
                routeHint: cableContact(snapshot, device))
        }
    }

    // The browse reads the trust first. A proof at the time the routes
    // already hold names their link and changes no time; the browse's
    // contact, which still carries the unnamed link, leaves it named.
    let browsed = try store.peerTrust(id: trust.id)
    let named = try store.peerTrust(id: trust.id)
    _ = try store.recordProbedDirectRoutes(
        peerTrust: named, selections: provedLanes(named), at: base)
    let afterNaming = try store.peerTrust(id: trust.id)
    try recordContacts(from: browsed)
    try check(
        afterNaming.routeHints.allSatisfy {
            $0.authenticatedAt == base && $0.linkClass == .thunderbolt
        } && store.peerTrust(id: trust.id).routeHints ==
            afterNaming.routeHints,
        "a contact carrying an older copy of a proved route leaves the link that proof named")

    // A Connect proves both routes again at +20, after the browse read the
    // trust, and another Connect reads the trust after that proof. Only
    // then do the browse's contacts land.
    let proving = try store.peerTrust(id: trust.id)
    let provingCommit = try store.recordProbedDirectRoutes(
        peerTrust: proving, selections: provedLanes(proving),
        at: base.addingTimeInterval(20))
    let later = try store.peerTrust(id: trust.id)
    try recordContacts(from: browsed)
    let afterContacts = try store.peerTrust(id: trust.id)
    check(afterContacts.routeHints == later.routeHints &&
          afterContacts.routeHints.allSatisfy {
              $0.authenticatedAt == base.addingTimeInterval(20)
          },
          "a contact carrying an older copy of a proved route never moves its time back")
    for lane in provingCommit {
        let response = try TLCredentialBroker.response(
            for: mount, peerTrust: afterContacts, selection: lane)
        check(response[512..<528] == lane.rdmaRoute!.clientGID &&
              response[528..<544] == lane.rdmaRoute!.serverGID,
              "the proving Connect's broker still serves its lanes after an older contact lands")
    }
    let laterCommit = try store.recordProbedDirectRoutes(
        peerTrust: later, selections: provedLanes(later),
        at: base.addingTimeInterval(25))
    try check(
        laterCommit.count == 2 && laterCommit.allSatisfy {
            $0.authenticatedAt == base.addingTimeInterval(25)
        } && store.peerTrust(id: trust.id).routeHints.allSatisfy {
            $0.authenticatedAt == base.addingTimeInterval(25)
        },
        "a Connect that read the trust after a proof commits after an older contact lands")
}

// A direct route over an address with no scope, as over a bridge, has no
// catalog contacts beside it, so its binding and its time alone decide
// whether a commit still holds the route its snapshot held.
private func checkUnscopedRouteCommitRefusals(in temporary: URL) throws {
    let base = Date(timeIntervalSince1970: 1_700_600_000)
    let bridged = TLPeerRouteHint(
        host: "peer-a.local", controlPort: 19_819,
        directAddress: "10.0.5.1", rdmaDevice: "rdma_en5",
        authenticatedAt: base, linkClass: .thunderbolt)
    let wired = networkRouteHint("wired.local", .ethernet, base)
    let trust = TLPeerTrust(
        id: uuid(390), fingerprint: try fingerprint(390),
        displayName: "Bridged Mac", state: .active,
        createdAt: base, activatedAt: base, routeHints: [bridged, wired])
    let url = temporary.appendingPathComponent(
        "UnscopedRouteCommit/config.json")
    try writeProtectedConfiguration(TLProductConfiguration(
        peerTrusts: [trust], peerTrustTransactions: [trustTransaction(
            for: trust, transactionID: uuid(391),
            localFingerprint: try fingerprint("e"), proofSeed: 3_910,
            complete: true)]), to: url)
    let store = TLProductStore(configurationURL: url)
    let snapshot = try store.peerTrust(id: trust.id)
    let lane = TLConnectionTransportSelection(
        kind: .rdma, host: "10.0.5.1", rdmaDevice: "rdma_en5",
        authenticatedAt: base, rdmaRoute: TLProbedRDMARoute(
            clientGID: Data(repeating: 0x05, count: 16),
            serverGID: Data(repeating: 0x15, count: 16)))
    let settled = try store.load()
    let refusals: [(String, (inout [TLPeerRouteHint]) -> Void)] = [
        ("an address that moved", { hints in
            let index = hints.firstIndex { $0.rdmaDevice == "rdma_en5" }!
            hints[index].directAddress = "10.0.5.2"
        }),
        ("a route that left the trust", { hints in
            hints.removeAll { $0.rdmaDevice == "rdma_en5" }
        }),
        ("a time that moved back", { hints in
            let index = hints.firstIndex { $0.rdmaDevice == "rdma_en5" }!
            hints[index].authenticatedAt = base.addingTimeInterval(-1)
        }),
    ]
    for (change, edit) in refusals {
        var changed = settled
        edit(&changed.peerTrusts[0].routeHints)
        try writeProtectedConfiguration(changed, to: url)
        let before = try Data(contentsOf: url)
        do {
            _ = try store.recordProbedDirectRoute(
                peerTrust: snapshot, selection: lane,
                at: base.addingTimeInterval(10))
            fatalError("an unscoped route commit accepted \(change) since its snapshot")
        } catch TLProductError.invalidConfiguration { }
        try check(Data(contentsOf: url) == before,
                  "an unscoped route commit refuses \(change) since its snapshot and writes nothing")
    }
    try writeProtectedConfiguration(settled, to: url)
    let committed = try store.recordProbedDirectRoute(
        peerTrust: snapshot, selection: lane, at: base.addingTimeInterval(10))
    var restamped = bridged
    restamped.authenticatedAt = base.addingTimeInterval(10)
    try check(
        committed.authenticatedAt == base.addingTimeInterval(10) &&
            store.peerTrust(id: trust.id).routeHints == [restamped, wired],
        "an unscoped route commit re-stamps the route its snapshot held")
}

// The broker ties an authenticated TCP selection to its saved route by
// host and time. A later contact over the host re-stamps the route and
// the selection is still served; an older contact that lands after it
// leaves the later time; a host the trust no longer holds, and a time
// that moved back, are refused.
private func checkAuthenticatedTCPBrokerTimes(in temporary: URL) throws {
    let base = Date(timeIntervalSince1970: 1_700_700_000)
    let trust = TLPeerTrust(
        id: uuid(400), fingerprint: try fingerprint(400),
        displayName: "Wired Mac", state: .active,
        createdAt: base, activatedAt: base,
        routeHints: [networkRouteHint("wired.local", .ethernet, base)])
    let url = temporary.appendingPathComponent(
        "AuthenticatedTCPBrokerTimes/config.json")
    try writeProtectedConfiguration(TLProductConfiguration(
        peerTrusts: [trust], peerTrustTransactions: [trustTransaction(
            for: trust, transactionID: uuid(401),
            localFingerprint: try fingerprint("e"), proofSeed: 4_010,
            complete: true)]), to: url)
    let store = TLProductStore(configurationURL: url)
    let mount = TLRemoteMountDefinition(
        peerTrustID: trust.id, remoteShareID: uuid(402),
        cachedPeerName: trust.displayName, cachedShareName: "Projects",
        cachedPort: 19_820, cachedAccess: .readWrite,
        catalogObservedAt: base)
    func tcpSelection(at authenticatedAt: Date) -> TLConnectionTransportSelection {
        TLConnectionTransportSelection(
            kind: .authenticatedTCP, host: "wired.local",
            rdmaDevice: nil, authenticatedAt: authenticatedAt)
    }

    let selected = tcpSelection(at: base)
    _ = try store.recordAuthenticatedPeerContact(
        id: trust.id, displayName: trust.displayName,
        routeHint: networkRouteHint(
            "wired.local", .ethernet, base.addingTimeInterval(60)))
    let restamped = try store.peerTrust(id: trust.id)
    check(restamped.routeHints == [networkRouteHint(
              "wired.local", .ethernet, base.addingTimeInterval(60))],
          "a later contact re-stamps the TCP route")
    _ = try TLCredentialBroker.response(
        for: mount, peerTrust: restamped, selection: selected)

    let reselected = tcpSelection(at: base.addingTimeInterval(60))
    _ = try store.recordAuthenticatedPeerContact(
        id: trust.id, displayName: trust.displayName,
        routeHint: networkRouteHint(
            "wired.local", .wifi, base.addingTimeInterval(50)))
    let afterOlder = try store.peerTrust(id: trust.id)
    check(afterOlder.routeHints == restamped.routeHints,
          "an older contact that lands after a later one leaves the TCP route as the later one left it")
    _ = try TLCredentialBroker.response(
        for: mount, peerTrust: afterOlder, selection: reselected)

    let refusals: [(String, (inout TLPeerTrust) -> Void)] = [
        ("a host the trust no longer holds", { trust in
            trust.routeHints[0].host = "other.local"
        }),
        ("a route whose time moved back", { trust in
            trust.routeHints[0].authenticatedAt = base.addingTimeInterval(59)
        }),
    ]
    for (change, edit) in refusals {
        var changed = afterOlder
        edit(&changed)
        do {
            _ = try TLCredentialBroker.response(
                for: mount, peerTrust: changed, selection: reselected)
            fatalError("the broker served a TCP selection over \(change)")
        } catch TLProductError.invalidConfiguration { }
    }
}

// An RDMA data lane's credential names the region it shares with the
// Agent and the ID of the Agent's link in its last 56 bytes: the name at
// 964, zero padded to 996, the length big-endian at 996 and the link ID at
// 1004. A credential with no region carries zeros there, and nothing else
// in a credential changes with its region.
private func checkBrokerCredentialRegion() throws {
    let base = Date(timeIntervalSince1970: 1_700_800_000)
    let cable = TLPeerRouteHint(
        host: "fe80::a%en1", controlPort: 19_819,
        directAddress: "fe80::a%en1", rdmaDevice: "rdma_en1",
        authenticatedAt: base)
    let trust = TLPeerTrust(
        id: uuid(410), fingerprint: try fingerprint(410),
        displayName: "Linked Mac", state: .active,
        createdAt: base, activatedAt: base,
        routeHints: [cable, networkRouteHint("wired.local", .ethernet, base)])
    let mount = TLRemoteMountDefinition(
        peerTrustID: trust.id, remoteShareID: uuid(411),
        cachedPeerName: trust.displayName, cachedShareName: "Projects",
        cachedPort: 19_820, cachedAccess: .readWrite,
        catalogObservedAt: base)
    let lane = TLConnectionTransportSelection(
        kind: .rdma, host: "fe80::a%en1", rdmaDevice: "rdma_en1",
        authenticatedAt: base,
        rdmaRoute: TLProbedRDMARoute(
            clientGID: Data(repeating: 0x01, count: 16),
            serverGID: Data(repeating: 0x11, count: 16)))
    let tcp = TLConnectionTransportSelection(
        kind: .authenticatedTCP, host: "wired.local", rdmaDevice: nil,
        authenticatedAt: base)
    let linkID = [UInt8](repeating: 0x4c, count: 16)

    let plain = try TLCredentialBroker.response(
        for: mount, peerTrust: trust, selection: lane)
    check(plain.count == 1440 && plain[964..<1020].allSatisfy { $0 == 0 },
          "an RDMA credential with no region carries something in the region's bytes")
    let plainTCP = try TLCredentialBroker.response(
        for: mount, peerTrust: trust, selection: tcp)
    check(plainTCP.count == 1440 &&
            plainTCP[964..<1020].allSatisfy { $0 == 0 },
          "a TCP credential carries something in the region's bytes")

    guard let longest = TLLinkRegionName.make(group: nil) else {
        fatalError("the test could not make a region name")
    }
    for name in ["/rfs.test", longest] {
        let region = TLBrokerCredentialRegion(
            name: name, bytes: 0x0000_000A_4000_4000, linkID: linkID)
        let named = try TLCredentialBroker.response(
            for: mount, peerTrust: trust, selection: lane, region: region)
        let nameBytes = Array(name.utf8)
        check(named.count == 1440 &&
                Array(named[964..<(964 + nameBytes.count)]) == nameBytes &&
                named[(964 + nameBytes.count)..<996].allSatisfy { $0 == 0 },
              "a credential does not carry its region's name, zero padded, at 964")
        check(Array(named[996..<1004]) ==
                [0x00, 0x00, 0x00, 0x0A, 0x40, 0x00, 0x40, 0x00],
              "a credential does not carry its region's length big-endian at 996")
        check(Array(named[1004..<1020]) == linkID,
              "a credential does not carry the link's ID at 1004")
        check(named[0..<964] == plain[0..<964],
              "naming a region changed the rest of the credential")
    }

    let valid = TLBrokerCredentialRegion(
        name: "/rfs.test", bytes: 4_096, linkID: linkID)
    let refusals: [(String, TLConnectionTransportSelection,
                    TLBrokerCredentialRegion)] = [
        ("a TCP credential", tcp, valid),
        ("an empty name", lane, TLBrokerCredentialRegion(
            name: "", bytes: 4_096, linkID: linkID)),
        ("a name over 31 bytes", lane, TLBrokerCredentialRegion(
            name: longest + "a", bytes: 4_096, linkID: linkID)),
        ("a name with a NUL", lane, TLBrokerCredentialRegion(
            name: "/rfs\u{0}test", bytes: 4_096, linkID: linkID)),
        ("zero bytes", lane, TLBrokerCredentialRegion(
            name: "/rfs.test", bytes: 0, linkID: linkID)),
        ("a link ID of 15 bytes", lane, TLBrokerCredentialRegion(
            name: "/rfs.test", bytes: 4_096,
            linkID: [UInt8](repeating: 0x4c, count: 15))),
        ("a link ID of 17 bytes", lane, TLBrokerCredentialRegion(
            name: "/rfs.test", bytes: 4_096,
            linkID: [UInt8](repeating: 0x4c, count: 17))),
        ("an all-zero link ID", lane, TLBrokerCredentialRegion(
            name: "/rfs.test", bytes: 4_096,
            linkID: [UInt8](repeating: 0, count: 16))),
    ]
    for (refusal, selection, region) in refusals {
        do {
            _ = try TLCredentialBroker.response(
                for: mount, peerTrust: trust, selection: selection,
                region: region)
            fatalError("the broker named a region with \(refusal)")
        } catch TLProductError.invalidConfiguration { }
    }
}

/// A broker answers a credential request within the time its module waits
/// for it: the work is bounded from the moment the request is accepted, on
/// the raw monotonic clock, and an attach to the Agent's link carries that
/// bound as its deadline.
private func checkCredentialAnswerBudget() {
    // The deadline is a time of the clock the core reads its deadlines on.
    let before = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9
    let accepted = TLCredentialAnswerPolicy.now()
    let after = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9
    check(before <= accepted && accepted <= after,
          "a request's deadline is not a time of the raw monotonic clock")
    let budget = TLCredentialAnswerPolicy.budgetSeconds
    check(TLCredentialAnswerPolicy.deadline(acceptedAt: 100) == 100 + budget,
          "a request's deadline does not count from when it was accepted")
    // The module waits 10 s for its credential and asks once
    // (CoreRust/src/control.rs): the answer is written with time to spare.
    // An attach that has to make the link has time for the lane's own
    // connect, the link hello's connect and its proof, 2 s each.
    check(budget <= 8 &&
            budget >= 3 * Double(TLRouteProbePolicy.connectTimeoutSeconds),
          "a broker's work on a request does not fit the time its module waits")
}

/// A Thunderbolt port that has no RDMA queue pair to give downgrades a
/// connection instead of failing it, and says why under one report code. A
/// refused attach is that refusal only for ENOMEM, which the core answers
/// for nothing else, and any other errno fails as the lane's own connection
/// does. A route whose probe is refused gives way to the next route in the
/// walk, as any route that does not prove does; with no other route, the
/// refusal is what the connection ends on, with the recovery of a folder
/// that could not connect. A multi-link walk keeps the lanes that prove.
private func checkQueuePairsUnavailable() throws {
    guard let refused = TLAgentLinks.failure(code: ENOMEM)
            as? RotorFSQueuePairsUnavailable, refused.step == .attach else {
        fatalError("a link the port has no queue pair for is not told from another failure")
    }
    for code in [Int32(0), EIO, ENOBUFS, ETIMEDOUT, EACCES, ESTALE] {
        guard case TLPinnedTLSError.connection(let detail) =
                TLAgentLinks.failure(code: code) else {
            fatalError("a refused attach did not fail as its lane's connection does: \(code)")
        }
        check(detail == "the RDMA link could not be made: " +
                String(cString: strerror(code == 0 ? EIO : code)),
              "a refused attach lost its errno: \(code)")
    }

    let message = RotorFSQueuePairsUnavailable.message
    let entry = RotorFSReportCode.matching(refused.localizedDescription)
    check(entry?.code == "RFS-434" && entry?.message == message &&
            entry?.recovery == RotorFSQueuePairsUnavailable.recovery,
          "the refusal is not the catalog's sentence")
    check(RotorFSReportCode.recoveryVariants.contains(
            RotorFSQueuePairsUnavailable.connectRecovery),
          "the recovery of a folder that could not connect is not an authored one")
    check(RotorFSReportCode.matching(
            message + " " + RotorFSQueuePairsUnavailable.recovery)?.code == "RFS-434" &&
            entry?.recoveryIn(
                message + " " + RotorFSQueuePairsUnavailable.connectRecovery) ==
                RotorFSQueuePairsUnavailable.connectRecovery,
          "a row's sentence with its recovery lost its code or its recovery")
    let command = RotorFSCommandErrorMapping.commandError(
        refused, step: "connection_connect")
    check(command.code == "rdma_queue_pairs_unavailable" &&
            command.message == message &&
            command.recovery == RotorFSQueuePairsUnavailable.connectRecovery,
          "the refusal's command error is not the catalog's")
    check(RotorFSQueuePairsUnavailable.matches(message) &&
            RotorFSQueuePairsUnavailable.matches(" " + message + "\n") &&
            !RotorFSQueuePairsUnavailable.matches(nil) &&
            !RotorFSQueuePairsUnavailable.matches(message + " More."),
          "a status detail is not matched by the sentence alone")

    let base = Date(timeIntervalSince1970: 1_700_950_000)
    var trust = TLPeerTrust(
        id: uuid(430), fingerprint: try fingerprint(430),
        displayName: "Busy Port Mac", state: .active,
        createdAt: base, activatedAt: base, routeHints: [
            TLPeerRouteHint(
                host: "fe80::1%en5", controlPort: 19819,
                directAddress: "fe80::1%en5", rdmaDevice: "rdma_en5",
                authenticatedAt: base),
            TLPeerRouteHint(
                host: "busy-port.local", controlPort: 19819,
                directAddress: nil, rdmaDevice: nil,
                authenticatedAt: base, linkClass: .ethernet),
        ])
    let probed = RotorFSTestJournal()
    let downgraded = try TLConnectionTransportSelector.select(
        peerTrust: trust, activeRDMADevices: ["rdma_en5"], livePorts: ["en5"]
    ) { candidate, _ in
        probed.record(candidate.kind.rawValue)
        if candidate.kind == .rdma {
            throw RotorFSQueuePairsUnavailable(step: .probe)
        }
        return TLConnectionTransportProbeResult(
            access: .readWrite, provedLinkClass: .ethernet)
    }
    check(downgraded.selection.kind == .authenticatedTCP &&
            downgraded.selection.host == "busy-port.local" &&
            downgraded.selection.rdmaRoute == nil &&
            downgraded.access == .readWrite &&
            probed.recorded == ["rdma", "authenticated_tcp"],
          "a port with no queue pair did not downgrade the connection to the next route")

    trust.routeHints.removeLast()
    do {
        _ = try TLConnectionTransportSelector.select(
            peerTrust: trust, activeRDMADevices: ["rdma_en5"], livePorts: ["en5"]
        ) { _, _ in throw RotorFSQueuePairsUnavailable(step: .probe) }
        fatalError("a connection with no route that proves was selected")
    } catch let error as RotorFSQueuePairsUnavailable {
        check(error.step == .probe,
              "the refusal a connection ends on is not its probe's")
    }

    trust.routeHints = (5...6).map { port in
        TLPeerRouteHint(
            host: "fe80::1%en\(port)", controlPort: 19819,
            directAddress: "fe80::1%en\(port)", rdmaDevice: "rdma_en\(port)",
            authenticatedAt: base)
    }
    let lanes = try TLConnectionTransportSelector.selectReadLanes(
        peerTrust: trust, activeRDMADevices: ["rdma_en5", "rdma_en6"],
        livePorts: ["en5", "en6"]
    ) { candidate, _ in
        guard candidate.rdmaDevice == "rdma_en6" else {
            throw RotorFSQueuePairsUnavailable(step: .probe)
        }
        return TLConnectionTransportProbeResult(
            access: .readOnly,
            rdmaRoute: TLProbedRDMARoute(
                clientGID: Data(repeating: 6, count: 16),
                serverGID: Data(repeating: 16, count: 16)))
    }
    check(lanes.selections.map(\.rdmaDevice) == ["rdma_en6"] &&
            lanes.failedRoutes.count == 1 &&
            lanes.failedRoutes[0].error is RotorFSQueuePairsUnavailable,
          "a port with no queue pair took the lane on the other port with it")
}

// A link the Agent has up to the peer proved its route when it was made, so
// a probe of an RDMA route over that device runs no proof of its own: it
// keeps only its pinned access query. With no link up the probe runs the
// helper's proof.
private func checkProvedLinkRouteProbe() throws {
    check(TLAuthenticatedShareGrantProbe.provedLinkRoute(
            peerFingerprint: String(repeating: "a", count: 64),
            device: "rdma_en9") == nil,
          "a process with no link up found a proved link route")
    let identity = try TLSLoopbackIdentity()
    // A port bound on loopback with no listener: the access query's
    // connection is refused.
    let reserved = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    check(reserved >= 0, "the test could not make a socket")
    defer { Darwin.close(reserved) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = 0
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(reserved, $0, length) == 0 &&
                Darwin.getsockname(reserved, $0, &length) == 0
        }
    }
    check(bound, "the test could not reserve a loopback port")
    let port = UInt16(bigEndian: address.sin_port)

    let base = Date(timeIntervalSince1970: 1_700_900_000)
    let trust = TLPeerTrust(
        id: uuid(420), fingerprint: try fingerprint(420),
        displayName: "Linked Mac", state: .active,
        createdAt: base, activatedAt: base, routeHints: [])
    let mount = TLRemoteMountDefinition(
        peerTrustID: trust.id, remoteShareID: uuid(421),
        cachedPeerName: trust.displayName, cachedShareName: "Projects",
        cachedPort: port, cachedAccess: .readWrite,
        catalogObservedAt: base)
    let selection = TLConnectionTransportSelection(
        kind: .rdma, host: "127.0.0.1", rdmaDevice: "rdma_en9",
        authenticatedAt: base)
    let runs = RotorFSTestJournal()
    let refusal = "This test runs no route proof."
    let runner = TLShareRouteProbeRunner { command, _ in
        runs.record("\(command.rdmaDevice) \(command.port)")
        throw TLProductError.system(refusal)
    }
    let asked = RotorFSTestJournal()
    let route = TLProbedRDMARoute(
        clientGID: Data(repeating: 0x21, count: 16),
        serverGID: Data(repeating: 0x31, count: 16))
    do {
        _ = try TLAuthenticatedShareGrantProbe.probe(
            for: mount, peerTrust: trust, identity: identity.identity,
            selection: selection, routeProbe: runner,
            provedLinkRoute: { fingerprint, device in
                asked.record(fingerprint + " " + device)
                return route
            },
            cancellation: TLTransportProbeCancellation(
                sessionStopRequested: { false }))
        fatalError("a probe over a proved link answered with no server")
    } catch TLProductError.system(let message) where message == refusal {
        fatalError("a probe over a proved link ran the helper's proof")
    } catch { }
    check(asked.recorded == [trust.fingerprint.rawValue + " rdma_en9"],
          "the probe did not ask for the link to the peer over its own device")
    check(runs.recorded.isEmpty,
          "a probe over a proved link ran the helper's proof")

    do {
        _ = try TLAuthenticatedShareGrantProbe.probe(
            for: mount, peerTrust: trust, identity: identity.identity,
            selection: selection, routeProbe: runner,
            provedLinkRoute: { _, _ in nil },
            cancellation: TLTransportProbeCancellation(
                sessionStopRequested: { false }))
        fatalError("a probe answered although its proof failed")
    } catch TLProductError.system(let message) where message == refusal { }
    check(runs.recorded == ["rdma_en9 \(port)"],
          "a probe with no link up did not run the helper's proof once")
}

/// A Rust engine's stop flag reads zero until it is requested.
private func checkEngineStopFlag() {
    let flag = TLEngineStopFlag()
    check(UnsafePointer<Int32>(flag.pointer).pointee == 0,
          "a stop flag was set before anything requested it")
    flag.request()
    check(UnsafePointer<Int32>(flag.pointer).pointee != 0,
          "a requested stop flag reads clear")
    flag.request()
    check(UnsafePointer<Int32>(flag.pointer).pointee != 0,
          "a stop flag requested twice reads clear")
}

private func checkBoundedDirectCandidates() throws {
    let base = Date(timeIntervalSince1970: 1_700_300_000)
    var trust = try networkRoutedTrust([("wired.local", .ethernet)], seed: 350)
    trust.routeHints += (1...7).map { index in
        TLPeerRouteHint(
            host: "fe80::\(index)%en7", controlPort: 19_819,
            directAddress: "fe80::\(index)%en7", rdmaDevice: "rdma_en7",
            authenticatedAt: base.addingTimeInterval(Double(index)))
    }
    let fresh = (1...64).map { index in
        TLConnectionTransportSelection(
            kind: .rdma, host: "fe80::\(String(index + 16, radix: 16))%en\(8 + index % 2)",
            rdmaDevice: "rdma_en\(8 + index % 2)",
            authenticatedAt: base.addingTimeInterval(100))
    }
    let journal = RotorFSTestJournal()
    let result = try TLConnectionTransportSelector.select(
        peerTrust: trust, activeRDMADevices: ["rdma_en7", "rdma_en8", "rdma_en9"],
        livePorts: ["en7", "en8", "en9"],
        additionalDirectCandidates: fresh + fresh.reversed()
    ) { candidate, _ in
        journal.record(candidate.endpointKey)
        if candidate.kind == .rdma { throw TLProductError.system("probe refused") }
        return TLConnectionTransportProbeResult(access: .readOnly)
    }
    let attempts = journal.recorded.filter { $0.hasPrefix("rdma|") }
    check(attempts.count == TLConnectionTransportSelector.maximumDirectCandidates &&
          Set(attempts).count == attempts.count &&
          ["rdma_en7", "rdma_en8", "rdma_en9"].allSatisfy { device in
              attempts.contains { $0.hasSuffix("|" + device) }
          } && result.selection.host == "wired.local",
          "discovery flooding is bounded after deduplication and cannot starve a distinct device or saved TCP fallback")

    let alternate = try TLConnectionTransportSelector.select(
        peerTrust: trust, activeRDMADevices: ["rdma_en8"],
        livePorts: ["en8"],
        additionalDirectCandidates: [fresh[1], fresh[3]]
    ) { candidate, _ in
        if candidate.host == fresh[1].host { throw TLProductError.system("first endpoint failed") }
        check(candidate.host == fresh[3].host, "another endpoint on the same port must still be tried")
        return TLConnectionTransportProbeResult(access: .readOnly, rdmaRoute: TLProbedRDMARoute(
            clientGID: Data(repeating: 0x11, count: 16),
            serverGID: Data(repeating: 0x22, count: 16)))
    }
    check(alternate.selection.host == fresh[3].host,
          "the candidate bound preserves a working alternate remote endpoint")

    let aliases = RotorFSTestJournal()
    _ = try TLConnectionTransportSelector.select(
        peerTrust: trust, activeRDMADevices: ["rdma_en7"],
        livePorts: ["en7"],
        additionalDirectCandidates: [TLConnectionTransportSelection(
            kind: .rdma, host: "FE80:0:0:0:0:0:0:7%en7", rdmaDevice: "rdma_en7",
            authenticatedAt: base.addingTimeInterval(200))]
    ) { candidate, _ in
        aliases.record(candidate.host)
        if candidate.host == "fe80::7%en7" {
            check(candidate.authenticatedAt == base.addingTimeInterval(7),
                  "rediscovered equivalent address must retain the saved proof timestamp")
        }
        if candidate.kind == .rdma { throw TLProductError.system("probe refused") }
        return TLConnectionTransportProbeResult(access: .readOnly)
    }
    check(aliases.recorded.count == 8 && !aliases.recorded.contains("FE80:0:0:0:0:0:0:7%en7"),
          "equivalent IPv6 spellings do not spend another probe or replace saved endpoint identity")
}

// A cable that moves to another port leaves a saved route behind, and the
// port that route names is no longer live. Such a candidate is skipped
// rather than probed, so the first probe after a move reaches the port the
// cable is in; a candidate discovery found on a dead port is dropped the
// same way, and an unscoped route, which names no port, keeps its own
// rules.
private func checkLivePortCandidates() throws {
    let base = Date(timeIntervalSince1970: 1_700_400_000)
    var trust = try networkRoutedTrust([("wired.local", .ethernet)], seed: 360)
    trust.routeHints += [7, 8, 9].map { port in
        TLPeerRouteHint(
            host: "fe80::\(port)%en\(port)", controlPort: 19_819,
            directAddress: "fe80::\(port)%en\(port)",
            rdmaDevice: "rdma_en\(port)",
            authenticatedAt: base.addingTimeInterval(Double(port)))
    }
    let devices: Set<String> = ["rdma_en7", "rdma_en8", "rdma_en9"]
    let proof = TLProbedRDMARoute(
        clientGID: Data(repeating: 0x31, count: 16),
        serverGID: Data(repeating: 0x32, count: 16))

    check(
        TLConnectionTransportSelector.orderedCandidates(
            peerTrust: trust, activeRDMADevices: devices,
            livePorts: ["en8"]).map(\.host) ==
            ["fe80::8%en8", "wired.local"],
        "the saved order itself holds only the routes on a port that is live")

    let movedProbes = RotorFSTestJournal()
    let afterMove = try TLConnectionTransportSelector.select(
        peerTrust: trust, activeRDMADevices: devices, livePorts: ["en8"]
    ) { candidate, _ in
        movedProbes.record(candidate.endpointKey)
        return TLConnectionTransportProbeResult(
            access: .readOnly, rdmaRoute: proof)
    }
    check(
        afterMove.selection.endpointKey == "rdma|fe80::8%en8|rdma_en8" &&
            movedProbes.recorded == ["rdma|fe80::8%en8|rdma_en8"],
        "the first route probed after a cable moves is the port it moved to, and the saved routes on the ports it left are never dialled")

    let everyPortProbes = RotorFSTestJournal()
    let everyPort = try TLConnectionTransportSelector.select(
        peerTrust: trust, activeRDMADevices: devices,
        livePorts: ["en7", "en8", "en9"]
    ) { candidate, _ in
        everyPortProbes.record(candidate.endpointKey)
        if candidate.kind == .rdma {
            throw TLProductError.system("probe refused")
        }
        return TLConnectionTransportProbeResult(access: .readOnly)
    }
    check(
        everyPortProbes.recorded == [
            "rdma|fe80::9%en9|rdma_en9",
            "rdma|fe80::8%en8|rdma_en8",
            "rdma|fe80::7%en7|rdma_en7",
            "authenticated_tcp|wired.local|",
        ] && everyPort.selection.host == "wired.local",
        "every port live keeps the order the walk always had, newest saved route first and the network route behind all of them")

    let discovered = [
        TLConnectionTransportSelection(
            kind: .rdma, host: "fe80::a%en7", rdmaDevice: "rdma_en7",
            authenticatedAt: base.addingTimeInterval(100)),
        TLConnectionTransportSelection(
            kind: .rdma, host: "fe80::b%en8", rdmaDevice: "rdma_en8",
            authenticatedAt: base.addingTimeInterval(100)),
    ]
    let discoveredProbes = RotorFSTestJournal()
    let fresh = try TLConnectionTransportSelector.select(
        peerTrust: trust, activeRDMADevices: devices, livePorts: ["en8"],
        additionalDirectCandidates: discovered
    ) { candidate, _ in
        discoveredProbes.record(candidate.endpointKey)
        return TLConnectionTransportProbeResult(
            access: .readOnly, rdmaRoute: proof)
    }
    check(
        fresh.selection.host == "fe80::b%en8" &&
            discoveredProbes.recorded == ["rdma|fe80::b%en8|rdma_en8"],
        "a candidate discovery found on a port that is no longer live is dropped with the saved route on that port")

    let lanes = try TLConnectionTransportSelector.selectReadLanes(
        peerTrust: trust, activeRDMADevices: devices, livePorts: ["en8", "en9"]
    ) { candidate, _ in
        let index = UInt8(candidate.rdmaDevice!.last!.wholeNumberValue!)
        return TLConnectionTransportProbeResult(
            access: .readOnly,
            rdmaRoute: TLProbedRDMARoute(
                clientGID: Data(repeating: index, count: 16),
                serverGID: Data(repeating: index + 10, count: 16)))
    }
    check(
        lanes.selections.map(\.host) == ["fe80::9%en9", "fe80::8%en8"],
        "read lanes are built from the ports that hold a cable, and the saved lane on the port one left is not one of them")

    // A reading that did not happen is not a Mac holding no cable. The
    // ports cannot be read while the RDMA enumeration times out or an
    // interface appears between the two halves of the inventory, and a
    // session runs on the transport it selects for its whole life: a
    // failed reading must not quietly turn a cable session into a TCP one.
    let unreadableProbes = RotorFSTestJournal()
    let unreadable = try TLConnectionTransportSelector.select(
        peerTrust: trust, activeRDMADevices: devices, livePorts: nil
    ) { candidate, _ in
        unreadableProbes.record(candidate.endpointKey)
        return TLConnectionTransportProbeResult(
            access: .readOnly, rdmaRoute: proof)
    }
    check(
        unreadable.selection.endpointKey == "rdma|fe80::9%en9|rdma_en9" &&
            unreadableProbes.recorded == ["rdma|fe80::9%en9|rdma_en9"],
        "a board that could not be read dropped the saved cable routes and downgraded the session to the network")

    var cableOnly = trust
    cableOnly.routeHints = cableOnly.routeHints.filter {
        $0.rdmaDevice != nil
    }
    check(
        TLConnectionTransportSelector.orderedCandidates(
            peerTrust: cableOnly, activeRDMADevices: devices,
            livePorts: nil).map(\.host) ==
            ["fe80::9%en9", "fe80::8%en8", "fe80::7%en7"],
        "a board that could not be read left a cable-only trust with no route to connect over at all")
}

// The authenticated TCP routes of one Connect run against each other.
// Every gate here is a semaphore or a counter, never a sleep the timing
// has to be lucky about: what one racer waits for is another racer
// having reached a named point.
private func checkRacedTransportSelection() throws {
    // The tie window outlasts any wait here wherever the proof is that
    // one racer ran while another was still in flight rather than that
    // the window expired.
    let patientPolicy = TLConnectionTransportRacePolicy(
        staggerSeconds: 0.05, tieWindowSeconds: 600)
    let policy = TLConnectionTransportRacePolicy(
        staggerSeconds: 0.05, tieWindowSeconds: 0.3)

    // A route still connecting does not hold the next one back: the
    // better-ordered candidate finishes only once the next one has
    // entered its own probe, which it could not do if the stagger waited
    // for an answer.
    let staggerEntries = RotorFSTestCounter()
    let staggerExits = RotorFSTestCounter()
    let nextEntered = DispatchSemaphore(value: 0)
    let staggered = try TLConnectionTransportSelector.select(
        peerTrust: try networkRoutedTrust(
            [("first.local", .ethernet), ("second.local", .wifi)], seed: 321),
        activeRDMADevices: [], livePorts: [], policy: patientPolicy
    ) { candidate, _ in
        staggerEntries.increment()
        defer { staggerExits.increment() }
        guard candidate.host == "first.local" else {
            nextEntered.signal()
            return TLConnectionTransportProbeResult(access: .readWrite)
        }
        guard nextEntered.wait(
            timeout: .now() + .seconds(testHangGuardSeconds)) == .success else {
            throw TLProductError.system("the next route never started")
        }
        return TLConnectionTransportProbeResult(access: .readWrite)
    }
    check(
        staggered.selection.host == "first.local" &&
            staggerEntries.value == 2 &&
            staggerExits.value == staggerEntries.value,
        "a route still connecting does not hold the next one back")

    // The route order, not the footrace, decides between two routes that
    // answer inside one stagger: the worse-ordered one answers first and
    // still loses.
    let tieJournal = RotorFSTestJournal()
    let worseAnswered = DispatchSemaphore(value: 0)
    let tied = try TLConnectionTransportSelector.select(
        peerTrust: try networkRoutedTrust(
            [("first.local", .ethernet), ("second.local", .wifi)], seed: 322),
        activeRDMADevices: [], livePorts: [], policy: patientPolicy
    ) { candidate, _ in
        guard candidate.host == "first.local" else {
            tieJournal.record("second.local")
            worseAnswered.signal()
            return TLConnectionTransportProbeResult(access: .readWrite)
        }
        guard worseAnswered.wait(
            timeout: .now() + .seconds(testHangGuardSeconds)) == .success else {
            throw TLProductError.system("the worse route never answered")
        }
        tieJournal.record("first.local")
        return TLConnectionTransportProbeResult(access: .readWrite)
    }
    check(
        tied.selection.host == "first.local" &&
            tieJournal.recorded == ["second.local", "first.local"],
        "the route order decides when two routes answer inside the stagger")

    // A dead address costs the stagger and the tie window, not an access
    // query that will never answer. Nothing the selection started
    // outlives it: the loser observed its own end before the winner was
    // returned.
    let deadEntries = RotorFSTestCounter()
    let deadExits = RotorFSTestCounter()
    let deadObservedCancel = RotorFSTestCounter()
    let alive = try TLConnectionTransportSelector.select(
        peerTrust: try networkRoutedTrust(
            [("dead.local", .ethernet), ("live.local", .wifi)], seed: 323),
        activeRDMADevices: [], livePorts: [], policy: policy
    ) { candidate, cancellation in
        deadEntries.increment()
        defer { deadExits.increment() }
        guard candidate.host == "dead.local" else {
            return TLConnectionTransportProbeResult(access: .readWrite)
        }
        while !cancellation.isCancelled { Thread.sleep(forTimeInterval: 0.01) }
        deadObservedCancel.increment()
        throw TLPinnedTLSError.connection("the route never answered")
    }
    check(
        alive.selection.host == "live.local" &&
            deadObservedCancel.value == 1 &&
            deadEntries.value == 2 &&
            deadExits.value == deadEntries.value,
        "a dead address costs the stagger, not the access query, and every route probe the selection started has ended before it returns")

    // A local-network denial ends the race rather than becoming one
    // route's failure: every candidate is a local-network destination, so
    // walking the rest only delays the report.
    let denialEntries = RotorFSTestCounter()
    let denialExits = RotorFSTestCounter()
    let denialObservedCancel = RotorFSTestCounter()
    let waitingEntered = DispatchSemaphore(value: 0)
    do {
        _ = try TLConnectionTransportSelector.select(
            peerTrust: try networkRoutedTrust(
                [("denied.local", .ethernet), ("waiting.local", .wifi)],
                seed: 324),
            activeRDMADevices: [], livePorts: [], policy: policy
        ) { candidate, cancellation in
            denialEntries.increment()
            defer { denialExits.increment() }
            guard candidate.host == "denied.local" else {
                waitingEntered.signal()
                while !cancellation.isCancelled {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                denialObservedCancel.increment()
                throw TLPinnedTLSError.connection("the route was ended")
            }
            guard waitingEntered.wait(
                timeout: .now() + .seconds(testHangGuardSeconds)) == .success else {
                throw TLProductError.system("the next route never started")
            }
            throw TLPinnedTLSError.localNetworkDenied
        }
        fatalError("a local-network denial did not end the route race")
    } catch TLPinnedTLSError.localNetworkDenied { }
    check(
        denialObservedCancel.value == 1 &&
            denialEntries.value == 2 &&
            denialExits.value == denialEntries.value,
        "a local-network denial ends the race rather than becoming one route's failure")

    // The session's stop wins over anything the race decided, and every
    // racer it raised the cancellation on has ended.
    let stopRequested = RotorFSTestCounter()
    let stopEntries = RotorFSTestCounter()
    let stopExits = RotorFSTestCounter()
    do {
        _ = try TLConnectionTransportSelector.select(
            peerTrust: try networkRoutedTrust(
                [("stopping.local", .ethernet), ("other.local", .wifi)],
                seed: 325),
            activeRDMADevices: [], livePorts: [], policy: policy,
            sessionStopRequested: { stopRequested.value > 0 }
        ) { _, cancellation in
            stopEntries.increment()
            defer { stopExits.increment() }
            stopRequested.increment()
            while !cancellation.isCancelled {
                Thread.sleep(forTimeInterval: 0.01)
            }
            throw TLPinnedTLSError.connection("the route was ended")
        }
        fatalError("a stopped session still chose a route")
    } catch TLProductError.system(let detail) {
        check(
            detail == "The connection was stopped while choosing its route.",
            "the session's stop ends the route race with the session's own report")
    }
    check(
        stopEntries.value >= 1 && stopExits.value == stopEntries.value,
        "a stopped selection ends every route probe it started")

    // The walk reports the route it would have preferred rather than
    // whichever one happened to answer last.
    do {
        _ = try TLConnectionTransportSelector.select(
            peerTrust: try networkRoutedTrust([
                ("best.local", .ethernet), ("middle.local", .wifi),
                ("worst.local", .unknown),
            ], seed: 326),
            activeRDMADevices: [], livePorts: [], policy: policy
        ) { candidate, _ in
            throw TLProductError.system("route \(candidate.host) failed")
        }
        fatalError("a walk in which every route failed still chose one")
    } catch TLProductError.system(let detail) {
        check(detail == "route best.local failed",
              "the route walk reports the route it would have preferred")
    }

    // The direct routes come before every network route in the order, so
    // a cable fault still speaks first.
    var cabled = try networkRoutedTrust(
        [("network.local", .ethernet)], seed: 327)
    cabled.routeHints.append(TLPeerRouteHint(
        host: "cable.local", controlPort: 19_819,
        directAddress: "10.0.99.1", rdmaDevice: "rdma_en3",
        authenticatedAt: Date(timeIntervalSince1970: 50_000),
        linkClass: .thunderbolt))
    do {
        _ = try TLConnectionTransportSelector.select(
            peerTrust: cabled, activeRDMADevices: ["rdma_en3"],
            livePorts: ["en3"], policy: policy
        ) { candidate, _ in
            throw TLProductError.system(
                "route \(candidate.endpointKey) failed")
        }
        fatalError("a walk in which every route failed still chose one")
    } catch TLProductError.system(let detail) {
        check(detail == "route rdma|10.0.99.1|rdma_en3 failed",
              "a cable fault is the fault the route walk reports")
    }

    // What the probe measured outranks what the hint expected, and a
    // route whose link nothing named carries no class to the App.
    let classed = try networkRoutedTrust(
        [("proved.local", .wifi)], seed: 328)
    let proved = try TLConnectionTransportSelector.select(
        peerTrust: classed, activeRDMADevices: [], livePorts: [],
        policy: policy
    ) { _, _ in
        TLConnectionTransportProbeResult(
            access: .readWrite, provedLinkClass: .ethernet)
    }
    check(
        proved.selection.linkClass == .ethernet &&
            proved.selection.routeClass == "ethernet",
        "the link a route probe proved names the route it won, in place of the link its hint expected")
    // A connection that cannot name its own link answers with no class at
    // all, and a network route keeps none: the keepalive the session runs
    // under and the link the App names both come from this, and neither
    // may rest on what a hint expected. A direct route is the cable
    // because of what it is, so it keeps its own class.
    let unnamed = try TLConnectionTransportSelector.select(
        peerTrust: classed, activeRDMADevices: [], livePorts: [],
        policy: policy
    ) { _, _ in
        TLConnectionTransportProbeResult(access: .readWrite)
    }
    let unclassed = try TLConnectionTransportSelector.select(
        peerTrust: try networkRoutedTrust(
            [("unnamed.local", .unknown)], seed: 329),
        activeRDMADevices: [], livePorts: [], policy: policy
    ) { _, _ in
        TLConnectionTransportProbeResult(access: .readWrite)
    }
    let unnamedCable = try TLConnectionTransportSelector.select(
        peerTrust: cabled, activeRDMADevices: ["rdma_en3"],
        livePorts: ["en3"], policy: policy
    ) { _, _ in
        TLConnectionTransportProbeResult(
            access: .readWrite,
            rdmaRoute: TLProbedRDMARoute(
                clientGID: Data(repeating: 0x21, count: 16),
                serverGID: Data(repeating: 0x43, count: 16)))
    }
    check(
        unnamed.selection.linkClass == .unknown &&
            unnamed.selection.routeClass == nil &&
            unclassed.selection.linkClass == .unknown &&
            unclassed.selection.routeClass == nil &&
            unnamedCable.selection.linkClass == .thunderbolt,
        "a network link the probe could not name leaves the route with no class at all, and only a direct route keeps the one it was chosen for")
}

/// The watch above is a decision table, and the connection is what wires
/// it: there is no link to unplug in a test process, so the wiring is read
/// from the source, with its whitespace removed so a reformat keeps it. The
/// handler is installed before the connection starts, so no report is
/// missed; it is armed in the ready state, so a handshake that never
/// completes is bounded by its own wait rather than called a loss; the loss
/// ends the connection, which fails the read blocked on it; and a report
/// that arrives after the cancel starts no wait at all.
private func checkPinnedTLSViabilityWiring() throws {
    let source = try String(
        contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Product/TLPinnedTLS.swift"),
        encoding: .utf8
    ).filter { !$0.isWhitespace }
    func between(_ start: String, _ end: String) -> String {
        guard let first = source.range(of: start),
              let last = source.range(
                of: end, range: first.upperBound..<source.endIndex)
        else { return "" }
        return String(source[first.upperBound..<last.lowerBound])
    }
    let installedBeforeStart: Bool
    if let installed = source.range(
        of: "connection.viabilityUpdateHandler={"),
       let started = source.range(of: "connection.start(queue:queue)") {
        installedBeforeStart = installed.upperBound < started.lowerBound
    } else {
        installedBeforeStart = false
    }
    check(
        installedBeforeStart,
        "the viability handler is installed after the connection starts, or not at all")
    check(
        between("case.ready:", "case.waiting:")
            .contains("self?.viabilityWatchIsArmed=true"),
        "the viability watch is armed somewhere other than the ready state")
    check(
        between("case.lost:", "}").contains("cancel()"),
        "a path that did not come back inside the bound no longer ends the connection")
    check(
        source.contains("guardviabilityWatchIsArmed,!isStoppedelse{return}"),
        "a viability report reaching a cancelled connection still starts a wait")
}

// MARK: - Mutual TLS over loopback

/// A failed step of a loopback TLS pair.
struct TLSLoopbackFailure: Error, CustomStringConvertible {
    let description: String
}

/// A process-local identity: a P-256 key that is never stored, and a
/// self-signed certificate for it. Immutable once made.
struct TLSLoopbackIdentity: @unchecked Sendable {
    let identity: SecIdentity
    let fingerprint: TLSPKIFingerprint

    init() throws {
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey([
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
        ] as CFDictionary, &error) else {
            throw TLSLoopbackFailure(description: "could not create a test key")
        }
        let der = try TLX509Certificate.makeSelfSigned(privateKey: key)
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let identity = SecIdentityCreate(nil, certificate, key) else {
            throw TLSLoopbackFailure(description: "could not create a test identity")
        }
        self.identity = identity
        fingerprint = try TLSPKIFingerprint.certificateFingerprint(certificate)
    }
}

/// A throwing call run on a thread of its own, and how it ended.
final class TLSLoopbackCall: @unchecked Sendable {
    enum Outcome {
        case running
        case returned
        case threw(Error)
    }

    private let lock = NSLock()
    private var outcome = Outcome.running
    private let ended = DispatchSemaphore(value: 0)

    init(_ body: @escaping @Sendable () throws -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let result: Outcome
            do {
                try body()
                result = .returned
            } catch {
                result = .threw(error)
            }
            lock.withLock { outcome = result }
            ended.signal()
        }
    }

    /// How the call stands, without waiting.
    var current: Outcome { lock.withLock { outcome } }

    var isRunning: Bool {
        guard case .running = current else { return false }
        return true
    }

    /// How the call ended, waiting for it at most `seconds`: a failure
    /// bound, past which it is still running.
    func outcome(within seconds: Int) -> Outcome {
        if ended.wait(timeout: .now() + .seconds(seconds)) == .success {
            ended.signal()
        }
        return current
    }
}

/// What the handshake of a loopback pair reports across the TCP hop.
private final class TLSLoopbackEvents: @unchecked Sendable {
    enum Event: UInt8 {
        case clientReady = 1, clientFailed, serverReady, serverFailed
    }

    private let lock = NSLock()
    private var pipe: (read: Int32, write: Int32)?
    private var accepted: NWConnection?
    private var dialed: TLPinnedTLSConnection?

    init() throws {
        var descriptors: [Int32] = [-1, -1]
        guard Darwin.pipe(&descriptors) == 0 else {
            throw TLSLoopbackFailure(description: "pipe failed: \(errno)")
        }
        pipe = (descriptors[0], descriptors[1])
    }

    /// The end the hop polls for events; valid until `close`.
    var readDescriptor: Int32 { lock.withLock { pipe?.read ?? -1 } }

    /// Reports `event`. One that comes after `close` is dropped: the
    /// handlers outlive the handshake.
    func signal(_ event: Event) {
        lock.withLock {
            guard let pipe else { return }
            var byte = event.rawValue
            _ = Darwin.write(pipe.write, &byte, 1)
        }
    }

    /// Takes the listener's first connection; there is no second.
    func adopt(_ connection: NWConnection) -> Bool {
        lock.withLock {
            guard accepted == nil else { return false }
            accepted = connection
            return true
        }
    }

    var server: NWConnection? { lock.withLock { accepted } }

    var client: TLPinnedTLSConnection? {
        get { lock.withLock { dialed } }
        set { lock.withLock { dialed = newValue } }
    }

    func close() {
        lock.withLock {
            guard let pipe else { return }
            Darwin.close(pipe.read)
            Darwin.close(pipe.write)
            self.pipe = nil
        }
    }
}

/// A mutual TLS 1.3 connection over loopback between the pinned client and
/// a Network framework listener's accepted connection, with this process's
/// own sockets for the TCP hop between them. The handshake is copied across
/// the hop until both ends are ready, and nothing after it, so a test reads
/// what one end sent from the socket that end's TCP is connected to and
/// resets that socket itself. No Keychain item is read or written.
final class TLSLoopbackPair: @unchecked Sendable {
    /// Every wait here is bounded by this, as a failure bound only.
    static let boundSeconds = testHangGuardSeconds

    let client: TLPinnedTLSConnection
    /// The listener's connection to the client, ready.
    let server: NWConnection
    /// The socket the client's TCP is connected to.
    let clientPeer: Int32
    /// The socket the server's TCP is connected to.
    let serverPeer: Int32
    private let listener: NWListener
    private let lock = NSLock()
    private var openPeers: Set<Int32>

    private init(
        client: TLPinnedTLSConnection, server: NWConnection,
        clientPeer: Int32, serverPeer: Int32, listener: NWListener
    ) {
        self.client = client
        self.server = server
        self.clientPeer = clientPeer
        self.serverPeer = serverPeer
        self.listener = listener
        openPeers = [clientPeer, serverPeer]
    }

    static func open() throws -> TLSLoopbackPair {
        let serverIdentity = try TLSLoopbackIdentity()
        let clientIdentity = try TLSLoopbackIdentity()
        let events = try TLSLoopbackEvents()
        defer { events.close() }
        let queue = DispatchQueue(label: "com.dev7a.RotorFS.tests.tls-loopback")
        let listener = try makeListener(
            serverIdentity, queue: queue, events: events)
        var peers = [Int32]()
        var opened = false
        defer {
            if !opened {
                listener.cancel()
                events.client?.cancel()
                events.server?.cancel()
                peers.forEach { _ = Darwin.close($0) }
            }
        }
        guard let listenerPort = listener.port?.rawValue else {
            throw TLSLoopbackFailure(description: "the listener has no port")
        }

        let front = try listeningSocket()
        defer { Darwin.close(front.descriptor) }
        // The client's handshake waits for the hop, so it dials on a
        // thread of its own.
        let dial = TLSLoopbackCall {
            do {
                events.client = try TLPinnedTLSConnection(
                    host: "127.0.0.1", port: front.port,
                    identity: clientIdentity.identity,
                    expectedPeer: serverIdentity.fingerprint,
                    timeoutSeconds: boundSeconds, keepalive: .network)
                events.signal(.clientReady)
            } catch {
                events.signal(.clientFailed)
                throw error
            }
        }
        var polled = pollfd(fd: front.descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&polled, 1, Int32(boundSeconds * 1000)) == 1 else {
            throw TLSLoopbackFailure(description: "the client did not reach the hop")
        }
        let clientPeer = accept(front.descriptor, nil, nil)
        guard clientPeer >= 0 else {
            throw TLSLoopbackFailure(description: "accept failed: \(errno)")
        }
        peers.append(clientPeer)
        let serverPeer = socket(AF_INET, SOCK_STREAM, 0)
        guard serverPeer >= 0 else {
            throw TLSLoopbackFailure(description: "socket failed: \(errno)")
        }
        peers.append(serverPeer)
        for descriptor in peers {
            var one: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one,
                       socklen_t(MemoryLayout<Int32>.size))
        }
        var address = loopbackAddress(port: listenerPort)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(serverPeer, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            throw TLSLoopbackFailure(description: "connect to the listener failed: \(errno)")
        }

        try copyHandshake(
            between: clientPeer, and: serverPeer, events: events)
        guard case .returned = dial.outcome(within: boundSeconds),
              let client = events.client, let server = events.server else {
            throw TLSLoopbackFailure(description: "the client did not connect: \(dial.current)")
        }
        opened = true
        return TLSLoopbackPair(
            client: client, server: server, clientPeer: clientPeer,
            serverPeer: serverPeer, listener: listener)
    }

    /// Reads and drops `count` bytes of what arrives on `descriptor`, one
    /// of this pair's peer sockets.
    func read(from descriptor: Int32, count: Int) throws {
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        var total = 0
        let deadline = DispatchTime.now() + .seconds(Self.boundSeconds)
        while total < count {
            var polled = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&polled, 1, Self.milliseconds(until: deadline)) == 1 else {
                throw TLSLoopbackFailure(
                    description: "\(total) of \(count) bytes arrived")
            }
            let got = buffer.withUnsafeMutableBytes {
                recv(descriptor, $0.baseAddress, min($0.count, count - total), 0)
            }
            guard got > 0 else {
                throw TLSLoopbackFailure(
                    description: "the hop ended after \(total) of \(count) bytes")
            }
            total += got
        }
    }

    /// Resets the TCP connection on `descriptor`, one of this pair's peer
    /// sockets: closed with a zero linger, it sends RST rather than FIN.
    func reset(_ descriptor: Int32) {
        var abort = linger(l_onoff: 1, l_linger: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_LINGER, &abort,
                   socklen_t(MemoryLayout<linger>.size))
        closePeer(descriptor)
    }

    func close() {
        client.cancel()
        server.cancel()
        listener.cancel()
        closePeer(clientPeer)
        closePeer(serverPeer)
    }

    private func closePeer(_ descriptor: Int32) {
        let wasOpen = lock.withLock { openPeers.remove(descriptor) != nil }
        if wasOpen { Darwin.close(descriptor) }
    }

    /// A TLS 1.3 listener on 127.0.0.1 that requires a client
    /// certificate and accepts any, ready. The client's own pin is what
    /// these tests rely on.
    private static func makeListener(
        _ identity: TLSLoopbackIdentity, queue: DispatchQueue,
        events: TLSLoopbackEvents
    ) throws -> NWListener {
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        guard let protocolIdentity = sec_identity_create(identity.identity) else {
            throw TLSLoopbackFailure(description: "the server identity is unusable")
        }
        sec_protocol_options_set_local_identity(security, protocolIdentity)
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(security, .TLSv13)
        sec_protocol_options_set_peer_authentication_required(security, true)
        sec_protocol_options_set_verify_block(
            security, { _, _, complete in complete(true) }, queue)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let settled = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: settled.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { connection in
            guard events.adopt(connection) else {
                connection.cancel()
                return
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: events.signal(.serverReady)
                case .failed, .cancelled: events.signal(.serverFailed)
                default: break
                }
            }
            connection.start(queue: queue)
        }
        listener.start(queue: queue)
        guard settled.wait(timeout: .now() + .seconds(boundSeconds)) == .success,
              listener.state == .ready else {
            listener.cancel()
            throw TLSLoopbackFailure(
                description: "the listener is not ready: \(listener.state)")
        }
        return listener
    }

    /// Copies bytes both ways between the hop's sockets until both ends
    /// report their handshake ready.
    private static func copyHandshake(
        between clientPeer: Int32, and serverPeer: Int32,
        events: TLSLoopbackEvents
    ) throws {
        var clientReady = false
        var serverReady = false
        var buffer = [UInt8](repeating: 0, count: 16 << 10)
        let deadline = DispatchTime.now() + .seconds(boundSeconds)
        while !(clientReady && serverReady) {
            var polled = [clientPeer, serverPeer, events.readDescriptor].map {
                pollfd(fd: $0, events: Int16(POLLIN), revents: 0)
            }
            guard poll(&polled, 3, milliseconds(until: deadline)) > 0 else {
                throw TLSLoopbackFailure(description: "the handshake did not finish")
            }
            for (source, destination) in [(0, serverPeer), (1, clientPeer)]
            where polled[source].revents != 0 {
                let got = buffer.withUnsafeMutableBytes {
                    recv(polled[source].fd, $0.baseAddress, $0.count, 0)
                }
                guard got > 0 else {
                    throw TLSLoopbackFailure(description: "the hop ended in the handshake")
                }
                var sent = 0
                while sent < got {
                    let wrote = buffer.withUnsafeBytes {
                        send(destination, $0.baseAddress! + sent, got - sent, 0)
                    }
                    guard wrote > 0 else {
                        throw TLSLoopbackFailure(description: "the hop could not send: \(errno)")
                    }
                    sent += wrote
                }
            }
            if polled[2].revents != 0 {
                var byte: UInt8 = 0
                guard Darwin.read(polled[2].fd, &byte, 1) == 1,
                      let event = TLSLoopbackEvents.Event(rawValue: byte) else {
                    throw TLSLoopbackFailure(description: "the events pipe failed")
                }
                switch event {
                case .clientReady: clientReady = true
                case .serverReady: serverReady = true
                case .clientFailed, .serverFailed:
                    throw TLSLoopbackFailure(description: "the handshake failed: \(event)")
                }
            }
        }
    }

    private static func listeningSocket() throws -> (descriptor: Int32, port: UInt16) {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw TLSLoopbackFailure(description: "socket failed: \(errno)")
        }
        var address = loopbackAddress(port: 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let listening = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && listen(descriptor, 1) == 0 &&
                    getsockname(descriptor, $0, &length) == 0
            }
        }
        guard listening else {
            Darwin.close(descriptor)
            throw TLSLoopbackFailure(description: "the hop could not listen: \(errno)")
        }
        return (descriptor, UInt16(bigEndian: address.sin_port))
    }

    private static func loopbackAddress(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        return address
    }

    /// Whether `reached` holds within this pair's bound, asked again each
    /// millisecond: for a state that no event announces. The bound is a
    /// failure bound only.
    static func waitUntil(_ reached: () throws -> Bool) rethrows -> Bool {
        let deadline = DispatchTime.now() + .seconds(boundSeconds)
        while try !reached() {
            guard DispatchTime.now() < deadline else { return false }
            usleep(1000)
        }
        return true
    }

    private static func milliseconds(until deadline: DispatchTime) -> Int32 {
        let now = DispatchTime.now().uptimeNanoseconds
        guard deadline.uptimeNanoseconds > now else { return 0 }
        return Int32((deadline.uptimeNanoseconds - now) / 1_000_000)
    }
}

/// Whether a failure's detail names a peer reset. Network framework can
/// end a write the peer reset under by itself, with EPIPE or ECONNRESET.
/// Once the connection's failure is recorded, the cancel it leads to ends
/// the write instead, and the write reports that failure, ECONNRESET.
func namesPeerReset(_ detail: String?) -> Bool {
    guard let detail else { return false }
    return [ECONNRESET, EPIPE].contains {
        detail.contains(String(cString: strerror($0)))
    }
}

/// Whether a failure's detail names a cancel by this side: a send the
/// cancel ends reports ENOTCONN, and ECANCELED is the cancel's own code.
func namesCancel(_ detail: String?) -> Bool {
    guard let detail else { return false }
    return [ENOTCONN, ECANCELED].contains {
        detail.contains(String(cString: strerror($0)))
    }
}

/// The detail of a pinned TLS transport failure the call threw, if it
/// threw one.
private func pinnedTransportDetail(_ outcome: TLSLoopbackCall.Outcome) -> String? {
    guard case .threw(let error) = outcome,
          case .transport(let detail)? = error as? TLPinnedTLSError else { return nil }
    return detail
}

/// A pinned TLS write ends when its connection does. A peer that resets
/// while the write is in flight fails it at once with the reset, long
/// before its bound. Network framework can leave that send in flight until
/// the failed connection is cancelled, but on a fast Mac it usually ends
/// the send by itself first, with EPIPE or ECONNRESET, so that case
/// catches a hang only on a slow runner. A write after the reset reports
/// the connection's failure rather than the code the cancel ends it with,
/// which shows on any Mac that the failure was recorded. A cancel by this
/// side still reports the cancel, and a peer that reads no more leaves the
/// write to its bound.
private func checkPinnedTLSWriteEnds() throws {
    // More than the loopback TCP buffers of both ends hold, so the write
    // cannot complete while the peer reads no more of it.
    let payload = Data(count: 32 << 20)
    // What the peer reads before it acts: more than the handshake could
    // have left behind, so the write is under way.
    let sentBytes = 64 << 10

    let resetPair = try TLSLoopbackPair.open()
    defer { resetPair.close() }
    let resetWrite = TLSLoopbackCall {
        try resetPair.client.write(payload, timeoutSeconds: 30)
    }
    try resetPair.read(from: resetPair.clientPeer, count: sentBytes)
    check(resetWrite.isRunning, "the write is in flight")
    resetPair.reset(resetPair.clientPeer)
    let reset = resetWrite.outcome(within: TLSLoopbackPair.boundSeconds)
    check(
        namesPeerReset(pinnedTransportDetail(reset)),
        "a peer that resets fails the write in flight at once with the reset, not at its bound: \(reset)")
    // The write can end before the connection's failure reaches its state
    // handler, and nothing outside the connection shows when the handler
    // has recorded it. A write before then reports ENOTCONN, so write a
    // byte until one reports the failure; without the handler, every write
    // after the reset reports ENOTCONN. A write that runs into its own
    // timeout cancels the connection, so the timeout is the failure bound.
    var late: String?
    let lateReportsReset = TLSLoopbackPair.waitUntil {
        do {
            try resetPair.client.write(
                Data(count: 1), timeoutSeconds: TLSLoopbackPair.boundSeconds)
            late = nil
        } catch TLPinnedTLSError.transport(let detail) {
            late = detail
        } catch {
            late = "\(error)"
        }
        return namesPeerReset(late)
    }
    check(
        lateReportsReset,
        "a write after the peer reset reports the connection's failure, not the cancel's code: \(late ?? "returned")")

    let cancelPair = try TLSLoopbackPair.open()
    defer { cancelPair.close() }
    let cancelledWrite = TLSLoopbackCall {
        try cancelPair.client.write(payload, timeoutSeconds: 30)
    }
    try cancelPair.read(from: cancelPair.clientPeer, count: sentBytes)
    check(cancelledWrite.isRunning, "the write is in flight")
    cancelPair.client.cancel()
    let cancelled = cancelledWrite.outcome(within: TLSLoopbackPair.boundSeconds)
    check(
        namesCancel(pinnedTransportDetail(cancelled)),
        "a cancel by this side still ends the write in flight with the cancel: \(cancelled)")

    let unreadPair = try TLSLoopbackPair.open()
    defer { unreadPair.close() }
    let unreadWrite = TLSLoopbackCall {
        try unreadPair.client.write(payload, timeoutSeconds: 1)
    }
    let unread = unreadWrite.outcome(within: TLSLoopbackPair.boundSeconds)
    check(
        pinnedTransportDetail(unread) == "send timed out",
        "a write the peer does not read ends at its bound: \(unread)")
}

struct TLProductCoreTests {
    static func main() throws {
        if try runStoreTestHelperIfRequested() { return }
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "RotorFSSecurityTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.createDirectory(
            at: temporary, withIntermediateDirectories: true)
        check(
            TLPinnedTLSKeepalivePolicy.network.failureDetectionBoundSeconds == 11 &&
                TLPinnedTLSKeepalivePolicy.network.idleSeconds >
                    TLPinnedTLSKeepalivePolicy.cable.failureDetectionBoundSeconds,
            "a network session outlives the late answers a cable session may not")
        check(
            TLPinnedTLSKeepalivePolicy.wired.failureDetectionBoundSeconds == 5 &&
                TLPinnedTLSKeepalivePolicy.wired.failureDetectionBoundSeconds >
                    TLPinnedTLSKeepalivePolicy.cable
                        .failureDetectionBoundSeconds &&
                TLPinnedTLSKeepalivePolicy.wired.failureDetectionBoundSeconds <
                    TLPinnedTLSKeepalivePolicy.network
                        .failureDetectionBoundSeconds,
            "a wired session is given more than the cable and far less than Wi-Fi")
        check(
            TLPinnedTLSKeepalivePolicy.authenticatedTCP(over: .ethernet) ==
                .wired &&
                TLPinnedTLSKeepalivePolicy.authenticatedTCP(over: .wifi) ==
                    .network &&
                TLPinnedTLSKeepalivePolicy.authenticatedTCP(over: .unknown) ==
                    .network &&
                TLPinnedTLSKeepalivePolicy.authenticatedTCP(
                    over: .thunderbolt) == .network,
            "only a route proved wired takes the wired bound: a link nothing named may well be wireless, and the cable's own bound belongs to a route the walk knows is direct")
        var cableViability = TLPinnedTLSViabilityWatch(keepalive: .cable)
        var wiredViability = TLPinnedTLSViabilityWatch(keepalive: .wired)
        var networkViability = TLPinnedTLSViabilityWatch(keepalive: .network)
        let cableWait = cableViability.pathBecame(viable: false)
        let wiredWait = wiredViability.pathBecame(viable: false)
        let networkWait = networkViability.pathBecame(viable: false)
        check(
            cableWait == .waitForPath(
                seconds: TLPinnedTLSKeepalivePolicy.cable
                    .failureDetectionBoundSeconds, wait: 1) &&
                wiredWait == .waitForPath(
                    seconds: TLPinnedTLSKeepalivePolicy.wired
                        .failureDetectionBoundSeconds, wait: 1) &&
                networkWait == .waitForPath(
                    seconds: TLPinnedTLSKeepalivePolicy.network
                        .failureDetectionBoundSeconds, wait: 1),
            "a path that stops carrying a connection is waited out for the bound that link's keepalive gives a quiet one")
        let cableStaysGone = cableViability.pathBecame(viable: false)
        let cableLost = cableViability.waitEnded(1)
        check(
            cableStaysGone == .nothing && cableLost == .lost,
            "a path still gone when its wait ends is the loss an unplugged cable is, and a repeated report does not restart the bound")
        let wiredReturned = wiredViability.pathBecame(viable: true)
        let wiredDroppedWait = wiredViability.waitEnded(1)
        let wiredWentAgain = wiredViability.pathBecame(viable: false)
        let wiredStaleWait = wiredViability.waitEnded(1)
        let wiredLost = wiredViability.waitEnded(2)
        check(
            wiredReturned == .nothing && wiredDroppedWait == .nothing &&
                wiredWentAgain == .waitForPath(
                    seconds: TLPinnedTLSKeepalivePolicy.wired
                        .failureDetectionBoundSeconds, wait: 2) &&
                wiredStaleWait == .nothing && wiredLost == .lost,
            "a path back inside the bound keeps the session, and only the wait still outstanding ends one")
        try checkPinnedTLSViabilityWiring()
        try checkPinnedTLSWriteEnds()
        // The capture is the subject here, not the device budget, so the
        // command gets the hang guard and no freshness bound.
        check(
            TLDirectConnectionProfile.commandOutputSample(
                "/usr/bin/printf", ["probe-ready"],
                timeoutSeconds: TimeInterval(testHangGuardSeconds),
                requiresFreshDeviceSample: false)?.output == "probe-ready",
            "direct-connection probe captures successful command output")
        let failedDeviceProbe: TLDirectRDMADeviceProbeResult =
            TLDirectConnectionProfile.commandOutput("/usr/bin/false", []).map {
                .available(Set(TLDirectConnectionProfile
                    .activeRDMADevices(in: $0)))
            } ?? .unavailable
        check(
            failedDeviceProbe == .unavailable &&
                !failedDeviceProbe.provesSelectedDeviceAbsent("rdma_en3"),
            "a failed RDMA probe is unavailable and never proves the selected device absent")
        // The device enumeration seam: an installed enumerator is what
        // detection reads; none installed leaves the devices unavailable.
        // Each read runs on a clock that stands still, so neither the probe
        // budget nor the freshness bound can run out before the enumeration
        // answers, and each waits for its enumeration to let go of the slot
        // before the next enumerator is installed.
        let enumerationDiagnostics = RotorFSEnumerationDiagnosticJournal()
        TLRDMADeviceEnumeration.installDiagnosticHandler {
            enumerationDiagnostics.record($0)
        }
        func settled<Read>(_ read: () -> Read) -> Read {
            let mark = enumerationDiagnostics.count
            let result = read()
            check(enumerationDiagnostics.waitForWorkers(since: mark),
                  "an enumeration did not complete")
            return result
        }
        TLRDMADeviceEnumeration.install { ["rdma_en3"] }
        let installedDevices = settled {
            TLRDMADeviceEnumeration.boundedActiveThunderboltDevices(
                shouldStop: { false }, now: stoppedClock())?.devices
        }
        let installedProbe = settled {
            TLDirectConnectionProfile.detectActiveRDMADevices(
                now: stoppedClock())
        }
        check(
            installedDevices == ["rdma_en3"] &&
                installedProbe.devicesForInitialSelection == ["rdma_en3"],
            "an installed device enumeration is what the probe reads")
        TLRDMADeviceEnumeration.install { nil }
        check(
            settled {
                TLDirectConnectionProfile.detectActiveRDMADevices(
                    now: stoppedClock())
            } == .unavailable,
            "an enumeration that cannot read devices is unavailable")
        TLRDMADeviceEnumeration.install(nil)
        check(
            settled {
                TLDirectConnectionProfile.detectActiveRDMADevices(
                    now: stoppedClock())
            } == .unavailable,
            "a process that installs no enumeration finds its devices unavailable")
        check(
            TLDirectConnectionProfile.soleActiveRDMADevice(["a", "b"]) == nil &&
                TLDirectConnectionProfile.soleActiveRDMADevice(["a"]) == "a",
            "one active device is the profile's device; several are none")
        // A blocked enumeration is abandoned: a stop request ends the
        // probe at once, and one that outlives the budget is unavailable.
        // The enumeration stays wedged until it is released below. How
        // each wait ended is read from what its caller recorded.
        let blockedEnumerations = RotorFSTestCounter()
        let wedgedEntered = DispatchSemaphore(value: 0)
        let releaseWedgedEnumeration = DispatchSemaphore(value: 0)
        TLRDMADeviceEnumeration.install {
            blockedEnumerations.increment()
            wedgedEntered.signal()
            releaseWedgedEnumeration.wait()
            return ["rdma_en9"]
        }
        let wedgedMark = enumerationDiagnostics.count
        var stopObserved = false
        let stoppedProbe = TLDirectConnectionProfile.detectActiveRDMADevices(
            shouldStop: {
                defer { stopObserved = true }
                return stopObserved
            })
        check(
            stoppedProbe == .unavailable &&
                enumerationDiagnostics.callerEvents(since: wedgedMark)
                    .map(\.kind) == [.requested, .cancelled],
            "a stop request ends a blocked device enumeration at once")
        let budgetMark = enumerationDiagnostics.count
        check(
            TLRDMADeviceEnumeration.boundedActiveThunderboltDevices(
                shouldStop: { false }, deadlineSeconds: 0.05) == nil &&
                enumerationDiagnostics.callerEvents(since: budgetMark)
                    .map(\.kind) == [.requested, .timeout],
            "an enumeration that outlives the probe budget is unavailable")
        // Readiness, discovery, and the proof binding read the same
        // bounded path, so a wedged device cannot hold them.
        let unboundedMark = enumerationDiagnostics.count
        let wedged = TLRDMADeviceEnumeration.activeThunderboltDevices()
        check(
            wedged == nil &&
                enumerationDiagnostics.callerEvents(since: unboundedMark)
                    .map(\.kind) == [.requested, .timeout],
            "every device enumeration is bounded, not only the connect probe")
        check(
            wedgedEntered.wait(
                timeout: .now() + .seconds(testHangGuardSeconds)) == .success,
            "the wedged enumeration never ran")
        let wedgedRequests = enumerationDiagnostics
            .callerEvents(since: wedgedMark).filter { $0.kind == .requested }
        check(
            blockedEnumerations.value == 1 && wedgedRequests.count == 3 &&
                Set(wedgedRequests.map(\.enumerationID)).count == 1,
            "a wedged enumeration is joined by later callers, never repeated")
        // Installing an enumerator does not replace one in flight, so the
        // wedged worker is let go, and its completion waited for, before a
        // fresh enumeration starts.
        let wedgedID = wedgedRequests[0].enumerationID
        releaseWedgedEnumeration.signal()
        check(enumerationDiagnostics.waitForCompletion(wedgedID),
              "the released enumeration did not complete")
        // Its late completion is the evidence of a wedged device: the
        // thread started, a caller gave up, and only then did it return.
        let wedgedCompletion = enumerationDiagnostics.recorded.first(where: {
            $0.enumerationID == wedgedID && $0.kind == .workerCompleted
        })
        check(
            wedgedCompletion?.callerGaveUp == true &&
                wedgedCompletion?.workerStartedAtNanoseconds != nil &&
                wedgedCompletion?.workerCompletedAtNanoseconds != nil,
            "a worker that completes after its caller timed out says so, with its start and completion times")
        // A caller that joins an enumeration already running rejects a
        // result older than its own budget, even one that completes inside
        // its own wait. The first caller gives up on the held worker after
        // a whole budget of its own. The joining caller's clock stands
        // still at the moment it joins, so its wait cannot run out before
        // the worker it lets go returns, and the result is older than the
        // shorter budget it allows by construction.
        let releaseLateEnumeration = DispatchSemaphore(value: 0)
        TLRDMADeviceEnumeration.install {
            releaseLateEnumeration.wait()
            return ["rdma_en9"]
        }
        let lateMark = enumerationDiagnostics.count
        check(TLRDMADeviceEnumeration.boundedActiveThunderboltDevices(
            shouldStop: { false }, deadlineSeconds: 1) == nil,
              "the held enumeration first times out")
        check(TLRDMADeviceEnumeration.boundedActiveThunderboltDevices(
            shouldStop: { releaseLateEnumeration.signal(); return false },
            deadlineSeconds: 0.9, now: stoppedClock()) == nil,
              "a joined enumeration completed inside the new wait still fails its original-age freshness bound")
        let lateEvents = enumerationDiagnostics.callerEvents(since: lateMark)
        check(lateEvents.map(\.kind) == [.requested, .timeout, .requested, .stale] &&
                Set(lateEvents.map(\.enumerationID)).count == 1,
              "the joining caller found the held enumeration's late result stale")
        check(enumerationDiagnostics.waitForCompletion(lateEvents[0].enumerationID),
              "the stale outcome's worker completion is recorded before inspecting its timeline")
        let diagnosticEvents = enumerationDiagnostics.recorded
        let diagnosticKinds = Set(diagnosticEvents.map { $0.kind.rawValue })
        check(Set(["requested", "worker_started", "worker_completed", "available",
                   "unavailable", "cancelled", "timeout", "stale"]).isSubset(of: diagnosticKinds),
              "diagnostics distinguish completed, unavailable, cancelled, timed out and stale enumeration outcomes; observed \(diagnosticKinds.sorted())")
        if let stale = diagnosticEvents.last(where: { $0.kind == .stale }) {
            let sameEnumeration = diagnosticEvents.filter { $0.enumerationID == stale.enumerationID }
            check(sameEnumeration.contains(where: { $0.kind == .timeout }) &&
                  sameEnumeration.contains(where: { $0.kind == .workerCompleted }) &&
                  sameEnumeration.filter { $0.kind == .requested }.count == 2 &&
                  sameEnumeration.allSatisfy { $0.queuedAtNanoseconds == stale.queuedAtNanoseconds &&
                      $0.observedAtNanoseconds >= $0.queuedAtNanoseconds },
                  "joined callers retain the original enumeration identity and timing through timeout and late completion")
            // The held worker had not returned when the first caller timed
            // out; the stale outcome carries the whole timeline.
            let timedOut = sameEnumeration.first(where: { $0.kind == .timeout })
            check(timedOut?.callerGaveUp == true &&
                  timedOut?.workerCompletedAtNanoseconds == nil &&
                  timedOut?.hostGapNanoseconds != nil &&
                  stale.callerGaveUp && stale.hostGapNanoseconds != nil &&
                  stale.workerStartedAtNanoseconds.map { started in
                      stale.workerCompletedAtNanoseconds.map {
                          started >= stale.queuedAtNanoseconds && $0 >= started &&
                              stale.observedAtNanoseconds >= $0
                      } ?? false
                  } ?? false,
                  "a stale or timed-out outcome carries its worker's start and completion times and the host gap its caller measured")
        } else { fatalError("missing stale enumeration diagnostic") }
        TLRDMADeviceEnumeration.installDiagnosticHandler(nil)
        TLRDMADeviceEnumeration.install(nil)
        check(
            TLDirectConnectionProfile.soleActiveRDMADevice(
                TLDirectConnectionProfile.activeRDMADevices(in: """
                hca_id: ethernet0
                    transport: Ethernet (0)
                    state: PORT_ACTIVE (4)
                hca_id: rdma_en3
                    transport: Thunderbolt (100)
                    state: PORT_ACTIVE (4)
                """)) == "rdma_en3",
            "direct-connection readiness ignores non-Thunderbolt RDMA devices")
        check(
            TLDirectConnectionProfile.soleActiveRDMADevice(
                TLDirectConnectionProfile.activeRDMADevices(in: """
                hca_id: rdma_en3
                    transport: Thunderbolt (100)
                    state: PORT_ACTIVE (4)
                hca_id: rdma_en4
                    transport: Thunderbolt (100)
                    state: PORT_ACTIVE (4)
                """)) == nil,
            "multiple active direct devices remain ambiguous")
        let successfulAbsenceProbe = TLDirectRDMADeviceProbeResult.available(
            Set(TLDirectConnectionProfile.activeRDMADevices(in: """
                hca_id: rdma_en4
                    transport: Thunderbolt (100)
                    state: PORT_ACTIVE (4)
                """)))
        check(
            successfulAbsenceProbe == .available(["rdma_en4"]) &&
                successfulAbsenceProbe
                    .provesSelectedDeviceAbsent("rdma_en3") &&
                !successfulAbsenceProbe
                    .provesSelectedDeviceAbsent("rdma_en4"),
            "only a successful RDMA probe can prove the selected device absent")
        let finalConsumptionNow = DispatchTime.now().uptimeNanoseconds
        let nearFreshnessLimitStart = finalConsumptionNow -
            TLMonotonicTimePolicy.nanoseconds(
                for: TLConnectionRelayInterruptionPolicy
                    .maximumSuccessfulRDMAProbeSeconds - 0.01)
        let delayedFinalConsumption = TLDirectConnectionProfile
            .timedRDMADeviceProbeResult(
                devices: TLDirectConnectionProfile.activeRDMADevices(in: """
                    hca_id: rdma_en4
                        transport: Thunderbolt (100)
                        state: PORT_ACTIVE (4)
                    """),
                startedAtNanoseconds: nearFreshnessLimitStart,
                observedAtNanoseconds: {
                    usleep(20_000)
                    return DispatchTime.now().uptimeNanoseconds
                })
        check(
            delayedFinalConsumption == .unavailable &&
                !delayedFinalConsumption
                    .provesSelectedDeviceAbsent("rdma_en3"),
            "a post-reap output-consumption delay beyond the strict RDMA freshness deadline makes the probe unavailable")
        // A probe that ignores TERM and would sleep far past the hang
        // guard, so only a kill ends it in time. It reports its PID once
        // its trap is in place.
        let stalledProbe = temporary.appendingPathComponent("stalled-probe.sh")
        let stalledPID = temporary.appendingPathComponent("stalled-probe.pid")
        try """
            #!/bin/sh
            trap '' TERM
            /usr/bin/printf %s "$$" > "$1"
            exec /bin/sleep 600
            """.write(to: stalledProbe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: stalledProbe.path)
        // The wait for the child is held, at its first look, until the
        // script has set its trap, so the TERM sent at the deadline is
        // always the one it ignores. The look before the spawn is not held.
        var stalledLooks = 0
        var stalledProcessID: Int32?
        let stalledStarted = DispatchTime.now().uptimeNanoseconds
        let stalledDeviceOutput = TLDirectConnectionProfile.commandOutputSample(
            stalledProbe.path, [stalledPID.path],
            shouldStop: {
                stalledLooks += 1
                if stalledLooks > 1, stalledProcessID == nil {
                    guard let reported = awaitProbePID(stalledPID) else {
                        fatalError("the stalled probe never set its TERM trap")
                    }
                    stalledProcessID = reported
                }
                return false
            })?.output
        let stalledDeviceProbe: TLDirectRDMADeviceProbeResult =
            stalledDeviceOutput.map {
                .available(Set(TLDirectConnectionProfile
                    .activeRDMADevices(in: $0)))
            } ?? .unavailable
        check(
            stalledDeviceOutput == nil &&
                stalledDeviceProbe == .unavailable &&
                !stalledDeviceProbe
                    .provesSelectedDeviceAbsent("rdma_en3"),
            "a timed-out RDMA probe is unavailable and never proves the selected device absent")
        // The call waits out the deadline and then the grace a TERM it
        // ignores earns, and no less.
        let stalledElapsed = DispatchTime.now().uptimeNanoseconds -
            stalledStarted
        check(
            stalledElapsed >=
                TLMonotonicTimePolicy.nanoseconds(
                    for: TLConnectionRelayInterruptionPolicy
                        .maximumSynchronousRDMAProbeSeconds - 0.05),
            "TERM-ignoring direct-connection probe is killed at its deadline")
        // The kill is what ends the child: it would sleep on past the
        // guard. The reap happens after the call returns.
        guard let stalledProcessID else {
            fatalError("stalled direct-connection probe did not report its PID")
        }
        check(awaitReaped(stalledProcessID),
              "TERM-ignoring direct-connection probe has no surviving or unreaped child")
        let shared = temporary.appendingPathComponent("Shared", isDirectory: true)
        try FileManager.default.createDirectory(
            at: shared, withIntermediateDirectories: true)
        let configurationURL = temporary.appendingPathComponent("Config/config.json")
        let store = TLProductStore(configurationURL: configurationURL)

        let nonWritable = temporary.appendingPathComponent(
            "Read Only Source", isDirectory: true)
        try FileManager.default.createDirectory(
            at: nonWritable, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o500])
        do {
            _ = try store.addShare(
                name: "Unsafe Write", path: nonWritable.path,
                readOnly: false)
            fatalError("read-write share accepted a non-writable folder")
        } catch TLProductError.invalidPath { }
        _ = try store.addShare(
            name: "Safe Read Only", path: nonWritable.path,
            readOnly: true)
        try store.removeShare(named: "Safe Read Only")

        // A share the App did not name is named after its folder, and the
        // next folder of the same name takes " 2", under the store's own
        // mutation; an explicit duplicate is still refused.
        check(
            TLProductStore.uniqueShareName(
                preferred: "Projects", existing: []) == "Projects" &&
                TLProductStore.uniqueShareName(
                    preferred: "Projects", existing: ["projects"]) ==
                    "Projects 2" &&
                TLProductStore.uniqueShareName(
                    preferred: "Projects",
                    existing: ["Projects", "PROJECTS 2"]) == "Projects 3" &&
                TLProductStore.uniqueShareName(
                    preferred: "Projects", existing: ["Projects 2"]) ==
                    "Projects" &&
                TLProductStore.uniqueShareName(
                    preferred: " Projects ", existing: []) == "Projects",
            "a folder name is suffixed past every taken name, case-insensitively")
        let longFolderName = String(repeating: "a", count: 70)
        let longShareName = String(repeating: "a", count: 64)
        try check(
            TLProductStore.uniqueShareName(
                preferred: longFolderName, existing: []) == longShareName &&
                TLProductStore.uniqueShareName(
                    preferred: longFolderName, existing: [longShareName]) ==
                    String(repeating: "a", count: 62) + " 2" &&
                TLProductStore.uniqueShareName(
                    preferred: "Café Photos: 2024!", existing: []) ==
                    "Cafe Photos 2024" &&
                TLProductStore.uniqueShareName(
                    preferred: "..hidden_folder", existing: []) ==
                    "hidden_folder" &&
                TLProductStore.uniqueShareName(
                    preferred: ". .hidden", existing: []) == "hidden" &&
                TLProductStore.uniqueShareName(
                    preferred: "- .git", existing: []) == "git" &&
                TLProductStore.uniqueShareName(
                    preferred: "***", existing: []) == "Shared Folder" &&
                (try TLProductStore.validatedName(
                    TLProductStore.uniqueShareName(
                        preferred: "Résumé (2025)",
                        existing: ["Resume 2025"]))) == "Resume 2025 2",
            "an Agent-chosen name stays inside the 64-byte bound and the name alphabet")
        let projectsFolder = temporary.appendingPathComponent(
            "Projects", isDirectory: true)
        let otherProjectsFolder = temporary.appendingPathComponent(
            "Elsewhere/Projects", isDirectory: true)
        for folder in [projectsFolder, otherProjectsFolder] {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true)
        }
        let namedAfterFolder = try store.addShare(
            name: nil, path: projectsFolder.path, readOnly: true)
        let namedAfterSecondFolder = try store.addShare(
            name: nil, path: otherProjectsFolder.path, readOnly: true)
        try check(
            namedAfterFolder.name == "Projects" &&
                namedAfterSecondFolder.name == "Projects 2" &&
                (try store.load().shares.map(\.name)) ==
                    ["Projects", "Projects 2"],
            "an unnamed share is named after its folder and saved")
        do {
            _ = try store.addShare(
                name: "projects", path: projectsFolder.path, readOnly: true)
            fatalError("an explicit duplicate name was accepted")
        } catch TLProductError.duplicateName { }
        // The App proposes the share ID so a create whose reply was lost
        // can be asked for again. The same ID, folder, and access answer
        // with the share already saved — one share, its own name and port
        // — while a different folder or access under that ID is a
        // conflicting request, not a second export of the folder.
        let proposedID = UUID()
        let proposed = try store.addShare(
            id: proposedID, name: nil, path: projectsFolder.path,
            readOnly: true)
        let replayed = try store.addShare(
            id: proposedID, name: nil, path: projectsFolder.path,
            readOnly: true)
        try check(
            replayed == proposed && replayed.name == "Projects 3" &&
                replayed.port == proposed.port &&
                (try store.load().shares.filter { $0.id == proposedID })
                    .count == 1,
            "a replayed share add returns the share already saved under its ID")
        do {
            _ = try store.addShare(
                id: proposedID, name: nil, path: projectsFolder.path,
                readOnly: false)
            fatalError("a replay that changed the access was accepted")
        } catch TLProductError.conflictingRequest(let detail) {
            check(
                detail.contains("Projects 3") &&
                    detail.contains("Read only"),
                "the conflicting replay names the share and the access it already has")
        }
        do {
            _ = try store.addShare(
                id: proposedID, name: nil, path: otherProjectsFolder.path,
                readOnly: true)
            fatalError("a replay that changed the folder was accepted")
        } catch TLProductError.conflictingRequest(let detail) {
            check(
                detail.contains(projectsFolder.path),
                "the conflicting replay names the folder it already shares")
        }
        // The access is named as the Share a Folder sheet names it.
        let writableID = UUID()
        _ = try store.addShare(
            id: writableID, name: nil, path: otherProjectsFolder.path,
            readOnly: false)
        do {
            _ = try store.addShare(
                id: writableID, name: nil, path: otherProjectsFolder.path,
                readOnly: true)
            fatalError("a replay that changed the access was accepted")
        } catch TLProductError.conflictingRequest(let detail) {
            check(
                detail.contains("with Read & write access") &&
                    !detail.contains("Read and write"),
                "the conflicting replay names Read & write as the sheet does")
        }
        try store.removeShare(id: writableID)
        // A missing identity is said as the App says it: the App sets it
        // up by itself, so neither half names a command to run.
        let identityMissing = RotorFSCommandErrorMapping.commandError(
            TLIdentityError.notConfigured, step: "peer_trust")
        check(
            identityMissing.code == "identity_not_configured" &&
                RotorFSReportCode.matching(identityMissing.message)?.code ==
                    "RFS-331" &&
                identityMissing.recovery ==
                    RotorFSReportCode.rfs331.recovery &&
                !identityMissing.message.contains("rotorfs ") &&
                !identityMissing.recovery.contains("rotorfs "),
            "a missing identity is RFS-331 and names no command")
        check(
            RotorFSCommandErrorMapping.commandError(
                TLProductError.conflictingRequest("detail"),
                step: "share_creation").code == "conflicting_request",
            "a conflicting request presents its own command code")
        for failure in RotorFSMultiLinkConnectionFailure.allCases {
            let error = RotorFSCommandErrorMapping.commandError(failure, step: "connection")
            check(error.code == "multi_link_unavailable" && error.message == failure.message &&
                error.recovery == failure.recovery && !error.message.contains("Invalid RotorFS configuration"),
                "multi-link refusals preserve actionable wording through command mapping")
        }
        try store.removeShare(id: proposedID)

        try store.removeShare(id: namedAfterFolder.id)
        try store.removeShare(id: namedAfterSecondFolder.id)

        let share = try store.addShare(name: "Fast Files", path: shared.path)
        let archive = try store.addShare(
            name: "Archive", path: shared.path, readOnly: true)
        // The Agent's bookmark rides with a share and is absent for a
        // path-only share.
        let granted = try store.addShare(
            name: "Granted", path: shared.path, readOnly: true,
            agentBookmark: Data([0x0b, 0x0c]))
        try check(
            try store.load().shares.first { $0.id == granted.id }?
                .agentBookmark == Data([0x0b, 0x0c]) &&
                store.load().shares.first { $0.id == share.id }?
                    .agentBookmark == nil,
            "a share keeps the Agent's bookmark and a path-only share has none")
        try store.setShareAgentBookmark(id: granted.id, bookmark: nil)
        try check(
            try store.load().shares.first { $0.id == granted.id }?
                .agentBookmark == nil,
            "the Agent's bookmark can be replaced")
        // The folder a bookmark resolves to moved: the bookmark and the
        // access change save the current path with them.
        let movedFolder = shared.deletingLastPathComponent()
            .appendingPathComponent("Moved Granted", isDirectory: true)
        try FileManager.default.createDirectory(
            at: movedFolder, withIntermediateDirectories: true)
        try store.setShareAgentBookmark(
            id: granted.id, bookmark: Data([0x0d]), path: movedFolder.path)
        try check(
            try store.load().shares.first { $0.id == granted.id }
                .map { $0.path == movedFolder.path && $0.agentBookmark == Data([0x0d]) }
                == true,
            "saving the Agent's bookmark saves the folder's current path")
        let readWrite = try store.setShareAccess(
            id: granted.id, access: TLShareAccess.readWrite, currentPath: movedFolder.path)
        check(
            !readWrite.readOnly && readWrite.path == movedFolder.path,
            "the access change validates and saves the folder's current path")
        do {
            _ = try store.setShareAccess(
                id: granted.id, access: TLShareAccess.readWrite,
                currentPath: movedFolder.appendingPathComponent("absent").path)
            fatalError("access change accepted an absent current path")
        } catch TLProductError.invalidPath { }
        try store.removeShare(named: "Granted")
        check(share.id != TLProductStore.zeroUUID, "share has stable nonzero ID")
        try check(
            try store.load().version == 7 &&
                store.load().shares.allSatisfy {
                    $0.desiredState == .running
                },
            "durable share-intent schema version")

        let saveFaultShare = TLShareDefinition(
            id: uuid(9_000), name: "Save Fault Share", path: shared.path,
            port: 29_000, readOnly: true, desiredState: .running)
        let saveFaultOld = TLProductConfiguration(
            version: 7, shares: [saveFaultShare])
        let preRenameStages: [TLConfigurationSaveStage] = [
            .temporaryCreate, .temporaryWrite, .temporaryPermissions,
            .temporaryFileSync,
        ]
        for (index, stage) in preRenameStages.enumerated() {
            let url = temporary.appendingPathComponent(
                "SaveFaultPre\(index)/config.json")
            try writeProtectedConfiguration(saveFaultOld, to: url)
            var injectionCount = 0
            let faultStore = TLProductStore(
                configurationURL: url,
                saveFault: { candidate in
                    guard candidate == stage else { return nil }
                    injectionCount += 1
                    return EIO
                })
            do {
                _ = try faultStore.setShareDesiredState(
                    id: saveFaultShare.id, desiredState: .stopped)
                fatalError("pre-rename save fault reported a commit")
            } catch TLConfigurationCommitError.uncommitted(
                let observedStage, _
            ) {
                check(observedStage == stage,
                      "pre-rename save fault reported the wrong stage")
            }
            try check(
                injectionCount == 1 &&
                    TLProductStore(configurationURL: url).load() ==
                        saveFaultOld,
                "pre-rename save fault changed the exact old configuration")
        }

        // A rename error is not proof the rename did not land, so its
        // outcome is classified by re-read, exactly like a post-rename
        // error. When the visible configuration is still the old one,
        // the result is uncommitted; a regression that trusted errno
        // alone would report the wrong stage or skip the re-read.
        do {
            let url = temporary.appendingPathComponent(
                "SaveFaultRenameOld/config.json")
            try writeProtectedConfiguration(saveFaultOld, to: url)
            let faultStore = TLProductStore(
                configurationURL: url,
                saveFault: { $0 == .rename ? EIO : nil })
            do {
                _ = try faultStore.setShareDesiredState(
                    id: saveFaultShare.id, desiredState: .stopped)
                fatalError("a rename fault with old state visible reported a commit")
            } catch TLConfigurationCommitError.uncommitted(let stage, _) {
                check(stage == .rename,
                      "the rename re-read reported the wrong stage")
            }
            try check(
                TLProductStore(configurationURL: url).load() == saveFaultOld,
                "a rename fault with old state visible changed the configuration")
        }
        // When the visible configuration is instead the intended one (a
        // rename that landed while reporting an error), the re-read
        // classifies it committed through the durability confirmation.
        do {
            let url = temporary.appendingPathComponent(
                "SaveFaultRenameLanded/config.json")
            try writeProtectedConfiguration(saveFaultOld, to: url)
            var intended = saveFaultOld
            intended.shares[0].desiredState = .stopped
            let faultStore = TLProductStore(
                configurationURL: url,
                saveFault: { stage in
                    guard stage == .rename else { return nil }
                    try! writeProtectedConfiguration(intended, to: url)
                    return EIO
                })
            let saved = try faultStore.setShareDesiredState(
                id: saveFaultShare.id, desiredState: .stopped)
            try check(
                saved.desiredState == .stopped &&
                    TLProductStore(configurationURL: url).load().shares ==
                        [saved],
                "a landed rename reported through an error was not classified committed")
        }

        // A directory-open fault is retried by the durability
        // confirmation; a real reopen and full synchronization then
        // completes the committed path.
        do {
            let url = temporary.appendingPathComponent(
                "SaveFaultCommittedOpen/config.json")
            try writeProtectedConfiguration(saveFaultOld, to: url)
            let faultStore = TLProductStore(
                configurationURL: url,
                saveFault: { $0 == .directoryOpen ? EMFILE : nil })
            let saved = try faultStore.setShareDesiredState(
                id: saveFaultShare.id, desiredState: .stopped)
            try check(
                saved.desiredState == .stopped &&
                    TLProductStore(configurationURL: url).load().shares == [
                        saved,
                    ],
                "post-rename intended observation did not complete the committed path")
        }
        // A persistent directory-sync failure is never swallowed: the
        // visible content is intended, but durability is unconfirmed,
        // so the mutation is ambiguous and callers stay fail-closed.
        do {
            let url = temporary.appendingPathComponent(
                "SaveFaultUnsynchronized/config.json")
            try writeProtectedConfiguration(saveFaultOld, to: url)
            let faultStore = TLProductStore(
                configurationURL: url,
                saveFault: { $0 == .directorySync ? EIO : nil })
            do {
                _ = try faultStore.setShareDesiredState(
                    id: saveFaultShare.id, desiredState: .stopped)
                fatalError("an unconfirmed directory synchronization reported a commit")
            } catch TLConfigurationCommitError.ambiguous(
                _, let observation, _
            ) {
                check(observation == .unsynchronizedDirectory,
                      "a persistent directory-sync failure was not classified as unsynchronized")
            }
        }
        // A transient directory-sync failure commits once the retry
        // durably synchronizes the directory.
        do {
            let url = temporary.appendingPathComponent(
                "SaveFaultTransientSync/config.json")
            try writeProtectedConfiguration(saveFaultOld, to: url)
            var syncFaults = 0
            let faultStore = TLProductStore(
                configurationURL: url,
                saveFault: { stage in
                    guard stage == .directorySync else { return nil }
                    syncFaults += 1
                    return syncFaults == 1 ? EIO : nil
                })
            let saved = try faultStore.setShareDesiredState(
                id: saveFaultShare.id, desiredState: .stopped)
            try check(
                saved.desiredState == .stopped && syncFaults == 2 &&
                    TLProductStore(configurationURL: url).load().shares == [
                        saved,
                    ],
                "a transient directory-sync failure did not commit through the retry")
        }

        let observedOldURL = temporary.appendingPathComponent(
            "SaveFaultObservedOld/config.json")
        try writeProtectedConfiguration(saveFaultOld, to: observedOldURL)
        let observedOldStore = TLProductStore(
            configurationURL: observedOldURL,
            saveFault: { stage in
                guard stage == .directoryOpen else { return nil }
                try! writeProtectedConfiguration(
                    saveFaultOld, to: observedOldURL)
                return EMFILE
            })
        do {
            _ = try observedOldStore.setShareDesiredState(
                id: saveFaultShare.id, desiredState: .stopped)
            fatalError("post-rename old observation reported a commit")
        } catch TLConfigurationCommitError.uncommitted(
            let stage, _
        ) {
            check(stage == .directoryOpen,
                  "post-rename old observation reported the wrong stage")
        }
        try check(
            TLProductStore(configurationURL: observedOldURL).load() ==
                saveFaultOld,
            "post-rename old observation did not preserve the exact old state")

        let ambiguousObservations: [TLConfigurationAmbiguousObservation] = [
            .missing, .unreadable, .invalid, .thirdConfiguration,
        ]
        for (index, expectedObservation) in ambiguousObservations.enumerated() {
            let url = temporary.appendingPathComponent(
                "SaveFaultAmbiguous\(index)/config.json")
            try writeProtectedConfiguration(saveFaultOld, to: url)
            var third = saveFaultOld
            third.shares[0].name = "Third Configuration"
            let faultStore = TLProductStore(
                configurationURL: url,
                saveFault: { stage in
                    guard stage == .directoryOpen else { return nil }
                    switch expectedObservation {
                    case .missing:
                        check(unlink(url.path) == 0,
                              "could not inject missing configuration")
                    case .unreadable:
                        check(chmod(url.path, 0) == 0,
                              "could not inject unreadable configuration")
                    case .invalid:
                        try! Data("{invalid".utf8).write(to: url)
                        try! FileManager.default.setAttributes(
                            [.posixPermissions: 0o600],
                            ofItemAtPath: url.path)
                    case .thirdConfiguration:
                        try! writeProtectedConfiguration(third, to: url)
                    case .unsynchronizedDirectory:
                        fatalError("unsynchronizedDirectory is not an injected observation")
                    }
                    return EIO
                })
            do {
                _ = try faultStore.setShareDesiredState(
                    id: saveFaultShare.id, desiredState: .stopped)
                fatalError("ambiguous post-rename observation reported a commit")
            } catch TLConfigurationCommitError.ambiguous(
                let stage, let observation, _
            ) {
                check(stage == .directoryOpen &&
                      observation == expectedObservation,
                      "post-rename ambiguity was not classified exactly")
            }
        }

        let orphanURL = temporary.appendingPathComponent(
            "OrphanConfigurationTemps/config.json")
        try writeProtectedConfiguration(saveFaultOld, to: orphanURL)
        let orphanDirectory = orphanURL.deletingLastPathComponent()
        for index in 0..<(TLProductStore.maximumOrphanConfigurationTempsPerPass + 3) {
            let orphan = orphanDirectory.appendingPathComponent(
                ".config-\(uuid(UInt64(30_000 + index)).uuidString.lowercased()).tmp")
            try Data("orphan".utf8).write(to: orphan)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: orphan.path)
        }
        let malformedTemp = orphanDirectory.appendingPathComponent(
            ".config-not-a-uuid.tmp")
        try Data("keep".utf8).write(to: malformedTemp)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: malformedTemp.path)
        let orphanStore = TLProductStore(configurationURL: orphanURL)
        try check(try orphanStore.load() == saveFaultOld,
                  "orphan recovery changed the saved configuration")
        var remainingTemps = try FileManager.default.contentsOfDirectory(
            atPath: orphanDirectory.path).filter {
                $0.hasPrefix(".config-") && $0.hasSuffix(".tmp") &&
                    $0 != malformedTemp.lastPathComponent
            }
        check(remainingTemps.count == 3,
              "one recovery pass did not enforce the orphan cleanup bound")
        _ = try orphanStore.load()
        remainingTemps = try FileManager.default.contentsOfDirectory(
            atPath: orphanDirectory.path).filter {
                $0.hasPrefix(".config-") && $0.hasSuffix(".tmp") &&
                    $0 != malformedTemp.lastPathComponent
            }
        check(remainingTemps.isEmpty &&
              FileManager.default.fileExists(atPath: malformedTemp.path),
              "bounded recovery did not remove only exact orphan temp names")

        for (index, stage) in TLConfigurationSaveStage.allCases.enumerated() {
            let url = temporary.appendingPathComponent(
                "SaveCrash\(index)/config.json")
            try writeProtectedConfiguration(saveFaultOld, to: url)
            let child = try storeTestProcess(arguments: [
                "--store-test-crash-save", url.path, stage.rawValue,
                saveFaultShare.id.uuidString,
            ])
            child.waitUntilExit()
            check(child.terminationReason == .exit &&
                  child.terminationStatus == 91,
                  "save-stage crash helper did not stop at the requested stage")
            var expected = saveFaultOld
            if stage == .directoryOpen || stage == .directorySync {
                expected.shares[0].desiredState = .stopped
            }
            let restarted = TLProductStore(configurationURL: url)
            try check(try restarted.load() == expected,
                      "save-stage crash exposed a torn or wrong configuration")
            let crashTemps = try FileManager.default.contentsOfDirectory(
                atPath: url.deletingLastPathComponent().path).filter {
                    $0.hasPrefix(".config-") && $0.hasSuffix(".tmp")
                }
            check(crashTemps.isEmpty,
                  "restart did not remove a save-stage orphan temp")
        }

        let concurrentURL = temporary.appendingPathComponent(
            "ConcurrentWriters/config.json")
        try writeProtectedConfiguration(
            TLProductConfiguration(), to: concurrentURL)
        let holderInput = Pipe()
        let holderOutput = Pipe()
        let holder = try storeTestProcess(
            arguments: ["--store-test-hold-config-lock", concurrentURL.path],
            standardInput: holderInput, standardOutput: holderOutput)
        storeTestAwaitSignal(
            holderOutput.fileHandleForReading.fileDescriptor,
            0x4c, "the holder took the configuration lock")

        // Each writer says when it found the lock held and is about to wait
        // for it, so both are waiting on the holder before it lets go.
        var writerProcesses: [Process] = []
        var writerInputs: [Pipe] = []
        var writerOutputs: [Pipe] = []
        for index in 0..<2 {
            let input = Pipe()
            let output = Pipe()
            let contended = Pipe()
            let process = try storeTestProcess(
                arguments: [
                    "--store-test-blocked-add", concurrentURL.path,
                    shared.path, "Concurrent \(index)",
                    String(30_100 + index),
                ],
                standardInput: input, standardOutput: output,
                standardError: contended)
            storeTestAwaitSignal(
                contended.fileHandleForReading.fileDescriptor,
                0x53, "a configuration writer found the lock held")
            writerProcesses.append(process)
            writerInputs.append(input)
            writerOutputs.append(output)
        }
        // A writer waiting in the lock sends nothing, so nothing here can
        // see it wait. That the lock holds the writers is shown by each
        // finding it held, by one writer at a time reaching its save, and
        // by both changes being kept.
        storeTestWriteSignal(
            holderInput.fileHandleForWriting.fileDescriptor, 0x52)
        holder.waitUntilExit()
        check(holder.terminationStatus == 0,
              "configuration lock holder failed")

        // The first writer to take the lock holds it inside its save, so
        // the other cannot reach its own save until it is let go.
        var readyPoll = writerOutputs.map {
            pollfd(
                fd: $0.fileHandleForReading.fileDescriptor,
                events: Int16(POLLIN), revents: 0)
        }
        let readyResult = readyPoll.withUnsafeMutableBufferPointer {
            Darwin.poll(
                $0.baseAddress, nfds_t($0.count),
                Int32(testHangGuardSeconds * 1_000))
        }
        let readyIndices = readyPoll.indices.filter {
            readyPoll[$0].revents & Int16(POLLIN) != 0
        }
        check(readyResult == 1 && readyIndices.count == 1,
              "two configuration writers entered one save critical section")
        let firstWriter = readyIndices[0]
        storeTestReadSignal(
            writerOutputs[firstWriter].fileHandleForReading.fileDescriptor)
        storeTestWriteSignal(
            writerInputs[firstWriter].fileHandleForWriting.fileDescriptor,
            0x52)
        writerProcesses[firstWriter].waitUntilExit()
        check(writerProcesses[firstWriter].terminationStatus == 0,
              "first serialized configuration writer failed")
        let secondWriter = firstWriter == 0 ? 1 : 0
        storeTestAwaitSignal(
            writerOutputs[secondWriter].fileHandleForReading.fileDescriptor,
            0x4c, "the second configuration writer reached its save")
        storeTestWriteSignal(
            writerInputs[secondWriter].fileHandleForWriting.fileDescriptor,
            0x52)
        writerProcesses[secondWriter].waitUntilExit()
        check(writerProcesses[secondWriter].terminationStatus == 0,
              "second serialized configuration writer failed")
        try check(
            try TLProductStore(configurationURL: concurrentURL).load()
                .shares.map(\.name).sorted() == [
                    "Concurrent 0", "Concurrent 1",
                ],
            "serialized writers did not preserve both nonconflicting changes")

        let boundedShares = (0..<TLProductStore.maximumShares).map { index in
            TLShareDefinition(
                id: uuid(UInt64(10_000 + index)),
                name: String(format: "Bounded Share %03d", index),
                path: shared.path, port: UInt16(20_000 + index),
                readOnly: true)
        }
        let boundedURL = temporary.appendingPathComponent(
            "BoundedShares/config.json")
        try writeProtectedConfiguration(
            TLProductConfiguration(
                version: 7, shares: Array(boundedShares.dropLast())),
            to: boundedURL)
        let boundedStore = TLProductStore(configurationURL: boundedURL)
        _ = try boundedStore.addShare(
            name: boundedShares.last!.name, path: shared.path,
            port: boundedShares.last!.port, readOnly: true)
        try check(
            try boundedStore.load().shares.count ==
                TLProductStore.maximumShares,
            "exactly 128 shares were not accepted")
        do {
            _ = try boundedStore.addShare(
                name: "Bounded Share 128", path: shared.path,
                port: 20_128, readOnly: true)
            fatalError("share creation accepted a 129th share")
        } catch TLProductError.invalidConfiguration { }
        do {
            _ = try boundedStore.addShare(
                name: nil, path: shared.path, port: 20_128, readOnly: true)
            fatalError("Agent naming accepted a 129th share")
        } catch TLProductError.invalidConfiguration { }

        // The file bound is sized to the advertised capacities, so a valid
        // configuration never reaches it and a browse or connect never fails
        // for want of room: 128 shares with 64 KiB bookmarks, 128 trust
        // records of which 64 are active with full 128-row catalogs and 8
        // route hints, all pretty-printed, load and save under the bound
        // while encoding to more than 1 MiB.
        let capacityDate = Date(timeIntervalSince1970: 1_700_000_000)
        let largeBookmark = Data(
            repeating: 0x42, count: TLProductStore.maximumShareBookmarkBytes)
        let capacityShares = (0..<TLProductStore.maximumShares).map { index in
            TLShareDefinition(
                id: uuid(30_000 + UInt64(index)),
                name: String(format: "Capacity Share %03d", index),
                path: shared.path, port: UInt16(22_000 + index),
                readOnly: true, agentBookmark: largeBookmark)
        }
        let fullCatalog = (0..<TLProductStore.maximumCatalogShares).map { index in
            TLPeerCatalogShare(
                id: uuid(40_000 + UInt64(index)),
                name: String(
                    repeating: "n",
                    count: TLProductStore.maximumCatalogShareNameBytes),
                port: UInt16(19_820 + index), access: .readWrite,
                desiredState: .running, available: false,
                unavailableReason: String(
                    repeating: "r",
                    count: TLProductStore.maximumCatalogUnavailableReasonBytes))
        }
        let fullRoutes = (0..<TLProductStore.maximumRouteHintsPerPeer).map { index in
            TLPeerRouteHint(
                host: String(repeating: "h", count: 240) + ".local",
                controlPort: 19_819, directAddress: "10.0.20.\(index + 10)",
                rdmaDevice: "rdma_en\(index)",
                authenticatedAt: capacityDate.addingTimeInterval(
                    TimeInterval(index)))
        }
        let capacityTrusts = try (0..<TLProductStore.maximumPeerTrusts).map {
            index -> TLPeerTrust in
            let active = index < TLProductStore.maximumActivePeerTrusts
            return TLPeerTrust(
                id: uuid(50_000 + UInt64(index)),
                fingerprint: try fingerprint(UInt64(1_000 + index)),
                displayName: String(repeating: "d", count: 60),
                state: active ? .active : .revoked,
                createdAt: capacityDate,
                activatedAt: capacityDate.addingTimeInterval(10),
                revokedAt: active ? nil : capacityDate.addingTimeInterval(20),
                remoteRevocationAcknowledgedAt:
                    active ? nil : capacityDate.addingTimeInterval(30),
                routeHints: fullRoutes,
                hardwareModel: String(
                    repeating: "m",
                    count: TLProductStore.maximumHardwareModelBytes),
                lastCatalog: active
                    ? TLPeerCatalogSnapshot(
                        observedAt: capacityDate, shares: fullCatalog)
                    : nil)
        }
        // Every active trust carries its complete activation transcript,
        // as validation demands; 64 of the 128 transaction slots are used.
        let capacityLocalFingerprint = try fingerprint("f")
        let capacityTransactions = capacityTrusts
            .filter { $0.state == .active }
            .enumerated().map { index, trust in
                trustTransaction(
                    for: trust, transactionID: uuid(60_000 + UInt64(index)),
                    localFingerprint: capacityLocalFingerprint,
                    proofSeed: 70_000 + UInt64(index) * 4, complete: true)
            }
        let capacityConfiguration = TLProductConfiguration(
            version: 7, shares: capacityShares, peerTrusts: capacityTrusts,
            peerTrustTransactions: capacityTransactions)
        let capacityEncoder = JSONEncoder()
        capacityEncoder.outputFormatting = [
            .prettyPrinted, .sortedKeys, .withoutEscapingSlashes,
        ]
        let capacityBytes = try capacityEncoder.encode(capacityConfiguration).count
        check(
            capacityBytes > 1024 * 1024 &&
                capacityBytes <= TLProductStore.maximumConfigurationBytes,
            "the configuration bound is not sized to the advertised capacities (\(capacityBytes) bytes)")
        let capacityURL = temporary.appendingPathComponent(
            "CapacityConfiguration/config.json")
        try writeProtectedConfiguration(capacityConfiguration, to: capacityURL)
        let capacityStore = TLProductStore(configurationURL: capacityURL)
        let loadedCapacity = try capacityStore.load()
        check(
            loadedCapacity.shares.count == TLProductStore.maximumShares &&
                loadedCapacity.peerTrusts.count ==
                    TLProductStore.maximumPeerTrusts &&
                loadedCapacity.peerTrusts.filter { $0.lastCatalog != nil }
                    .count == TLProductStore.maximumActivePeerTrusts,
            "a configuration at the advertised capacities did not load")
        // A mutation at capacity saves: the write bound is the read bound.
        let refreshedCapacity = try capacityStore.recordPeerCatalog(
            id: capacityTrusts[0].id, catalog: fullCatalog,
            at: capacityDate.addingTimeInterval(60))
        try check(
            refreshedCapacity.lastCatalog?.observedAt ==
                capacityDate.addingTimeInterval(60) &&
                (try capacityStore.load()).peerTrusts[0].lastCatalog?
                    .shares.count == TLProductStore.maximumCatalogShares,
            "a catalog refresh at capacity did not save")
        let oversizedSharesURL = temporary.appendingPathComponent(
            "OversizedShares/config.json")
        try writeProtectedConfiguration(
            TLProductConfiguration(
                version: 7,
                shares: boundedShares + [TLShareDefinition(
                    id: uuid(20_128), name: "Bounded Share 128",
                    path: shared.path, port: 20_128, readOnly: true)]),
            to: oversizedSharesURL)
        do {
            _ = try TLProductStore(
                configurationURL: oversizedSharesURL).load()
            fatalError("configuration validation accepted 129 shares")
        } catch TLProductError.invalidConfiguration { }

        let untrustedServer = try TLProductCommands.serverConfiguration(
            for: share, trustedPeers: [])
        check(untrustedServer.peers.isEmpty,
              "share without trust cold-starts with an empty authenticated allow-list and no direct link")

        let firstFingerprint = try fingerprint("a")
        let secondFingerprint = try fingerprint("b")
        let tcpOnlyTrustID = uuid(99)
        let tcpOnlyServer = try TLProductCommands.serverConfiguration(
            for: share, trustedPeers: [TLServerPeerTrust(
                trustID: tcpOnlyTrustID, fingerprint: firstFingerprint,
                rdmaDevice: nil)])
        check(tcpOnlyServer.peers == [.init(
                trustID: tcpOnlyTrustID, fingerprint: firstFingerprint.rawValue,
                rdmaDevice: "")],
              "a trusted peer without a local device remains authorized for authenticated TCP")
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let activatedAt = createdAt.addingTimeInterval(10)
        let revokedAt = activatedAt.addingTimeInterval(10)
        let acknowledgedAt = revokedAt.addingTimeInterval(10)
        let route = TLPeerRouteHint(
            host: "peer-a.local", controlPort: 19_820,
            directAddress: "10.0.20.2", rdmaDevice: "rdma_en3",
            authenticatedAt: activatedAt)
        let preparedRoute = TLPeerRouteHint(
            host: "prepared.local", controlPort: 19_819,
            directAddress: "10.0.20.4", rdmaDevice: "rdma_en5",
            authenticatedAt: createdAt)
        let pendingRoute = TLPeerRouteHint(
            host: "pending.local", controlPort: 19_819,
            directAddress: "10.0.20.5", rdmaDevice: "rdma_en6",
            authenticatedAt: createdAt)
        let revokedEpoch = TLPeerTrust(
            id: uuid(1), fingerprint: firstFingerprint,
            displayName: "Studio", state: .revoked,
            createdAt: createdAt, activatedAt: activatedAt,
            revokedAt: revokedAt,
            remoteRevocationAcknowledgedAt: acknowledgedAt,
            routeHints: [route])
        let activeEpoch = TLPeerTrust(
            id: uuid(2), fingerprint: firstFingerprint,
            displayName: "Studio", state: .active,
            createdAt: acknowledgedAt, activatedAt: acknowledgedAt,
            routeHints: [route])
        let secondActive = TLPeerTrust(
            id: uuid(3), fingerprint: secondFingerprint,
            displayName: "Laptop", state: .active,
            createdAt: createdAt, activatedAt: activatedAt,
            routeHints: [
                TLPeerRouteHint(
                    host: "laptop.local", controlPort: 19_821,
                    directAddress: "10.0.20.3", rdmaDevice: "rdma_en4",
                    authenticatedAt: activatedAt),
                TLPeerRouteHint(
                    host: "laptop.local", controlPort: 19_821,
                    directAddress: nil, rdmaDevice: nil,
                    authenticatedAt: activatedAt.addingTimeInterval(60)),
            ])
        let prepared = TLPeerTrust(
            id: uuid(4), fingerprint: try fingerprint("c"),
            displayName: "Prepared Mac", state: .prepared,
            createdAt: createdAt, routeHints: [preparedRoute])
        let pending = TLPeerTrust(
            id: uuid(5), fingerprint: try fingerprint("d"),
            displayName: "Pending Mac", state: .activePendingConfirmation,
            createdAt: createdAt, routeHints: [pendingRoute])
        let revoking = TLPeerTrust(
            id: uuid(6), fingerprint: try fingerprint("e"),
            displayName: "Revoking Mac", state: .revoking,
            createdAt: createdAt, activatedAt: activatedAt)
        let configurationLocalFingerprint = try fingerprint("f")
        let activeTransaction = trustTransaction(
            for: activeEpoch, transactionID: uuid(200),
            localFingerprint: configurationLocalFingerprint,
            proofSeed: 201, complete: true)
        let secondActiveTransaction = trustTransaction(
            for: secondActive, transactionID: uuid(210),
            localFingerprint: configurationLocalFingerprint,
            proofSeed: 211, complete: true)
        let preparedTransaction = trustTransaction(
            for: prepared, transactionID: uuid(220),
            localFingerprint: configurationLocalFingerprint,
            proofSeed: 221, complete: false)
        let pendingTransaction = trustTransaction(
            for: pending, transactionID: uuid(230),
            localFingerprint: configurationLocalFingerprint,
            proofSeed: 231, complete: true)
        let trustConfiguration = TLProductConfiguration(
            version: 7, shares: [share, archive], connections: [],
            peerTrusts: [
                revokedEpoch, activeEpoch, secondActive, prepared, pending,
                revoking,
            ],
            peerTrustTransactions: [
                activeTransaction, secondActiveTransaction,
                preparedTransaction, pendingTransaction,
            ])
        let trustURL = temporary.appendingPathComponent(
            "TrustConfig/config.json")
        try writeProtectedConfiguration(trustConfiguration, to: trustURL)
        let trustStore = TLProductStore(configurationURL: trustURL)
        try check(try trustStore.load() == trustConfiguration,
                  "schema-5 peer trust states round trip")
        let exactLifetimeConfiguration = TLProductConfiguration(
            version: 7, peerTrusts: [prepared],
            peerTrustTransactions: [preparedTransaction])
        let exactLifetimeURL = temporary.appendingPathComponent(
            "ExactTrustLifetime/config.json")
        try writeProtectedConfiguration(
            exactLifetimeConfiguration, to: exactLifetimeURL)
        try check(
            try TLProductStore(configurationURL: exactLifetimeURL).load() ==
                exactLifetimeConfiguration,
            "schema 5 rejected the exact five-minute transaction lifetime")

        var lifetimeOverflow = preparedTransaction
        lifetimeOverflow.expiresAt = lifetimeOverflow.createdAt
            .addingTimeInterval(
                TLProductStore.maximumPeerTrustTransactionLifetime + 1)
        try checkRejectedConfiguration(
            TLProductConfiguration(
                version: 7, peerTrusts: [prepared],
                peerTrustTransactions: [lifetimeOverflow]),
            at: temporary.appendingPathComponent(
                "OverflowTrustLifetime/config.json"),
            "schema 5 loaded a transaction lifetime above five minutes")

        var orphanActive = trustConfiguration
        orphanActive.peerTrustTransactions.removeAll {
            $0.trustID == activeEpoch.id
        }
        try checkRejectedConfiguration(
            orphanActive,
            at: temporary.appendingPathComponent("OrphanActive/config.json"),
            "schema 5 authorized an active trust without its transaction")
        var orphanPrepared = trustConfiguration
        orphanPrepared.peerTrustTransactions.removeAll {
            $0.trustID == prepared.id
        }
        try checkRejectedConfiguration(
            orphanPrepared,
            at: temporary.appendingPathComponent("OrphanPrepared/config.json"),
            "schema 5 loaded a prepared trust without its transaction")
        var orphanPending = trustConfiguration
        orphanPending.peerTrustTransactions.removeAll {
            $0.trustID == pending.id
        }
        try checkRejectedConfiguration(
            orphanPending,
            at: temporary.appendingPathComponent("OrphanPending/config.json"),
            "schema 5 loaded a pending trust without its transaction")
        var orphanTransaction = trustConfiguration
        orphanTransaction.peerTrusts.removeAll { $0.id == prepared.id }
        try checkRejectedConfiguration(
            orphanTransaction,
            at: temporary.appendingPathComponent(
                "OrphanTrustTransaction/config.json"),
            "schema 5 loaded a transaction without its trust epoch")

        var incompleteActive = trustConfiguration
        let activeTransactionIndex = incompleteActive.peerTrustTransactions
            .firstIndex { $0.trustID == activeEpoch.id }!
        incompleteActive.peerTrustTransactions[activeTransactionIndex]
            .remoteActivationCommitment = nil
        try checkRejectedConfiguration(
            incompleteActive,
            at: temporary.appendingPathComponent(
                "IncompleteActiveTransaction/config.json"),
            "schema 5 authorized an active trust with an incomplete transcript")
        var completePrepared = trustConfiguration
        let preparedTransactionIndex = completePrepared.peerTrustTransactions
            .firstIndex { $0.trustID == prepared.id }!
        completePrepared.peerTrustTransactions[preparedTransactionIndex]
            .localPreparationReceipt = uuid(240)
        completePrepared.peerTrustTransactions[preparedTransactionIndex]
            .remotePreparationReceipt = uuid(241)
        completePrepared.peerTrustTransactions[preparedTransactionIndex]
            .localActivationCommitment = uuid(242)
        completePrepared.peerTrustTransactions[preparedTransactionIndex]
            .remoteActivationCommitment = uuid(243)
        try checkRejectedConfiguration(
            completePrepared,
            at: temporary.appendingPathComponent(
                "CompletePreparedTransaction/config.json"),
            "schema 5 kept a completed transaction in prepared state")

        let revokedTransaction = trustTransaction(
            for: revokedEpoch, transactionID: uuid(250),
            localFingerprint: configurationLocalFingerprint,
            proofSeed: 251, complete: true)
        var transactionOnRevoked = trustConfiguration
        transactionOnRevoked.peerTrustTransactions.append(revokedTransaction)
        try checkRejectedConfiguration(
            transactionOnRevoked,
            at: temporary.appendingPathComponent(
                "RevokedActivationTransaction/config.json"),
            "schema 5 retained an activation transaction on a revoked tombstone")
        let revokingTransaction = trustTransaction(
            for: revoking, transactionID: uuid(260),
            localFingerprint: configurationLocalFingerprint,
            proofSeed: 261, complete: true)
        var transactionOnRevoking = trustConfiguration
        transactionOnRevoking.peerTrustTransactions.append(revokingTransaction)
        try checkRejectedConfiguration(
            transactionOnRevoking,
            at: temporary.appendingPathComponent(
                "RevokingActivationTransaction/config.json"),
            "schema 5 retained an activation transaction during revocation")
        try check(try trustStore.activePeerTrust(id: activeEpoch.id) == activeEpoch,
                  "new trust epoch is active")
        do {
            _ = try trustStore.activePeerTrust(id: revokedEpoch.id)
            fatalError("revoked trust epoch authorized")
        } catch TLProductError.invalidConfiguration { }
        // A credential pass revalidates its trust under the configuration
        // lock and stops waiting on a holder that never lets go once the
        // pass ends; `giveUp` is asked only while the lock is held.
        let heldConfigurationLock = open(
            trustURL.deletingLastPathComponent()
                .appendingPathComponent(".config.lock").path,
            O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o600))
        check(heldConfigurationLock >= 0 &&
                  flock(heldConfigurationLock, LOCK_EX) == 0,
              "the test could not hold the configuration lock")
        var lockedAsks = 0
        do {
            _ = try trustStore.activePeerTrust(
                id: activeEpoch.id,
                givingUpWhen: { lockedAsks += 1; return lockedAsks == 3 })
            fatalError("a trust lookup outwaited the pass that asked for it")
        } catch TLProductError.system(let detail) {
            check(detail == "The RotorFS configuration stayed locked." &&
                      lockedAsks == 3,
                  "a trust lookup gives up on a held configuration lock when its pass ends")
        }
        flock(heldConfigurationLock, LOCK_UN)
        close(heldConfigurationLock)
        try check(try trustStore.activePeerTrust(
            id: activeEpoch.id, givingUpWhen: { true }) == activeEpoch,
                  "a trust lookup takes a free configuration lock without asking to give up")
        let writablePeers = try trustStore.authorizedPeers(
            for: share.id)
        let readOnlyPeers = try trustStore.authorizedPeers(
            for: archive.id)
        check(
            writablePeers.map(\.fingerprint) == [
                firstFingerprint, secondFingerprint,
            ] && writablePeers.map(\.trustID) == [
                activeEpoch.id, secondActive.id,
            ] && writablePeers.map(\.rdmaDevice) == [
                "rdma_en3", "rdma_en4",
            ] && readOnlyPeers == writablePeers,
            "active trust epochs carry distinct current local RDMA devices to every share")
        let writablePeerServer = try TLProductCommands.serverConfiguration(
            for: share, trustedPeers: writablePeers)
        let readOnlyPeerServer = try TLProductCommands.serverConfiguration(
            for: archive, trustedPeers: readOnlyPeers)
        check(
            !writablePeerServer.readOnly && readOnlyPeerServer.readOnly &&
                readOnlyPeers.map(\.fingerprint) == [
                firstFingerprint, secondFingerprint,
            ], "TLShareDefinition.readOnly is the sole server access source")
        let peerTrustsBeforeAccessChange = try trustStore.load().peerTrusts
        let writableArchive = try trustStore.setShareAccess(
            id: archive.id, access: TLShareAccess.readWrite)
        try check(!writableArchive.readOnly &&
              (try trustStore.load().peerTrusts) == peerTrustsBeforeAccessChange,
              "share access mutation changes only the local share")
        let readOnlyArchive = try trustStore.setShareAccess(
            id: archive.id, access: TLShareAccess.readOnly)
        check(readOnlyArchive.readOnly,
              "share access mutation persists read-only as the sole source")

        var duplicateID = trustConfiguration
        duplicateID.peerTrusts[1].id = duplicateID.peerTrusts[0].id
        try checkRejectedConfiguration(
            duplicateID,
            at: temporary.appendingPathComponent("DuplicateTrustID/config.json"),
            "duplicate trust epoch ID loaded")
        var duplicateUnfinishedFingerprint = trustConfiguration
        duplicateUnfinishedFingerprint.peerTrusts[3].fingerprint = firstFingerprint
        try checkRejectedConfiguration(
            duplicateUnfinishedFingerprint,
            at: temporary.appendingPathComponent(
                "DuplicateLiveFingerprint/config.json"),
            "multiple unfinished epochs for one fingerprint loaded")
        var missingActivation = trustConfiguration
        missingActivation.peerTrusts[1].activatedAt = nil
        try checkRejectedConfiguration(
            missingActivation,
            at: temporary.appendingPathComponent("MissingActivation/config.json"),
            "active trust without activation date loaded")
        var earlyAcknowledgement = trustConfiguration
        earlyAcknowledgement.peerTrusts[0]
            .remoteRevocationAcknowledgedAt = activatedAt
        try checkRejectedConfiguration(
            earlyAcknowledgement,
            at: temporary.appendingPathComponent("EarlyRevocationAck/config.json"),
            "revocation acknowledgement before revocation loaded")
        var tooManyRoutes = trustConfiguration
        tooManyRoutes.peerTrusts[1].routeHints = (0...8).map { index in
            TLPeerRouteHint(
                host: "route\(index).local",
                controlPort: UInt16(20_000 + index), directAddress: nil,
                rdmaDevice: nil, authenticatedAt: activatedAt)
        }
        try checkRejectedConfiguration(
            tooManyRoutes,
            at: temporary.appendingPathComponent("TooManyRoutes/config.json"),
            "peer trust route bound was exceeded")
        var duplicateRoutes = trustConfiguration
        duplicateRoutes.peerTrusts[1].routeHints = [route, route]
        try checkRejectedConfiguration(
            duplicateRoutes,
            at: temporary.appendingPathComponent("DuplicateRoutes/config.json"),
            "duplicate peer route loaded")

        let tooManyRecords = try (0...TLProductStore.maximumPeerTrusts).map {
            index in
            TLPeerTrust(
                id: uuid(UInt64(1_000 + index)),
                fingerprint: try fingerprint(UInt64(1_000 + index)),
                displayName: "Revoked \(index)", state: .revoked,
                createdAt: createdAt, activatedAt: activatedAt,
                revokedAt: revokedAt)
        }
        try checkRejectedConfiguration(
            TLProductConfiguration(
                version: 7, shares: [share], connections: [],
                peerTrusts: tooManyRecords),
            at: temporary.appendingPathComponent("TooManyTrusts/config.json"),
            "peer trust record bound was exceeded")
        let tooManyActive = try (0...TLProductStore.maximumActivePeerTrusts).map {
            index in
            TLPeerTrust(
                id: uuid(UInt64(2_000 + index)),
                fingerprint: try fingerprint(UInt64(2_000 + index)),
                displayName: "Active \(index)", state: .active,
                createdAt: createdAt, activatedAt: activatedAt)
        }
        let tooManyActiveTransactions = tooManyActive.enumerated().map {
            index, trust in
            trustTransaction(
                for: trust,
                transactionID: uuid(UInt64(40_000 + index)),
                localFingerprint: configurationLocalFingerprint,
                proofSeed: UInt64(50_000 + index * 4), complete: true)
        }
        try checkRejectedConfiguration(
            TLProductConfiguration(
                version: 7, shares: [share], connections: [],
                peerTrusts: tooManyActive,
                peerTrustTransactions: tooManyActiveTransactions),
            at: temporary.appendingPathComponent("TooManyActive/config.json"),
            "active peer bound was exceeded")

        let remoteMount = TLRemoteMountDefinition(
            id: uuid(50), peerTrustID: activeEpoch.id,
            remoteShareID: uuid(51),
            cachedPeerName: "Studio", cachedShareName: "Files",
            cachedPort: 19_820, cachedAccess: .readWrite,
            catalogObservedAt: acknowledgedAt)
        let remoteConfiguration = TLProductConfiguration(
            version: 7, shares: [share], connections: [remoteMount],
            peerTrusts: [revokedEpoch, activeEpoch],
            peerTrustTransactions: [activeTransaction])
        let remoteURL = temporary.appendingPathComponent(
            "RemoteConfig/config.json")
        try writeProtectedConfiguration(remoteConfiguration, to: remoteURL)
        try check(
            try TLProductStore(configurationURL: remoteURL).load() ==
                remoteConfiguration,
            "remote mount persists trust epoch and remote share identity")
        var duplicateRemoteShare = remoteConfiguration
        var secondMount = remoteMount
        secondMount.id = uuid(52)
        duplicateRemoteShare.connections.append(secondMount)
        try checkRejectedConfiguration(
            duplicateRemoteShare,
            at: temporary.appendingPathComponent(
                "DuplicateRemoteShare/config.json"),
            "one remote share was saved twice for the same trust epoch")
        var revokedRemote = remoteConfiguration
        revokedRemote.connections[0].peerTrustID = revokedEpoch.id
        let revokedRemoteURL = temporary.appendingPathComponent(
            "RevokedRemote/config.json")
        try writeProtectedConfiguration(revokedRemote, to: revokedRemoteURL)
        try check(
            try TLProductStore(configurationURL: revokedRemoteURL).load() ==
                revokedRemote,
            "saved remote mount remains bound to its revoked trust epoch")
        var preparedRemote = remoteConfiguration
        preparedRemote.peerTrusts.append(prepared)
        preparedRemote.peerTrustTransactions.append(preparedTransaction)
        preparedRemote.connections[0].peerTrustID = prepared.id
        try checkRejectedConfiguration(
            preparedRemote,
            at: temporary.appendingPathComponent(
                "PreparedRemote/config.json"),
            "saved remote mount referenced a never-active trust epoch")

        let localFingerprint = try fingerprint("8")
        let cancellableURL = temporary.appendingPathComponent(
            "CancellableTrust/config.json")
        let cancellableStore = TLProductStore(
            configurationURL: cancellableURL)
        let cancellableCreatedAt = Date(timeIntervalSince1970: 1_709_000_000)
        let cancellableTransaction = TLPeerTrustTransaction(
            transactionID: uuid(4_000), trustID: uuid(4_001),
            localFingerprint: localFingerprint, localName: "Local Mac",
            peerFingerprint: firstFingerprint, peerName: "Cancellable Peer",
            physicalAddress: "10.0.20.40",
            peerLinkLayerAddress: "36:a0:02:0c:0d:40",
            bridgeMember: "en40", rdmaDevice: "rdma_en40",
            peerRDMACertificateFingerprint: firstFingerprint,
            physicalProofChallenge: String(repeating: "4", count: 64),
            localPreparationReceipt: nil,
            remotePreparationReceipt: nil,
            localActivationCommitment: nil,
            remoteActivationCommitment: nil,
            createdAt: cancellableCreatedAt,
            expiresAt: cancellableCreatedAt.addingTimeInterval(300))
        let cancellableRoute = TLPeerRouteHint(
            host: "cancellable.local", controlPort: 19_819,
            directAddress: cancellableTransaction.physicalAddress,
            rdmaDevice: cancellableTransaction.rdmaDevice,
            authenticatedAt: cancellableCreatedAt)
        do {
            _ = try cancellableStore.preparePeerTrustTransaction(
                cancellableTransaction, routeHint: cancellableRoute,
                at: cancellableCreatedAt,
                beforeCommit: { throw StoreCommitCancellation.requested })
            fatalError("cancelled trust preparation was persisted")
        } catch StoreCommitCancellation.requested { }
        try check(
            try cancellableStore.load().peerTrustTransactions.isEmpty,
            "cancelled trust preparation changed durable state")
        var cancellationLockChecks = 0
        _ = try cancellableStore.preparePeerTrustTransaction(
            cancellableTransaction, routeHint: cancellableRoute,
            at: cancellableCreatedAt,
            beforeCommit: {
                checkStoreLockHeld(cancellableURL)
                cancellationLockChecks += 1
            })
        _ = try cancellableStore.preparePeerTrust(
            id: cancellableTransaction.trustID,
            fingerprint: cancellableTransaction.peerFingerprint,
            displayName: cancellableTransaction.peerName,
            routeHint: cancellableRoute,
            at: cancellableCreatedAt.addingTimeInterval(1),
            beforeCommit: {
                checkStoreLockHeld(cancellableURL)
                cancellationLockChecks += 1
            })
        var receiptTransaction = cancellableTransaction
        receiptTransaction.localPreparationReceipt = uuid(4_002)
        do {
            _ = try cancellableStore.upsertPeerTrustTransaction(
                receiptTransaction,
                at: cancellableCreatedAt.addingTimeInterval(2),
                beforeCommit: { throw StoreCommitCancellation.requested })
            fatalError("cancelled trust receipt was persisted")
        } catch StoreCommitCancellation.requested { }
        try check(
            try cancellableStore.load().peerTrustTransactions == [
                cancellableTransaction,
            ],
            "cancelled trust receipt changed the prepared transaction")
        receiptTransaction = try cancellableStore.upsertPeerTrustTransaction(
            receiptTransaction,
            at: cancellableCreatedAt.addingTimeInterval(2),
            beforeCommit: {
                checkStoreLockHeld(cancellableURL)
                cancellationLockChecks += 1
            })
        receiptTransaction.remotePreparationReceipt = uuid(4_003)
        receiptTransaction = try cancellableStore
            .upsertPeerTrustTransaction(
                receiptTransaction,
                at: cancellableCreatedAt.addingTimeInterval(3),
                beforeCommit: {
                    checkStoreLockHeld(cancellableURL)
                    cancellationLockChecks += 1
                })
        var firstCommitment = receiptTransaction
        firstCommitment.localActivationCommitment = uuid(4_004)
        do {
            _ = try cancellableStore.upsertPeerTrustTransaction(
                firstCommitment,
                at: cancellableCreatedAt.addingTimeInterval(4),
                beforeCommit: { throw StoreCommitCancellation.requested })
            fatalError("cancelled first activation commitment was persisted")
        } catch StoreCommitCancellation.requested { }
        firstCommitment = try cancellableStore.upsertPeerTrustTransaction(
            firstCommitment,
            at: cancellableCreatedAt.addingTimeInterval(4),
            beforeCommit: {
                checkStoreLockHeld(cancellableURL)
                cancellationLockChecks += 1
            })
        let repeatedFirstCommitment = try cancellableStore
            .upsertPeerTrustTransaction(
                firstCommitment,
                at: cancellableCreatedAt.addingTimeInterval(5),
                beforeCommit: { throw StoreCommitCancellation.requested })
        check(repeatedFirstCommitment == firstCommitment &&
              cancellationLockChecks == 5,
              "cancellation did not stop before or converge after commitment")

        let commitCancellationURL = temporary.appendingPathComponent(
            "CommitCancellation/config.json")
        let commitCancellationStore = TLProductStore(
            configurationURL: commitCancellationURL)
        var commitCancellationTransaction = cancellableTransaction
        commitCancellationTransaction.transactionID = uuid(4_100)
        commitCancellationTransaction.trustID = uuid(4_101)
        commitCancellationTransaction.localPreparationReceipt = uuid(4_102)
        commitCancellationTransaction.remotePreparationReceipt = uuid(4_103)
        _ = try commitCancellationStore.preparePeerTrustTransaction(
            commitCancellationTransaction, routeHint: cancellableRoute,
            at: cancellableCreatedAt, beforeCommit: { })
        var completeCommit = commitCancellationTransaction
        completeCommit.localActivationCommitment = uuid(4_104)
        completeCommit.remoteActivationCommitment = uuid(4_105)
        do {
            _ = try commitCancellationStore.commitPeerTrustActivation(
                completeCommit,
                at: cancellableCreatedAt.addingTimeInterval(1),
                beforeCommit: { throw StoreCommitCancellation.requested })
            fatalError("cancelled activation commit was persisted")
        } catch StoreCommitCancellation.requested { }
        try check(
            try commitCancellationStore.peerTrust(
                id: completeCommit.trustID).state == .prepared,
            "cancelled activation commit changed the trust state")
        let committedAfterCancellation = try commitCancellationStore
            .commitPeerTrustActivation(
                completeCommit,
                at: cancellableCreatedAt.addingTimeInterval(1),
                beforeCommit: {
                    checkStoreLockHeld(commitCancellationURL)
                })
        let repeatedCommitAfterCancellation = try commitCancellationStore
            .commitPeerTrustActivation(
                completeCommit,
                at: cancellableCreatedAt.addingTimeInterval(2),
                beforeCommit: { throw StoreCommitCancellation.requested })
        let preparedAfterCommit = try commitCancellationStore
            .preparePeerTrustTransaction(
                completeCommit, routeHint: cancellableRoute,
                at: cancellableCreatedAt.addingTimeInterval(2),
                beforeCommit: { throw StoreCommitCancellation.requested })
        check(committedAfterCancellation == repeatedCommitAfterCancellation &&
              preparedAfterCommit.transaction == completeCommit &&
              preparedAfterCommit.peer.state == .activePendingConfirmation,
              "committed activation retry did not ignore later cancellation")

        let recoveryCancellationURL = temporary.appendingPathComponent(
            "RecoveryCancellation/config.json")
        let recoveryCancellationStore = TLProductStore(
            configurationURL: recoveryCancellationURL)
        var recoveryCancellationTransaction = commitCancellationTransaction
        recoveryCancellationTransaction.transactionID = uuid(4_200)
        recoveryCancellationTransaction.trustID = uuid(4_201)
        recoveryCancellationTransaction.expiresAt = cancellableCreatedAt
            .addingTimeInterval(5)
        _ = try recoveryCancellationStore.preparePeerTrustTransaction(
            recoveryCancellationTransaction, routeHint: cancellableRoute,
            at: cancellableCreatedAt, beforeCommit: { })
        var completeRecovery = recoveryCancellationTransaction
        completeRecovery.localActivationCommitment = uuid(4_204)
        completeRecovery.remoteActivationCommitment = uuid(4_205)
        let recoveryCommitDate = recoveryCancellationTransaction.expiresAt
            .addingTimeInterval(1)
        do {
            _ = try recoveryCancellationStore.recoverPeerTrustActivation(
                completeRecovery, at: recoveryCommitDate,
                beforeCommit: { throw StoreCommitCancellation.requested })
            fatalError("cancelled recovery commitment was persisted")
        } catch StoreCommitCancellation.requested { }
        try check(
            try recoveryCancellationStore.peerTrust(
                id: completeRecovery.trustID).state == .prepared,
            "cancelled recovery commitment changed the trust state")
        let recoveredAfterCancellation = try recoveryCancellationStore
            .recoverPeerTrustActivation(
                completeRecovery, at: recoveryCommitDate,
                beforeCommit: {
                    checkStoreLockHeld(recoveryCancellationURL)
                })
        let repeatedRecoveryAfterCancellation = try recoveryCancellationStore
            .recoverPeerTrustActivation(
                completeRecovery,
                at: recoveryCommitDate.addingTimeInterval(1),
                beforeCommit: { throw StoreCommitCancellation.requested })
        check(recoveredAfterCancellation == repeatedRecoveryAfterCancellation,
              "recovered commitment retry did not ignore later cancellation")

        let blockedCancellationURL = temporary.appendingPathComponent(
            "BlockedTrustCancellation/config.json")
        let blockedCancellationStore = TLProductStore(
            configurationURL: blockedCancellationURL)
        var blockedCancellationTransaction = cancellableTransaction
        blockedCancellationTransaction.transactionID = uuid(4_300)
        blockedCancellationTransaction.trustID = uuid(4_301)
        _ = try blockedCancellationStore.preparePeerTrustTransaction(
            blockedCancellationTransaction, routeHint: cancellableRoute,
            at: cancellableCreatedAt, beforeCommit: { })
        let blockedPreparedTransaction = blockedCancellationTransaction
        blockedCancellationTransaction.localPreparationReceipt = uuid(4_302)
        let blockedTransactionURL = temporary.appendingPathComponent(
            "blocked-transaction.json")
        try JSONEncoder().encode(blockedCancellationTransaction).write(
            to: blockedTransactionURL)
        let blockedCancellationMarker = temporary.appendingPathComponent(
            "blocked-cancellation-requested")
        let cancellationHolderInput = Pipe()
        let cancellationHolderOutput = Pipe()
        let cancellationHolder = try storeTestProcess(
            arguments: [
                "--store-test-hold-config-lock", blockedCancellationURL.path,
            ],
            standardInput: cancellationHolderInput,
            standardOutput: cancellationHolderOutput)
        storeTestAwaitSignal(
            cancellationHolderOutput.fileHandleForReading.fileDescriptor,
            0x4c, "the holder took the configuration lock")
        // The cancellation is raised only once the writer has found the
        // lock held and waits for it.
        let cancelledWriterOutput = Pipe()
        let cancelledWriter = try storeTestProcess(
            arguments: [
                "--store-test-cancel-upsert", blockedCancellationURL.path,
                blockedTransactionURL.path, blockedCancellationMarker.path,
            ], standardOutput: cancelledWriterOutput)
        storeTestAwaitSignal(
            cancelledWriterOutput.fileHandleForReading.fileDescriptor,
            0x53, "the cancelled writer found the lock held")
        try Data("cancel".utf8).write(to: blockedCancellationMarker)
        storeTestWriteSignal(
            cancellationHolderInput.fileHandleForWriting.fileDescriptor,
            0x52)
        cancellationHolder.waitUntilExit()
        cancelledWriter.waitUntilExit()
        check(cancellationHolder.terminationStatus == 0 &&
              cancelledWriter.terminationStatus == 0,
              "blocked cancellation helpers failed")
        try check(
            try blockedCancellationStore.load().peerTrustTransactions == [
                blockedPreparedTransaction,
            ],
            "cancellation while blocked on the lock persisted new evidence")

        var smallerTransaction = cancellableTransaction
        smallerTransaction.transactionID = uuid(5_000)
        smallerTransaction.trustID = uuid(5_001)
        smallerTransaction.physicalProofChallenge = String(
            repeating: "5", count: 64)
        var largerTransaction = cancellableTransaction
        largerTransaction.transactionID = uuid(5_100)
        largerTransaction.trustID = uuid(5_101)
        largerTransaction.physicalProofChallenge = String(
            repeating: "6", count: 64)
        // Which of two simultaneous requests wins is
        // checkPeerTrustApprovalArbitration's; once one side holds an
        // activation commitment there is nothing left to arbitrate.
        let committedArbitrationURL = temporary.appendingPathComponent(
            "CommittedArbitration/config.json")
        let committedArbitration = TLProductStore(
            configurationURL: committedArbitrationURL)
        _ = try committedArbitration.preparePeerTrustTransaction(
            largerTransaction, routeHint: cancellableRoute,
            at: cancellableCreatedAt, beforeCommit: { })
        var committedLarger = largerTransaction
        committedLarger.localPreparationReceipt = uuid(5_102)
        committedLarger.remotePreparationReceipt = uuid(5_103)
        committedLarger.localActivationCommitment = uuid(5_104)
        _ = try committedArbitration.upsertPeerTrustTransaction(
            committedLarger,
            at: cancellableCreatedAt.addingTimeInterval(1),
            beforeCommit: { })
        do {
            _ = try committedArbitration.preparePeerTrustTransaction(
                smallerTransaction, routeHint: cancellableRoute,
                at: cancellableCreatedAt.addingTimeInterval(1),
                beforeCommit: { })
            fatalError("arbitration replaced a transaction after commitment")
        } catch TLProductError.staleState { }
        try check(
            try committedArbitration.load().peerTrustTransactions == [
                committedLarger,
            ],
            "failed post-commit arbitration changed the committed winner")

        let duplicateDeliveryURL = temporary.appendingPathComponent(
            "DuplicateTrustDelivery/config.json")
        let duplicateDeliveryStore = TLProductStore(
            configurationURL: duplicateDeliveryURL)
        var duplicateTransaction = cancellableTransaction
        duplicateTransaction.transactionID = uuid(5_200)
        duplicateTransaction.trustID = uuid(5_201)
        _ = try duplicateDeliveryStore.preparePeerTrustTransaction(
            duplicateTransaction, routeHint: cancellableRoute,
            at: cancellableCreatedAt, beforeCommit: { })
        duplicateTransaction.localPreparationReceipt = uuid(5_202)
        let duplicateTransactionURL = temporary.appendingPathComponent(
            "duplicate-transaction.json")
        try JSONEncoder().encode(duplicateTransaction).write(
            to: duplicateTransactionURL)
        let duplicateHolderInput = Pipe()
        let duplicateHolderOutput = Pipe()
        let duplicateHolder = try storeTestProcess(
            arguments: [
                "--store-test-hold-config-lock", duplicateDeliveryURL.path,
            ], standardInput: duplicateHolderInput,
            standardOutput: duplicateHolderOutput)
        storeTestAwaitSignal(
            duplicateHolderOutput.fileHandleForReading.fileDescriptor,
            0x4c, "the holder took the configuration lock")
        // Both deliveries wait on the held lock before it is let go.
        var duplicateProcesses: [Process] = []
        for _ in 0..<2 {
            let output = Pipe()
            let child = try storeTestProcess(
                arguments: [
                    "--store-test-upsert", duplicateDeliveryURL.path,
                    duplicateTransactionURL.path,
                ], standardOutput: output)
            storeTestAwaitSignal(
                output.fileHandleForReading.fileDescriptor,
                0x53, "a duplicate delivery found the lock held")
            duplicateProcesses.append(child)
        }
        storeTestWriteSignal(
            duplicateHolderInput.fileHandleForWriting.fileDescriptor, 0x52)
        duplicateHolder.waitUntilExit()
        for child in duplicateProcesses {
            child.waitUntilExit()
            check(child.terminationStatus == 0,
                  "simultaneous duplicate trust delivery failed")
        }
        try check(
            try duplicateDeliveryStore.load().peerTrustTransactions == [
                duplicateTransaction,
            ],
            "simultaneous duplicate delivery did not commit one exact proof field")

        let lifecycleURL = temporary.appendingPathComponent(
            "PeerLifecycle/config.json")
        let lifecycleStore = TLProductStore(configurationURL: lifecycleURL)
        let lifecycleTransactionID = uuid(100)
        let lifecycleTrustID = uuid(101)
        let transcriptCreatedAt = Date(timeIntervalSince1970: 1_710_000_000)
        var lifecycleTransaction = TLPeerTrustTransaction(
            transactionID: lifecycleTransactionID,
            trustID: lifecycleTrustID,
            localFingerprint: localFingerprint, localName: "Local Mac",
            peerFingerprint: firstFingerprint, peerName: "Peer Mac",
            physicalAddress: "10.0.20.9",
            peerLinkLayerAddress: "36:a0:02:0c:0d:40",
            bridgeMember: "en5",
            rdmaDevice: "rdma_en5",
            peerRDMACertificateFingerprint: firstFingerprint,
            physicalProofChallenge: String(repeating: "b", count: 64),
            localPreparationReceipt: uuid(102),
            remotePreparationReceipt: nil,
            localActivationCommitment: nil,
            remoteActivationCommitment: nil,
            createdAt: transcriptCreatedAt,
            expiresAt: transcriptCreatedAt.addingTimeInterval(300))
        let lifecycleRoute = TLPeerRouteHint(
            host: "peer.local", controlPort: 19_819,
            directAddress: lifecycleTransaction.physicalAddress,
            rdmaDevice: lifecycleTransaction.rdmaDevice,
            authenticatedAt: transcriptCreatedAt)
        let lifecyclePreparation = try lifecycleStore
            .preparePeerTrustTransaction(
                lifecycleTransaction, routeHint: lifecycleRoute,
                at: transcriptCreatedAt, beforeCommit: { })
        let lifecyclePrepared = lifecyclePreparation.peer
        check(
            lifecyclePreparation.transaction == lifecycleTransaction &&
                lifecyclePrepared.id == lifecycleTrustID,
            "trust preparation transcript and epoch are persisted atomically")
        var refreshedLifecycleRoute = lifecycleRoute
        refreshedLifecycleRoute.authenticatedAt = transcriptCreatedAt
            .addingTimeInterval(2)
        let refreshedPrepared = try lifecycleStore.preparePeerTrust(
            id: lifecycleTrustID, fingerprint: firstFingerprint,
            displayName: lifecycleTransaction.peerName,
            routeHint: refreshedLifecycleRoute,
            at: transcriptCreatedAt.addingTimeInterval(2), beforeCommit: { })
        check(lifecyclePrepared.createdAt == refreshedPrepared.createdAt &&
              refreshedPrepared.routeHints == [refreshedLifecycleRoute],
              "prepared trust retry refreshes only authenticatedAt")
        do {
            _ = try lifecycleStore.preparePeerTrust(
                id: lifecycleTrustID, fingerprint: firstFingerprint,
                displayName: "Different Peer", routeHint: lifecycleRoute,
                at: transcriptCreatedAt.addingTimeInterval(2),
                beforeCommit: { })
            fatalError("prepared trust accepted a changed peer name")
        } catch TLProductError.invalidConfiguration { }
        var changedLifecycleRoute = lifecycleRoute
        changedLifecycleRoute.host = "changed.local"
        do {
            _ = try lifecycleStore.preparePeerTrust(
                id: lifecycleTrustID, fingerprint: firstFingerprint,
                displayName: lifecycleTransaction.peerName,
                routeHint: changedLifecycleRoute,
                at: transcriptCreatedAt.addingTimeInterval(2),
                beforeCommit: { })
            fatalError("prepared trust accepted a changed route tuple")
        } catch TLProductError.invalidConfiguration { }
        do {
            _ = try lifecycleStore.transitionPeerTrust(
                id: lifecycleTrustID, from: .prepared,
                to: .activePendingConfirmation,
                at: transcriptCreatedAt.addingTimeInterval(3))
            fatalError("trust activated with an incomplete preparation transcript")
        } catch TLProductError.invalidConfiguration { }
        lifecycleTransaction.remotePreparationReceipt = uuid(103)
        _ = try lifecycleStore.upsertPeerTrustTransaction(
            lifecycleTransaction,
            at: transcriptCreatedAt.addingTimeInterval(3),
            beforeCommit: { })
        do {
            _ = try lifecycleStore.transitionPeerTrust(
                id: lifecycleTrustID, from: .prepared,
                to: .activePendingConfirmation,
                at: transcriptCreatedAt.addingTimeInterval(4))
            fatalError("pending trust accepted incomplete commitments")
        } catch TLProductError.invalidConfiguration { }
        lifecycleTransaction.localActivationCommitment = uuid(104)
        lifecycleTransaction.remoteActivationCommitment = uuid(105)
        let lifecycleCommit = try lifecycleStore.commitPeerTrustActivation(
            lifecycleTransaction,
            at: transcriptCreatedAt.addingTimeInterval(5),
            beforeCommit: { })
        let lifecyclePending = lifecycleCommit.peer
        let committedTransaction = lifecycleCommit.transaction
        check(lifecyclePending.activatedAt == nil &&
              lifecyclePending.state == .activePendingConfirmation,
              "complete activation enters pending confirmation atomically")
        try check(
            try lifecycleStore.upsertPeerTrustTransaction(
                lifecycleTransaction,
                at: transcriptCreatedAt.addingTimeInterval(5),
                beforeCommit: { }) ==
                committedTransaction,
            "same-value trust transcript retry is idempotent")
        var mismatchedTransaction = lifecycleTransaction
        mismatchedTransaction.localName = "Different Local Mac"
        do {
            _ = try lifecycleStore.upsertPeerTrustTransaction(
                mismatchedTransaction,
                at: transcriptCreatedAt.addingTimeInterval(5),
                beforeCommit: { })
            fatalError("transaction ID accepted a different immutable transcript")
        } catch TLProductError.invalidConfiguration { }
        var mismatchedLinkTransaction = lifecycleTransaction
        mismatchedLinkTransaction.peerLinkLayerAddress =
            "36:a0:02:0c:0d:41"
        do {
            _ = try lifecycleStore.upsertPeerTrustTransaction(
                mismatchedLinkTransaction,
                at: transcriptCreatedAt.addingTimeInterval(5),
                beforeCommit: { })
            fatalError("transaction ID accepted a different peer member address")
        } catch TLProductError.invalidConfiguration { }
        do {
            _ = try lifecycleStore.resolvePeerTrustActivation(
                transactionID: lifecycleTransactionID,
                trustID: uuid(999),
                at: transcriptCreatedAt.addingTimeInterval(6))
            fatalError("activation resolution accepted a mismatched trust ID")
        } catch TLProductError.notFound { }
        let lifecycleResolution = try lifecycleStore
            .resolvePeerTrustActivation(
                transactionID: lifecycleTransactionID,
                trustID: lifecycleTrustID,
                at: transcriptCreatedAt.addingTimeInterval(6))
        let lifecycleActive = lifecycleResolution.peer
        check(
            lifecycleResolution.transaction == lifecycleTransaction &&
                lifecycleResolution.didBecomeActive &&
            lifecycleActive.activatedAt ==
                transcriptCreatedAt.addingTimeInterval(6),
            "exact activation resolution records the confirmed commitment date")
        let repeatedLifecycleResolution = try lifecycleStore
            .resolvePeerTrustActivation(
                transactionID: lifecycleTransactionID,
                trustID: lifecycleTrustID,
                at: transcriptCreatedAt.addingTimeInterval(7))
        check(!repeatedLifecycleResolution.didBecomeActive &&
              repeatedLifecycleResolution.peer == lifecycleActive,
              "exact activation resolution is idempotent")
        let renamedRoute = TLPeerRouteHint(
            host: "renamed.local", controlPort: 19_819,
            directAddress: "10.0.20.10", rdmaDevice: "rdma_en6",
            authenticatedAt: transcriptCreatedAt.addingTimeInterval(7))
        let renamedTrust = try lifecycleStore.recordAuthenticatedPeerContact(
            id: lifecycleTrustID, displayName: "Peer Renamed",
            routeHint: renamedRoute)
        check(renamedTrust.displayName == "Peer Renamed" &&
              renamedTrust.routeHints.contains(renamedRoute),
              "active authenticated contact can refresh name and route cache")
        for index in 0...8 {
            _ = try lifecycleStore.recordAuthenticatedPeerContact(
                id: lifecycleTrustID, displayName: "Peer Renamed",
                routeHint: TLPeerRouteHint(
                    host: "route\(index).local", controlPort: 19_819,
                    directAddress: "10.0.20.\(20 + index)",
                    rdmaDevice: "rdma_en\(index)",
                    authenticatedAt: transcriptCreatedAt.addingTimeInterval(
                        Double(10 + index))))
        }
        try check(
            try lifecycleStore.peerTrust(id: lifecycleTrustID)
                .routeHints.count == TLProductStore.maximumRouteHintsPerPeer,
            "authenticated route cache remains bounded")
        try check(
            try lifecycleStore.peerTrust(id: lifecycleTrustID)
                .hardwareModel == nil,
            "a trust starts without a hardware model")
        let modeledTrust = try lifecycleStore.recordAuthenticatedPeerContact(
            id: lifecycleTrustID, displayName: "Peer Renamed",
            routeHint: renamedRoute, hardwareModel: " Mac15,14\n")
        check(modeledTrust.hardwareModel == "Mac15,14",
              "authenticated contact records the trimmed hardware model")
        let unmodeledTrust = try lifecycleStore.recordAuthenticatedPeerContact(
            id: lifecycleTrustID, displayName: "Peer Renamed",
            routeHint: renamedRoute, hardwareModel: nil)
        let unboundedTrust = try lifecycleStore.recordAuthenticatedPeerContact(
            id: lifecycleTrustID, displayName: "Peer Renamed",
            routeHint: renamedRoute,
            hardwareModel: String(repeating: "M", count: 65))
        check(unmodeledTrust.hardwareModel == "Mac15,14" &&
                  unboundedTrust.hardwareModel == "Mac15,14",
              "a missing or unbounded hardware model keeps the last good one")
        let remodeledTrust = try lifecycleStore.recordAuthenticatedPeerContact(
            id: lifecycleTrustID, displayName: "Peer Renamed",
            routeHint: renamedRoute, hardwareModel: "Mac16,7")
        check(remodeledTrust.hardwareModel == "Mac16,7",
              "authenticated contact refreshes the hardware model")

        try check(
            try lifecycleStore.peerTrust(id: lifecycleTrustID).lastCatalog == nil,
            "a trust starts without a persisted catalog")
        let catalogShare = TLPeerCatalogShare(
            id: uuid(106), name: "Remote Files", port: 19_820,
            access: .readOnly, desiredState: .running,
            available: true, unavailableReason: nil)
        let stoppedCatalogShare = TLPeerCatalogShare(
            id: uuid(107), name: "Archive", port: 19_821,
            access: .readWrite, desiredState: .stopped,
            available: false, unavailableReason: "The share is stopped.")
        let catalogObservedAt = transcriptCreatedAt.addingTimeInterval(19)
        let cataloguedTrust = try lifecycleStore.recordPeerCatalog(
            id: lifecycleTrustID, catalog: [catalogShare, stoppedCatalogShare],
            at: catalogObservedAt)
        check(
            cataloguedTrust.lastCatalog == TLPeerCatalogSnapshot(
                observedAt: catalogObservedAt,
                shares: [catalogShare, stoppedCatalogShare]) &&
                cataloguedTrust.hardwareModel == "Mac16,7",
            "an active trust records the served catalog beside its model")
        try check(
            try lifecycleStore.peerTrust(id: lifecycleTrustID) == cataloguedTrust,
            "the persisted catalog reloads from the store")
        let overwrittenTrust = try lifecycleStore.recordPeerCatalog(
            id: lifecycleTrustID, catalog: [stoppedCatalogShare],
            at: catalogObservedAt.addingTimeInterval(0.5))
        check(
            overwrittenTrust.lastCatalog?.shares == [stoppedCatalogShare] &&
                overwrittenTrust.lastCatalog?.observedAt ==
                    catalogObservedAt.addingTimeInterval(0.5),
            "a later catalog replaces the previous snapshot whole")
        // A response that lost the race to a newer fetch must not turn the
        // clock back: it leaves the stored snapshot alone.
        let staleTrust = try lifecycleStore.recordPeerCatalog(
            id: lifecycleTrustID, catalog: [catalogShare, stoppedCatalogShare],
            at: catalogObservedAt)
        try check(
            staleTrust == overwrittenTrust &&
                (try lifecycleStore.peerTrust(id: lifecycleTrustID))
                    .lastCatalog == overwrittenTrust.lastCatalog,
            "an older catalog response overwrote a newer snapshot")
        let emptiedTrust = try lifecycleStore.recordPeerCatalog(
            id: lifecycleTrustID, catalog: [],
            at: catalogObservedAt.addingTimeInterval(1))
        check(emptiedTrust.lastCatalog?.shares.isEmpty == true,
              "an empty catalog is a snapshot, not a missing one")
        let boundedCatalog = (0..<TLProductStore.maximumCatalogShares).map {
            TLPeerCatalogShare(
                id: uuid(UInt64(1_000 + $0)), name: "Share \($0)", port: 19_820,
                access: .readOnly, desiredState: .running,
                available: true, unavailableReason: nil)
        }
        // Later than every snapshot above, so the record is not a stale write.
        let boundedObservedAt = catalogObservedAt.addingTimeInterval(2)
        _ = try lifecycleStore.recordPeerCatalog(
            id: lifecycleTrustID, catalog: boundedCatalog, at: boundedObservedAt)
        do {
            _ = try lifecycleStore.recordPeerCatalog(
                id: lifecycleTrustID,
                catalog: boundedCatalog + [catalogShare], at: boundedObservedAt)
            fatalError("an oversized peer catalog was persisted")
        } catch TLProductError.invalidConfiguration(let detail) {
            check(detail.contains("\(TLProductStore.maximumCatalogShares)"),
                  "the persisted catalog is bounded like the wire catalog")
        }
        do {
            _ = try lifecycleStore.recordPeerCatalog(
                id: lifecycleTrustID,
                catalog: [catalogShare, catalogShare], at: boundedObservedAt)
            fatalError("a catalog with duplicate share IDs was persisted")
        } catch TLProductError.invalidConfiguration { }
        do {
            _ = try lifecycleStore.recordPeerCatalog(
                id: lifecycleTrustID,
                catalog: [TLPeerCatalogShare(
                    id: uuid(108), name: "Stopped", port: 19_820,
                    access: .readOnly, desiredState: .stopped,
                    available: true, unavailableReason: nil)],
                at: boundedObservedAt)
            fatalError("a stopped-yet-available catalog share was persisted")
        } catch TLProductError.invalidConfiguration { }
        do {
            _ = try lifecycleStore.recordPeerCatalog(
                id: uuid(999), catalog: [catalogShare], at: boundedObservedAt)
            fatalError("an unknown trust accepted a catalog")
        } catch TLProductError.notFound { }
        try check(
            try lifecycleStore.peerTrust(id: lifecycleTrustID)
                .lastCatalog?.shares == boundedCatalog,
            "refused catalogs leave the last good snapshot in place")
        _ = try lifecycleStore.recordPeerCatalog(
            id: lifecycleTrustID, catalog: [catalogShare, stoppedCatalogShare],
            at: boundedObservedAt)

        let lifecycleMountPreflight = try lifecycleStore.prepareRemoteMount(
            peerTrustID: lifecycleTrustID, remoteShareID: uuid(106),
            cachedPeerName: "Peer Renamed", cachedShareName: "Remote Files")
        let lifecycleMount = try lifecycleStore.saveRemoteMount(
            lifecycleMountPreflight, cachedPeerName: "Peer Renamed",
            cachedShareName: "Remote Files", cachedPort: 19_820,
            cachedAccess: .readOnly,
            catalogObservedAt: transcriptCreatedAt.addingTimeInterval(20),
            beforeCommit: { })
        let lifecycleRevoking = try lifecycleStore.transitionPeerTrust(
            id: lifecycleTrustID, from: .active, to: .revoking,
            at: transcriptCreatedAt.addingTimeInterval(21))
        let repeatedLifecycleRevoking = try lifecycleStore.transitionPeerTrust(
            id: lifecycleTrustID, from: .active, to: .revoking,
            at: transcriptCreatedAt.addingTimeInterval(21.5))
        check(repeatedLifecycleRevoking == lifecycleRevoking,
              "active-to-revoking retry was not exact and idempotent")
        check(lifecycleRevoking.lastCatalog == nil &&
                  lifecycleRevoking.hardwareModel == "Mac16,7",
              "beginning revocation clears the persisted catalog")
        do {
            _ = try lifecycleStore.recordPeerCatalog(
                id: lifecycleTrustID, catalog: [catalogShare],
                at: transcriptCreatedAt.addingTimeInterval(21.6))
            fatalError("a revoking trust accepted a catalog")
        } catch TLProductError.invalidConfiguration { }
        try check(
            try lifecycleStore.load().peerTrustTransactions.allSatisfy {
                $0.trustID != lifecycleTrustID
            },
            "beginning revocation atomically removes the activation transaction")
        let lifecycleRevoked = try lifecycleStore.transitionPeerTrust(
            id: lifecycleTrustID, from: .revoking, to: .revoked,
            at: transcriptCreatedAt.addingTimeInterval(22))
        let repeatedLifecycleRevoked = try lifecycleStore.transitionPeerTrust(
            id: lifecycleTrustID, from: .revoking, to: .revoked,
            at: transcriptCreatedAt.addingTimeInterval(22.5))
        check(repeatedLifecycleRevoked == lifecycleRevoked,
              "revoking-to-revoked retry changed the exact tombstone")
        check(lifecycleRevoked.lastCatalog == nil,
              "a revoked tombstone keeps no catalog")
        // The trust-state ladder alone never touches a connection: the
        // record stays valid on its tombstone, which is what lets the
        // revocation coordinator forget it afterwards through
        // `removeConnection`, and keep the one whose volume is still
        // mounted until the user ejects.
        try check(
            try lifecycleStore.load().connections == [lifecycleMount],
            "the trust-state transition alone did not preserve the saved connection on its old epoch")
        do {
            _ = try lifecycleStore.activePeerTrust(id: lifecycleTrustID)
            fatalError("revoked trust remained usable for mounting")
        } catch TLProductError.invalidConfiguration { }
        do {
            _ = try lifecycleStore.prepareRemoteMount(
                peerTrustID: lifecycleTrustID,
                remoteShareID: lifecycleMount.remoteShareID,
                cachedPeerName: "Peer Renamed", cachedShareName: "Remote Files")
            fatalError("revoked trust refreshed its saved mount")
        } catch TLProductError.invalidConfiguration { }
        do {
            _ = try lifecycleStore.updateRemoteMountCatalog(
                id: lifecycleMount.id, cachedPeerName: "Peer Renamed",
                cachedShareName: "Remote Files", cachedPort: 19_820,
                cachedAccess: .readOnly,
                catalogObservedAt: transcriptCreatedAt.addingTimeInterval(23))
            fatalError("revoked trust refreshed its remote catalog")
        } catch TLProductError.invalidConfiguration { }
        let lifecycleAcknowledged = try lifecycleStore.acknowledgePeerRevocation(
            id: lifecycleTrustID,
            at: transcriptCreatedAt.addingTimeInterval(23))
        let repeatedLifecycleAcknowledged = try lifecycleStore
            .acknowledgePeerRevocation(
                id: lifecycleTrustID,
                at: transcriptCreatedAt.addingTimeInterval(24))
        check(lifecycleRevoked.revokedAt ==
                transcriptCreatedAt.addingTimeInterval(22) &&
              lifecycleAcknowledged.remoteRevocationAcknowledgedAt ==
                transcriptCreatedAt.addingTimeInterval(23) &&
              repeatedLifecycleAcknowledged == lifecycleAcknowledged,
              "revocation and remote acknowledgement dates are ordered")

        var nextEpochTransaction = lifecycleTransaction
        nextEpochTransaction.transactionID = uuid(107)
        nextEpochTransaction.trustID = uuid(108)
        nextEpochTransaction.localPreparationReceipt = uuid(139)
        nextEpochTransaction.remotePreparationReceipt = nil
        nextEpochTransaction.localActivationCommitment = nil
        nextEpochTransaction.remoteActivationCommitment = nil
        nextEpochTransaction.createdAt = transcriptCreatedAt.addingTimeInterval(24)
        nextEpochTransaction.expiresAt = transcriptCreatedAt.addingTimeInterval(324)
        let nextEpoch = try lifecycleStore.preparePeerTrustTransaction(
            nextEpochTransaction, routeHint: lifecycleRoute,
            at: transcriptCreatedAt.addingTimeInterval(24),
            beforeCommit: { }).peer
        check(nextEpoch.state == .prepared &&
              nextEpoch.id != lifecycleTrustID,
              "revoked identity can start a new trust epoch without rebinding links")
        do {
            _ = try lifecycleStore.preparePeerTrust(
                id: uuid(109), fingerprint: firstFingerprint,
                displayName: "Peer Mac", routeHint: lifecycleRoute,
                at: transcriptCreatedAt.addingTimeInterval(25),
                beforeCommit: { })
            fatalError("same fingerprint started two unfinished epochs")
        } catch TLProductError.invalidConfiguration { }

        var equalIDTransaction = nextEpochTransaction
        equalIDTransaction.transactionID = uuid(110)
        equalIDTransaction.trustID = uuid(110)
        do {
            _ = try lifecycleStore.upsertPeerTrustTransaction(
                equalIDTransaction,
                at: transcriptCreatedAt.addingTimeInterval(25),
                beforeCommit: { })
            fatalError("transaction ID matched its trust epoch ID")
        } catch TLProductError.invalidConfiguration { }
        var wrongCertificateTransaction = nextEpochTransaction
        wrongCertificateTransaction.transactionID = uuid(111)
        wrongCertificateTransaction.trustID = uuid(112)
        wrongCertificateTransaction.peerRDMACertificateFingerprint =
            secondFingerprint
        do {
            _ = try lifecycleStore.upsertPeerTrustTransaction(
                wrongCertificateTransaction,
                at: transcriptCreatedAt.addingTimeInterval(25),
                beforeCommit: { })
            fatalError("RDMA certificate proof did not match peer identity")
        } catch TLProductError.invalidConfiguration { }
        var replayedProofTransaction = nextEpochTransaction
        replayedProofTransaction.transactionID = uuid(113)
        replayedProofTransaction.trustID = uuid(114)
        replayedProofTransaction.localPreparationReceipt =
            nextEpochTransaction.localPreparationReceipt
        do {
            _ = try lifecycleStore.upsertPeerTrustTransaction(
                replayedProofTransaction,
                at: transcriptCreatedAt.addingTimeInterval(25),
                beforeCommit: { })
            fatalError("trust receipt UUID was replayed")
        } catch TLProductError.invalidConfiguration { }
        var outOfOrderTransaction = nextEpochTransaction
        outOfOrderTransaction.transactionID = uuid(115)
        outOfOrderTransaction.trustID = uuid(116)
        outOfOrderTransaction.localPreparationReceipt = nil
        outOfOrderTransaction.remotePreparationReceipt = uuid(117)
        let outOfOrderTrust = TLPeerTrust(
            id: outOfOrderTransaction.trustID,
            fingerprint: outOfOrderTransaction.peerFingerprint,
            displayName: outOfOrderTransaction.peerName, state: .prepared,
            createdAt: outOfOrderTransaction.createdAt,
            routeHints: [lifecycleRoute])
        try checkRejectedConfiguration(
            TLProductConfiguration(
                version: 7, peerTrusts: [outOfOrderTrust],
                peerTrustTransactions: [outOfOrderTransaction]),
            at: temporary.appendingPathComponent(
                "OutOfOrderTranscript/config.json"),
            "out-of-order trust transaction proofs loaded")
        let tooManyTransactions = (0...TLProductStore.maximumPeerTrustTransactions)
            .map { index -> TLPeerTrustTransaction in
                var transaction = nextEpochTransaction
                transaction.transactionID = uuid(UInt64(10_000 + index))
                transaction.trustID = uuid(UInt64(20_000 + index))
                return transaction
            }
        try checkRejectedConfiguration(
            TLProductConfiguration(
                version: 7, peerTrustTransactions: tooManyTransactions),
            at: temporary.appendingPathComponent(
                "TooManyTrustTransactions/config.json"),
            "peer trust transaction bound was exceeded")
        let transactionJSON = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(nextEpochTransaction)) as? [String: Any]
        check(transactionJSON?["shareID"] == nil &&
              transactionJSON?["access"] == nil &&
              transactionJSON?["localFingerprint"] != nil &&
              transactionJSON?["peerRDMACertificateFingerprint"] != nil &&
              transactionJSON?["peerLinkLayerAddress"] as? String ==
                "36:a0:02:0c:0d:40" &&
              transactionJSON?["physicalProofChallenge"] as? String ==
                String(repeating: "b", count: 64),
              "trust transaction is computer-level and binds both identities")
        var invalidChallengeTransaction = nextEpochTransaction
        invalidChallengeTransaction.transactionID = uuid(130)
        invalidChallengeTransaction.trustID = uuid(131)
        invalidChallengeTransaction.physicalProofChallenge =
            String(repeating: "C", count: 64)
        try checkRejectedConfiguration(
            TLProductConfiguration(
                version: 7,
                peerTrustTransactions: [invalidChallengeTransaction]),
            at: temporary.appendingPathComponent(
                "InvalidProofChallenge/config.json"),
            "non-canonical physical proof challenge loaded")
        var invalidLinkTransaction = nextEpochTransaction
        invalidLinkTransaction.transactionID = uuid(132)
        invalidLinkTransaction.trustID = uuid(133)
        invalidLinkTransaction.peerLinkLayerAddress =
            "02:00:00:00:00:00"
        try checkRejectedConfiguration(
            TLProductConfiguration(
                version: 7,
                peerTrustTransactions: [invalidLinkTransaction]),
            at: temporary.appendingPathComponent(
                "InvalidPeerLinkAddress/config.json"),
            "privacy-redacted peer member address loaded")

        let expiryURL = temporary.appendingPathComponent(
            "ExpiredTransaction/config.json")
        let expiryStore = TLProductStore(configurationURL: expiryURL)
        var expiringTransaction = nextEpochTransaction
        expiringTransaction.transactionID = uuid(118)
        expiringTransaction.trustID = uuid(119)
        expiringTransaction.createdAt = transcriptCreatedAt
        expiringTransaction.expiresAt = transcriptCreatedAt.addingTimeInterval(5)
        _ = try expiryStore.preparePeerTrustTransaction(
            expiringTransaction, routeHint: lifecycleRoute,
            at: transcriptCreatedAt, beforeCommit: { })
        let expiredTransactionIDs = try expiryStore.expirePeerTrustTransactions(
            at: expiringTransaction.expiresAt)
        let expiredConfiguration = try expiryStore.load()
        check(expiredTransactionIDs == [expiringTransaction.transactionID] &&
              expiredConfiguration.peerTrustTransactions.isEmpty &&
              expiredConfiguration.peerTrusts.isEmpty,
              "expired incomplete transaction removes its prepared trust epoch")
        try check(
            try expiryStore.expirePeerTrustTransactions(
                at: expiringTransaction.expiresAt.addingTimeInterval(1))
                .isEmpty,
            "transaction expiry reports only transaction IDs it removed")
        try check(
            try expiryStore.expirePeerTrustTransaction(
                transactionID: expiringTransaction.transactionID,
                trustID: expiringTransaction.trustID,
                at: expiringTransaction.expiresAt.addingTimeInterval(2)) == nil,
            "exact prepared-to-absent retry was not idempotent")

        let activationURL = temporary.appendingPathComponent(
            "AtomicActivation/config.json")
        let activationStore = TLProductStore(configurationURL: activationURL)
        let activationShare = try activationStore.addShare(
            name: "Activation Share", path: shared.path)
        var activationTransaction = lifecycleTransaction
        activationTransaction.transactionID = uuid(132)
        activationTransaction.trustID = uuid(133)
        activationTransaction.localPreparationReceipt = uuid(134)
        activationTransaction.remotePreparationReceipt = uuid(135)
        activationTransaction.localActivationCommitment = uuid(136)
        activationTransaction.remoteActivationCommitment = nil
        activationTransaction.createdAt = transcriptCreatedAt
            .addingTimeInterval(1_000)
        activationTransaction.expiresAt = activationTransaction.createdAt
            .addingTimeInterval(5)
        let activationRoute = TLPeerRouteHint(
            host: "activation-peer.local", controlPort: 19_819,
            directAddress: activationTransaction.physicalAddress,
            rdmaDevice: activationTransaction.rdmaDevice,
            authenticatedAt: activationTransaction.createdAt)
        _ = try activationStore.preparePeerTrustTransaction(
            activationTransaction, routeHint: activationRoute,
            at: activationTransaction.createdAt, beforeCommit: { })
        check(!activationTransaction.hasCompleteActivationTranscript,
              "an incomplete activation transcript is identified")
        do {
            _ = try activationStore.commitPeerTrustActivation(
                activationTransaction,
                at: activationTransaction.createdAt.addingTimeInterval(1),
                beforeCommit: { })
            fatalError("an incomplete activation transcript was committed")
        } catch TLProductError.invalidConfiguration { }
        try check(
            try activationStore.peerTrust(id: activationTransaction.trustID)
                .state == .prepared,
            "rejected activation commit leaves the trust prepared")
        activationTransaction.remoteActivationCommitment = uuid(137)
        check(activationTransaction.hasCompleteActivationTranscript,
              "a complete activation transcript is identified")
        _ = try activationStore.commitPeerTrustActivation(
            activationTransaction,
            at: activationTransaction.createdAt.addingTimeInterval(2),
            beforeCommit: { })
        try check(
            try activationStore.authorizedPeers(for: activationShare.id)
                .isEmpty,
            "pending trust is not authorized")
        try check(
            try activationStore.expirePeerTrustTransactions(
                at: activationTransaction.expiresAt).isEmpty,
            "complete pending activation is retained at its deadline")
        let afterActivationDeadline = activationTransaction.expiresAt
            .addingTimeInterval(20)
        try check(
            try activationStore.expirePeerTrustTransactions(
                at: afterActivationDeadline).isEmpty &&
                activationStore.load().peerTrustTransactions == [
                    activationTransaction,
                ],
            "complete pending activation is retained after its deadline")
        do {
            _ = try activationStore.resolvePeerTrustActivation(
                transactionID: activationTransaction.transactionID,
                trustID: uuid(138), at: afterActivationDeadline)
            fatalError("expired activation accepted a mismatched trust ID")
        } catch TLProductError.notFound { }
        let activationResolution = try activationStore
            .resolvePeerTrustActivation(
                transactionID: activationTransaction.transactionID,
                trustID: activationTransaction.trustID,
                at: afterActivationDeadline)
        check(activationResolution.transaction == activationTransaction &&
              activationResolution.peer.state == .active &&
              activationResolution.peer.activatedAt == afterActivationDeadline &&
              activationResolution.didBecomeActive,
              "exact complete activation resolves after its deadline")
        try check(
            try activationStore.expirePeerTrustTransactions(
                at: afterActivationDeadline.addingTimeInterval(2)).isEmpty &&
                activationStore.load().peerTrustTransactions == [
                    activationTransaction,
                ],
            "complete active transcript remains available for resolution retry")

        let recoveryURL = temporary.appendingPathComponent(
            "RecoveredActivation/config.json")
        let recoveryStore = TLProductStore(configurationURL: recoveryURL)
        var recoveryTransaction = lifecycleTransaction
        recoveryTransaction.transactionID = uuid(140)
        recoveryTransaction.trustID = uuid(141)
        recoveryTransaction.localPreparationReceipt = uuid(142)
        recoveryTransaction.remotePreparationReceipt = uuid(143)
        recoveryTransaction.localActivationCommitment = uuid(144)
        recoveryTransaction.remoteActivationCommitment = nil
        recoveryTransaction.createdAt = transcriptCreatedAt
            .addingTimeInterval(2_000)
        recoveryTransaction.expiresAt = recoveryTransaction.createdAt
            .addingTimeInterval(5)
        let recoveryRoute = TLPeerRouteHint(
            host: "recovery-peer.local", controlPort: 19_819,
            directAddress: recoveryTransaction.physicalAddress,
            rdmaDevice: recoveryTransaction.rdmaDevice,
            authenticatedAt: recoveryTransaction.createdAt)
        _ = try recoveryStore.preparePeerTrustTransaction(
            recoveryTransaction, routeHint: recoveryRoute,
            at: recoveryTransaction.createdAt, beforeCommit: { })
        let recoveryDate = recoveryTransaction.expiresAt
            .addingTimeInterval(20)
        var completeRecoveryTransaction = recoveryTransaction
        completeRecoveryTransaction.remoteActivationCommitment = uuid(145)
        do {
            _ = try recoveryStore.upsertPeerTrustTransaction(
                completeRecoveryTransaction, at: recoveryDate,
                beforeCommit: { })
            fatalError("ordinary transaction upsert accepted expired recovery")
        } catch TLProductError.invalidConfiguration { }
        do {
            _ = try recoveryStore.commitPeerTrustActivation(
                completeRecoveryTransaction, at: recoveryDate,
                beforeCommit: { })
            fatalError("ordinary activation commit accepted expired recovery")
        } catch TLProductError.invalidConfiguration { }
        do {
            _ = try recoveryStore.recoverPeerTrustActivation(
                recoveryTransaction, at: recoveryDate,
                beforeCommit: { })
            fatalError("recovery accepted an incomplete durable transcript")
        } catch TLProductError.invalidConfiguration { }
        var mismatchedRecovery = completeRecoveryTransaction
        mismatchedRecovery.rdmaDevice = "rdma_en8"
        do {
            _ = try recoveryStore.recoverPeerTrustActivation(
                mismatchedRecovery, at: recoveryDate,
                beforeCommit: { })
            fatalError("recovery accepted a changed physical binding")
        } catch TLProductError.invalidConfiguration { }
        var changedReceiptRecovery = completeRecoveryTransaction
        changedReceiptRecovery.localPreparationReceipt = uuid(146)
        do {
            _ = try recoveryStore.recoverPeerTrustActivation(
                changedReceiptRecovery, at: recoveryDate,
                beforeCommit: { })
            fatalError("recovery accepted a changed durable receipt")
        } catch TLProductError.invalidConfiguration { }
        var unknownRecovery = completeRecoveryTransaction
        unknownRecovery.transactionID = uuid(147)
        unknownRecovery.trustID = uuid(148)
        do {
            _ = try recoveryStore.recoverPeerTrustActivation(
                unknownRecovery, at: recoveryDate,
                beforeCommit: { })
            fatalError("recovery created a new expired trust transaction")
        } catch TLProductError.notFound { }
        let recoveredActivation = try recoveryStore
            .recoverPeerTrustActivation(
                completeRecoveryTransaction, at: recoveryDate,
                beforeCommit: { })
        try check(
            recoveredActivation.transaction == completeRecoveryTransaction &&
                recoveredActivation.peer.state ==
                    .activePendingConfirmation &&
                recoveryStore.load().peerTrustTransactions == [
                    completeRecoveryTransaction,
                ],
            "exact durable UUIDs did not recover an expired activation")
        let recoveredResolution = try recoveryStore
            .resolvePeerTrustActivation(
                transactionID: completeRecoveryTransaction.transactionID,
                trustID: completeRecoveryTransaction.trustID,
                at: recoveryDate.addingTimeInterval(1))
        check(
            recoveredResolution.transaction == completeRecoveryTransaction &&
                recoveredResolution.peer.state == .active &&
                recoveredResolution.didBecomeActive,
            "recovered expired activation did not resolve exactly")
        do {
            _ = try recoveryStore.expirePeerTrustTransaction(
                transactionID: completeRecoveryTransaction.transactionID,
                trustID: completeRecoveryTransaction.trustID,
                at: recoveryDate.addingTimeInterval(2))
            fatalError("selective expiry removed a complete transcript")
        } catch TLProductError.invalidConfiguration { }

        let selectiveExpiryURL = temporary.appendingPathComponent(
            "SelectiveExpiry/config.json")
        let selectiveExpiryStore = TLProductStore(
            configurationURL: selectiveExpiryURL)
        var firstExpiredTransaction = recoveryTransaction
        firstExpiredTransaction.transactionID = uuid(150)
        firstExpiredTransaction.trustID = uuid(151)
        firstExpiredTransaction.localPreparationReceipt = nil
        firstExpiredTransaction.remotePreparationReceipt = nil
        firstExpiredTransaction.localActivationCommitment = nil
        var secondExpiredTransaction = firstExpiredTransaction
        secondExpiredTransaction.transactionID = uuid(152)
        secondExpiredTransaction.trustID = uuid(153)
        secondExpiredTransaction.peerFingerprint = try fingerprint(15_300)
        secondExpiredTransaction.peerRDMACertificateFingerprint =
            secondExpiredTransaction.peerFingerprint
        secondExpiredTransaction.peerName = "Second Recovery Peer"
        _ = try selectiveExpiryStore.preparePeerTrustTransaction(
            firstExpiredTransaction, routeHint: recoveryRoute,
            at: firstExpiredTransaction.createdAt, beforeCommit: { })
        _ = try selectiveExpiryStore.preparePeerTrustTransaction(
            secondExpiredTransaction, routeHint: recoveryRoute,
            at: secondExpiredTransaction.createdAt, beforeCommit: { })
        do {
            _ = try selectiveExpiryStore.expirePeerTrustTransaction(
                transactionID: firstExpiredTransaction.transactionID,
                trustID: firstExpiredTransaction.trustID,
                at: firstExpiredTransaction.createdAt)
            fatalError("selective expiry removed a live transaction")
        } catch TLProductError.invalidConfiguration { }
        let removedTransaction = try selectiveExpiryStore
            .expirePeerTrustTransaction(
                transactionID: firstExpiredTransaction.transactionID,
                trustID: firstExpiredTransaction.trustID,
                at: recoveryDate)
        let selectivelyExpiredConfiguration = try selectiveExpiryStore.load()
        check(
            removedTransaction == firstExpiredTransaction &&
                selectivelyExpiredConfiguration.peerTrustTransactions == [
                    secondExpiredTransaction,
                ] &&
                selectivelyExpiredConfiguration.peerTrusts.map(\.id) == [
                    secondExpiredTransaction.trustID,
                ],
            "selective expiry changed an unrelated transaction or epoch")

        let pathURL = temporary.appendingPathComponent(
            "MountPaths/config.json")
        try writeProtectedConfiguration(
            TLProductConfiguration(
                version: 7, peerTrusts: [activeEpoch],
                peerTrustTransactions: [activeTransaction]),
            to: pathURL)
        let pathStore = TLProductStore(configurationURL: pathURL)
        let decomposedShareName = "Cafe\u{301}"
        let generatedPreflight = try pathStore.prepareRemoteMount(
            peerTrustID: activeEpoch.id, remoteShareID: uuid(120),
            cachedPeerName: "Peer 🚀",
            cachedShareName: decomposedShareName)
        let generatedMount = try pathStore.saveRemoteMount(
            generatedPreflight, cachedPeerName: "Peer 🚀",
            cachedShareName: decomposedShareName, cachedPort: 19_820,
            cachedAccess: .readOnly, catalogObservedAt: acknowledgedAt,
            beforeCommit: { })
        check(
            generatedMount.cachedShareName == decomposedShareName
                .precomposedStringWithCanonicalMapping,
            "the saved share name is Unicode-normalized")
        let renamedPreflight = try pathStore.prepareRemoteMount(
            peerTrustID: activeEpoch.id,
            remoteShareID: generatedMount.remoteShareID,
            cachedPeerName: "Peer Renamed",
            cachedShareName: "Share Renamed")
        let renamedMount = try pathStore.saveRemoteMount(
            renamedPreflight, cachedPeerName: "Peer Renamed",
            cachedShareName: "Share Renamed", cachedPort: 19_821,
            cachedAccess: .readWrite,
            catalogObservedAt: acknowledgedAt.addingTimeInterval(1),
            beforeCommit: { })
        check(renamedMount.id == generatedMount.id &&
              renamedMount.cachedPeerName == "Peer Renamed" &&
              renamedMount.cachedShareName == "Share Renamed",
              "peer and share rename updates presentation without replacing the exact saved connection")
        let collidingPreflight = try pathStore.prepareRemoteMount(
            peerTrustID: activeEpoch.id, remoteShareID: uuid(121),
            cachedPeerName: "Peer Renamed",
            cachedShareName: "Share Renamed")
        let collidingMount = try pathStore.saveRemoteMount(
            collidingPreflight, cachedPeerName: "Peer Renamed",
            cachedShareName: "Share Renamed", cachedPort: 19_822,
            cachedAccess: .readOnly,
            catalogObservedAt: acknowledgedAt.addingTimeInterval(2),
            beforeCommit: { })
        check(collidingMount.cachedPeerName == "Peer Renamed" &&
              collidingMount.cachedShareName == "Share Renamed" &&
              collidingMount.id != renamedMount.id,
              "matching presentation names do not create a saved-name identity")
        let matchingPresentationIDs = try pathStore.load().connections
            .filter {
                $0.cachedPeerName == "Peer Renamed" &&
                    $0.cachedShareName == "Share Renamed"
            }.map(\.id)
        check(
            matchingPresentationIDs == matchingPresentationIDs.sorted {
                $0.uuidString < $1.uuidString
            },
            "matching presentation fields use UUID as the deterministic sort key")
        let catalogRenamedMount = try pathStore.updateRemoteMountCatalog(
            id: collidingMount.id, cachedPeerName: "A Peer",
            cachedShareName: "A Share", cachedPort: 19_823,
            cachedAccess: .readWrite,
            catalogObservedAt: acknowledgedAt.addingTimeInterval(3))
        let catalogRenamedConnections = try pathStore.load().connections
        check(
            catalogRenamedMount.id == collidingMount.id &&
                catalogRenamedConnections.first?.id == collidingMount.id,
            "catalog rename preserves the saved connection and re-sorts presentation fields")

        let configurationBeforeStopIntent = try store.load()
        let stoppedShare = try store.setShareDesiredState(
            id: share.id, desiredState: .stopped)
        var expectedStoppedConfiguration = configurationBeforeStopIntent
        expectedStoppedConfiguration.shares[
            expectedStoppedConfiguration.shares.firstIndex {
                $0.id == share.id
            }!].desiredState = .stopped
        try check(
            stoppedShare.desiredState == .stopped &&
                store.load() == expectedStoppedConfiguration,
            "stopping one share preserves unrelated schema-5 state")
        let restartedShare = try store.setShareDesiredState(
            id: share.id, desiredState: .running)
        try check(
            restartedShare.desiredState == .running &&
                store.load() == configurationBeforeStopIntent,
            "starting one share restores only its durable intent")

        let hostedConfiguration = try TLProductCommands.serverConfiguration(
            for: share, trustedPeers: writablePeers,
            telemetryPath: "/private/tmp/rotorfs-page")
        check(hostedConfiguration.shareID == share.id &&
              hostedConfiguration.name == share.name &&
              hostedConfiguration.root == share.path &&
              hostedConfiguration.port == share.port &&
              hostedConfiguration.telemetryPath == "/private/tmp/rotorfs-page",
              "server receives stable share ID")
        check(hostedConfiguration.peers == [
                .init(trustID: activeEpoch.id,
                      fingerprint: firstFingerprint.rawValue,
                      rdmaDevice: "rdma_en3"),
                .init(trustID: secondActive.id,
                      fingerprint: secondFingerprint.rawValue,
                      rdmaDevice: "rdma_en4"),
              ],
              "server receives trust epochs, public pins, and per-peer devices without bearer credentials")

        let remotePeerName = "Studio"
        let remoteShareID = share.id
        let remoteShareName = share.name
        let remotePort = share.port
        let remoteAccess = TLShareAccess.readWrite

        do {
            let preflight = try trustStore.prepareRemoteMount(
                peerTrustID: activeEpoch.id,
                remoteShareID: remoteShareID,
                cachedPeerName: remotePeerName,
                cachedShareName: remoteShareName)
            _ = try trustStore.saveRemoteMount(
                preflight,
                cachedPeerName: remotePeerName,
                cachedShareName: remoteShareName,
                cachedPort: remotePort,
                cachedAccess: remoteAccess,
                catalogObservedAt: acknowledgedAt,
                beforeCommit: { throw RemoteMountCommitCancellation.requested })
            fatalError("cancelled remote mount save persisted a connection")
        } catch RemoteMountCommitCancellation.requested { }
        try check(try trustStore.load().connections.isEmpty,
                  "remote mount cancellation is checked under the configuration lock")

        let mountPreflight = try trustStore.prepareRemoteMount(
            peerTrustID: activeEpoch.id,
            remoteShareID: remoteShareID,
            cachedPeerName: remotePeerName,
            cachedShareName: remoteShareName)
        let mount = try trustStore.saveRemoteMount(
            mountPreflight,
            cachedPeerName: remotePeerName,
            cachedShareName: remoteShareName,
            cachedPort: remotePort,
            cachedAccess: remoteAccess,
            catalogObservedAt: acknowledgedAt,
            beforeCommit: { })
        check(mount.remoteShareID == remoteShareID,
              "the saved connection binds the stable remote share identity")
        let query = TLAuthenticatedShareGrantProbe.request(
            shareID: mount.remoteShareID, trustID: mount.peerTrustID)
        let directQuery = TLAuthenticatedShareGrantProbe.request(
            shareID: mount.remoteShareID, trustID: mount.peerTrustID,
            selectedTransport: .rdma)
        let tcpQuery = TLAuthenticatedShareGrantProbe.request(
            shareID: mount.remoteShareID, trustID: mount.peerTrustID,
            selectedTransport: .authenticatedTCP)
        var queryTrustID = mount.peerTrustID.uuid
        let queryTrustBytes = withUnsafeBytes(of: &queryTrustID) { Array($0) }
        check(TLAuthenticatedShareGrantProbe.helloBytes == 144 &&
              TLAuthenticatedShareGrantProbe.configBytes == 204,
              "the access query or its answer is not the share protocol's hello or config size")
        check(query.count == TLAuthenticatedShareGrantProbe.helloBytes &&
              Array(query[8..<12]) == [0, 0, 0, 1 << 3] &&
              query[12..<16].allSatisfy({ $0 == 0 }) &&
              Array(query[32..<48]) == queryTrustBytes &&
              query[48..<144].allSatisfy({ $0 == 0 }),
              "access query binds the stable share and trust epoch identities")
        check(
            Array(directQuery[8..<12]) == [0, 0, 0, (1 << 3) | (1 << 4)],
            "direct preflight requires an RDMA-ready authenticated route")
        check(
            Array(tcpQuery[8..<12]) == [0, 0, 0, (1 << 3) | (1 << 2)],
            "authenticated TCP preflight declares its fixed transport")
        var fullSlotServer = grantResponse(
            shareID: mount.remoteShareID, trustID: mount.peerTrustID,
            access: .readOnly)
        fullSlotServer.replaceSubrange(4..<8, with: [0, 0, 0, 17])
        do {
            _ = try TLAuthenticatedShareGrantProbe.access(
                from: fullSlotServer, expectedShareID: mount.remoteShareID,
                expectedTrustID: mount.peerTrustID)
            fatalError("v17 full-slot server passed the v19 mount preflight")
        } catch TLProductError.invalidConfiguration { }
        // A query serves no RDMA lane, so its answer names no link.
        var linkedServer = grantResponse(
            shareID: mount.remoteShareID, trustID: mount.peerTrustID,
            access: .readOnly)
        linkedServer[51] = 1
        do {
            _ = try TLAuthenticatedShareGrantProbe.access(
                from: linkedServer, expectedShareID: mount.remoteShareID,
                expectedTrustID: mount.peerTrustID)
            fatalError("an access answer that names a link passed the mount preflight")
        } catch TLProductError.invalidConfiguration { }
        try check(try TLAuthenticatedShareGrantProbe.access(
            from: grantResponse(
                shareID: mount.remoteShareID, trustID: mount.peerTrustID,
                access: .readOnly),
            expectedShareID: mount.remoteShareID,
            expectedTrustID: mount.peerTrustID) == .readOnly,
            "authenticated grant query maps server read-only access")
        try check(try TLAuthenticatedShareGrantProbe.access(
            from: grantResponse(
                shareID: mount.remoteShareID, trustID: mount.peerTrustID,
                access: .readWrite),
            expectedShareID: mount.remoteShareID,
            expectedTrustID: mount.peerTrustID) == .readWrite,
            "authenticated grant query maps server read-write access")
        do {
            _ = try TLAuthenticatedShareGrantProbe.access(
                from: grantResponse(
                    shareID: UUID(), trustID: mount.peerTrustID,
                    access: .readWrite),
                expectedShareID: mount.remoteShareID,
                expectedTrustID: mount.peerTrustID)
            fatalError("grant query accepted a different stable share identity")
        } catch TLProductError.invalidConfiguration { }
        do {
            _ = try TLAuthenticatedShareGrantProbe.access(
                from: grantResponse(
                    shareID: mount.remoteShareID, trustID: uuid(999),
                    access: .readWrite),
                expectedShareID: mount.remoteShareID,
                expectedTrustID: mount.peerTrustID)
            fatalError("grant query accepted a different trust epoch")
        } catch TLProductError.invalidConfiguration { }
        let synchronizedReadOnly = try trustStore.updateRemoteMountCatalog(
            id: mount.id, cachedPeerName: remotePeerName,
            cachedShareName: remoteShareName, cachedPort: remotePort,
            cachedAccess: .readOnly,
            catalogObservedAt: acknowledgedAt.addingTimeInterval(1))
        check(synchronizedReadOnly.cachedAccess == .readOnly,
              "catalog refresh persists the presentation access cache")
        let synchronizedReadWrite = try trustStore.updateRemoteMountCatalog(
            id: mount.id, cachedPeerName: remotePeerName,
            cachedShareName: remoteShareName, cachedPort: remotePort,
            cachedAccess: .readWrite,
            catalogObservedAt: acknowledgedAt.addingTimeInterval(2))
        check(synchronizedReadWrite.cachedAccess == .readWrite,
              "catalog refresh replaces the presentation access cache")
        let replacementPeerName = "Cancelled Replacement"
        do {
            let preflight = try trustStore.prepareRemoteMount(
                peerTrustID: activeEpoch.id,
                remoteShareID: remoteShareID,
                cachedPeerName: replacementPeerName,
                cachedShareName: remoteShareName)
            _ = try trustStore.saveRemoteMount(
                preflight,
                cachedPeerName: replacementPeerName,
                cachedShareName: remoteShareName,
                cachedPort: remotePort,
                cachedAccess: remoteAccess,
                catalogObservedAt: acknowledgedAt.addingTimeInterval(3),
                beforeCommit: { throw RemoteMountCommitCancellation.requested })
            fatalError("cancelled remote mount refresh replaced a connection")
        } catch RemoteMountCommitCancellation.requested { }
        try check(
            try trustStore.load().connections.first?.cachedPeerName ==
                synchronizedReadWrite.cachedPeerName,
            "remote mount cancellation preserves the saved connection")
        _ = try trustStore.prepareRemoteMount(
            peerTrustID: activeEpoch.id,
            remoteShareID: mount.remoteShareID,
            cachedPeerName: mount.cachedPeerName,
            cachedShareName: mount.cachedShareName)
        do {
            let remoteMountLease = try trustStore.acquireRemoteMountMutationLease()
            do {
                _ = try trustStore.acquireRemoteMountMutationLease()
                fatalError("remote mount mutation lease was acquired twice")
            } catch TLProductError.busy(let detail) {
                check(
                    detail.contains("remote mount change is already in progress"),
                    "remote mount lease reports a concurrent mutation")
            }
            withExtendedLifetime(remoteMountLease) { }
        }
        do {
            let foregroundFence = try trustStore.acquireShareLifecycleFence(
                id: share.id, inheritedByExec: true)
            let foregroundRuntime = try trustStore.acquireShareRuntimeLease(
                id: share.id, inheritedByExec: true)
            try withExtendedLifetime((foregroundFence, foregroundRuntime)) {
                try checkShareLifecycleFenceRejected(
                    by: trustStore, id: share.id,
                    "access change ignored a foreground share lifecycle fence")
                try check(
                    try trustStore.load().shares.first(where: {
                        $0.id == share.id
                    })?.readOnly == false,
                    "foreground-first contention preserves old saved access")
            }
        }

        var managedReplacement: TLRuntimeLease?
        do {
            let accessFence = try trustStore.acquireShareLifecycleFence(
                id: share.id)
            try withExtendedLifetime(accessFence) {
                try checkShareLifecycleFenceRejected(
                    by: trustStore, id: share.id,
                    "foreground share entered the confirmed stop-to-save boundary")
                try check(
                    try trustStore.load().shares.first(where: {
                        $0.id == share.id
                    })?.readOnly == false,
                    "access-first contention blocks the old mode before save")
                let stoppedRuntime = try trustStore.acquireShareRuntimeLease(
                    id: share.id)
                let updated = try trustStore.setShareAccess(
                    id: share.id, access: TLShareAccess.readOnly)
                check(updated.readOnly,
                      "fenced access change saves the new mode")
                stoppedRuntime.release()
                managedReplacement = try trustStore.acquireShareRuntimeLease(
                    id: share.id, inheritedByExec: true)
            }
        }
        try withExtendedLifetime(managedReplacement) {
            do {
                let foregroundAfterSuccess =
                    try trustStore.acquireShareLifecycleFence(id: share.id)
                try withExtendedLifetime(foregroundAfterSuccess) {
                    do {
                        _ = try trustStore.acquireShareRuntimeLease(id: share.id)
                        fatalError(
                            "foreground share displaced the managed replacement")
                    } catch TLProductError.busy(let detail) {
                        check(
                            detail.contains("already running or changing"),
                            "managed replacement alone holds runtime after success")
                    }
                    try check(
                        try trustStore.load().shares.first(where: {
                            $0.id == share.id
                        })?.readOnly == true,
                        "post-success foreground admission sees only the new mode")
                }
            }
        }
        managedReplacement = nil

        do {
            let failedRestartFence =
                try trustStore.acquireShareLifecycleFence(id: share.id)
            try withExtendedLifetime(failedRestartFence) {
                let stoppedRuntime = try trustStore.acquireShareRuntimeLease(
                    id: share.id)
                let updated = try trustStore.setShareAccess(
                    id: share.id, access: TLShareAccess.readWrite)
                check(!updated.readOnly,
                      "saved restart-failure fixture changes access")
                stoppedRuntime.release()
                try checkShareLifecycleFenceRejected(
                    by: trustStore, id: share.id,
                    "foreground share survived a saved restart failure")
            }
            let stoppedRuntimeProbe = try trustStore.acquireShareRuntimeLease(
                id: share.id)
            withExtendedLifetime(stoppedRuntimeProbe) { }
        }

        _ = try trustStore.setShareDesiredState(
            id: share.id, desiredState: .stopped)
        do {
            let stoppedAccessFence =
                try trustStore.acquireShareLifecycleFence(id: share.id)
            try withExtendedLifetime(stoppedAccessFence) {
                let stoppedRuntime = try trustStore.acquireShareRuntimeLease(
                    id: share.id)
                let updated = try trustStore.setShareAccess(
                    id: share.id, access: TLShareAccess.readOnly)
                check(
                    updated.readOnly && updated.desiredState == .stopped,
                    "stopped fenced access change preserves stopped intent")
                stoppedRuntime.release()
                try checkShareLifecycleFenceRejected(
                    by: trustStore, id: share.id,
                    "foreground share survived a stopped access change")
            }
            let stoppedRuntimeProbe = try trustStore.acquireShareRuntimeLease(
                id: share.id)
            withExtendedLifetime(stoppedRuntimeProbe) { }
        }
        _ = try trustStore.setShareDesiredState(
            id: share.id, desiredState: .running)
        do {
            let restoreFence = try trustStore.acquireShareLifecycleFence(
                id: share.id)
            try withExtendedLifetime(restoreFence) {
                _ = try trustStore.setShareAccess(
                    id: share.id, access: TLShareAccess.readWrite)
            }
        }
        do {
            let foregroundShare = try trustStore.acquireShareRuntimeLease(id: share.id)
            do {
                _ = try trustStore.acquireIdentityRenewalLeases()
                fatalError("identity renewal ignored a foreground share")
            } catch TLProductError.system(let detail) {
                check(detail.contains("Stop foreground share 'Fast Files'"),
                      "identity renewal rejects an unsupervised foreground share")
            }
            withExtendedLifetime(foregroundShare) { }
        }
        do {
            let foregroundConnection = try trustStore.acquireConnectionRuntimeLease(
                id: mount.id)
            do {
                _ = try trustStore.acquireIdentityRenewalLeases()
                fatalError("identity renewal ignored a foreground connection")
            } catch TLProductError.system(let detail) {
                check(detail.contains(
                    "Eject '\(mount.cachedShareName)' in Finder"),
                      "identity renewal rejects an unsupervised foreground connection")
            }
            withExtendedLifetime(foregroundConnection) { }
        }
        do {
            let renewalLeases = try trustStore.acquireIdentityRenewalLeases()
            check(renewalLeases.count == 4,
                  "identity renewal fences configuration and every runtime definition")
        }
        let brokerSocketPath =
            "/Users/test/Library/Group Containers/TEAM.com.dev7a.RotorFS.ipc/b/ABCDEF/s"
        let resource = mount.resourceURL(
            brokerSocketPath: brokerSocketPath, brokerPID: 12_345)!.absoluteString
        check(resource.contains(mount.id.uuidString.lowercased()),
              "mount resource carries the connection ID")
        check(!resource.contains(firstFingerprint.rawValue) &&
              !resource.contains(route.directAddress!),
              "extension resource omits peer identity and endpoint")
        let endpoint = sockaddr_un()
        check(brokerSocketPath.utf8.count <
                MemoryLayout.size(ofValue: endpoint.sun_path) &&
              resource.hasSuffix("&brokerPID=12345") &&
              resource.contains("brokerSocket=/Users/test/Library/Group%20Containers/"),
              "extension resource names the container socket and the broker process")
        // The sweep at Agent start asks the mount table which broker
        // session directories still have a volume standing on them, and
        // this is the only place a volume says so.
        check(TLMountRecord(
            source: resource, fileSystemType: "rotorfs",
            mountPoint: "/Volumes/" + mount.cachedShareName)
            .brokerSessionDirectoryName == "ABCDEF",
              "a mounted volume does not name the broker directory it stands on")
        check(mount.resourceURL(brokerSocketPath: brokerSocketPath, brokerPID: 0) == nil,
              "mount resource rejects a broker without a process ID")
        let overlongBrokerPath = "/" + String(
            repeating: "x",
            count: MemoryLayout.size(ofValue: endpoint.sun_path) - 1)
        check(mount.resourceURL(brokerSocketPath: overlongBrokerPath) == nil,
              "mount resource rejects a socket path at the sun_path limit")
        var stripedTrust = activeEpoch
        stripedTrust.routeHints = (0..<3).map { index in
            TLPeerRouteHint(host: "fe80::1%en\(index + 2)", controlPort: 19819,
                directAddress: "fe80::1%en\(index + 2)", rdmaDevice: "rdma_en\(index + 2)",
                authenticatedAt: route.authenticatedAt)
        }
        let laneDevices = Set(["rdma_en2", "rdma_en3", "rdma_en4"])
        let laneLivePorts = Set(["en2", "en3", "en4"])
        let stripeSelection = try TLConnectionTransportSelector.selectReadLanes(
            peerTrust: stripedTrust, activeRDMADevices: laneDevices,
            livePorts: laneLivePorts) { candidate, _ in
                let index = UInt8(candidate.rdmaDevice!.last!.wholeNumberValue!)
                return TLConnectionTransportProbeResult(access: .readWrite,
                    rdmaRoute: TLProbedRDMARoute(clientGID: Data(repeating: index, count: 16),
                        serverGID: Data(repeating: index + 10, count: 16)))
            }
        check(stripeSelection.selections.count == 3 && stripeSelection.access == .readWrite,
              "all independently proved lanes selected; mount restricts the grant later")
        for failedDevice in laneDevices {
            let attempted = RotorFSTestJournal()
            let surviving = try TLConnectionTransportSelector.selectReadLanes(
                peerTrust: stripedTrust, activeRDMADevices: laneDevices,
                livePorts: laneLivePorts) { candidate, _ in
                    let device = candidate.rdmaDevice!
                    attempted.record(device)
                    if device == failedDevice { throw TLPinnedTLSError.connection("link disappeared") }
                    let index = UInt8(device.last!.wholeNumberValue!)
                    return TLConnectionTransportProbeResult(access: .readOnly,
                        rdmaRoute: TLProbedRDMARoute(clientGID: Data(repeating: index, count: 16),
                            serverGID: Data(repeating: index + 10, count: 16)))
                }
            check(Set(attempted.recorded) == laneDevices && surviving.selections.count == 2 &&
                  !surviving.selections.contains { $0.rdmaDevice == failedDevice },
                  "a failed first, middle, or extra probe retains the two healthy lanes")
        }
        let cancellationProbes = RotorFSTestCounter()
        do {
            _ = try TLConnectionTransportSelector.selectReadLanes(
                peerTrust: stripedTrust, activeRDMADevices: laneDevices,
                livePorts: laneLivePorts,
                sessionStopRequested: { cancellationProbes.value >= 3 }) { candidate, _ in
                    cancellationProbes.increment()
                    if cancellationProbes.value == 3 {
                        throw TLPinnedTLSError.connection("cancelled")
                    }
                    let index = UInt8(candidate.rdmaDevice!.last!.wholeNumberValue!)
                    return TLConnectionTransportProbeResult(access: .readOnly,
                        rdmaRoute: TLProbedRDMARoute(clientGID: Data(repeating: index, count: 16),
                            serverGID: Data(repeating: index + 10, count: 16)))
                }
            fatalError("cancellation accepted previously proved lanes")
        } catch TLPinnedTLSError.connection { }
        check(cancellationProbes.value == 3, "cancellation stops selection even with two successful probes")
        // The setting allows reading across links; it does not require
        // more than one. A cable pulled leaves the lanes that remain, and
        // with none the caller takes the ordinary route walk.
        let single = try TLConnectionTransportSelector.selectReadLanes(
            peerTrust: stripedTrust, activeRDMADevices: laneDevices,
            livePorts: laneLivePorts) { candidate, _ in
                guard candidate.rdmaDevice == "rdma_en2" else {
                    throw TLPinnedTLSError.connection("link disappeared")
                }
                return TLConnectionTransportProbeResult(access: .readOnly,
                    rdmaRoute: TLProbedRDMARoute(clientGID: Data(repeating: 2, count: 16),
                        serverGID: Data(repeating: 12, count: 16)))
            }
        check(single.selections.map(\.rdmaDevice) == ["rdma_en2"] && single.access == .readOnly &&
              single.failedRoutes.count == 2,
              "a single surviving lane is enough to read over, and the failed routes are kept")
        let noLane = try TLConnectionTransportSelector.selectReadLanes(
            peerTrust: stripedTrust, activeRDMADevices: laneDevices,
            livePorts: laneLivePorts) { _, _ in
                throw TLPinnedTLSError.connection("link disappeared")
            }
        check(noLane.selections.isEmpty && noLane.access == nil &&
              Set(noLane.failedRoutes.compactMap(\.route.rdmaDevice)) == laneDevices,
              "no proved lane leaves the connection to the ordinary route walk, with every failure kept")
        // A port holds one cable to one Mac. A saved cable route on a port
        // that has since proved a route to another Mac is from before the
        // cable was moved, and trying it costs a connect timeout while a
        // mounted volume waits. It is left out unless the browse has just
        // found it again, and a route no later proof contradicts is tried.
        let moved = route.authenticatedAt.addingTimeInterval(60)
        var otherMac = activeEpoch
        otherMac.id = uuid(9_701)
        otherMac.fingerprint = try TLSPKIFingerprint(String(repeating: "7", count: 64))
        otherMac.routeHints = [
            TLPeerRouteHint(host: "fe80::9%en3", controlPort: 19819,
                directAddress: "fe80::9%en3", rdmaDevice: "rdma_en3",
                authenticatedAt: moved),
            TLPeerRouteHint(host: "fe80::8%en3", controlPort: 19819,
                directAddress: "fe80::8%en3", rdmaDevice: "rdma_en3",
                authenticatedAt: moved.addingTimeInterval(-30)),
            // A bridge address names no port, and an older proof moves none.
            TLPeerRouteHint(host: "fe80::9%bridge0", controlPort: 19819,
                directAddress: "fe80::9%bridge0", rdmaDevice: "rdma_en2",
                authenticatedAt: moved),
            TLPeerRouteHint(host: "fe80::9%en4", controlPort: 19819,
                directAddress: "fe80::9%en4", rdmaDevice: "rdma_en4",
                authenticatedAt: route.authenticatedAt.addingTimeInterval(-60)),
        ]
        var revokedMac = otherMac
        revokedMac.id = uuid(9_703)
        revokedMac.fingerprint = try TLSPKIFingerprint(String(repeating: "8", count: 64))
        revokedMac.state = .revoked
        revokedMac.routeHints[0].rdmaDevice = "rdma_en2"
        revokedMac.routeHints[0].directAddress = "fe80::9%en2"
        let otherMacsPorts = TLConnectionTransportSelector.cablePortsProvedForOtherMacs(
            than: stripedTrust, among: [stripedTrust, otherMac, revokedMac],
            browsed: laneDevices)
        check(otherMacsPorts == [
            "rdma_en3": moved,
            "rdma_en4": route.authenticatedAt.addingTimeInterval(-60),
        ], "a port's proof for another Mac is its latest cable route among the other active trusts")
        // The browse is what overrules the rule, so a port it did not look
        // at, or failed on, is answered for by no proof at all.
        check(TLConnectionTransportSelector.cablePortsProvedForOtherMacs(
            than: stripedTrust, among: [stripedTrust, otherMac, revokedMac],
            browsed: ["rdma_en4"]) == [
                "rdma_en4": route.authenticatedAt.addingTimeInterval(-60),
            ] && TLConnectionTransportSelector.cablePortsProvedForOtherMacs(
                than: stripedTrust, among: [stripedTrust, otherMac, revokedMac],
                browsed: []).isEmpty,
            "a port the browse did not look at keeps every saved route")
        let laneProbe: @Sendable (RotorFSTestJournal) -> @Sendable (
            TLConnectionTransportSelection, TLTransportProbeCancellation
        ) throws -> TLConnectionTransportProbeResult = { journal in
            { candidate, _ in
                let device = candidate.rdmaDevice!
                journal.record(device)
                let index = UInt8(device.last!.wholeNumberValue!)
                return TLConnectionTransportProbeResult(access: .readWrite,
                    rdmaRoute: TLProbedRDMARoute(clientGID: Data(repeating: index, count: 16),
                        serverGID: Data(repeating: index + 10, count: 16)))
            }
        }
        let movedProbes = RotorFSTestJournal()
        let afterMove = try TLConnectionTransportSelector.selectReadLanes(
            peerTrust: stripedTrust, activeRDMADevices: laneDevices,
            livePorts: laneLivePorts,
            cablePortsProvedForOtherMacs: otherMacsPorts,
            probe: laneProbe(movedProbes))
        check(Set(movedProbes.recorded) == ["rdma_en2", "rdma_en4"] &&
              Set(afterMove.selections.compactMap(\.rdmaDevice)) == ["rdma_en2", "rdma_en4"] &&
              afterMove.failedRoutes.isEmpty,
              "a saved cable route is not tried on a port that has since proved a route to another Mac")
        let foundAgainProbes = RotorFSTestJournal()
        let foundAgain = try TLConnectionTransportSelector.selectReadLanes(
            peerTrust: stripedTrust, activeRDMADevices: laneDevices,
            livePorts: laneLivePorts,
            additionalDirectCandidates: [TLConnectionTransportSelection(
                kind: .rdma, host: "fe80::1%en3", rdmaDevice: "rdma_en3",
                authenticatedAt: moved.addingTimeInterval(60), linkClass: .thunderbolt)],
            cablePortsProvedForOtherMacs: otherMacsPorts,
            probe: laneProbe(foundAgainProbes))
        check(Set(foundAgainProbes.recorded) == laneDevices &&
              foundAgain.selections.first { $0.rdmaDevice == "rdma_en3" }?.authenticatedAt ==
                route.authenticatedAt,
              "a route the browse found again is tried, as the saved route it is")
        let walkProbes = RotorFSTestJournal()
        let afterMoveWalk = try TLConnectionTransportSelector.select(
            peerTrust: stripedTrust, activeRDMADevices: ["rdma_en3", "rdma_en4"],
            livePorts: laneLivePorts,
            cablePortsProvedForOtherMacs: otherMacsPorts,
            probe: laneProbe(walkProbes))
        check(walkProbes.recorded == ["rdma_en4"] &&
              afterMoveWalk.selection.rdmaDevice == "rdma_en4",
              "the ordinary route walk leaves the same route out")
        // The ordinary walk takes those failures as known: it probes none
        // of them again and still reports the preferred route's failure.
        let reprobes = RotorFSTestCounter()
        do {
            _ = try TLConnectionTransportSelector.select(
                peerTrust: stripedTrust, activeRDMADevices: laneDevices,
                livePorts: laneLivePorts, alreadyFailed: noLane.failedRoutes
            ) { _, _ in
                reprobes.increment()
                throw TLPinnedTLSError.connection("probed again")
            }
            fatalError("a walk of failed routes succeeded")
        } catch TLPinnedTLSError.connection(let detail) {
            check(reprobes.value == 0 && detail == "link disappeared",
                  "the fallback walk does not probe a route the lane walk just failed")
        }
        var oneHint = stripedTrust
        oneHint.routeHints = [oneHint.routeHints[0]]
        let oneHintLanes = try TLConnectionTransportSelector.selectReadLanes(
            peerTrust: oneHint, activeRDMADevices: laneDevices,
            livePorts: laneLivePorts) { _, _ in
                TLConnectionTransportProbeResult(access: .readWrite,
                    rdmaRoute: TLProbedRDMARoute(clientGID: Data(repeating: 1, count: 16),
                        serverGID: Data(repeating: 11, count: 16)))
            }
        check(oneHintLanes.selections.count == 1,
              "a Mac on one cable reads over that one lane")
        for deniedProbe in [1, 3] {
            let attempts = RotorFSTestCounter()
            do {
                _ = try TLConnectionTransportSelector.selectReadLanes(
                    peerTrust: stripedTrust, activeRDMADevices: laneDevices,
                    livePorts: laneLivePorts
                ) { candidate, _ in
                    attempts.increment()
                    if attempts.value == deniedProbe { throw TLPinnedTLSError.localNetworkDenied }
                    let index = UInt8(candidate.rdmaDevice!.last!.wholeNumberValue!)
                    return TLConnectionTransportProbeResult(access: .readOnly,
                        rdmaRoute: TLProbedRDMARoute(
                            clientGID: Data(repeating: index, count: 16),
                            serverGID: Data(repeating: index + 10, count: 16)))
                }
                fatalError("Local Network denial accepted earlier proved lanes")
            } catch TLPinnedTLSError.localNetworkDenied { }
            check(attempts.value == deniedProbe,
                  "Local Network denial ends multi-lane selection immediately")
        }
        for failure in [0, 2, 3] {
            var trust = stripedTrust
            if failure == 0 { trust.state = .prepared }
            let probes = RotorFSTestCounter()
            do {
                _ = try TLConnectionTransportSelector.selectReadLanes(peerTrust: trust,
                    activeRDMADevices: laneDevices,
                    livePorts: laneLivePorts) { _, _ in
                    probes.increment()
                    let count = probes.value
                    return TLConnectionTransportProbeResult(access: failure == 3 && count == 2 ? .readOnly : .readWrite,
                        rdmaRoute: TLProbedRDMARoute(clientGID: Data(repeating: UInt8(count), count: 16),
                            serverGID: Data(repeating: failure == 2 ? 10 : UInt8(count + 10), count: 16)))
                }
                fatalError("unsafe read lanes accepted")
            } catch let error as RotorFSMultiLinkConnectionFailure {
                let expected: RotorFSMultiLinkConnectionFailure = failure == 0
                    ? .trustRequired : .inconsistentLinks
                check(error == expected, "unsafe lanes retain the specific actionable refusal")
            }
        }
        let provedRoute = TLProbedRDMARoute(
            clientGID: Data(repeating: 0x12, count: 16),
            serverGID: Data(repeating: 0x34, count: 16))
        let directSelection = TLConnectionTransportSelection(
            kind: .rdma, host: route.directAddress!,
            rdmaDevice: route.rdmaDevice,
            authenticatedAt: route.authenticatedAt,
            rdmaRoute: provedRoute)
        for address in ["10.0.20.1", "fe80::1234:5678:abcd:ef01%en7", "fe80::1%bridge0",
                        "fe80::1%en7", "fe80::1234%en123"] {
            try check(TLProductStore.validatedAddress(address) == address,
                      "valid direct address survives validation")
            try check(TLProductStore.validatedHost(address) == address,
                      "scoped numeric host survives credential host validation")
        }
        for address in ["fe80::1", "fe80::1%7", "fe80::1%", "fe80::1%en7%en8",
                        "2001:db8::1%en7", "::1%lo0", "fe80::1%en7\n",
                        "fe80::1%abcdefghijklmnop", "10.0.0.1\0suffix"] {
            do {
                _ = try TLProductStore.validatedAddress(address)
                fatalError("unsafe scoped address accepted: \(address)")
            } catch TLProductError.invalidAddress { }
        }
        var ipv6Trust = activeEpoch
        let ipv6Hint = TLPeerRouteHint(
            host: "fe80::1234:5678:abcd:ef01%en7", controlPort: 19_819,
            directAddress: "fe80::1234:5678:abcd:ef01%en7", rdmaDevice: "rdma_en7",
            authenticatedAt: route.authenticatedAt)
        ipv6Trust.routeHints = [ipv6Hint]
        let ipv6Selection = TLConnectionTransportSelection(
            kind: .rdma, host: ipv6Hint.directAddress!, rdmaDevice: ipv6Hint.rdmaDevice,
            authenticatedAt: ipv6Hint.authenticatedAt, rdmaRoute: provedRoute)
        let ipv6Response = try TLCredentialBroker.response(
            for: mount, peerTrust: ipv6Trust, selection: ipv6Selection)
        check(ipv6Response.count == 1440 &&
              String(data: ipv6Response[32..<(32 + ipv6Selection.host.utf8.count)],
                     encoding: .ascii) == ipv6Selection.host &&
              ipv6Response[512..<528] == provedRoute.clientGID,
              "the broker response preserves the scoped IPv6 address and exact GID receipt")

        let response = try TLCredentialBroker.response(
            for: mount, peerTrust: activeEpoch,
            selection: directSelection)
        check(response.count == TLCredentialBroker.responseBytes,
              "broker response layout")
        for name in ["Cafe\u{301}", "\u{feff}share", "a\0b", String(repeating: "é", count: 32)] {
            var named = mount
            named.cachedShareName = name
            let encoded = try TLCredentialBroker.response(for: named, peerTrust: activeEpoch,
                selection: directSelection)
            check(encoded[352..<(352 + name.utf8.count)] == Data(name.utf8),
                "broker encoder preserves share-name UTF-8 without normalization or NUL truncation")
        }
        for invalid in [TLProbedRDMARoute(clientGID: Data(), serverGID: provedRoute.serverGID),
                        TLProbedRDMARoute(clientGID: provedRoute.clientGID, serverGID: provedRoute.clientGID),
                        TLProbedRDMARoute(clientGID: Data(repeating: 0, count: 16), serverGID: provedRoute.serverGID)] {
            check(!invalid.isValid, "shared exact-endpoint validator rejects malformed proof")
            var selection = directSelection
            selection.rdmaRoute = invalid
            do {
                _ = try TLCredentialBroker.response(for: mount, peerTrust: activeEpoch, selection: selection)
                fatalError("broker encoded a malformed endpoint proof")
            } catch TLProductError.invalidConfiguration { }
        }
        check(response[512..<528] == provedRoute.clientGID &&
              response[528..<544] == provedRoute.serverGID,
              "broker binds both exact RDMA endpoints proved before mount")
        let lanePaths = (1...3).map { "/private/tmp/rotorfs-lane-\($0)/s" }
        for access in [TLShareAccess.readOnly, .readWrite] {
            var laneMount = mount
            laneMount.cachedAccess = access
            let singleLaneResponse = try TLCredentialBroker.response(
                for: laneMount, peerTrust: activeEpoch, selection: directSelection)
            for auxiliaryCount in 1...3 {
                let paths = Array(lanePaths.prefix(auxiliaryCount))
                let encoded = try TLCredentialBroker.response(
                    for: laneMount, peerTrust: activeEpoch,
                    selection: directSelection, readLaneSockets: paths)
                check(encoded.count == 1440 && encoded[15] == (access == .readWrite ? 1 : 0) &&
                      encoded.prefix(544) == singleLaneResponse.prefix(544) &&
                      Array(encoded[544..<548]) == [0, 0, 0, UInt8(auxiliaryCount + 1)],
                      "two- through four-lane credentials preserve authenticated access, exact primary identity and total lane count")
                for index in 0..<3 {
                    let start = 548 + index * 104
                    let slot = Array(encoded[start..<(start + 104)])
                    let expected = index < paths.count ? Array(paths[index].utf8) : []
                    check(Array(slot.prefix(expected.count)) == expected &&
                          slot.dropFirst(expected.count).allSatisfy { $0 == 0 },
                          "lane paths retain order and leave terminators, padding and unused slots zero")
                }
            }
            let longestLanePath = "/" + String(repeating: "é", count: 51)
            let longestLaneResponse = try TLCredentialBroker.response(
                for: laneMount, peerTrust: activeEpoch, selection: directSelection,
                readLaneSockets: [longestLanePath])
            check(Array(longestLaneResponse[548..<651]) == Array(longestLanePath.utf8) &&
                  longestLaneResponse[651] == 0,
                  "the lane path limit counts UTF-8 bytes and reserves its terminating NUL")
            let metadataPath = "/private/tmp/rotorfs-metadata/s"
            let metadataResponse = try TLCredentialBroker.response(
                for: laneMount, peerTrust: activeEpoch, selection: directSelection,
                readLaneSockets: [lanePaths[0]], metadataSocket: metadataPath)
            check(metadataResponse.count == 1440 &&
                  Array(metadataResponse[544..<548]) == [0, 0, 0, 2] &&
                  metadataResponse[15] == (access == .readWrite ? 1 : 0) &&
                  Array(metadataResponse[860..<(860 + metadataPath.utf8.count)]) == Array(metadataPath.utf8) &&
                  metadataResponse[(860 + metadataPath.utf8.count)...].allSatisfy { $0 == 0 },
                  "metadata control gets one separate terminated slot without changing data lanes or access")
            check(singleLaneResponse[860..<964].allSatisfy { $0 == 0 },
                  "a leaf credential has no nested metadata broker")
            check(singleLaneResponse[964..<1020].allSatisfy { $0 == 0 } &&
                  metadataResponse[964..<1020].allSatisfy { $0 == 0 },
                  "a credential names no shared region and no link")
            let longestMetadata = try TLCredentialBroker.response(
                for: laneMount, peerTrust: activeEpoch, selection: directSelection,
                metadataSocket: longestLanePath)
            check(Array(longestMetadata[860..<963]) == Array(longestLanePath.utf8) &&
                  longestMetadata[963] == 0,
                  "metadata path capacity counts UTF-8 bytes")
            for invalid in ["", "relative/path", "/" + String(repeating: "x", count: 103),
                            "/private/tmp/meta\0suffix", lanePaths[0]] {
                do {
                    _ = try TLCredentialBroker.response(for: laneMount, peerTrust: activeEpoch,
                        selection: directSelection, readLaneSockets: [lanePaths[0]],
                        metadataSocket: invalid)
                    fatalError("broker encoded an invalid or aliased metadata path")
                } catch TLProductError.invalidConfiguration { }
            }
            let invalidLanePaths = [
                [""], ["relative/path"], ["/" + String(repeating: "x", count: 103)],
                [lanePaths[0], lanePaths[0]], ["/private/tmp/lane\0suffix"],
                ["/private/tmp/Caf\u{e9}/s", "/private/tmp/Cafe\u{301}/s"],
                lanePaths + ["/private/tmp/rotorfs-lane-4/s"],
            ]
            for paths in invalidLanePaths {
                do {
                    _ = try TLCredentialBroker.response(
                        for: laneMount, peerTrust: activeEpoch,
                        selection: directSelection, readLaneSockets: paths)
                    fatalError("broker encoded an invalid lane path list")
                } catch TLProductError.invalidConfiguration { }
            }
            // The write lanes: one for each read lane of a session that
            // writes, after the region and the link.
            let writerPaths = (0...3).map { "/private/tmp/rotorfs-writer-\($0)/s" }
            for auxiliaryCount in 0...3 {
                let readers = Array(lanePaths.prefix(auxiliaryCount))
                let writers = Array(writerPaths.prefix(auxiliaryCount + 1))
                guard access == .readWrite else {
                    do {
                        _ = try TLCredentialBroker.response(
                            for: laneMount, peerTrust: activeEpoch, selection: directSelection,
                            readLaneSockets: readers, writeLaneSockets: writers)
                        fatalError("broker listed write lanes for a session that may not write")
                    } catch TLProductError.invalidConfiguration { }
                    continue
                }
                let without = try TLCredentialBroker.response(
                    for: laneMount, peerTrust: activeEpoch, selection: directSelection,
                    readLaneSockets: readers)
                let encoded = try TLCredentialBroker.response(
                    for: laneMount, peerTrust: activeEpoch, selection: directSelection,
                    readLaneSockets: readers, writeLaneSockets: writers)
                check(without[1020...].allSatisfy { $0 == 0 },
                      "a credential with no write lane leaves their count and their slots zero")
                check(encoded.count == 1440 && encoded.prefix(1020) == without.prefix(1020) &&
                      Array(encoded[1020..<1024]) == [0, 0, 0, UInt8(writers.count)],
                      "the write lanes follow the region and the link and change nothing before them")
                for index in 0..<4 {
                    let start = 1024 + index * 104
                    let slot = Array(encoded[start..<(start + 104)])
                    let expected = index < writers.count ? Array(writers[index].utf8) : []
                    check(Array(slot.prefix(expected.count)) == expected &&
                          slot.dropFirst(expected.count).allSatisfy { $0 == 0 },
                          "write-lane paths retain order and leave terminators, padding and unused slots zero")
                }
            }
            if access == .readWrite {
                let metadataPath = "/private/tmp/rotorfs-metadata/s"
                let invalidWriters = [
                    [writerPaths[0]], Array(writerPaths.prefix(3)),
                    [writerPaths[0], writerPaths[0]], [writerPaths[0], lanePaths[0]],
                    [writerPaths[0], metadataPath], [writerPaths[0], ""],
                    [writerPaths[0], "relative/path"],
                    [writerPaths[0], "/private/tmp/writer\0suffix"],
                    [writerPaths[0], "/" + String(repeating: "x", count: 103)],
                ]
                for writers in invalidWriters {
                    do {
                        _ = try TLCredentialBroker.response(
                            for: laneMount, peerTrust: activeEpoch, selection: directSelection,
                            readLaneSockets: [lanePaths[0]], writeLaneSockets: writers,
                            metadataSocket: metadataPath)
                        fatalError("broker encoded an invalid write-lane path list")
                    } catch TLProductError.invalidConfiguration { }
                }
            }
        }
        // Changing the multi-link preference or the catalog grant cannot
        // change a standing mount's intent. Check primary and child wire flags,
        // including RO share -> RW and a current RW share -> RO downgrade (the
        // authenticated share hello must still refuse the latter with EROFS).
        for intent in [TLShareAccess.readOnly, .readWrite] {
            for currentGrant in [TLShareAccess.readOnly, .readWrite] {
                let access = TLCredentialBroker.credentialAccess(
                    for: .mountedCredential(intent), catalogAccess: currentGrant)
                check(access == intent, "a standing mount keeps its access through preference and grant changes")
                var resumed = mount
                resumed.cachedAccess = access
                for sockets in [[String](), ["/private/tmp/rotorfs-lane/s"]] {
                    let encoded = try TLCredentialBroker.response(
                        for: resumed, peerTrust: activeEpoch, selection: directSelection,
                        readLaneSockets: sockets)
                    check(encoded[15] == (intent == .readWrite ? 1 : 0),
                          "primary and auxiliary credentials carry the same mounted access")
                }
                check(TLCredentialBroker.credentialAccess(for: .credential,
                    catalogAccess: currentGrant) == currentGrant,
                    "a fresh mount asks for its share's current grant, however many links it uses")
            }
        }
        var unprovedSelection = directSelection
        unprovedSelection.rdmaRoute = nil
        do {
            _ = try TLCredentialBroker.response(
                for: mount, peerTrust: activeEpoch, selection: unprovedSelection)
            fatalError("broker accepted an unproved direct route")
        } catch TLProductError.invalidConfiguration { }
        var probeFields = [
            "access": "read_write",
            "clientGID": String(repeating: "12", count: 16),
            "serverGID": String(repeating: "34", count: 16),
            "device": route.rdmaDevice!,
            "peerFingerprint": activeEpoch.fingerprint.rawValue,
            "trustID": mount.peerTrustID.uuidString.lowercased(),
            "shareID": mount.remoteShareID.uuidString.lowercased(),
        ]
        let receipt = try TLShareRouteProbeProcess.result(
            from: JSONSerialization.data(withJSONObject: probeFields),
            connection: mount, peerTrust: activeEpoch, selection: directSelection)
        check(receipt.access == .readWrite && receipt.rdmaRoute == provedRoute,
              "native route receipt retains the exact successful endpoint pair")
        for (field, rejectedValue) in [
            ("clientGID", String(repeating: "00", count: 16)),
            ("clientGID", String(repeating: "A1", count: 16)),
            ("serverGID", String(repeating: "12", count: 16)),
            ("serverGID", "ab"),
            ("device", "rdma_other"),
            ("peerFingerprint", String(repeating: "0", count: 64)),
            ("trustID", uuid(888).uuidString.lowercased()),
            ("shareID", uuid(889).uuidString.lowercased()),
            ("access", "unknown"),
            ("unexpected", "extra"),
        ] {
            let original = probeFields[field]
            probeFields[field] = rejectedValue
            do {
                _ = try TLShareRouteProbeProcess.result(
                    from: JSONSerialization.data(withJSONObject: probeFields),
                    connection: mount, peerTrust: activeEpoch, selection: directSelection)
                fatalError("native receipt accepted invalid field: \(field)")
            } catch TLProductError.invalidConfiguration { }
            probeFields[field] = original
        }
        let probeCommand = try TLShareRouteProbeProcess.command(
            connection: mount, peerTrust: activeEpoch, selection: directSelection)
        check(probeCommand.peerFingerprint == activeEpoch.fingerprint.rawValue &&
              probeCommand.trustID == mount.peerTrustID &&
              probeCommand.shareID == mount.remoteShareID &&
              probeCommand.rdmaDevice == route.rdmaDevice,
              "route preflight uses pinned share authorization, never pairing mode")
        // A command's output is captured within its bound, and a stop
        // request ends the command early.
        func boundedOutput(
            _ executable: String, _ arguments: [String],
            shouldStop: () -> Bool
        ) -> String? {
            TLDirectConnectionProfile.commandOutputSample(
                executable, arguments, shouldStop: shouldStop,
                timeoutSeconds: 20, requiresFreshDeviceSample: false)?.output
        }
        check(boundedOutput(
            "/usr/bin/printf", ["bounded probe"], shouldStop: { false }) == "bounded probe" &&
              boundedOutput(
                "/bin/sleep", ["20"], shouldStop: { true }) == nil,
              "native probe capture is bounded and honors cancellation before spawn")
        // A stop raised once the probe has set its TERM trap sends TERM,
        // waits out the termination grace from the stop, and kills it. Its
        // deadline lies far past the hang guard, so a call that ends inside
        // the guard ended on the grace.
        let cancelledProbePID = temporary.appendingPathComponent("cancelled-route-probe.pid")
        let terminationGrace = TLMonotonicTimePolicy.nanoseconds(
            for: TLConnectionRelayInterruptionPolicy
                .maximumSynchronousRDMAProbeSeconds -
                TLConnectionRelayInterruptionPolicy
                    .maximumSuccessfulRDMAProbeSeconds)
        let cancelledProbe = TLSLoopbackCall {
            var stoppedAt: UInt64?
            let output = TLDirectConnectionProfile.commandOutputSample(
                stalledProbe.path, [cancelledProbePID.path],
                shouldStop: {
                    if stoppedAt == nil, probePID(cancelledProbePID) != nil {
                        stoppedAt = DispatchTime.now().uptimeNanoseconds
                    }
                    return stoppedAt != nil
                },
                timeoutSeconds: 3_600, requiresFreshDeviceSample: false)?.output
            guard output == nil, let stoppedAt else {
                throw TLProductError.system("the probe was not stopped")
            }
            guard DispatchTime.now().uptimeNanoseconds - stoppedAt >=
                    terminationGrace else {
                throw TLProductError.system(
                    "the probe was killed before its termination grace")
            }
        }
        let cancelledProbeEnd = cancelledProbe.outcome(within: testHangGuardSeconds)
        guard case .returned = cancelledProbeEnd,
              let cancelledProcessID = probePID(cancelledProbePID) else {
            fatalError("cancelling a TERM-ignoring route probe uses the termination grace, not its deadline: \(cancelledProbeEnd)")
        }
        check(awaitReaped(cancelledProcessID),
              "a cancelled TERM-ignoring route probe has no surviving or unreaped child")
        var brokerTrustUUID = mount.peerTrustID.uuid
        let brokerTrustBytes = withUnsafeBytes(of: &brokerTrustUUID) {
            Array($0)
        }
        var shareUUID = mount.remoteShareID.uuid
        let shareBytes = withUnsafeBytes(of: &shareUUID) { Array($0) }
        check(Array(response[416..<432]) == brokerTrustBytes &&
              Array(response[432..<448]) == shareBytes,
              "broker binds the extension handshake to trust and share IDs")
        check(!String(decoding: response, as: UTF8.self)
            .contains(firstFingerprint.rawValue),
              "broker response does not expose the pinned identity")

        var wifiOnlyEpoch = activeEpoch
        wifiOnlyEpoch.routeHints = [TLPeerRouteHint(
            host: "peer-a.local", controlPort: route.controlPort,
            directAddress: nil, rdmaDevice: nil,
            authenticatedAt: route.authenticatedAt)]
        let tcpSelection = TLConnectionTransportSelection(
            kind: .authenticatedTCP, host: "peer-a.local",
            rdmaDevice: nil, authenticatedAt: route.authenticatedAt)
        let wifiResponse = try TLCredentialBroker.response(
            for: mount, peerTrust: wifiOnlyEpoch,
            selection: tcpSelection)
        check(Array(wifiResponse[12..<16]) == [0, 0, 0, 3] &&
              Array(wifiResponse[18..<20]) == [0, 0] &&
              Array(wifiResponse[20..<22]) == [0, 12] &&
              Array(wifiResponse[22..<24]) == [0, 0],
              "broker encodes a trusted Wi-Fi-only route as initial TCP")
        check(String(
            data: wifiResponse[96..<108], encoding: .ascii) == "peer-a.local",
              "broker carries the authenticated TCP host without direct credentials")
        check(wifiResponse[512..<544].allSatisfy({ $0 == 0 }),
              "TCP carries no RDMA endpoint credentials")
        do {
            _ = try TLCredentialBroker.response(
                for: mount, peerTrust: wifiOnlyEpoch,
                selection: tcpSelection, readLaneSockets: [lanePaths[0]])
            fatalError("TCP credential encoded auxiliary RDMA lanes")
        } catch TLProductError.invalidConfiguration { }
        do {
            _ = try TLCredentialBroker.response(
                for: mount, peerTrust: wifiOnlyEpoch, selection: tcpSelection,
                metadataSocket: "/private/tmp/metadata/s")
            fatalError("TCP credential encoded a metadata sibling")
        } catch TLProductError.invalidConfiguration { }
        do {
            _ = try TLCredentialBroker.response(
                for: mount, peerTrust: wifiOnlyEpoch,
                selection: directSelection)
            fatalError("direct broker response omitted its direct address")
        } catch TLProductError.invalidConfiguration { }

        var incompleteDirectEpoch = wifiOnlyEpoch
        incompleteDirectEpoch.routeHints[0].directAddress = "10.0.20.2"
        do {
            let incompleteSelection = TLConnectionTransportSelection(
                kind: .rdma, host: "10.0.20.2",
                rdmaDevice: nil,
                authenticatedAt: route.authenticatedAt)
            _ = try TLCredentialBroker.response(
                for: mount, peerTrust: incompleteDirectEpoch,
                selection: incompleteSelection)
            fatalError("broker accepted mismatched direct route fields")
        } catch TLProductError.invalidConfiguration { }

        var unsafeTCPHostEpoch = wifiOnlyEpoch
        unsafeTCPHostEpoch.routeHints[0].host = "Studio Local"
        do {
            let unsafeSelection = TLConnectionTransportSelection(
                kind: .authenticatedTCP, host: "Studio Local",
                rdmaDevice: nil,
                authenticatedAt: route.authenticatedAt)
            _ = try TLCredentialBroker.response(
                for: mount, peerTrust: unsafeTCPHostEpoch,
                selection: unsafeSelection)
            fatalError("broker accepted an unsafe TCP fallback host")
        } catch TLProductError.invalidConfiguration { }

        let routeOrderBase = Date(timeIntervalSince1970: 30_000)
        var routeOrderTrust = activeEpoch
        routeOrderTrust.routeHints = [
            TLPeerRouteHint(
                host: "alpha.local", controlPort: route.controlPort,
                directAddress: "10.0.20.1", rdmaDevice: "rdma_en7",
                authenticatedAt: routeOrderBase, linkClass: .wifi),
            TLPeerRouteHint(
                host: "zeta.local", controlPort: route.controlPort,
                directAddress: "10.0.20.9", rdmaDevice: "rdma_en9",
                authenticatedAt: routeOrderBase.addingTimeInterval(2),
                linkClass: .ethernet),
            TLPeerRouteHint(
                host: "beta.local", controlPort: route.controlPort,
                directAddress: "10.0.20.2", rdmaDevice: "rdma_en8",
                authenticatedAt: routeOrderBase, linkClass: .ethernet),
            TLPeerRouteHint(
                host: "tcp-only.local", controlPort: route.controlPort,
                directAddress: nil, rdmaDevice: nil,
                authenticatedAt: routeOrderBase.addingTimeInterval(20)),
            TLPeerRouteHint(
                host: "wired.local", controlPort: route.controlPort,
                directAddress: nil, rdmaDevice: nil,
                authenticatedAt: routeOrderBase.addingTimeInterval(5),
                linkClass: .ethernet),
            TLPeerRouteHint(
                host: "wireless.local", controlPort: route.controlPort,
                directAddress: nil, rdmaDevice: nil,
                authenticatedAt: routeOrderBase.addingTimeInterval(30),
                linkClass: .wifi),
        ]
        let orderedRoutes = TLConnectionTransportSelector.orderedCandidates(
            peerTrust: routeOrderTrust,
            activeRDMADevices: ["rdma_en7", "rdma_en8", "rdma_en9"],
            livePorts: ["en7", "en8", "en9"])
        check(
            orderedRoutes.map(\.endpointKey) == [
                "rdma|10.0.20.9|rdma_en9",
                "rdma|10.0.20.1|rdma_en7",
                "rdma|10.0.20.2|rdma_en8",
                "authenticated_tcp|wired.local|",
                "authenticated_tcp|wireless.local|",
                "authenticated_tcp|tcp-only.local|",
                "authenticated_tcp|zeta.local|",
                "authenticated_tcp|alpha.local|",
                "authenticated_tcp|beta.local|",
            ],
            "transport routes put the cable first, then wired before Wi-Fi, newest authentication inside a class, and an unnamed link last, a cabled hint's own host name among them")

        let directProbeOrder = RotorFSTestJournal()
        let secondDirect = try TLConnectionTransportSelector.select(
            peerTrust: routeOrderTrust,
            activeRDMADevices: ["rdma_en7", "rdma_en8", "rdma_en9"],
            livePorts: ["en7", "en8", "en9"]
        ) { candidate, _ in
            directProbeOrder.record(candidate.endpointKey)
            if candidate.host == "10.0.20.9" {
                throw TLProductError.system("test direct preflight failure")
            }
            return TLConnectionTransportProbeResult(access: .readWrite, rdmaRoute: provedRoute)
        }
        check(
            secondDirect.selection.endpointKey ==
                "rdma|10.0.20.1|rdma_en7" &&
                directProbeOrder.recorded == [
                    "rdma|10.0.20.9|rdma_en9",
                    "rdma|10.0.20.1|rdma_en7",
                ],
            "a failed direct preflight selects the next ordered direct route, one direct probe at a time")

        // The stagger outlasts any wait here, so the next TCP candidate
        // starts only once the one before it has failed.
        let serialRace = TLConnectionTransportRacePolicy(
            staggerSeconds: 600, tieWindowSeconds: 600)
        let tcpProbeOrder = RotorFSTestJournal()
        let selectedTCP = try TLConnectionTransportSelector.select(
            peerTrust: routeOrderTrust,
            activeRDMADevices: ["rdma_en7", "rdma_en8", "rdma_en9"],
            livePorts: ["en7", "en8", "en9"], policy: serialRace
        ) { candidate, _ in
            tcpProbeOrder.record(candidate.endpointKey)
            if candidate.kind == .rdma {
                throw TLProductError.system("test direct preflight failure")
            }
            return TLConnectionTransportProbeResult(access: .readOnly)
        }
        check(
            selectedTCP.selection.endpointKey ==
                "authenticated_tcp|wired.local|" &&
                tcpProbeOrder.recorded == [
                    "rdma|10.0.20.9|rdma_en9",
                    "rdma|10.0.20.1|rdma_en7",
                    "rdma|10.0.20.2|rdma_en8",
                    "authenticated_tcp|wired.local|",
                ],
            "a TCP candidate that proves access at once wins before the stagger starts another")

        let beforeRouteRefresh = try trustStore.load()
        let refreshedSelection = try trustStore.recordProbedDirectRoute(
            peerTrust: activeEpoch, selection: directSelection,
            at: route.authenticatedAt.addingTimeInterval(500))
        let afterRouteRefresh = try trustStore.load()
        check(refreshedSelection.authenticatedAt == route.authenticatedAt.addingTimeInterval(500) &&
              refreshedSelection.rdmaRoute == provedRoute &&
              afterRouteRefresh.shares == beforeRouteRefresh.shares &&
              afterRouteRefresh.connections == beforeRouteRefresh.connections &&
              afterRouteRefresh.peerTrusts.map(\.id) == beforeRouteRefresh.peerTrusts.map(\.id),
              "successful physical proof refreshes ordering without changing shares, connections, or trust epochs")
        let refreshedTrust = try trustStore.peerTrust(id: activeEpoch.id)
        let refreshedBrokerResponse = try TLCredentialBroker.response(
            for: mount, peerTrust: refreshedTrust, selection: refreshedSelection)
        check(refreshedBrokerResponse[512..<528] == provedRoute.clientGID,
              "persisted authentication time still accepts the exact selected runtime proof")
        let refreshedConfigurationJSON = String(
            decoding: try JSONEncoder().encode(afterRouteRefresh), as: UTF8.self)
        check(refreshedTrust.routeHints.count == activeEpoch.routeHints.count &&
              !refreshedConfigurationJSON.contains("clientGID"),
              "route proof retains the existing route set and never persists runtime endpoint proof")
        // A second proof of the same route from the older snapshot, as a
        // Connect that overlapped the first one makes, is a re-proof: it
        // commits, and the route keeps the later of the two times.
        let reproved = try trustStore.recordProbedDirectRoute(
            peerTrust: activeEpoch, selection: directSelection,
            at: route.authenticatedAt.addingTimeInterval(400))
        try check(reproved.authenticatedAt == refreshedSelection.authenticatedAt &&
                  trustStore.peerTrust(id: activeEpoch.id).routeHints == refreshedTrust.routeHints,
                  "a proof from an older snapshot re-proves an unchanged route without moving its time back")
        var wrongProofIdentity = activeEpoch
        wrongProofIdentity.fingerprint = try TLSPKIFingerprint(String(
            repeating: activeEpoch.fingerprint.rawValue.first == "a" ? "b" : "a",
            count: 64))
        do {
            _ = try trustStore.recordProbedDirectRoute(
                peerTrust: wrongProofIdentity, selection: refreshedSelection)
            fatalError("proof refreshed a different pinned peer identity")
        } catch TLProductError.invalidConfiguration { }

        let discoveredSelection = TLConnectionTransportSelection(
            kind: .rdma, host: ipv6Selection.host,
            rdmaDevice: ipv6Selection.rdmaDevice, authenticatedAt: Date())
        let savedEthernet = TLPeerRouteHint(
            host: "saved-ethernet.local", controlPort: 19_819,
            directAddress: nil, rdmaDevice: nil, authenticatedAt: Date(),
            linkClass: .ethernet)
        let ethernetTrust = try trustStore.recordAuthenticatedPeerContact(
            id: refreshedTrust.id, displayName: refreshedTrust.displayName,
            routeHint: savedEthernet)
        for invalidReceipt in [false, true] {
            let beforeFailedDiscovery = try Data(contentsOf: trustURL)
            let fallbackProbeOrder = RotorFSTestJournal()
            let fallback = try TLConnectionTransportSelector.select(
                peerTrust: ethernetTrust, activeRDMADevices: ["rdma_en7"],
                livePorts: ["en7"], policy: serialRace,
                additionalDirectCandidates: [discoveredSelection]
            ) { candidate, _ in
                fallbackProbeOrder.record(candidate.endpointKey)
                if candidate.kind == .rdma {
                    if invalidReceipt {
                        return TLConnectionTransportProbeResult(
                            access: .readWrite,
                            rdmaRoute: TLProbedRDMARoute(
                                clientGID: Data(repeating: 0, count: 16),
                                serverGID: provedRoute.serverGID))
                    }
                    throw TLProductError.system("new IPv6 physical probe failed")
                }
                check(candidate.host == savedEthernet.host,
                      "failed discovery must not invent an IPv6 TCP fallback")
                return TLConnectionTransportProbeResult(
                    access: .readOnly, provedLinkClass: .ethernet)
            }
            check(fallback.selection.kind == .authenticatedTCP &&
                  fallback.selection.host == savedEthernet.host &&
                  fallback.selection.linkClass == .ethernet &&
                  fallback.selection.rdmaRoute == nil && fallback.access == .readOnly &&
                  fallbackProbeOrder.recorded == [
                    discoveredSelection.endpointKey,
                    "authenticated_tcp|saved-ethernet.local|",
                  ], "a failed or invalid new IPv6 proof falls back to the saved Ethernet route")
            try check(Data(contentsOf: trustURL) == beforeFailedDiscovery &&
                      trustStore.peerTrust(id: refreshedTrust.id).routeHints == ethernetTrust.routeHints,
                      "a failed new IPv6 proof leaves the persisted route hints untouched")
        }

        let discoveryProbeOrder = RotorFSTestJournal()
        let discovered = try TLConnectionTransportSelector.select(
            peerTrust: refreshedTrust, activeRDMADevices: ["rdma_en7"],
            livePorts: ["en7"],
            additionalDirectCandidates: [
                TLConnectionTransportSelection(
                    kind: .authenticatedTCP, host: "unproved.local", rdmaDevice: nil,
                    authenticatedAt: Date()),
                discoveredSelection, discoveredSelection,
            ]
        ) { candidate, _ in
            discoveryProbeOrder.record(candidate.endpointKey)
            check(candidate.rdmaRoute == nil, "discovered route cannot carry a proof into its probe")
            return TLConnectionTransportProbeResult(access: .readWrite, rdmaRoute: provedRoute)
        }
        check(discoveryProbeOrder.recorded == [discoveredSelection.endpointKey] &&
              discovered.selection.rdmaRoute == provedRoute,
              "runtime direct candidates are deduplicated and authenticated before use")
        do {
            _ = try trustStore.recordProbedDirectRoute(
                peerTrust: refreshedTrust, selection: discoveredSelection)
            fatalError("unproved discovery was persisted")
        } catch TLProductError.invalidConfiguration { }
        let mismatchedScope = TLConnectionTransportSelection(
            kind: .rdma, host: discovered.selection.host, rdmaDevice: "rdma_en8",
            authenticatedAt: discovered.selection.authenticatedAt,
            rdmaRoute: discovered.selection.rdmaRoute)
        do {
            _ = try trustStore.recordProbedDirectRoute(
                peerTrust: refreshedTrust, selection: mismatchedScope)
            fatalError("a local scope was persisted against a different RDMA device")
        } catch TLProductError.invalidConfiguration { }
        let beforeDiscoveryCommit = try trustStore.load()
        let admittedSelection = try trustStore.recordProbedDirectRoute(
            peerTrust: refreshedTrust, selection: discovered.selection)
        let admittedTrust = try trustStore.peerTrust(id: refreshedTrust.id)
        let afterDiscoveryCommit = try trustStore.load()
        check(admittedTrust.routeHints.contains {
            $0.host == admittedSelection.host && $0.directAddress == admittedSelection.host &&
                $0.controlPort == 19_819 && $0.rdmaDevice == "rdma_en7" &&
                $0.authenticatedAt == admittedSelection.authenticatedAt
        }, "a newly proved scoped route is durably admitted under the existing epoch")
        check(admittedTrust.lastCatalog == refreshedTrust.lastCatalog &&
              beforeDiscoveryCommit.shares == afterDiscoveryCommit.shares &&
              beforeDiscoveryCommit.connections == afterDiscoveryCommit.connections &&
              admittedTrust.routeHints.map(\.authenticatedAt) ==
                admittedTrust.routeHints.map(\.authenticatedAt).sorted(by: >),
              "route admission preserves catalog and definition state and sorts the route cache")
        _ = try TLCredentialBroker.response(
            for: mount, peerTrust: admittedTrust, selection: admittedSelection)
        do {
            _ = try TLCredentialBroker.response(
                for: mount, peerTrust: admittedTrust,
                selection: TLConnectionTransportSelection(
                    kind: .authenticatedTCP, host: admittedSelection.host,
                    rdmaDevice: nil, authenticatedAt: admittedSelection.authenticatedAt))
            fatalError("broker manufactured a TCP credential from a scoped proof hint")
        } catch TLProductError.invalidConfiguration { }
        do {
            _ = try trustStore.recordProbedDirectRoute(
                peerTrust: refreshedTrust, selection: discovered.selection)
            fatalError("concurrent discovery replaced an already admitted endpoint")
        } catch TLProductError.invalidConfiguration { }
        var endedDiscoveryTrust = refreshedTrust
        endedDiscoveryTrust.state = .revoked
        do {
            _ = try trustStore.recordProbedDirectRoute(
                peerTrust: endedDiscoveryTrust, selection: discovered.selection)
            fatalError("an ended trust admitted a discovered route")
        } catch TLProductError.invalidConfiguration { }

        let laneCacheRoot = temporary.appendingPathComponent("lane-cache", isDirectory: true)
        try FileManager.default.createDirectory(
            at: laneCacheRoot, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let laneCacheURL = laneCacheRoot.appendingPathComponent("config.json")
        var laneCacheConfiguration = try trustStore.load()
        let lanePeerIndex = laneCacheConfiguration.peerTrusts.firstIndex {
            $0.id == activeEpoch.id
        }!
        let laneDate = Date()
        laneCacheConfiguration.peerTrusts[lanePeerIndex].routeHints = (0..<8).map { index in
            TLPeerRouteHint(host: "fe80::1%en\(index)", controlPort: 19_819,
                directAddress: "fe80::1%en\(index)", rdmaDevice: "rdma_en\(index)",
                authenticatedAt: laneDate.addingTimeInterval(Double(index)))
        }
        try JSONEncoder().encode(laneCacheConfiguration).write(to: laneCacheURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: laneCacheURL.path)
        let laneCacheStore = TLProductStore(configurationURL: laneCacheURL)
        let laneCacheTrust = try laneCacheStore.peerTrust(id: activeEpoch.id)
        let newLaneCandidates = (8..<10).map { index in
            TLConnectionTransportSelection(kind: .rdma, host: "fe80::1%en\(index)",
                rdmaDevice: "rdma_en\(index)", authenticatedAt: laneDate.addingTimeInterval(20))
        }
        let fullCacheSelection = try TLConnectionTransportSelector.selectReadLanes(
            peerTrust: laneCacheTrust,
            activeRDMADevices: ["rdma_en0", "rdma_en1", "rdma_en8", "rdma_en9"],
            livePorts: ["en0", "en1", "en8", "en9"],
            additionalDirectCandidates: newLaneCandidates
        ) { candidate, _ in
            let index = UInt8(candidate.rdmaDevice!.last!.wholeNumberValue!)
            return TLConnectionTransportProbeResult(access: .readOnly,
                rdmaRoute: TLProbedRDMARoute(
                    clientGID: Data(repeating: index + 1, count: 16),
                    serverGID: Data(repeating: index + 11, count: 16)))
        }
        check(fullCacheSelection.selections.prefix(2).allSatisfy {
            newLaneCandidates.map(\.host).contains($0.host)
        }, "new runtime lanes are selected ahead of old saved lanes in a full cache")
        let fullCacheAdmitted = try laneCacheStore.recordProbedDirectRoutes(
            peerTrust: laneCacheTrust, selections: fullCacheSelection.selections,
            at: laneDate.addingTimeInterval(30))
        let afterLaneAdmission = try laneCacheStore.peerTrust(id: activeEpoch.id)
        check(fullCacheAdmitted.count == 4 && afterLaneAdmission.routeHints.count == 8 &&
              afterLaneAdmission.lastCatalog == laneCacheTrust.lastCatalog &&
              fullCacheAdmitted.allSatisfy { selection in
                  afterLaneAdmission.routeHints.contains {
                      $0.directAddress == selection.host &&
                          $0.authenticatedAt == selection.authenticatedAt
                  }
              }, "atomic admission retains every selected lane when new lanes would evict old ones")
        let beforeStaleLaneCommit = try Data(contentsOf: laneCacheURL)
        do {
            _ = try laneCacheStore.recordProbedDirectRoutes(
                peerTrust: laneCacheTrust, selections: fullCacheSelection.selections)
            fatalError("stale multi-lane proof replaced a concurrent route set")
        } catch TLProductError.invalidConfiguration { }
        try check(Data(contentsOf: laneCacheURL) == beforeStaleLaneCommit,
                  "a rejected multi-lane proof changes no persisted route")

        // The clock stands still in the next two cases, so neither budget
        // passes and each ends on the event it checks.
        var initialRequests = 0
        var pendingRequests = 0
        var mountIsRunning = true
        try TLServeMountCredentialRequests(
            mountIsRunning: { mountIsRunning },
            stopRequested: { false },
            totalTimeoutSeconds: 30,
            now: { Date(timeIntervalSinceReferenceDate: 0) },
            servePending: { _ in
                pendingRequests += 1
                if pendingRequests == 1 { initialRequests += 1 }
                if pendingRequests == 2 { mountIsRunning = false }
                return pendingRequests == 1
            })
        check(initialRequests == 1 && pendingRequests == 2,
              "credential broker remains available while the mount is pending")

        var stopRequested = false
        var cancellationPolls = 0
        do {
            try TLServeMountCredentialRequests(
                mountIsRunning: { true },
                stopRequested: { stopRequested },
                totalTimeoutSeconds: 30,
                now: { Date(timeIntervalSinceReferenceDate: 0) },
                servePending: { _ in
                    cancellationPolls += 1
                    stopRequested = true
                    return false
                })
            fatalError("mount startup ignored cancellation")
        } catch TLProductError.system(let detail) {
            check(detail.contains("stopped while mounting"),
                  "mount startup reports cancellation")
        }
        check(cancellationPolls == 1,
              "mount startup stops broker polling after cancellation")

        // A mount fskitd never answers is given up on at the total
        // budget, after its credentials were served. The clock stands
        // still until the pass is served, which moves it past the budget,
        // so the budget is checked before the pass and after it.
        var stalledClock = Date(timeIntervalSinceReferenceDate: 0)
        var stalledPasses = 0
        do {
            try TLServeMountCredentialRequests(
                mountIsRunning: { true },
                stopRequested: { false },
                totalTimeoutSeconds: 0.2,
                now: { stalledClock },
                servePending: { deadline in
                    stalledPasses += 1
                    check(stalledPasses == 1,
                          "mount startup served a pass past its total budget")
                    stalledClock = deadline.addingTimeInterval(1)
                    return true
                })
            fatalError("a mount that never finished was waited on forever")
        } catch TLProductError.system(let detail) {
            check(detail == "The volume did not finish mounting in time.",
                  "mount startup gives up at its total budget")
        }
        check(stalledPasses == 1,
              "mount startup serves a pass before its total budget passes")

        // A pass the deadline cuts short reports the deadline, not the
        // cancellation it ended on. The pass moves the clock past the
        // budget before it ends.
        var cutShortClock = Date(timeIntervalSinceReferenceDate: 0)
        var cutShortPasses = 0
        do {
            try TLServeMountCredentialRequests(
                mountIsRunning: { true },
                stopRequested: { false },
                totalTimeoutSeconds: 0.2,
                now: { cutShortClock },
                servePending: { deadline in
                    cutShortPasses += 1
                    check(cutShortPasses == 1,
                          "mount startup served a pass after one the deadline cut short")
                    cutShortClock = deadline.addingTimeInterval(1)
                    throw TLProductError.system("connection attempt cancelled")
                })
            fatalError("a pass past the deadline was not reported as the deadline")
        } catch TLProductError.system(let detail) {
            check(detail == "The volume did not finish mounting in time.",
                  "a broker pass the deadline cut short reports the deadline")
        }
        check(cutShortPasses == 1, "the pass the deadline cut short ran once")

        let acknowledgedTelemetryPipe = Pipe()
        try acknowledgedTelemetryPipe.fileHandleForWriting.write(
            contentsOf: Data([0x41]))
        // A deadline the test does not reach is the hang guard.
        let telemetryGuardNanoseconds =
            UInt64(testHangGuardSeconds) * TLMonotonicTimePolicy.nanosecondsPerSecond
        try check(
            try TLWaitForConnectionTelemetryAcquisition(
                from: acknowledgedTelemetryPipe.fileHandleForReading
                    .fileDescriptor,
                timeoutNanoseconds: telemetryGuardNanoseconds,
                stopRequested: { false }) == 0x41,
            "telemetry acquisition returns an available acknowledgement")
        try acknowledgedTelemetryPipe.fileHandleForWriting.close()
        try acknowledgedTelemetryPipe.fileHandleForReading.close()

        let missingTelemetryPipe = Pipe()
        do {
            _ = try TLWaitForConnectionTelemetryAcquisition(
                from: missingTelemetryPipe.fileHandleForReading.fileDescriptor,
                timeoutNanoseconds: 0,
                stopRequested: { false })
            fatalError("missing telemetry acknowledgement ignored its deadline")
        } catch TLProductError.system(let detail) {
            check(detail.contains("before the deadline"),
                  "missing telemetry acknowledgement reports its deadline")
        }
        try missingTelemetryPipe.fileHandleForWriting.close()
        try missingTelemetryPipe.fileHandleForReading.close()

        let closedTelemetryPipe = Pipe()
        try closedTelemetryPipe.fileHandleForWriting.close()
        do {
            _ = try TLWaitForConnectionTelemetryAcquisition(
                from: closedTelemetryPipe.fileHandleForReading.fileDescriptor,
                timeoutNanoseconds: telemetryGuardNanoseconds,
                stopRequested: { false })
            fatalError("closed telemetry acquisition channel was accepted")
        } catch TLProductError.system(let detail) {
            check(detail.contains("closed"),
                  "telemetry acquisition reports channel EOF")
        }
        try closedTelemetryPipe.fileHandleForReading.close()

        // The wait asks for a stop before and after each of its polls. The
        // stop comes at the fourth ask, after the second poll, which the
        // wait starts only if its first poll ended before the deadline: a
        // poll that took the whole deadline would end the wait there.
        let cancelledTelemetryPipe = Pipe()
        var telemetryStopChecks = 0
        do {
            _ = try TLWaitForConnectionTelemetryAcquisition(
                from: cancelledTelemetryPipe.fileHandleForReading
                    .fileDescriptor,
                timeoutNanoseconds: telemetryGuardNanoseconds,
                stopRequested: {
                    telemetryStopChecks += 1
                    return telemetryStopChecks >= 4
                })
            fatalError("telemetry acquisition ignored stop cancellation")
        } catch TLProductError.system(let detail) {
            check(detail.contains("connection was stopped"),
                  "telemetry acquisition reports stop cancellation")
        }
        check(
            telemetryStopChecks == 4,
            "telemetry acquisition rechecks cancellation during bounded polling")
        try cancelledTelemetryPipe.fileHandleForWriting.close()
        try cancelledTelemetryPipe.fileHandleForReading.close()

        // The wait asks for a stop before each of its polls. The stop comes
        // at the third ask, after the second poll, which the wait starts
        // only if its first poll ended before the timeout: a poll that took
        // the whole timeout would end the wait timed out.
        let blockedTLSReady = DispatchSemaphore(value: 0)
        var tlsWaitPolls = 0
        let tlsWaitResult = TLWaitForPinnedTLSReady(
            blockedTLSReady, timeoutSeconds: testHangGuardSeconds,
            stopRequested: {
                tlsWaitPolls += 1
                return tlsWaitPolls >= 3
            })
        check(tlsWaitResult == .cancelled && tlsWaitPolls == 3,
              "TLS connection setup observes cancellation before its timeout")

        let currentConfiguration = try trustStore.load()
        let currentData = try JSONEncoder().encode(currentConfiguration)
        // A store of any other schema, older or newer, is refused whole and
        // left as it is: there is no migration, only the reset the refusal
        // names. Each one is this build's own store with its version
        // changed, so the version alone is what refuses it.
        guard let currentObject = try JSONSerialization.jsonObject(
            with: currentData) as? [String: Any]
        else { fatalError("could not create a schema fixture") }
        for version in Array(1..<TLProductStore.currentVersion) +
                [TLProductStore.currentVersion + 1] {
            var otherSchemaObject = currentObject
            otherSchemaObject["version"] = version
            let otherSchemaData = try JSONSerialization.data(
                withJSONObject: otherSchemaObject, options: [.sortedKeys])
            let otherSchemaURL = temporary.appendingPathComponent(
                "Schema\(version)/config.json")
            try FileManager.default.createDirectory(
                at: otherSchemaURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try otherSchemaData.write(to: otherSchemaURL)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: otherSchemaURL.path)
            do {
                _ = try TLProductStore(configurationURL: otherSchemaURL).load()
                fatalError("a schema-\(version) store loaded")
            } catch TLProductError.invalidConfiguration(let detail) {
                check(detail.contains("schema \(version) is not supported") &&
                          !detail.contains("rotorfs ") &&
                          detail.range(of: #"\b[a-z]+-reset\b"#,
                                       options: .regularExpression) == nil,
                      "schema \(version) is refused without a command to run")
            }
            try check(try Data(contentsOf: otherSchemaURL) == otherSchemaData,
                      "a refused schema-\(version) store was changed")
        }

        let immutableURL = temporary.appendingPathComponent(
            "Immutable/config.json")
        try FileManager.default.createDirectory(
            at: immutableURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try currentData.write(to: immutableURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: immutableURL.path)
        check(
            Darwin.chflags(immutableURL.path, UInt32(UF_IMMUTABLE)) == 0,
            "test configuration becomes immutable")
        defer { _ = Darwin.chflags(immutableURL.path, 0) }
        do {
            _ = try TLProductStore(configurationURL: immutableURL)
                .setShareDesiredState(
                    id: currentConfiguration.shares[0].id,
                    desiredState: .stopped)
            fatalError("immutable configuration accepted a desired-state write")
        } catch { }
        try check(
            try Data(contentsOf: immutableURL) == currentData,
            "persistence failure leaves prior durable intent intact")

        let storedJSON = try String(contentsOf: configurationURL, encoding: .utf8)
        check(!storedJSON.lowercased().contains("token"),
              "configuration contains no bearer-token field")
        let directoryAttributes = try FileManager.default.attributesOfItem(
            atPath: configurationURL.deletingLastPathComponent().path)
        let fileAttributes = try FileManager.default.attributesOfItem(
            atPath: configurationURL.path)
        let directoryMode = directoryAttributes[.posixPermissions] as? NSNumber
        let fileMode = fileAttributes[.posixPermissions] as? NSNumber
        check(directoryMode?.intValue == 0o700, "configuration directory mode")
        check(fileMode?.intValue == 0o600, "configuration file mode")

        let symlinkDirectory = temporary.appendingPathComponent(
            "SymlinkConfig", isDirectory: true)
        try FileManager.default.createDirectory(
            at: symlinkDirectory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let symlinkConfiguration = symlinkDirectory.appendingPathComponent("config.json")
        try FileManager.default.createSymbolicLink(
            at: symlinkConfiguration, withDestinationURL: configurationURL)
        do {
            _ = try TLProductStore(configurationURL: symlinkConfiguration).load()
            fatalError("symbolic-link configuration accepted")
        } catch TLProductError.invalidConfiguration { }

        let publicDirectory = temporary.appendingPathComponent(
            "PublicConfig", isDirectory: true)
        try FileManager.default.createDirectory(
            at: publicDirectory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o755])
        do {
            _ = try TLProductStore(configurationURL:
                publicDirectory.appendingPathComponent("config.json")).load()
            fatalError("public configuration directory accepted")
        } catch TLProductError.invalidConfiguration { }

        let privateKey = try makeKey()
        let certificateDate = Date()
        let firstDER = try TLX509Certificate.makeSelfSigned(
            privateKey: privateKey, now: certificateDate)
        let renewedDER = try TLX509Certificate.makeSelfSigned(
            privateKey: privateKey,
            now: certificateDate.addingTimeInterval(86_400))
        guard let firstCertificate = SecCertificateCreateWithData(
            kCFAllocatorDefault, firstDER as CFData),
              let renewedCertificate = SecCertificateCreateWithData(
                kCFAllocatorDefault, renewedDER as CFData) else {
            fatalError("self-signed certificate did not parse")
        }
        let pinned = try TLSPKIFingerprint.certificateFingerprint(firstCertificate)
        try check(try TLSPKIFingerprint.certificateFingerprint(renewedCertificate) == pinned,
              "certificate renewal preserves the SPKI pin")
        try check(TLPinnedTrust.evaluate(try trust(for: firstCertificate), expected: pinned),
              "self-signed leaf is accepted only as its own pinned anchor")
        try check(!TLPinnedTrust.evaluate(
            try trust(for: firstCertificate), expected: secondFingerprint),
              "wrong peer pin is rejected")
        let expiredDER = try TLX509Certificate.makeSelfSigned(
            privateKey: privateKey,
            now: Calendar(identifier: .gregorian).date(
                byAdding: .year, value: -11, to: certificateDate)!)
        let expiredCertificate = SecCertificateCreateWithData(
            kCFAllocatorDefault, expiredDER as CFData)!
        try check(!TLPinnedTrust.evaluate(
            try trust(for: expiredCertificate), expected: pinned),
              "an expired certificate is rejected even when its SPKI pin matches")
        let renewableExpiredIdentity = try TLIdentityStore.identityMaterial(
            privateKey: privateKey, certificate: expiredCertificate,
            requireCurrentCertificate: false)
        check(renewableExpiredIdentity.peerIdentity.fingerprint == pinned,
              "renewal accepts an expired certificate that still matches its key")
        do {
            _ = try TLIdentityStore.identityMaterial(
                privateKey: privateKey, certificate: expiredCertificate,
                requireCurrentCertificate: true)
            fatalError("expired certificate passed ordinary identity validation")
        } catch TLIdentityError.securityFailure { }
        let replacementKey = try makeKey()
        let replacementDER = try TLX509Certificate.makeSelfSigned(
            privateKey: replacementKey,
            now: certificateDate)
        let replacementCertificate = SecCertificateCreateWithData(
            kCFAllocatorDefault, replacementDER as CFData)!
        try check(try TLSPKIFingerprint.certificateFingerprint(
            replacementCertificate) != pinned,
              "key replacement changes the pin and requires new trust")
        do {
            _ = try TLIdentityStore.identityMaterial(
                privateKey: privateKey, certificate: replacementCertificate,
                requireCurrentCertificate: false)
            fatalError("renewal accepted a certificate for a different key")
        } catch TLIdentityError.invalidCertificate { }

        let configurationBeforeShareRemoval = try trustStore.load()
        try trustStore.removeShare(id: archive.id)
        let configurationAfterShareRemoval = try trustStore.load()
        check(
            configurationAfterShareRemoval.peerTrusts ==
                configurationBeforeShareRemoval.peerTrusts &&
                configurationAfterShareRemoval.connections ==
                    configurationBeforeShareRemoval.connections,
            "removing a local share preserves global peer trust and remote mounts")

        try checkMissingLinkLayerAddressIsRefused(in: temporary)
        try checkCommittedTransactionRetentionAndAbort(in: temporary)
        try checkPeerTrustApprovalGate(in: temporary)
        try checkPeerTrustApprovalArbitration(in: temporary)
        try checkPeerTrustDeclineIsOneMutation(in: temporary)
        try checkPeerTrustUnprovedRetireIsOneMutation(in: temporary)
        try checkFullResetContainment(in: temporary)
        try checkConfigurationProblemAndReset(in: temporary)
        try checkReleasedSchemaSevenLoads(in: temporary)
        try checkRuntimeLeaseReleasedDuringSpawn(in: temporary)
        try checkConnectionLifecyclePolicies(in: temporary)
        try checkResumableCredentialBroker(in: temporary)
        checkLinkRegionNames()
        try checkLinkRegionRecord(in: temporary)
        checkLinkRegionSweep()
        checkBrokerRelayLossRecording()
        try checkBrokerReadsDepartedClients()
        try checkShareServerConfigurationValidation()
        try checkHelperCommandValidation()
        checkLocalInterfaceByAddress()
        try checkLinkClassOrdering()
        try checkStoredHintIdentityIgnoresLinkClass(in: temporary)
        try checkScopedRouteCache(in: temporary)
        try checkConcurrentRouteReproof(in: temporary)
        try checkStaleContactKeepsReproof(in: temporary)
        try checkUnscopedRouteCommitRefusals(in: temporary)
        try checkAuthenticatedTCPBrokerTimes(in: temporary)
        try checkBrokerCredentialRegion()
        try checkProvedLinkRouteProbe()
        try checkQueuePairsUnavailable()
        checkCredentialAnswerBudget()
        checkEngineStopFlag()
        try checkBoundedDirectCandidates()
        try checkLivePortCandidates()
        try checkRacedTransportSelection()

        puts("TLProductCoreTests passed")
    }
}
