import Foundation

/// The hosted helper as the proof helper's runner.
extension RotorFSHostedHelperRunner: RotorFSPeerProofHelperRunner {}

/// The proof helper system on Agent threads.
enum RotorFSPeerProofHostedSystem {
    static func live(
        stopRequested: @escaping @Sendable () -> Bool
    ) -> RotorFSPeerProofHelperSystem {
        RotorFSPeerProofHelperSystem(
            runClient: { command in
                try runClient(command, stopRequested: stopRequested)
            },
            startServer: { command in
                guard command.mode == .server, command.port == 0 else {
                    throw RotorFSPeerPhysicalProofError.helperFailure(
                        "it was set up with a fixed port")
                }
                return try presentingHostFailures {
                    try RotorFSPeerProofRecordServerSession(
                        runner: RotorFSHostedHelperRunner(
                            command: .peerProof(command)))
                }
            })
    }

    /// A host that could not be created or started never ran; only the run
    /// itself reports a helper that ran and failed. Every throw the hosted
    /// runner reaches this way comes from its construction or its start, so
    /// the whole wrapper is the unavailable case.
    private static func presentingHostFailures<Value>(
        _ body: () throws -> Value
    ) throws -> Value {
        do { return try body() } catch let error as RotorFSPeerPhysicalProofError {
            throw error
        } catch {
            throw RotorFSPeerPhysicalProofError.helperUnavailable(
                error.localizedDescription)
        }
    }

    private static func runClient(
        _ command: RotorFSPeerProofHelperCommand,
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSPeerProofHelperReceipt {
        guard command.mode == .client else {
            throw RotorFSPeerPhysicalProofError.helperFailure(
                "it was set up for the wrong side")
        }
        // The helper gets 30 s; a host that gave up on the proof ends it
        // now instead.
        let outcome = try presentingHostFailures {
            try RotorFSHostedHelper.run(
                .peerProof(command), timeout: 30,
                stopRequested: stopRequested)
        }
        if outcome.stopped {
            throw RotorFSPeerPhysicalProofError.helperFailure(
                "it was stopped")
        }
        if outcome.timedOut {
            throw RotorFSPeerPhysicalProofError.helperFailure(
                "it timed out")
        }
        guard outcome.status == 0 else {
            throw RotorFSPeerPhysicalProofError.helperFailure(
                RotorFSPeerProofProcessSystem.diagnostic(
                    status: outcome.status,
                    detail: outcome.failure))
        }
        let records = try RotorFSPeerProofProcessSystem.records(
            from: outcome.output)
        guard records.count == 1 else {
            throw RotorFSPeerPhysicalProofError.invalidReceipt(
                "there wasn’t exactly one result")
        }
        return try RotorFSPeerProofHelperJSON.receipt(from: records[0])
    }
}

