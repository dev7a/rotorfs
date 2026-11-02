import Foundation

@main
private enum RotorFSWireContractTests {
    private struct TestFailure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() throws {
        for policy in [RotorFSConnectionShardingPolicy.singleLink, .multiLink] {
            try checkRoundTrip(policy, "retained sharding policy")
        }
        do {
            _ = try JSONDecoder().decode(RotorFSConnectionShardingPolicy.self,
                from: Data("\"read_only\"".utf8))
            throw TestFailure(description: "an unknown retained sharding policy was accepted")
        } catch is DecodingError {}
        let shareID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let connectionID = UUID(
            uuidString: "22222222-2222-4222-8222-222222222222")!
        let peerTrustID = UUID(
            uuidString: "33333333-3333-4333-8333-333333333333")!
        let catalogObservedAt = ISO8601DateFormatter().date(
            from: "2026-08-20T00:00:00Z")!

        let identity = RotorFSIdentityStatus(
            status: "not_configured", fingerprint: nil, detail: nil)
        try checkRoundTrip(identity, "identity")
        let identityObject = try object(identity)
        try check(
            identityObject["fingerprint"] is NSNull &&
                identityObject["detail"] is NSNull &&
                identityObject["hardwareModel"] is NSNull,
            "identity preserves explicit null fields")
        let modeledIdentity = RotorFSIdentityStatus(
            status: "configured",
            fingerprint: String(repeating: "a", count: 64), detail: nil,
            hardwareModel: "Mac15,14")
        try checkRoundTrip(modeledIdentity, "identity with hardware model")
        try check(
            try object(modeledIdentity)["hardwareModel"] as? String ==
                "Mac15,14",
            "identity carries this Mac's hardware model")

        let trustedAt = ISO8601DateFormatter().date(
            from: "2026-08-21T00:00:00Z")!
        let remoteShare = RotorFSRemoteShare(
            id: shareID, name: "Studio Files", port: 19_820,
            access: .readOnly, desiredState: .running,
            available: true, unavailableReason: nil)
        let trustedPeer = RotorFSTrustedPeer(
            id: peerTrustID, displayName: "Studio",
            fingerprint: String(repeating: "b", count: 64),
            state: .active, createdAt: trustedAt, activatedAt: trustedAt,
            revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
            routeHints: [RotorFSPeerRouteHint(
                host: "peer-a.local", controlPort: 19_819,
                directAddress: "10.0.20.1", rdmaDevice: "rdma_en2",
                authenticatedAt: trustedAt, linkClass: .thunderbolt)],
            hardwareModel: "Mac15,14",
            catalog: RotorFSPeerCatalogSnapshot(
                observedAt: trustedAt, shares: [remoteShare]))
        try checkRoundTrip(trustedPeer, "trusted peer with catalog")
        let trustedPeerObject = try object(trustedPeer)
        try check(
            trustedPeerObject["hardwareModel"] as? String ==
                "Mac15,14" &&
                ((trustedPeerObject["catalog"] as? [String: Any])?[
                    "shares"] as? [[String: Any]])?.first?["name"]
                    as? String == "Studio Files",
            "trusted peer status carries the hardware model and last catalog")
        // A route hint names the link it authenticated over, so the Mac
        // that reads it can put the cable and the wired network ahead of
        // Wi-Fi without measuring anything itself.
        try check(
            (trustedPeerObject["routeHints"] as? [[String: Any]])?
                .first?["linkClass"] as? String == "thunderbolt",
            "a route hint carries the link it authenticated over")
        let bareTrustedPeer = RotorFSTrustedPeer(
            id: peerTrustID, displayName: "Studio",
            fingerprint: String(repeating: "b", count: 64),
            state: .active, createdAt: trustedAt, activatedAt: trustedAt,
            revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
            routeHints: [])
        try checkRoundTrip(bareTrustedPeer, "trusted peer without catalog")

