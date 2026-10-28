import Foundation

/// The runtime side of a share access change: the pause, resume, fence,
/// and reload the Agent reaches in its own supervisor.
protocol RotorFSShareAccessControlling {
    func pauseShare(id: UUID) throws -> RotorFSServiceReply
    func resumeShare(id: UUID, pauseToken: String) throws -> RotorFSServiceReply
    func markShareConfigurationAmbiguous(
        id: UUID, pauseToken: String, detail: String
    ) throws -> RotorFSServiceReply
    func reloadShare(id: UUID, pauseToken: String?) throws -> RotorFSServiceReply
}

/// A held runtime lease or lifecycle fence.
protocol RotorFSShareLeaseHolding: AnyObject {
    func release()
}

/// The durable side of a share access change, as the change needs it, so
/// a test can stand in for the store.
protocol RotorFSShareAccessStoring {
    /// The share's lifecycle fence, held for the whole change.
    func holdShareLifecycleFence(id: UUID) throws -> RotorFSShareLeaseHolding
    /// The share as saved, or nil when no share has this id.
    func savedShare(id: UUID) throws -> RotorFSShareRecord?
    /// The share's runtime lease; fails while a runtime owns the share.
    func holdShareRuntimeLease(id: UUID) throws -> RotorFSShareLeaseHolding
    /// Persists the access; throws `TLConfigurationCommitError` when the
    /// commit did not, or may not, happen.
    func setShareAccess(
        id: UUID, access: RotorFSWireAccess
    ) throws -> RotorFSShareRecord
}

enum RotorFSPauseOwnershipFence {
    static func requireExactEcho(
        _ reply: RotorFSServiceReply, expectedToken: String,
        operation: String
    ) throws {
        guard reply.pauseToken == expectedToken else {
            throw TLProductError.system(
                "The RotorFS service did not return the exact pause token for \(operation).")
        }
    }
}

