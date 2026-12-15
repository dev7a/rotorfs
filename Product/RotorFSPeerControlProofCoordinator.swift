import Darwin
import Foundation
import Security
import Synchronization

enum RotorFSPeerProofChallenge {
    static func random() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) ==
                errSecSuccess else {
            throw RotorFSPeerPhysicalProofError.helperFailure(
                "this Mac couldn’t create a random challenge")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

struct RotorFSPeerProofHelperReady: Equatable, Sendable {
    let port: UInt16
    let reference: RotorFSPeerControlTransactionReference
    let challenge: String
}

struct RotorFSPeerProofHelperReceipt: Equatable, Sendable {
    let peerFingerprint: String
    let reference: RotorFSPeerControlTransactionReference
    let challenge: String
    let receiptID: UUID

    var wireReceipt: RotorFSPeerPhysicalProofReceipt {
        RotorFSPeerPhysicalProofReceipt(
            transactionID: reference.transactionID,
            trustID: reference.trustID,
            peerCertificateFingerprint: peerFingerprint,
            receiptID: receiptID)
    }
}

protocol RotorFSPeerProofHelperServerSession: AnyObject, Sendable {
    func waitUntilReady(deadline: Date) throws -> RotorFSPeerProofHelperReady
    func waitForReceipt(deadline: Date) throws -> RotorFSPeerProofHelperReceipt
    func cancel()
}

/// Where a proof helper's records come from: a helper mode hosted on an
/// Agent thread, with a record stream and an exit report.
protocol RotorFSPeerProofHelperRunner: AnyObject, Sendable {
    /// The read end of the helper's record stream; it ends when the helper
    /// has exited.
    var output: FileHandle { get }
    /// Starts the helper. `onExit` reports its status and the text the
    /// helper wrote to standard error, once, from any thread.
    func start(onExit: @escaping @Sendable (Int32, String) -> Void) throws
    /// Ends a running helper; idempotent.
    func cancel()
}

struct RotorFSPeerProofHelperSystem: @unchecked Sendable {
    let runClient: @Sendable (
        RotorFSPeerProofHelperCommand
    ) throws -> RotorFSPeerProofHelperReceipt
    let startServer: @Sendable (
        RotorFSPeerProofHelperCommand
    ) throws -> any RotorFSPeerProofHelperServerSession
}

enum RotorFSPeerProofHelperJSON {
    static func receipt(from data: Data) throws -> RotorFSPeerProofHelperReceipt {
        let object = try dictionary(from: data)
        let keys = Set([
            "peerFingerprint", "transactionID", "trustID", "challenge",
            "receiptID",
        ])
        guard Set(object.keys) == keys,
              let fingerprint = exactFingerprint(object["peerFingerprint"]),
              let transactionID = exactUUID(object["transactionID"]),
              let trustID = exactUUID(object["trustID"]),
              transactionID != trustID,
              let challenge = exactChallenge(object["challenge"]),
              let receiptID = exactUUID(object["receiptID"]),
              receiptID != transactionID, receiptID != trustID else {
            throw RotorFSPeerPhysicalProofError.invalidReceipt(
                "it was incomplete")
        }
        return RotorFSPeerProofHelperReceipt(
            peerFingerprint: fingerprint,
            reference: RotorFSPeerControlTransactionReference(
                transactionID: transactionID, trustID: trustID),
            challenge: challenge, receiptID: receiptID)
    }

    static func ready(from data: Data) throws -> RotorFSPeerProofHelperReady {
        let object = try dictionary(from: data)
        let keys = Set([
            "event", "port", "transactionID", "trustID", "challenge",
        ])
        guard Set(object.keys) == keys,
              object["event"] as? String == "peer_proof_ready",
              let portNumber = object["port"] as? NSNumber,
              CFGetTypeID(portNumber) != CFBooleanGetTypeID(),
              portNumber.doubleValue == Double(portNumber.intValue),
              (1...Int(UInt16.max)).contains(portNumber.intValue),
              let transactionID = exactUUID(object["transactionID"]),
              let trustID = exactUUID(object["trustID"]),
              transactionID != trustID,
              let challenge = exactChallenge(object["challenge"]) else {
            throw RotorFSPeerPhysicalProofError.invalidReceipt(
                "the start signal was incomplete")
        }
        return RotorFSPeerProofHelperReady(
            port: UInt16(portNumber.intValue),
            reference: RotorFSPeerControlTransactionReference(
                transactionID: transactionID, trustID: trustID),
            challenge: challenge)
    }

    private static func dictionary(from data: Data) throws -> [String: Any] {
        guard !data.isEmpty, data.count <= 4_096,
              data.last != 0 else {
            throw RotorFSPeerPhysicalProofError.invalidReceipt(
                "a reply was the wrong size")
        }
        do {
            guard let value = try JSONSerialization.jsonObject(
                with: data, options: []) as? [String: Any] else {
                throw RotorFSPeerPhysicalProofError.invalidReceipt(
                    "a reply was in the wrong format")
            }
            return value
        } catch let error as RotorFSPeerPhysicalProofError {
            throw error
        } catch {
            throw RotorFSPeerPhysicalProofError.invalidReceipt(
                "a reply couldn’t be read")
        }
    }

    private static func exactUUID(_ value: Any?) -> UUID? {
        guard let text = value as? String,
              let uuid = UUID(uuidString: text),
              text == uuid.uuidString.lowercased(),
              uuid != UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        else { return nil }
        return uuid
    }

    private static func exactFingerprint(_ value: Any?) -> String? {
        guard let text = value as? String, text.utf8.count == 64,
              text == text.lowercased(), text.allSatisfy({ $0.isHexDigit })
        else { return nil }
        return text
    }

    private static func exactChallenge(_ value: Any?) -> String? {
        guard let text = value as? String, text.utf8.count == 64,
              text == text.lowercased(), text.allSatisfy({ $0.isHexDigit })
        else { return nil }
        return text
    }
}

struct RotorFSPeerPhysicalProofProcessProvider:
    RotorFSPeerPhysicalProofProviding
{
    private let system: RotorFSPeerProofHelperSystem

    init(system: RotorFSPeerProofHelperSystem) {
        self.system = system
    }

    func prove(
        _ descriptor: RotorFSPeerPhysicalProofDescriptor,
        reference: RotorFSPeerControlTransactionReference,
        address: String, rdmaDevice: String,
        expectedPeerFingerprint: String
    ) throws -> RotorFSPeerPhysicalProofReceipt {
        guard descriptor.transactionID == reference.transactionID,
              descriptor.port != 0,
              descriptor.challenge.utf8.count == 64 else {
            throw RotorFSPeerPhysicalProofError.invalidReceipt(
                "it didn’t match this pairing")
        }
        let command = RotorFSPeerProofHelperCommand(
            mode: .client, address: address, rdmaDevice: rdmaDevice,
            port: descriptor.port, transactionID: reference.transactionID,
            trustID: reference.trustID, challenge: descriptor.challenge)
        let receipt = try system.runClient(command)
        guard receipt.reference == reference,
              receipt.challenge == descriptor.challenge,
              receipt.peerFingerprint == expectedPeerFingerprint else {
            throw RotorFSPeerPhysicalProofError.invalidReceipt(
                "the result didn’t match this pairing")
        }
        return receipt.wireReceipt
    }
}

/// What a proof helper writes: its record stream, one JSON line per
/// record, and the diagnostic its failure carries.
enum RotorFSPeerProofProcessSystem {
    static func records(from data: Data) throws -> [Data] {
        guard data.count <= 16_384, data.last == 0x0a else {
            throw RotorFSPeerPhysicalProofError.invalidReceipt(
                "the output was too long or cut off")
        }
        let records = data.split(separator: 0x0a, omittingEmptySubsequences: false)
        guard records.last?.isEmpty == true else {
            throw RotorFSPeerPhysicalProofError.invalidReceipt(
                "the output was cut off")
        }
        return records.dropLast().map(Data.init)
    }

    static func diagnostic(status: Int32, stderr: Data) -> String {
        diagnostic(
            status: status,
            detail: String(decoding: stderr.prefix(4_096), as: UTF8.self))
    }

    static func diagnostic(status: Int32, detail: String) -> String {
        let detail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        return detail.isEmpty
            ? "it stopped with error \(status)"
            : "it stopped with error \(status): \(detail)"
    }
}

/// The proof helper's server session: the readiness record, then the
/// receipt, from whichever runner produces them.
final class RotorFSPeerProofRecordServerSession:
    RotorFSPeerProofHelperServerSession, @unchecked Sendable
{
    private enum FinalState {
        case pending
        case success(RotorFSPeerProofHelperReceipt)
        case failure(RotorFSPeerPhysicalProofError)
    }

    private let condition = NSCondition()
    private let runner: any RotorFSPeerProofHelperRunner
    private var outputBuffer = Data()
    private var records = [Data]()
    private var readyRecord: RotorFSPeerProofHelperReady?
    private var receiptRecord: RotorFSPeerProofHelperReceipt?
    private var outputEnded = false
    private var runnerEnded = false
    private var exitStatus: Int32 = -1
    private var exitDetail = ""
    private var finalState = FinalState.pending

    init(runner: any RotorFSPeerProofHelperRunner) throws {
        self.runner = runner
        runner.output.readabilityHandler = { [weak self] handle in
            self?.consumeOutput(handle.availableData)
        }
        do {
            try runner.start { [weak self] status, detail in
                self?.exited(status, detail: detail)
            }
        } catch {
            runner.output.readabilityHandler = nil
            throw error
        }
    }

    func waitUntilReady(deadline: Date) throws -> RotorFSPeerProofHelperReady {
        condition.lock()
        defer { condition.unlock() }
        while readyRecord == nil {
            if case .failure(let error) = finalState { throw error }
            guard condition.wait(until: deadline) else {
                cancelLocked()
                throw RotorFSPeerPhysicalProofError.helperFailure(
                    "this Mac didn’t get ready")
            }
        }
        return readyRecord!
    }

    func waitForReceipt(deadline: Date) throws -> RotorFSPeerProofHelperReceipt {
        condition.lock()
        defer { condition.unlock() }
        while true {
            switch finalState {
            case .pending:
                guard condition.wait(until: deadline) else {
                    cancelLocked()
                    throw RotorFSPeerPhysicalProofError.helperFailure(
                        "the other Mac didn’t answer in time")
                }
            case .success(let receipt):
                return receipt
            case .failure(let error):
                throw error
            }
        }
    }

    func cancel() {
        condition.lock()
        cancelLocked()
        condition.unlock()
    }

    private func consumeOutput(_ data: Data) {
        condition.lock()
        defer {
            condition.broadcast()
            condition.unlock()
        }
        if data.isEmpty {
            outputEnded = true
            runner.output.readabilityHandler = nil
            finishIfPossible()
            return
        }
        guard outputBuffer.count + data.count <= 16_384 else {
            fail(.invalidReceipt("the output was too long"))
            return
        }
        outputBuffer.append(data)
        while let newline = outputBuffer.firstIndex(of: 0x0a) {
            let record = Data(outputBuffer[..<newline])
            outputBuffer.removeSubrange(...newline)
            do { try consumeRecord(record) } catch let error as RotorFSPeerPhysicalProofError {
                fail(error)
            } catch {
                fail(.invalidReceipt("a result was in the wrong format"))
            }
        }
    }

    private func consumeRecord(_ data: Data) throws {
        guard records.count < 2 else {
            throw RotorFSPeerPhysicalProofError.invalidReceipt(
                "there was more than one result")
        }
        records.append(data)
        if records.count == 1 {
            readyRecord = try RotorFSPeerProofHelperJSON.ready(from: data)
        } else {
            receiptRecord = try RotorFSPeerProofHelperJSON.receipt(from: data)
        }
    }

    private func exited(_ status: Int32, detail: String) {
        condition.lock()
        runnerEnded = true
        exitStatus = status
        exitDetail = detail
        finishIfPossible()
        condition.broadcast()
        condition.unlock()
    }

    private func finishIfPossible() {
        guard runnerEnded, outputEnded,
              case .pending = finalState else { return }
        guard outputBuffer.isEmpty, records.count == 2,
              let readyRecord, let receiptRecord,
              receiptRecord.reference == readyRecord.reference,
              receiptRecord.challenge == readyRecord.challenge,
              exitStatus == 0 else {
            fail(.helperFailure(RotorFSPeerProofProcessSystem.diagnostic(
                status: exitStatus, detail: exitDetail)))
            return
        }
        finalState = .success(receiptRecord)
    }

    private func fail(_ error: RotorFSPeerPhysicalProofError) {
        guard case .pending = finalState else { return }
        finalState = .failure(error)
        cancelLocked()
    }

    private func cancelLocked() {
        runner.cancel()
        condition.broadcast()
    }
}

private final class RotorFSPeerProofCoordinatorEntry: @unchecked Sendable {
    enum Outcome {
        case pending
        case receipt(RotorFSPeerProofHelperReceipt)
        case persisting(RotorFSPeerProofHelperReceipt)
        case success
        case failure(RotorFSPeerPhysicalProofError)
    }

    enum PersistenceStep {
        case unavailable
        case persist(RotorFSPeerProofHelperReceipt)
        case success
        case failure(RotorFSPeerPhysicalProofError)
    }

    let transaction: TLPeerTrustTransaction
    let bindAddress: String
    let descriptor: RotorFSPeerPhysicalProofDescriptor
    let session: any RotorFSPeerProofHelperServerSession
    private let condition = NSCondition()
    private let cancelled = Atomic(false)
    private var outcome = Outcome.pending

    init(
        transaction: TLPeerTrustTransaction, bindAddress: String,
        descriptor: RotorFSPeerPhysicalProofDescriptor,
        session: any RotorFSPeerProofHelperServerSession
    ) {
        self.transaction = transaction
        self.bindAddress = bindAddress
        self.descriptor = descriptor
        self.session = session
    }

    func publish(_ receipt: RotorFSPeerProofHelperReceipt) {
        condition.lock()
        if case .pending = outcome { outcome = .receipt(receipt) }
        condition.broadcast()
        condition.unlock()
    }

    func finishFailure(_ error: RotorFSPeerPhysicalProofError) {
        condition.lock()
        if case .pending = outcome { outcome = .failure(error) }
        condition.broadcast()
        condition.unlock()
    }

    func cancel(_ error: RotorFSPeerPhysicalProofError) {
        cancelled.store(true, ordering: .releasing)
        condition.lock()
        switch outcome {
        case .success, .failure:
            break
        case .pending, .receipt, .persisting:
            outcome = .failure(error)
        }
        condition.broadcast()
        condition.unlock()
    }

    func persistenceStep(deadline: Date?) -> PersistenceStep {
        condition.lock()
        defer { condition.unlock() }
        while true {
            switch outcome {
            case .pending, .persisting:
                guard let deadline else { return .unavailable }
                guard condition.wait(until: deadline) else {
                    let error = RotorFSPeerPhysicalProofError
                        .coordinatorUnavailable(
                            "it ran out of time")
                    cancelled.store(true, ordering: .releasing)
                    outcome = .failure(error)
                    condition.broadcast()
                    return .failure(error)
                }
            case .receipt(let receipt):
                outcome = .persisting(receipt)
                return .persist(receipt)
            case .success:
                return .success
            case .failure(let error):
                return .failure(error)
            }
        }
    }

    func finishPersistence(
        _ receipt: RotorFSPeerProofHelperReceipt, succeeded: Bool
    ) {
        condition.lock()
        if case .persisting(let claimed) = outcome, claimed == receipt {
            outcome = succeeded ? .success : .receipt(receipt)
        }
        condition.broadcast()
        condition.unlock()
    }

    func requirePersistenceAllowed() throws {
        guard !cancelled.load(ordering: .acquiring) else {
            throw RotorFSPeerPhysicalProofError.coordinatorUnavailable(
                "it was cancelled before it was saved")
        }
    }

}

final class RotorFSPeerPhysicalProofServerCoordinator: @unchecked Sendable {
    private let store: TLProductStore
    private let system: RotorFSPeerProofHelperSystem
    private let lock = NSLock()
    private var entries = [UUID: RotorFSPeerProofCoordinatorEntry]()
    private let completionQueue = DispatchQueue(
        label: "com.dev7a.RotorFS.peer-proof.completion",
        qos: .userInitiated, attributes: .concurrent)

    init(store: TLProductStore, system: RotorFSPeerProofHelperSystem) {
        self.store = store
        self.system = system
    }

    func prepare(
        transaction: TLPeerTrustTransaction, bindAddress: String,
        now: Date = Date()
    ) throws -> RotorFSPeerPhysicalProofDescriptor {
        guard transaction.expiresAt > now else {
            throw RotorFSPeerPhysicalProofError.coordinatorUnavailable(
                "the pairing request expired before the check began")
        }
        lock.lock()
        if let entry = entries[transaction.transactionID] {
            lock.unlock()
            guard Self.sameBinding(entry.transaction, transaction),
                  entry.bindAddress == bindAddress else {
                throw RotorFSPeerPhysicalProofError.coordinatorUnavailable(
                    "it was retried for a different pairing")
            }
            return try readyDescriptor(entry, now: now)
        }
        lock.unlock()

        let reference = RotorFSPeerControlTransactionReference(
            transactionID: transaction.transactionID,
            trustID: transaction.trustID)
        let command = RotorFSPeerProofHelperCommand(
            mode: .server, address: bindAddress,
            rdmaDevice: transaction.rdmaDevice, port: 0,
            transactionID: reference.transactionID, trustID: reference.trustID,
            challenge: transaction.physicalProofChallenge)
        let session = try system.startServer(command)
        let ready = try session.waitUntilReady(deadline: min(
            transaction.expiresAt, now.addingTimeInterval(5)))
        guard ready.reference == reference,
              ready.challenge == transaction.physicalProofChallenge,
              ready.port != 0 else {
            session.cancel()
            throw RotorFSPeerPhysicalProofError.invalidReceipt(
                "the start signal didn’t match this pairing")
        }
        let descriptor = RotorFSPeerPhysicalProofDescriptor(
            transactionID: transaction.transactionID,
            port: ready.port, challenge: transaction.physicalProofChallenge)
        let entry = RotorFSPeerProofCoordinatorEntry(
            transaction: transaction, bindAddress: bindAddress,
            descriptor: descriptor, session: session)
        lock.lock()
        if let raced = entries[transaction.transactionID] {
            lock.unlock()
            session.cancel()
            guard Self.sameBinding(raced.transaction, transaction),
                  raced.bindAddress == bindAddress else {
                throw RotorFSPeerPhysicalProofError.coordinatorUnavailable(
                    "another check for this pairing changed it")
            }
            return try readyDescriptor(raced, now: now)
        }
        entries[transaction.transactionID] = entry
        lock.unlock()
        completionQueue.async { [self, entry] in
            complete(entry)
        }
        return descriptor
    }

    func synchronize(
        _ reference: RotorFSPeerControlTransactionReference,
        expiresAt: Date, now: Date = Date()
    ) throws {
        let configuration = try store.load()
        guard let transaction = configuration.peerTrustTransactions.first(where: {
            $0.transactionID == reference.transactionID &&
                $0.trustID == reference.trustID
        }), transaction.expiresAt == expiresAt, expiresAt > now else {
            throw RotorFSPeerPhysicalProofError.coordinatorUnavailable(
                "the pairing request is missing or expired")
        }
        if transaction.localPreparationReceipt != nil {
            cancel(reference)
            return
        }
        lock.lock()
        let entry = entries[reference.transactionID]
        lock.unlock()
        guard let entry else {
            let refreshed = try store.load()
            if refreshed.peerTrustTransactions.contains(where: {
                $0.transactionID == reference.transactionID &&
                    $0.trustID == reference.trustID &&
                    $0.localPreparationReceipt != nil
            }) {
                return
            }
            throw RotorFSPeerPhysicalProofError.coordinatorUnavailable(
                "RotorFS restarted while it ran")
        }
        guard Self.sameBinding(entry.transaction, transaction) else {
            throw RotorFSPeerPhysicalProofError.coordinatorUnavailable(
                "it changed the pairing it was for")
        }
        _ = try persistReceipt(
            for: entry, deadline: expiresAt, propagateProofFailure: true)
        let refreshed = try store.load()
        guard refreshed.peerTrustTransactions.contains(where: {
            $0.transactionID == reference.transactionID &&
                $0.trustID == reference.trustID &&
                $0.localPreparationReceipt != nil
        }) else {
            throw RotorFSPeerPhysicalProofError.coordinatorUnavailable(
                "its result couldn’t be saved")
        }
    }

    @discardableResult
    func synchronizeIfComplete(
        _ reference: RotorFSPeerControlTransactionReference,
        expiresAt: Date, now: Date = Date()
    ) throws -> Bool {
        let configuration = try store.load()
        guard let transaction = configuration.peerTrustTransactions.first(where: {
            $0.transactionID == reference.transactionID &&
                $0.trustID == reference.trustID
        }), transaction.expiresAt == expiresAt, expiresAt > now else {
            throw RotorFSPeerPhysicalProofError.coordinatorUnavailable(
                "the pairing request is missing or expired")
        }
        if transaction.localPreparationReceipt != nil {
            cancel(reference)
            return true
        }
        lock.lock()
        let entry = entries[reference.transactionID]
        lock.unlock()
        guard let entry else {
            let refreshed = try store.load()
            if refreshed.peerTrustTransactions.contains(where: {
                $0.transactionID == reference.transactionID &&
                    $0.trustID == reference.trustID &&
                    $0.localPreparationReceipt != nil
            }) {
                return true
            }
            return false
        }
        guard Self.sameBinding(entry.transaction, transaction) else {
            throw RotorFSPeerPhysicalProofError.coordinatorUnavailable(
                "it changed the pairing it was for")
        }
        guard try persistReceipt(
            for: entry, deadline: nil, propagateProofFailure: false
        ) else { return false }
        let refreshed = try store.load()
        guard refreshed.peerTrustTransactions.contains(where: {
            $0.transactionID == reference.transactionID &&
                $0.trustID == reference.trustID &&
                $0.localPreparationReceipt != nil
        }) else {
            throw RotorFSPeerPhysicalProofError.coordinatorUnavailable(
                "its result couldn’t be saved")
        }
        return true
    }

    /// Whether a proof session stands for this transaction. A `prepare`
    /// that threw left none of its own behind — it cancels the session it
    /// started before it throws, and installs an entry only on the way
    /// out — so an entry here belongs to another invocation of the same
    /// transaction: the retry of a prepare whose response was lost, which
    /// is proving the link right now. Its helper is not the failed
    /// invocation's to cancel, and the rows under it are not that
    /// invocation's to take back.
    func holdsProof(transactionID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries[transactionID] != nil
    }

    func cancel(_ reference: RotorFSPeerControlTransactionReference) {
        lock.lock()
        let entry = entries.removeValue(forKey: reference.transactionID)
        lock.unlock()
        entry?.cancel(.coordinatorUnavailable(
            "it was cancelled"))
        entry?.session.cancel()
    }

    private func readyDescriptor(
        _ entry: RotorFSPeerProofCoordinatorEntry, now: Date
    ) throws -> RotorFSPeerPhysicalProofDescriptor {
        let ready = try entry.session.waitUntilReady(deadline: min(
            entry.transaction.expiresAt, now.addingTimeInterval(5)))
        guard ready.port == entry.descriptor.port,
              ready.reference.transactionID == entry.descriptor.transactionID,
              ready.challenge == entry.descriptor.challenge else {
            throw RotorFSPeerPhysicalProofError.invalidReceipt(
                "the check changed while it ran")
        }
        return entry.descriptor
    }

    private func complete(_ entry: RotorFSPeerProofCoordinatorEntry) {
        let receipt: RotorFSPeerProofHelperReceipt
        do {
            receipt = try entry.session.waitForReceipt(
                deadline: entry.transaction.expiresAt)
            let reference = RotorFSPeerControlTransactionReference(
                transactionID: entry.transaction.transactionID,
                trustID: entry.transaction.trustID)
            guard receipt.reference == reference,
                  receipt.challenge ==
                    entry.transaction.physicalProofChallenge,
                  receipt.peerFingerprint == entry.transaction
                    .peerRDMACertificateFingerprint.rawValue else {
                throw RotorFSPeerPhysicalProofError.invalidReceipt(
                    "the result from the other Mac didn’t match this pairing")
            }
        } catch let error as RotorFSPeerPhysicalProofError {
            entry.finishFailure(error)
            remove(entry)
            return
        } catch {
            entry.finishFailure(.coordinatorUnavailable(
                error.localizedDescription))
            remove(entry)
            return
        }
        entry.publish(receipt)
        // A failed save keeps this exact receipt claimable by the next
        // synchronize call. No proof helper is restarted with a new receipt.
        _ = try? persistReceipt(
            for: entry, deadline: nil, propagateProofFailure: true)
    }

    private func persistReceipt(
        for entry: RotorFSPeerProofCoordinatorEntry, deadline: Date?,
        propagateProofFailure: Bool
    ) throws -> Bool {
        switch entry.persistenceStep(deadline: deadline) {
        case .unavailable:
            return false
        case .success:
            remove(entry)
            return true
        case .failure(let error):
            entry.session.cancel()
            remove(entry)
            if propagateProofFailure { throw error }
            return false
        case .persist(let receipt):
            do {
                var transaction = entry.transaction
                transaction.localPreparationReceipt = receipt.receiptID
                let saved = try store.upsertPeerTrustTransaction(
                    transaction, beforeCommit: {
                        try entry.requirePersistenceAllowed()
                    })
                guard saved.localPreparationReceipt == receipt.receiptID,
                      Self.sameBinding(saved, entry.transaction) else {
                    throw RotorFSPeerPhysicalProofError.invalidReceipt(
                        "the saved result didn’t match this pairing")
                }
                entry.finishPersistence(receipt, succeeded: true)
                remove(entry)
                return true
            } catch {
                entry.finishPersistence(receipt, succeeded: false)
                if let proofError = error as? RotorFSPeerPhysicalProofError {
                    throw proofError
                }
                throw RotorFSPeerPhysicalProofError.coordinatorUnavailable(
                    "its result couldn’t be saved: " +
                        error.localizedDescription)
            }
        }
    }

    private func remove(_ entry: RotorFSPeerProofCoordinatorEntry) {
        lock.lock()
        if entries[entry.transaction.transactionID] === entry {
            entries.removeValue(forKey: entry.transaction.transactionID)
        }
        lock.unlock()
    }

    private static func sameBinding(
        _ left: TLPeerTrustTransaction, _ right: TLPeerTrustTransaction
    ) -> Bool {
        left.transactionID == right.transactionID &&
            left.trustID == right.trustID &&
            left.localFingerprint == right.localFingerprint &&
            left.localName == right.localName &&
            left.peerFingerprint == right.peerFingerprint &&
            left.peerName == right.peerName &&
            left.physicalAddress == right.physicalAddress &&
            left.peerLinkLayerAddress == right.peerLinkLayerAddress &&
            left.bridgeMember == right.bridgeMember &&
            left.rdmaDevice == right.rdmaDevice &&
            left.peerRDMACertificateFingerprint ==
                right.peerRDMACertificateFingerprint &&
            left.physicalProofChallenge == right.physicalProofChallenge &&
            left.createdAt == right.createdAt &&
            left.expiresAt == right.expiresAt
    }
}