        // A trust request rides the status row: the epoch says which Mac
        // owes the answer, and a row without the field is a settled one.
        let requestedPeer = RotorFSTrustedPeer(
            id: peerTrustID, displayName: "Studio",
            fingerprint: String(repeating: "b", count: 64),
            state: .prepared, createdAt: trustedAt, activatedAt: nil,
            revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
            routeHints: [], pendingApproval: .awaitingLocalApproval)
        try checkRoundTrip(requestedPeer, "trusted peer awaiting an answer")
        let waitingPeer = RotorFSTrustedPeer(
            id: peerTrustID, displayName: "Studio",
            fingerprint: String(repeating: "b", count: 64),
            state: .prepared, createdAt: trustedAt, activatedAt: nil,
            revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
            routeHints: [], pendingApproval: .awaitingRemoteApproval)
        let requestedObject = try object(requestedPeer)
        let waitingObject = try object(waitingPeer)
        let settledObject = try object(bareTrustedPeer)
        try check(
            requestedObject["pendingApproval"] as? String ==
                "awaiting_local_approval" &&
                waitingObject["pendingApproval"] as? String ==
                    "awaiting_remote_approval",
            "the pending approval does not name which Mac owes the answer")
        try check(
            bareTrustedPeer.pendingApproval == nil &&
                settledObject["pendingApproval"] == nil,
            "a settled trusted peer row carries a pending approval")