/// The share access change protocol: fence, pause with an ownership token,
/// runtime lease, durable commit, then reload under the same token; an
/// uncommitted failure resumes the share unchanged, and an ambiguous
/// commit leaves it stopped with the inventory fenced.
enum RotorFSShareAccessChange {
    static func perform(
        id: UUID, access: RotorFSWireAccess,
        store: RotorFSShareAccessStoring,
        control: RotorFSShareAccessControlling
    ) throws -> RotorFSShareRecord {
        let lifecycleFence = try store.holdShareLifecycleFence(id: id)
        defer { lifecycleFence.release() }
        guard let current = try store.savedShare(id: id) else {
            throw TLProductError.notFound(id.uuidString.lowercased())
        }
        if current.access == access {
            return current
        }

        let paused = try control.pauseShare(id: id)
        guard paused.success else {
            throw TLProductError.system(
                paused.message ?? "The selected share could not be paused.")
        }
        guard let pausedShare = paused.status.shares.first(where: {
            $0.share.id == id
        }), pausedShare.state == .stopped,
              pausedShare.processIdentifier == nil else {
            throw TLProductError.system(
                "The selected share could not be confirmed fully stopped.")
        }
        guard let pauseToken = paused.pauseToken else {
            throw TLProductError.system(
                "The selected share pause returned no ownership token.")
        }

        func restoreAfterUncommittedFailure(
            _ failure: Error
        ) throws -> Never {
            do {
                let resumed = try control.resumeShare(
                    id: id, pauseToken: pauseToken)
                guard resumed.success else {
                    throw TLProductError.system(
                        resumed.message ??
                            "The selected share could not resume after the failed change.")
                }
                try RotorFSPauseOwnershipFence.requireExactEcho(
                    resumed, expectedToken: pauseToken,
                    operation: "the failed share access change")
            } catch {
                throw TLProductError.system(
                    "\(failure.localizedDescription) The previous configuration was not " +
                        "changed, but the share could not resume: \(error.localizedDescription)")
            }
            throw failure
        }

        let stoppedRuntimeLease: RotorFSShareLeaseHolding
        do {
            stoppedRuntimeLease = try store.holdShareRuntimeLease(id: id)
        } catch {
            try restoreAfterUncommittedFailure(error)
        }

        let updated: RotorFSShareRecord
        do {
            updated = try store.setShareAccess(id: id, access: access)
        } catch let commitError as TLConfigurationCommitError {
            stoppedRuntimeLease.release()
            switch commitError {
            case .uncommitted:
                try restoreAfterUncommittedFailure(commitError)
            case .ambiguous:
                let fenced: RotorFSServiceReply
                do {
                    fenced = try control.markShareConfigurationAmbiguous(
                        id: id, pauseToken: pauseToken,
                        detail: commitError.localizedDescription)
                } catch {
                    throw RotorFSCommandError(
                        code: "configuration_commit_ambiguous",
                        step: "share_access",
                        message: commitError.localizedDescription +
                            " RotorFS also could not confirm the Agent inventory fence: " +
                            error.localizedDescription,
                        recovery: "Keep the share stopped. Reload RotorFS configuration inventory before another lifecycle change.")
                }
                guard fenced.success,
                      fenced.pauseToken == pauseToken,
                      fenced.status.inventoryError != nil,
                      fenced.status.shares.first(where: {
                          $0.share.id == id
                      }).map({
                          $0.state == .stopped &&
                              $0.processIdentifier == nil
                      }) == true else {
                    throw RotorFSCommandError(
                        code: "configuration_commit_ambiguous",
                        step: "share_access",
                        message: commitError.localizedDescription +
                            " RotorFS could not prove the affected share stopped with unavailable inventory.",
                        recovery: "Do not restart the share. Reload RotorFS configuration inventory before another lifecycle change.")
                }
                throw RotorFSCommandError(
                    code: "configuration_commit_ambiguous",
                    step: "share_access",
                    message: commitError.localizedDescription +
                        " The affected share remains stopped and RotorFS inventory is unavailable.",
                    recovery: "Reload RotorFS configuration inventory before another lifecycle change.")
            }
        } catch {
            let saveError = error
            stoppedRuntimeLease.release()
            try restoreAfterUncommittedFailure(saveError)
        }
        stoppedRuntimeLease.release()

        do {
            let reloaded = try control.reloadShare(
                id: id, pauseToken: pauseToken)
            guard reloaded.success else {
                throw TLProductError.system(
                    reloaded.message ?? "The selected share did not restart.")
            }
            try RotorFSPauseOwnershipFence.requireExactEcho(
                reloaded, expectedToken: pauseToken,
                operation: "the saved share access change")
        } catch {
            throw RotorFSCommandError(
                code: "share_reload_failed", step: "share_access",
                message: "The access change was saved, but the share remains stopped: " +
                    error.localizedDescription,
                recovery: "Keep the saved access setting. Retry this share after you fix the runtime error.")
        }
        return updated
    }
}

extension TLRuntimeLease: RotorFSShareLeaseHolding {}

/// The product store as the change's durable side.
extension TLProductStore: RotorFSShareAccessStoring {
    func holdShareLifecycleFence(id: UUID) throws -> RotorFSShareLeaseHolding {
        try acquireShareLifecycleFence(id: id, inheritedByExec: false)
    }

    func savedShare(id: UUID) throws -> RotorFSShareRecord? {
        try load().shares.first(where: { $0.id == id }).map(RotorFSShareRecord.init)
    }

    func holdShareRuntimeLease(id: UUID) throws -> RotorFSShareLeaseHolding {
        try acquireShareRuntimeLease(id: id, inheritedByExec: false)
    }

    func setShareAccess(
        id: UUID, access: RotorFSWireAccess
    ) throws -> RotorFSShareRecord {
        RotorFSShareRecord(try setShareAccess(
            id: id, access: access == .readOnly ? .readOnly : .readWrite))
    }
}