        // The trust verb asks with what its sheet showed: the port the line
        // named, the single link a sheet with no line was opened over, or
        // no expectation at all where no sheet asked. A named form without
        // its port names nothing the Agent could keep honest, so it is
        // refused rather than read as one of the other two.
        for expectation in [
            RotorFSTrustLinkExpectation.named("en5"), .single, .any,
        ] {
            try checkRoundTrip(expectation, "trust link expectation")
        }
        let namedExpectation = try object(
            RotorFSTrustLinkExpectation.named("en5"))
        let singleExpectation = try object(RotorFSTrustLinkExpectation.single)
        let anyExpectation = try object(RotorFSTrustLinkExpectation.any)
        try check(
            namedExpectation["kind"] as? String == "named" &&
                namedExpectation["port"] as? String == "en5" &&
                singleExpectation["kind"] as? String == "single" &&
                singleExpectation["port"] is NSNull &&
                anyExpectation["kind"] as? String == "any" &&
                anyExpectation["port"] is NSNull,
            "the trust link expectation does not carry its kind and the port it names")
        do {
            _ = try JSONDecoder().decode(
                RotorFSTrustLinkExpectation.self,
                from: Data(#"{"kind":"named","port":null}"#.utf8))
            throw TestFailure(
                description: "a named link expectation without a port was accepted")
        } catch is DecodingError {}
        do {
            _ = try JSONDecoder().decode(
                RotorFSTrustLinkExpectation.self,
                from: Data(#"{"kind":"lowest"}"#.utf8))
            throw TestFailure(
                description: "an unknown link expectation kind was accepted")
        } catch is DecodingError {}

        // The trust verb answers with the status-shaped trust row, the
        // served catalog, and the resolved transaction, through the service
        // codec.
        let trustResult = RotorFSTrustResult(
            peer: trustedPeer,
            catalog: RotorFSPeerCatalogSnapshot(
                observedAt: trustedAt, shares: [remoteShare]),
            transaction: RotorFSPeerControlTransactionState(
                transactionID: UUID(
                    uuidString: "44444444-4444-4444-8444-444444444444")!,
                trustID: peerTrustID, phase: .resolved,
                requesterPreparationReceipt: UUID(
                    uuidString: "55555555-5555-4555-8555-555555555555")!,
                responderPreparationReceipt: UUID(
                    uuidString: "66666666-6666-4666-8666-666666666666")!,
                requesterActivationCommitment: UUID(
                    uuidString: "77777777-7777-4777-8777-777777777777")!,
                responderActivationCommitment: UUID(
                    uuidString: "88888888-8888-4888-8888-888888888888")!,
                updatedAt: trustedAt,
                expiresAt: trustedAt.addingTimeInterval(300), detail: nil))
        try checkRoundTrip(trustResult, "trust result")
        let trustResultObject = try object(trustResult)
        try check(
            (trustResultObject["catalog"] as? [String: Any])?["observedAt"]
                as? String == "2026-08-21T00:00:00Z" &&
                (trustResultObject["transaction"] as? [String: Any])?["phase"]
                    as? String == "resolved" &&
                (trustResultObject["transaction"] as? [String: Any])?[
                    "awaitingApproval"] as? Bool == false &&
                trustResultObject["share"] == nil &&
                trustResultObject["connection"] == nil &&
                trustResultObject["outcome"] == nil,
            "the trust result carries the catalog and transaction and no connection")
        let bareTrustResult = RotorFSTrustResult(
            peer: bareTrustedPeer,
            catalog: RotorFSPeerCatalogSnapshot(
                observedAt: trustedAt, shares: []),
            transaction: nil)
        try checkRoundTrip(bareTrustResult, "trust result without transaction")
        try check(
            try object(bareTrustResult)["transaction"] == nil &&
                (try object(bareTrustResult)["catalog"] as? [String: Any])?[
                    "shares"] as? [Any] != nil,
            "a reused active epoch reports no transaction and an empty catalog")

        let readiness = RotorFSReadiness(
            result: "needs_attention", bridgeAddress: nil, rdmaDevice: nil,
            identityStatus: "not_configured", discoveryAvailable: false,
            issues: ["RotorFS identity is not configured"])
        try checkRoundTrip(readiness, "readiness")
        let readinessObject = try object(readiness)
        try check(
            readinessObject["bridgeAddress"] is NSNull &&
                readinessObject["rdmaDevice"] is NSNull &&
                readinessObject["discoveryAvailable"] as? Bool == false,
            "readiness uses schema-5 discovery terminology and preserves null fields")

        let share = RotorFSShareRecord(
            id: shareID, name: "Studio Files", path: "/Users/test/Studio",
            port: 19_820, access: .readWrite, desiredState: .stopped)
        let connection = RotorFSConnectionRecord(
            id: connectionID, peerTrustID: peerTrustID,
            remoteShareID: shareID,
            cachedPeerName: "Studio", cachedShareName: "Studio Files",
            cachedPort: 19_820,
            mountPath: "/Users/test/RotorFS/Studio Files", mounted: false,
            cachedAccess: .readOnly, catalogObservedAt: catalogObservedAt,
            trustState: "active",
            runtimeTransport: nil, routeClass: nil)
        try checkRoundTrip(share, "share")
        try checkRoundTrip(connection, "connection")
        let connectionObject = try object(connection)
        try check(
            connectionObject["runtimeTransport"] is NSNull &&
                connectionObject["routeClass"] is NSNull &&
                connectionObject["name"] == nil &&
                connectionObject["peerTrustID"] as? String ==
                    peerTrustID.uuidString,
            "schema-5 connection omits a saved name and preserves exact identity")
        // The link a live route runs over rides beside the transport, and
        // it is the App's only source for naming that route.
        let classedConnection = RotorFSConnectionRecord(
            id: connectionID, peerTrustID: peerTrustID,
            remoteShareID: shareID,
            cachedPeerName: "Studio", cachedShareName: "Studio Files",
            cachedPort: 19_820,
            mountPath: "/Users/test/RotorFS/Studio Files", mounted: true,
            cachedAccess: .readOnly, catalogObservedAt: catalogObservedAt,
            trustState: "active",
            runtimeTransport: "authenticated_tcp", routeClass: "ethernet")
        try checkRoundTrip(classedConnection, "connection with a route class")
        let classedObject = try object(classedConnection)
        try check(
            classedObject["routeClass"] as? String == "ethernet" &&
                classedObject["runtimeTransport"] as? String ==
                    "authenticated_tcp",
            "a live connection carries the link its route runs over beside the transport")
        try check(
            RotorFSLinkClass.allCases.map(\.rawValue) == [
                "thunderbolt", "ethernet", "wifi", "unknown",
            ] && RotorFSLinkClass.allCases.map(\.rank) == [0, 1, 2, 3],
            "the link vocabulary and its order are the wire's own")

        var runtimeConnection = connection
        runtimeConnection.runtimeAccess = .readWrite
        try checkRoundTrip(runtimeConnection, "connection with effective access")
        var lanedConnection = runtimeConnection
        lanedConnection.readLanes = 2
        try checkRoundTrip(lanedConnection, "connection with its session's read lanes")

        for outcome in RotorFSConnectionInterruptionMountOutcome.allCases {
            let interruption = RotorFSConnectionInterruption(
                eventID: UUID(), connectionID: connectionID,
                occurredAt: catalogObservedAt,
                previousTransport: "rdma", cause: .transportLost,
                mountOutcome: outcome,
                detail: "Test interruption",
                resumable: false, sessionAccess: .readOnly,
                diagnosticReason: .relayEnded)
            try checkRoundTrip(
                interruption,
                "\(outcome.rawValue) interruption mount outcome")
            let projected = interruption.withResumable(true)
            try check(projected.resumable && projected.sessionAccess == .readOnly &&
                      projected.withResumable(false) == interruption,
                      "resumability projections retain the ended session's access and identity")
            try check(
                try object(interruption)["mountOutcome"] as? String ==
                    outcome.rawValue,
                "interruption encodes the explicit \(outcome.rawValue) mount outcome")
            // Whether a Reconnect could start is the Agent's answer, and
            // an exact-present outcome is not it: a volume adopted by a
            // replacement Agent is exact and present and not resumable.
            // So the fact rides beside the outcome rather than being read
            // out of it, and it is on the wire either way.
            let resumableObject = try object(
                interruption.withResumable(true))
            try check(
                try object(interruption)["resumable"] as? Bool == false &&
                    resumableObject["resumable"] as? Bool == true,
                "\(outcome.rawValue) interruption carries the resume answer beside its outcome")
            try checkRoundTrip(
                interruption.withResumable(true),
                "\(outcome.rawValue) resumable interruption")
            // Whether RotorFS keeps trying on its own rides beside the
            // resume answer, and never says yes where a resume could not.
            let trying = interruption.withResumable(
                true, reconnectsAutomatically: true)
            try checkRoundTrip(
                trying, "\(outcome.rawValue) interruption RotorFS keeps trying")
            try check(
                trying.reconnectsAutomatically &&
                    (try object(trying))["reconnectsAutomatically"] as? Bool ==
                        true &&
                    (try object(interruption))["reconnectsAutomatically"] as?
                        Bool == false &&
                    !interruption.withResumable(
                        false, reconnectsAutomatically: true)
                        .reconnectsAutomatically &&
                    !trying.withResumable(true).reconnectsAutomatically,
                "\(outcome.rawValue) interruption carries whether RotorFS keeps trying, only beside a resume it could make")
            var wornInterruptionObject = try object(interruption)
            wornInterruptionObject.removeValue(forKey: "resumable")
            let wornInterruptionDecoder = JSONDecoder()
            wornInterruptionDecoder.dateDecodingStrategy = .iso8601
            try check(
                (try? wornInterruptionDecoder.decode(
                    RotorFSConnectionInterruption.self,
                    from: JSONSerialization.data(
                        withJSONObject: wornInterruptionObject))) == nil,
                "an interruption without the resume answer is refused rather than read as resumable")
        }
        for reason in RotorFSConnectionInterruptionDiagnosticReason.allCases {
            let interruption = RotorFSConnectionInterruption(
                eventID: UUID(), connectionID: connectionID,
                occurredAt: catalogObservedAt, previousTransport: "rdma",
                cause: .transportHealthUnproved, mountOutcome: .exactPresent,
                detail: "Private diagnostic detail",
                resumable: false, sessionAccess: .readOnly, diagnosticReason: reason)
            try checkRoundTrip(interruption, "diagnostic reason \(reason.rawValue)")
            try check(interruption.withResumable(true).diagnosticReason == reason,
                      "resumability projection retains the exact diagnostic reason")
            try check(try object(interruption)["diagnosticReason"] as? String == reason.rawValue,
                      "every interruption encodes its diagnostic reason")
            var missingReason = try object(interruption)
            missingReason.removeValue(forKey: "diagnosticReason")
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            try check((try? decoder.decode(RotorFSConnectionInterruption.self,
                from: JSONSerialization.data(withJSONObject: missingReason))) == nil,
                      "runtime interruption messages require an explicit diagnostic reason")
        }
        let unprovedTransportHealthInterruption =
            RotorFSConnectionInterruption(
                eventID: UUID(), connectionID: connectionID,
                occurredAt: catalogObservedAt,
                previousTransport: "rdma",
                cause: .transportHealthUnproved,
                mountOutcome: .exactAbsent,
                detail: "The selected RDMA device could not be checked.",
                resumable: false,
                diagnosticReason: .rdmaMonitoringDeadline)
        try checkRoundTrip(
            unprovedTransportHealthInterruption,
            "unproved transport-health interruption cause")
        try check(
            try object(unprovedTransportHealthInterruption)["cause"]
                as? String == "transport_health_unproved",
            "an unavailable direct-device monitor does not claim proved transport loss")
        // A replacement Agent that finds a volume still mounted names the
        // restart as the cause, with its own diagnostic reason. RotorFS
        // never unmounts, so no interruption carries a forced-unmount
        // field.
        let restartInterruption = RotorFSConnectionInterruption(
            eventID: UUID(), connectionID: connectionID,
            occurredAt: catalogObservedAt, previousTransport: "rdma",
            cause: .agentRestarted, mountOutcome: .exactPresent,
            detail: "RotorFS restarted and the volume is still mounted.",
            resumable: false, sessionAccess: .readWrite,
            diagnosticReason: .mountAdoptedAtAgentStart)
        try checkRoundTrip(restartInterruption, "restart interruption")
        let restartObject = try object(restartInterruption)
        try check(
            restartObject["cause"] as? String == "agent_restarted" &&
                restartObject["diagnosticReason"] as? String ==
                    "mount_adopted_at_agent_start" &&
                restartObject["forcedUnmountResult"] == nil &&
                RotorFSConnectionInterruptionDiagnosticReason.allCases
                    .contains(.mountAdoptedAtAgentStart),
            "a restart adoption has its own cause and reason on the wire, and no interruption names a forced unmount")

        let error = RotorFSCommandErrorEnvelope(error: RotorFSCommandError(
            code: "not_found", step: "peer_disconnect",
            message: "No active session matches.",
            recovery: "Refresh connected Macs and retry."))
        try checkRoundTrip(error, "structured error")
        try check(
            RotorFSWireAccess.readOnly.rawValue == "read_only" &&
                RotorFSWireAccess.readWrite.rawValue == "read_write" &&
                RotorFSShareDesiredState.running.rawValue == "running" &&
                RotorFSShareDesiredState.stopped.rawValue == "stopped",
            "wire access and durable share-intent values remain stable")
        try check(
            RotorFSConnectionStopReason.requested.rawValue == "requested" &&
                RotorFSConnectionStopReason.administrative.rawValue ==
                    "administrative" &&
                RotorFSConnectionStopReason.interrupted.rawValue ==
                    "interrupted" &&
                RotorFSConnectionStopReason.ejected.rawValue == "ejected" &&
                RotorFSConnectionStopReason.mountDisappeared.rawValue ==
                    "mount_disappeared",
            "unattributed mount disappearance is distinct from eject on the wire")
        try checkRoundTrip(
            RotorFSConnectionStopReason.mountDisappeared,
            "unattributed mount disappearance")

        // The pairing code is a function of the two fingerprints alone, so
        // both Macs derive the same six symbols without talking.
        let pairingA = String(repeating: "0123456789abcdef", count: 4)
        let pairingB = String(repeating: "fedcba9876543210", count: 4)
        let pairingAlphabet = Set("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
        let pairingCode = RotorFSPairingCode.derive(pairingA, pairingB)
        try check(
            pairingCode != nil &&
                pairingCode == RotorFSPairingCode.derive(pairingB, pairingA),
            "the pairing code is the same from either Mac")
        try check(
            pairingCode?.count == 6 &&
                pairingCode?.allSatisfy(pairingAlphabet.contains) == true,
            "the pairing code is six symbols from the unambiguous alphabet")
        try check(
            pairingCode == "5M8WXS",
            "the pairing code derivation is pinned")
        try check(
            RotorFSPairingCode.derive(pairingA.uppercased(), pairingB) == nil &&
                RotorFSPairingCode.derive(
                    pairingA, String(repeating: "g", count: 64)) == nil &&
                RotorFSPairingCode.derive(
                    String(pairingA.dropLast()), pairingB) == nil &&
                RotorFSPairingCode.derive(
                    String(repeating: "a", count: 61) + "\u{FF41}", pairingB) == nil,
            "the pairing code refuses a fingerprint that is not canonical, fullwidth hex included")
        guard let pairingCode else {
            throw TestFailure(
                description: "the pairing code derives for canonical fingerprints")
        }
        let pairingDisplay = RotorFSPairingCode.display(pairingCode)
        try check(
            pairingDisplay.range(
                of: "^[2-9A-HJ-NP-Z]{3} \u{00B7} [2-9A-HJ-NP-Z]{3}$",
                options: .regularExpression) != nil &&
                pairingDisplay == "5M8 \u{00B7} WXS",
            "the pairing code is shown as two groups of three")

        print("RotorFSWireContractTests passed")
    }

    private static func checkRoundTrip<Value: Codable & Equatable>(
        _ value: Value, _ label: String
    ) throws {
        let data = try encode(value)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        try check(
            try decoder.decode(Value.self, from: data) == value,
            "\(label) round-trips without schema drift")
    }

    private static func object<Value: Encodable>(
        _ value: Value
    ) throws -> [String: Any] {
        guard let result = try JSONSerialization.jsonObject(
            with: encode(value)) as? [String: Any] else {
            throw TestFailure(description: "wire value is not a JSON object")
        }
        return result
    }

    private static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private static func check(
        _ condition: @autoclosure () throws -> Bool, _ message: String
    ) throws {
        guard try condition() else { throw TestFailure(description: message) }
    }
}

private extension RotorFSConnectionInterruptionMountOutcome {
    static var allCases: [Self] {
        [.exactPresent, .exactAbsent, .unproved]
    }
}
