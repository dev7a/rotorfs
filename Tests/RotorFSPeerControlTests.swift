import Foundation
import Network
import dnssd

private struct RotorFSPeerControlTestFailure: Error, CustomStringConvertible {
    let description: String
}

private final class RotorFSPeerControlFixtureTransport: RotorFSPeerControlTransport {
    private let response: (RotorFSPeerControlEnvelope) throws
        -> RotorFSPeerControlEnvelope
    private var reads: [Data] = []
    private(set) var cancelled = false
    /// The bound each write was given.
    private(set) var writeTimeouts: [Int?] = []

    init(
        response: @escaping (RotorFSPeerControlEnvelope) throws
            -> RotorFSPeerControlEnvelope
    ) {
        self.response = response
    }

    func read(maximumLength: Int, timeoutSeconds: Int?) throws -> Data? {
        _ = maximumLength
        _ = timeoutSeconds
        return reads.isEmpty ? nil : reads.removeFirst()
    }

    func write(_ data: Data, timeoutSeconds: Int?) throws {
        writeTimeouts.append(timeoutSeconds)
        var decoder = RotorFSPeerControlFrameDecoder()
        guard let request = try decoder.append(data).only else {
            throw RotorFSPeerControlTestFailure(
                description: "fixture client wrote an invalid request")
        }
        let frame = try RotorFSPeerControlCodec.encode(try response(request))
        reads = [Data(frame.prefix(2)), Data(frame.dropFirst(2))]
    }

    func cancel() { cancelled = true }
}

private final class RotorFSPeerControlScriptedTransport:
    RotorFSPeerControlTransport
{
    private let readFailure: Error?
    private let response: ((RotorFSPeerControlEnvelope) throws
        -> RotorFSPeerControlEnvelope)?
    private let observe: (RotorFSPeerControlEnvelope) throws -> Void
    private var reads: [Data] = []
    /// The link this transport says it was measured to run over.
    let linkClass: RotorFSLinkClass

    init(
        readFailure: Error? = nil,
        linkClass: RotorFSLinkClass = .unknown,
        observe: @escaping (RotorFSPeerControlEnvelope) throws -> Void,
        response: ((RotorFSPeerControlEnvelope) throws
            -> RotorFSPeerControlEnvelope)? = nil
    ) {
        self.readFailure = readFailure
        self.linkClass = linkClass
        self.observe = observe
        self.response = response
    }

    func read(maximumLength: Int, timeoutSeconds: Int?) throws -> Data? {
        _ = maximumLength
        _ = timeoutSeconds
        if let readFailure { throw readFailure }
        return reads.isEmpty ? nil : reads.removeFirst()
    }

    func write(_ data: Data, timeoutSeconds: Int?) throws {
        _ = timeoutSeconds
        var decoder = RotorFSPeerControlFrameDecoder()
        guard let request = try decoder.append(data).only else {
            throw RotorFSPeerControlTestFailure(
                description: "scripted client wrote an invalid request")
        }
        try observe(request)
        if let response {
            reads = [try RotorFSPeerControlCodec.encode(response(request))]
        }
    }

    func cancel() { }
}

private extension Array {
    var only: Element? { count == 1 ? self[0] : nil }
}

/// Records values from any thread, in the order they arrived. The raced
/// route candidates run on threads of their own, so what each of them saw
/// is read back through a lock rather than from a captured array.
private final class RotorFSPeerControlJournal<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var entries = [Value]()

    func record(_ entry: Value) {
        lock.lock()
        entries.append(entry)
        lock.unlock()
    }

    var recorded: [Value] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

/// Counts events from any thread, and answers with the count this call
/// made, so a raced candidate can tell its first attempt from its second.
/// A thread can wait for the count to reach a value. The server tests
/// count with it too.
final class RotorFSPeerControlCounter: @unchecked Sendable {
    private let condition = NSCondition()
    private var counted = 0

    @discardableResult
    func increment() -> Int {
        condition.lock()
        defer { condition.unlock() }
        counted += 1
        condition.broadcast()
        return counted
    }

    var value: Int {
        condition.lock()
        defer { condition.unlock() }
        return counted
    }

    /// Whether the count reached `target` within the hang guard.
    func wait(untilAtLeast target: Int) -> Bool {
        let deadline = Date().addingTimeInterval(
            TimeInterval(TLSLoopbackPair.boundSeconds))
        condition.lock()
        defer { condition.unlock() }
        while counted < target {
            guard condition.wait(until: deadline) else { return false }
        }
        return true
    }
}

/// A transport that answers nothing and remembers whether the walk ended
/// it: a route the race cancelled reaches this after the winner is taken.
private final class RotorFSPeerControlIdleTransport:
    RotorFSPeerControlTransport, @unchecked Sendable
{
    private let lock = NSLock()
    private var ended = false

    func read(maximumLength: Int, timeoutSeconds: Int?) throws -> Data? {
        _ = maximumLength
        _ = timeoutSeconds
        return nil
    }

    func write(_ data: Data, timeoutSeconds: Int?) throws {
        _ = data
        _ = timeoutSeconds
    }

    func cancel() {
        lock.lock()
        ended = true
        lock.unlock()
    }

    var cancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ended
    }
}

private final class RotorFSPeerCommandRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var commands = [String]()

    func record(_ executable: String) {
        lock.lock()
        commands.append(executable)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return commands
    }
}

enum RotorFSPeerControlTests {
    private static let discoveryID = UUID(
        uuidString: "11111111-1111-4111-8111-111111111111")!
    private static let shareID = UUID(
        uuidString: "22222222-2222-4222-8222-222222222222")!
    private static let trustID = UUID(
        uuidString: "33333333-3333-4333-8333-333333333333")!
    private static let transactionID = UUID(
        uuidString: "44444444-4444-4444-8444-444444444444")!
    private static let connectionID = UUID(
        uuidString: "55555555-5555-4555-8555-555555555555")!
    private static let requesterPreparationReceipt = UUID(
        uuidString: "66666666-6666-4666-8666-666666666666")!
    private static let responderPreparationReceipt = UUID(
        uuidString: "77777777-7777-4777-8777-777777777777")!
    private static let requesterActivationCommitment = UUID(
        uuidString: "88888888-8888-4888-8888-888888888888")!
    private static let responderActivationCommitment = UUID(
        uuidString: "99999999-9999-4999-8999-999999999999")!
    private static let fingerprint = String(repeating: "a", count: 64)
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    /// The walk's own order is what the order tests are about, not the
    /// footrace: a stagger no test reaches leaves the next candidate to
    /// be started by the settling of the one before it, which is the
    /// serial walk those assertions describe. The race's own cases pass
    /// their own policies.
    private static let serialRacePolicy = TLConnectionTransportRacePolicy(
        staggerSeconds: 600, tieWindowSeconds: 0)

    static func main() throws {
        try testAllOperationsRoundTrip()
        try testFrameBounds()
        try testSecretFreeDTOs()
        try testResolvedDiscoveryInterfaceSelection()
        try testDNSServiceAddressBatchesAndRemoval()
        try testFairDNSServiceResolution()
        try testContactTagAttribution()
        try testSuccessfulEmptyCommandOutput()
        try testInjectedDiscovery()
        try testAmbiguousDiscovery()
        try testControlClientAndHandler()
        try testStandalonePairingAuthorization()
        try testTrustedRouteOrderingAndAllFail()
        try testTrustedRouteIdentityAndEpochRejection()
        try testClassifiedBonjourOrder()
        try testStoredHintClassOrder()
        try testSavedRouteOnMovedPortIsSkipped()
        try testSavedRouteOffTheCableIsStillDialled()
        try testCableReachStaysOnTheCable()
        try testCableDiscoveryBrowsesOnlyTheCable()
        try testTrustedRevocationFailsOverToWiFi()
        try testRacedTrustedRouteWalk()
        try testLocalNetworkDenialShortCircuitsRoutes()
        try testLocalNetworkDenialClassification()
        try testDiscoveryDenialSurvivesRouteWalk()
        try testResolutionDenialPropagates()
        print("RotorFSPeerControlTests passed")
    }

    private static func testTrustedRouteOrderingAndAllFail() throws {
        let newer = now.addingTimeInterval(20)
        let middle = now.addingTimeInterval(10)
        let peer = trustedPeer(state: .active, routeHints: [
            RotorFSPeerRouteHint(
                host: "new-direct.local.", controlPort: 19_819,
                directAddress: "10.0.20.1", rdmaDevice: "rdma_en2",
                authenticatedAt: newer),
            RotorFSPeerRouteHint(
                host: "old-direct.local.", controlPort: 19_819,
                directAddress: "10.0.20.2", rdmaDevice: "rdma_en3",
                authenticatedAt: middle),
            RotorFSPeerRouteHint(
                host: "stored.local.", controlPort: 19_819,
                directAddress: "192.168.1.40", rdmaDevice: nil,
                authenticatedAt: now),
        ])
        let wrongFingerprint = String(repeating: "b", count: 64)
        let events = RotorFSPeerControlJournal<String>()
        let attempts = RotorFSPeerControlJournal<
            RotorFSPeerControlTrustedRouteCandidate>()
        do {
            _ = try RotorFSPeerControlClient(
                trustedPeer: peer, racePolicy: serialRacePolicy,
                candidateDiscovery: {
                    events.record("discover")
                    return [
                        endpoint(
                            id: UUID(uuidString:
                                "10000000-0000-4000-8000-000000000009")!,
                            name: "WiFi Later", address: "192.168.1.50",
                            interfaceIndex: 9, linkClass: .ethernet),
                        endpoint(
                            id: UUID(uuidString:
                                "10000000-0000-4000-8000-000000000001")!,
                            name: "Direct Duplicate", address: "10.0.20.1",
                            interfaceIndex: 1),
                        endpoint(
                            id: UUID(uuidString:
                                "10000000-0000-4000-8000-000000000003")!,
                            name: "WiFi Duplicate", address: "192.168.1.40",
                            interfaceIndex: 3, linkClass: .wifi),
                        endpoint(
                            id: UUID(uuidString:
                                "10000000-0000-4000-8000-000000000002")!,
                            name: "WiFi First", address: "192.168.1.40",
                            interfaceIndex: 2, linkClass: .wifi),
                        endpoint(
                            id: UUID(uuidString:
                                "10000000-0000-4000-8000-000000000004")!,
                            name: "Wrong Identity", address: "192.168.1.60",
                            fingerprint: wrongFingerprint, interfaceIndex: 4),
                    ]
                },
                transportFactory: { candidate, _, _ in
                    attempts.record(candidate)
                    events.record("\(candidate.source):\(candidate.host)")
                    throw TLPinnedTLSError.connection(candidate.host)
                })
            throw RotorFSPeerControlTestFailure(
                description: "all failing trusted routes were accepted")
        } catch let error as TLPinnedTLSError {
            guard case .connection(let detail) = error else { throw error }
            try check(
                detail == "stored.local.",
                "all-fail reports the final authenticated route failure")
        }

        let walked = attempts.recorded
        try check(
            walked.map(\.host) == [
                "10.0.20.1", "10.0.20.2",
                "192.168.1.50", "192.168.1.40",
                "new-direct.local.", "old-direct.local.", "stored.local.",
            ],
            "trusted routes use direct, current Bonjour wired before Wi-Fi, then stored order")
        try check(
            walked.map(\.source) == [
                .directRDMA, .directRDMA,
                .bonjour, .bonjour,
                .storedHint, .storedHint, .storedHint,
            ],
            "trusted route sources keep deterministic priority")
        try check(
            Set(walked.map { "\($0.host.lowercased())|\($0.port)" }).count ==
                walked.count,
            "trusted route failover removes duplicate endpoints")
        try check(
            walked.allSatisfy {
                $0.trustID == trustID &&
                    $0.expectedFingerprint == fingerprint
            } && !walked.contains { $0.host == "192.168.1.60" },
            "every route keeps the saved trust epoch and exact SPKI")
        try check(
            events.recorded.prefix(3) == [
                "directRDMA:10.0.20.1",
                "directRDMA:10.0.20.2", "discover",
            ],
            "Bonjour discovery starts only after direct routes fail")
    }

    private static func testClassifiedBonjourOrder() throws {
        // The interface index a record arrived on is arbitrary and does
        // not survive a reboot, so these indices run against the link
        // order on purpose: sorted by index the walk would be exactly
        // backwards.
        let attempts = RotorFSPeerControlJournal<
            RotorFSPeerControlTrustedRouteCandidate>()
        do {
            _ = try RotorFSPeerControlClient(
                trustedPeer: trustedPeer(state: .active, routeHints: []),
                racePolicy: serialRacePolicy,
                candidateDiscovery: {
                    [
                        endpoint(
                            id: UUID(uuidString:
                                "20000000-0000-4000-8000-000000000004")!,
                            name: "Unnamed", address: "192.168.1.2",
                            interfaceIndex: 10),
                        endpoint(
                            id: UUID(uuidString:
                                "20000000-0000-4000-8000-000000000003")!,
                            name: "Wireless B", address: "192.168.1.8",
                            interfaceIndex: 20, linkClass: .wifi),
                        endpoint(
                            id: UUID(uuidString:
                                "20000000-0000-4000-8000-000000000005")!,
                            name: "Wireless A", address: "192.168.1.7",
                            interfaceIndex: 25, linkClass: .wifi),
                        endpoint(
                            id: UUID(uuidString:
                                "20000000-0000-4000-8000-000000000002")!,
                            name: "Wired", address: "192.168.9.9",
                            interfaceIndex: 30, linkClass: .ethernet),
                        endpoint(
                            id: UUID(uuidString:
                                "20000000-0000-4000-8000-000000000001")!,
                            name: "Cable", address: "10.0.20.9",
                            interfaceIndex: 40, linkClass: .thunderbolt),
                    ]
                },
                transportFactory: { candidate, _, _ in
                    attempts.record(candidate)
                    throw TLPinnedTLSError.connection(candidate.host)
                })
            throw RotorFSPeerControlTestFailure(
                description: "all failing discovered routes were accepted")
        } catch let error as TLPinnedTLSError {
            guard case .connection = error else { throw error }
        }
        try check(
            attempts.recorded.map(\.host) == [
                "10.0.20.9", "192.168.9.9",
                "192.168.1.7", "192.168.1.8", "192.168.1.2",
            ],
            "discovered routes are walked by their link: the cable, then wired, then Wi-Fi, then a link nothing named")
        try check(
            attempts.recorded.map(\.linkClass) == [
                .thunderbolt, .ethernet, .wifi, .wifi, .unknown,
            ] && attempts.recorded.allSatisfy { $0.source == .bonjour },
            "the link an endpoint was answered on reaches the candidate the walk tries")

        // The same rule on the discovery side, where the interface index
        // is what the classifier is asked about and the endpoint order
        // decides only inside one class.
        let classified = try RotorFSPeerDiscovery(
            system: RotorFSPeerDiscoverySystem(
                interfaceIndex: { _ in 0 },
                browse: { _, _, _, _, _ in
                    [
                        endpoint(
                            id: discoveryID, name: "Wireless",
                            address: "192.168.1.7", interfaceIndex: 11),
                        endpoint(
                            id: discoveryID, name: "Wired Six",
                            address: "fe80::9%en5", interfaceIndex: 12),
                        endpoint(
                            id: discoveryID, name: "Wired Four",
                            address: "192.168.9.9", interfaceIndex: 13),
                    ]
                },
                commandOutput: { _, _ in nil },
                activeRDMADevices: { nil },
                linkClass: { $0 == 11 ? .wifi : .ethernet }))
            .trustedCandidates(fingerprint: fingerprint)
        try check(
            classified.map(\.address) == [
                "192.168.9.9", "fe80::9%en5", "192.168.1.7",
            ] && classified.map(\.linkClass) == [
                .ethernet, .ethernet, .wifi,
            ],
            "discovery classifies the interface a record arrived on and orders wired before Wi-Fi, IPv4 before IPv6 inside one class")
    }

    private static func testStoredHintClassOrder() throws {
        let attempts = RotorFSPeerControlJournal<
            RotorFSPeerControlTrustedRouteCandidate>()
        do {
            _ = try RotorFSPeerControlClient(
                trustedPeer: trustedPeer(state: .active, routeHints: [
                    RotorFSPeerRouteHint(
                        host: "unnamed.local.", controlPort: 19_819,
                        directAddress: nil, rdmaDevice: nil,
                        authenticatedAt: now.addingTimeInterval(200)),
                    RotorFSPeerRouteHint(
                        host: "wifi.local.", controlPort: 19_819,
                        directAddress: nil, rdmaDevice: nil,
                        authenticatedAt: now.addingTimeInterval(100),
                        linkClass: .wifi),
                    RotorFSPeerRouteHint(
                        host: "wired.local.", controlPort: 19_819,
                        directAddress: nil, rdmaDevice: nil,
                        authenticatedAt: now, linkClass: .ethernet),
                ]),
                racePolicy: serialRacePolicy,
                candidateDiscovery: { [] },
                transportFactory: { candidate, _, _ in
                    attempts.record(candidate)
                    throw TLPinnedTLSError.connection(candidate.host)
                })
            throw RotorFSPeerControlTestFailure(
                description: "all failing stored routes were accepted")
        } catch let error as TLPinnedTLSError {
            guard case .connection = error else { throw error }
        }
        try check(
            attempts.recorded.map(\.host) == [
                "wired.local.", "wifi.local.", "unnamed.local.",
            ] && attempts.recorded.allSatisfy { $0.source == .storedHint },
            "a stored route's link comes before its recency: the newest Wi-Fi hint waits behind the oldest wired one")
        try check(
            attempts.recorded.map(\.linkClass) == [.ethernet, .wifi, .unknown],
            "the link a stored hint recorded reaches the candidate the walk tries")
    }

    // A cable that moves to another port leaves a saved route behind, and
    // the port that route names is no longer live. The walk skips it
    // rather than spending a connect timeout on it, so the first route it
    // dials after a move is the port the cable is in now. The rule reaches
    // the saved direct routes and the stored addresses that repeat them
    // alike; a stored host name belongs to no port and keeps its place.
    // A fresh sighting is the port being live, so a discovered route is
    // dialled whatever the saved live set holds.
    private static func testSavedRouteOnMovedPortIsSkipped() throws {
        let peer = trustedPeer(state: .active, routeHints: [
            RotorFSPeerRouteHint(
                host: "moved.local.", controlPort: 19_819,
                directAddress: "fe80::1%en1", rdmaDevice: "rdma_en1",
                authenticatedAt: now.addingTimeInterval(20)),
            RotorFSPeerRouteHint(
                host: "current.local.", controlPort: 19_819,
                directAddress: "fe80::2%en2", rdmaDevice: "rdma_en2",
                authenticatedAt: now.addingTimeInterval(10)),
            RotorFSPeerRouteHint(
                host: "stored.local.", controlPort: 19_819,
                directAddress: nil, rdmaDevice: nil, authenticatedAt: now),
        ])
        func walked(livePorts: Set<String>?) throws -> [String] {
            let attempts = RotorFSPeerControlJournal<
                RotorFSPeerControlTrustedRouteCandidate>()
            do {
                _ = try RotorFSPeerControlClient(
                    trustedPeer: peer, racePolicy: serialRacePolicy,
                    livePorts: { livePorts },
                    candidateDiscovery: {
                        [
                            endpoint(
                                id: UUID(uuidString:
                                    "30000000-0000-4000-8000-000000000001")!,
                                name: "Moved", address: "fe80::3%en1",
                                interfaceIndex: 41, linkClass: .thunderbolt),
                        ]
                    },
                    transportFactory: { candidate, _, _ in
                        attempts.record(candidate)
                        throw TLPinnedTLSError.connection(candidate.host)
                    })
                throw RotorFSPeerControlTestFailure(
                    description: "all failing moved-port routes were accepted")
            } catch let error as TLPinnedTLSError {
                guard case .connection = error else { throw error }
            }
            return attempts.recorded.map(\.host)
        }

        let afterMove = try walked(livePorts: ["en2"])
        try check(
            afterMove == [
                "fe80::2%en2", "fe80::3%en1", "moved.local.",
                "current.local.", "stored.local.",
            ],
            "the first route dialled after a cable moves is the port it moved to, not the saved route on the port it left")
        try check(
            afterMove.filter { $0.contains("%en1") } == ["fe80::3%en1"],
            "the saved route on the port the cable left is never dialled, as a direct route or as the stored address that repeats it, while the route just seen on that port is")
        try check(
            try walked(livePorts: ["en1", "en2"]) == [
                "fe80::1%en1", "fe80::2%en2", "fe80::3%en1",
                "moved.local.", "current.local.", "stored.local.",
            ],
            "both ports live keeps the order the walk always had")
        try check(
            try walked(livePorts: []) == [
                "fe80::3%en1", "moved.local.", "current.local.",
                "stored.local.",
            ],
            "a stored host name belongs to no port and is tried whatever is plugged in, and so is a route a browse just answered on")
        try check(
            try walked(livePorts: nil) == [
                "fe80::1%en1", "fe80::2%en2", "fe80::3%en1",
                "moved.local.", "current.local.", "stored.local.",
            ],
            "a board that could not be read is no evidence that a cable moved, and costs the walk none of its saved routes")
    }

    // A walk held to the cable, as an unpairing notice is once its day on
    // Ethernet and Wi-Fi has passed, names a cable interface for every
    // candidate it dials, which the connection must leave by: a saved
    // link-local route its own port, a saved IPv4 route with an RDMA device
    // the bridge it was paired on, and a record the cable browse found the
    // interface it was found on. A stored host name, a saved address that
    // names no device and a record that names no interface are never
    // dialled. The same peer walked on any link dials all of them, and
    // binds only what discovery bound.
    private static func testCableReachStaysOnTheCable() throws {
        let peer = trustedPeer(state: .revoked, routeHints: [
            RotorFSPeerRouteHint(
                host: "direct.local.", controlPort: 19_819,
                directAddress: "fe80::1%en2", rdmaDevice: "rdma_en2",
                authenticatedAt: now.addingTimeInterval(20)),
            RotorFSPeerRouteHint(
                host: "bridge.local.", controlPort: 19_819,
                directAddress: "fe80::2%bridge0", rdmaDevice: nil,
                authenticatedAt: now.addingTimeInterval(10)),
            RotorFSPeerRouteHint(
                host: "wired.local.", controlPort: 19_819,
                directAddress: "192.168.1.40", rdmaDevice: nil,
                authenticatedAt: now, linkClass: .ethernet),
            RotorFSPeerRouteHint(
                host: "ipv4-direct.local.", controlPort: 19_819,
                directAddress: "10.0.20.1", rdmaDevice: "rdma_en3",
                authenticatedAt: now.addingTimeInterval(30)),
        ])
        func walked(
            _ reach: RotorFSPeerControlRouteReach
        ) throws -> [String] {
            let attempts = RotorFSPeerControlJournal<
                RotorFSPeerControlTrustedRouteCandidate>()
            do {
                _ = try RotorFSPeerControlClient(
                    trustedPeer: peer, requireActive: false, reach: reach,
                    racePolicy: serialRacePolicy,
                    livePorts: { ["en2"] },
                    candidateDiscovery: {
                        [
                            bound(endpoint(
                                id: UUID(uuidString:
                                    "40000000-0000-4000-8000-000000000001")!,
                                name: "Cable", address: "fe80::3%en2",
                                interfaceIndex: 41, linkClass: .thunderbolt),
                                to: "en2"),
                            endpoint(
                                id: UUID(uuidString:
                                    "40000000-0000-4000-8000-000000000002")!,
                                name: "Wireless", address: "192.168.1.50",
                                interfaceIndex: 9, linkClass: .wifi),
                            bound(endpoint(
                                id: UUID(uuidString:
                                    "40000000-0000-4000-8000-000000000003")!,
                                name: "Bridge IPv4", address: "10.0.20.9",
                                interfaceIndex: 27, linkClass: .thunderbolt),
                                to: "bridge0"),
                            endpoint(
                                id: UUID(uuidString:
                                    "40000000-0000-4000-8000-000000000004")!,
                                name: "Unbound", address: "10.0.20.8",
                                interfaceIndex: 27, linkClass: .thunderbolt),
                        ]
                    },
                    transportFactory: { candidate, _, _ in
                        attempts.record(candidate)
                        throw TLPinnedTLSError.connection(candidate.host)
                    })
                throw RotorFSPeerControlTestFailure(
                    description: "all failing routes were accepted")
            } catch let error as TLPinnedTLSError {
                guard case .connection = error else { throw error }
            }
            return attempts.recorded.map {
                $0.host + "|" + ($0.requiredInterface ?? "-")
            }
        }
        let cable = try walked(.cable)
        try check(
            cable.count == 4 && Set(cable) == [
                "fe80::1%en2|en2", "10.0.20.1|bridge0",
                "fe80::3%en2|en2", "10.0.20.9|bridge0",
            ],
            "a walk held to the cable dialled a candidate without the cable interface it must leave by, a host name, an address that names no device or a record that names no interface")
        let anyLink = try walked(.anyLink)
        try check(
            anyLink.count == 12 && Set(anyLink) == [
                "fe80::1%en2|-", "10.0.20.1|-", "fe80::3%en2|en2",
                "10.0.20.9|bridge0", "10.0.20.8|-", "192.168.1.50|-",
                "direct.local.|-", "fe80::2%bridge0|-", "bridge.local.|-",
                "192.168.1.40|-", "wired.local.|-", "ipv4-direct.local.|-",
            ],
            "a walk on any link left out a route it always dialled")
    }

    // The browse behind a walk held to the cable asks the Thunderbolt
    // Bridge and each standalone Thunderbolt port, one at a time, and
    // never every interface at once, which would ask Ethernet and Wi-Fi
    // too. Each record it keeps names the interface it was found on as
    // the one to leave by, an IPv4 address on the bridge included, and a
    // record scoped to another interface is dropped. What it keeps is the
    // cable, whatever the interface's type says. A browse that fails on one
    // port leaves the others to answer; a refusal of Local Network access
    // refuses them all.
    private static func testCableDiscoveryBrowsesOnlyTheCable() throws {
        let browsed = RotorFSPeerControlJournal<UInt32>()
        let standalone = [
            RotorFSThunderboltInterfaceEvidence(
                interfaceName: "en2", interfaceIndex: 41,
                address: "fe80::9%en2", linkLayerAddress: "36:a0:02:0c:0d:42"),
            RotorFSThunderboltInterfaceEvidence(
                interfaceName: "en3", interfaceIndex: 42,
                address: "fe80::8%en3", linkLayerAddress: "36:a0:02:0c:0d:43"),
        ]
        func system(
            failing: RotorFSPeerDiscoveryError
        ) -> RotorFSPeerDiscoverySystem {
            var system = RotorFSPeerDiscoverySystem(
                interfaceIndex: {
                    $0 == RotorFSPeerControlConstants.bridgeInterface ? 27 : 0
                },
                browse: { index, _, _, _, identity in
                    browsed.record(index)
                    try check(
                        identity == .trusted(fingerprint: fingerprint),
                        "the cable browse did not look for the trusted Mac's tag")
                    if index == 41 { throw failing }
                    return [
                        endpoint(
                            id: discoveryID, name: "Bridge",
                            address: "fe80::2%bridge0", interfaceIndex: 27),
                        endpoint(
                            id: discoveryID, name: "Bridge IPv4",
                            address: "169.254.10.2", interfaceIndex: 27),
                        endpoint(
                            id: discoveryID, name: "Port",
                            address: "fe80::3%en3", interfaceIndex: 42),
                        endpoint(
                            id: discoveryID, name: "Other Scope",
                            address: "fe80::4%en5", interfaceIndex: 42),
                        endpoint(
                            id: discoveryID, name: "Wireless",
                            address: "192.168.1.50", interfaceIndex: 9),
                    ]
                },
                commandOutput: { _, _ in nil },
                activeRDMADevices: { nil },
                linkClass: { $0 == 9 ? .wifi : .ethernet })
            system.standaloneInterfaces = { standalone }
            return system
        }
        let found = try RotorFSPeerDiscovery(
            system: system(failing: .browseFailed(-65_563)))
            .cableTrustedCandidates(fingerprint: fingerprint)
        try check(
            browsed.recorded == [27, 41, 42],
            "the cable browse asked an interface that is not the bridge or a standalone port")
        try check(
            Set(found.map { $0.address + "|" + ($0.requiredInterface ?? "-") })
                == [
                    "fe80::2%bridge0|bridge0", "169.254.10.2|bridge0",
                    "fe80::3%en3|en3",
                ] && found.count == 3 &&
                found.allSatisfy { $0.linkClass == .thunderbolt },
            "the cable browse kept a record from another link or one scoped elsewhere, did not bind a record to the interface it was found on, lost one after a failed port, or did not count its records as the cable")
        do {
            _ = try RotorFSPeerDiscovery(
                system: system(failing: .localNetworkDenied))
                .cableTrustedCandidates(fingerprint: fingerprint)
            throw RotorFSPeerControlTestFailure(
                description: "the cable browse hid a Local Network refusal")
        } catch RotorFSPeerDiscoveryError.localNetworkDenied {}
    }

    // A scope names a cable's port only where the route's own RDMA device
    // names that same port. A saved bridge or Wi-Fi link-local address is
    // a route this Mac keeps and no cable's, so the Thunderbolt reading is
    // no evidence about it and the walk dials it whatever is plugged in.
    private static func testSavedRouteOffTheCableIsStillDialled() throws {
        let peer = trustedPeer(state: .active, routeHints: [
            RotorFSPeerRouteHint(
                host: "fe80::2%bridge0", controlPort: 19_819,
                directAddress: nil, rdmaDevice: nil,
                authenticatedAt: now.addingTimeInterval(20),
                linkClass: .ethernet),
            RotorFSPeerRouteHint(
                host: "fe80::9%en0", controlPort: 19_819,
                directAddress: nil, rdmaDevice: nil,
                authenticatedAt: now.addingTimeInterval(10),
                linkClass: .wifi),
            RotorFSPeerRouteHint(
                host: "moved.local.", controlPort: 19_819,
                directAddress: "fe80::1%en1", rdmaDevice: "rdma_en1",
                authenticatedAt: now),
        ])
        func walked(livePorts: Set<String>?) throws -> [String] {
            let attempts = RotorFSPeerControlJournal<
                RotorFSPeerControlTrustedRouteCandidate>()
            do {
                _ = try RotorFSPeerControlClient(
                    trustedPeer: peer, racePolicy: serialRacePolicy,
                    livePorts: { livePorts },
                    candidateDiscovery: { [] },
                    transportFactory: { candidate, _, _ in
                        attempts.record(candidate)
                        throw TLPinnedTLSError.connection(candidate.host)
                    })
                throw RotorFSPeerControlTestFailure(
                    description: "all failing routes off the cable were accepted")
            } catch let error as TLPinnedTLSError {
                guard case .connection = error else { throw error }
            }
            return attempts.recorded.map(\.host)
        }

        let offTheCable = ["fe80::2%bridge0", "fe80::9%en0", "moved.local."]
        try check(
            try walked(livePorts: ["en2"]) == offTheCable,
            "a saved bridge or Wi-Fi link-local route was dropped by a reading that is no evidence about its port")
        try check(
            try walked(livePorts: []) == offTheCable,
            "a Mac holding no cable at all stopped dialling the saved routes that never needed one")
        try check(
            try walked(livePorts: nil) == ["fe80::1%en1"] + offTheCable,
            "a board that could not be read cost the walk its saved cable route")
    }

    private static func testTrustedRouteIdentityAndEpochRejection() throws {
        let wrongIdentityFactoryCalls = RotorFSPeerControlCounter()
        do {
            _ = try RotorFSPeerControlClient(
                trustedPeer: trustedPeer(state: .active, routeHints: []),
                candidateDiscovery: {
                    [endpoint(
                        id: discoveryID, name: "Changed Identity",
                        address: "192.168.1.60",
                        fingerprint: String(repeating: "b", count: 64))]
                },
                transportFactory: { _, _, _ in
                    wrongIdentityFactoryCalls.increment()
                    return RotorFSPeerControlScriptedTransport(
                        observe: { _ in })
                })
            throw RotorFSPeerControlTestFailure(
                description: "a changed Bonjour identity became a route")
        } catch RotorFSPeerControlClientError.disabledPeer { }
        try check(
            wrongIdentityFactoryCalls.value == 0,
            "a changed Bonjour SPKI is rejected before transport creation")

        let writes = RotorFSPeerControlCounter()
        let discoveryCalls = RotorFSPeerControlCounter()
        let client = try RotorFSPeerControlClient(
            trustedPeer: trustedPeer(state: .active),
            racePolicy: serialRacePolicy,
            candidateDiscovery: {
                discoveryCalls.increment()
                return []
            },
            transportFactory: { candidate, _, _ in
                try check(
                    candidate.trustID == trustID &&
                        candidate.expectedFingerprint == fingerprint,
                    "transport factory received a changed route authority")
                return RotorFSPeerControlScriptedTransport(
                    observe: { _ in writes.increment() })
            })
        try check(
            client.connectedTrustedRoute?.source == .directRDMA &&
                client.connectedTrustedRoute?.host == "10.0.20.1" &&
                client.connectedTrustedRoute?.rdmaDevice == "rdma_en2",
            "the trusted client records the exact authenticated direct route")
        do {
            _ = try client.revoke(RotorFSPeerControlRevokeRequest(
                transactionID: transactionID, trustID: UUID(),
                peerFingerprint: fingerprint))
            throw RotorFSPeerControlTestFailure(
                description: "a changed trust epoch was sent")
        } catch RotorFSPeerControlClientError.unexpectedResponse { }
        try check(
            writes.value == 0 && discoveryCalls.value == 0,
            "a changed trust epoch is rejected before I/O or route failover")

        let changedTrustID = UUID(
            uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let responseDiscoveryCalls = RotorFSPeerControlCounter()
        let responseFactoryCalls = RotorFSPeerControlCounter()
        let changedResponseClient = try RotorFSPeerControlClient(
            trustedPeer: trustedPeer(state: .active),
            racePolicy: serialRacePolicy,
            candidateDiscovery: {
                responseDiscoveryCalls.increment()
                return []
            },
            transportFactory: { _, _, _ in
                responseFactoryCalls.increment()
                return RotorFSPeerControlScriptedTransport(
                    observe: { _ in },
                    response: { request in
                        RotorFSPeerControlEnvelope(
                            requestID: request.requestID,
                            message: .revokeResponse(
                                RotorFSPeerControlTransactionState(
                                    transactionID: transactionID,
                                    trustID: changedTrustID, phase: .revoked,
                                    requesterPreparationReceipt: nil,
                                    responderPreparationReceipt: nil,
                                    requesterActivationCommitment: nil,
                                    responderActivationCommitment: nil,
                                    updatedAt: now,
                                    expiresAt: now.addingTimeInterval(60),
                                    detail: nil)))
                    })
            })
        do {
            _ = try changedResponseClient.revoke(
                RotorFSPeerControlRevokeRequest(
                    transactionID: transactionID, trustID: trustID,
                    peerFingerprint: fingerprint))
            throw RotorFSPeerControlTestFailure(
                description: "a changed response trust epoch was accepted")
        } catch RotorFSPeerControlClientError.unexpectedResponse { }
        try check(
            responseFactoryCalls.value == 1 &&
                responseDiscoveryCalls.value == 0,
            "an authenticated epoch rejection does not try another route")
    }

    private static func testTrustedRevocationFailsOverToWiFi() throws {
        try revocationFailsOverToWiFi(
            measuredLink: .unknown, expectedLink: .wifi)
        try revocationFailsOverToWiFi(
            measuredLink: .ethernet, expectedLink: .ethernet)
    }

    /// The failover once with a transport that cannot name its link, whose
    /// route keeps the class discovery expected, and once with a transport
    /// measured to run over Ethernet under a candidate discovery called
    /// Wi-Fi, whose route is named by the measurement: a hint records what
    /// the contact ran over, not what the route it followed was last
    /// called.
    private static func revocationFailsOverToWiFi(
        measuredLink: RotorFSLinkClass, expectedLink: RotorFSLinkClass
    ) throws {
        let events = RotorFSPeerControlJournal<String>()
        let sent = RotorFSPeerControlJournal<RotorFSPeerControlMessage>()
        let peer = trustedPeer(state: .revoking)
        let client = try RotorFSPeerControlClient(
            trustedPeer: peer, requireActive: false,
            racePolicy: serialRacePolicy,
            candidateDiscovery: {
                events.record("discover")
                return [endpoint(
                    id: discoveryID, name: "Studio WiFi",
                    address: "192.168.1.50", interfaceIndex: 4,
                    linkClass: .wifi)]
            },
            transportFactory: { candidate, _, _ in
                events.record("connect-\(candidate.source):\(candidate.host)")
                if candidate.source == .directRDMA {
                    return RotorFSPeerControlScriptedTransport(
                        readFailure: TLPinnedTLSError.transport(
                            "direct cable removed"),
                        observe: { request in
                            events.record("write-direct")
                            sent.record(request.message)
                        })
                }
                return RotorFSPeerControlScriptedTransport(
                    linkClass: measuredLink,
                    observe: { request in
                        events.record("write-wifi")
                        sent.record(request.message)
                    },
                    response: { request in
                        RotorFSPeerControlEnvelope(
                            requestID: request.requestID,
                            message: .revokeResponse(transaction(.revoked)))
                    })
            })
        let request = RotorFSPeerControlRevokeRequest(
            transactionID: transactionID, trustID: trustID,
            peerFingerprint: fingerprint)
        let result = try client.revoke(request)
        try check(
            result.phase == .revoked,
            "revocation completes over Wi-Fi after direct transport loss")
        try check(
            sent.recorded == [.revokeRequest(request), .revokeRequest(request)],
            "revocation retries the same durable transaction and trust epoch")
        try check(
            events.recorded == [
                "connect-directRDMA:10.0.20.1", "write-direct", "discover",
                "connect-bonjour:192.168.1.50", "write-wifi",
            ],
            "cable removal retries the current pinned Wi-Fi route in order")
        try check(
            client.connectedTrustedRoute?.source == .bonjour &&
                client.connectedTrustedRoute?.host == "192.168.1.50" &&
                client.connectedTrustedRoute?.rdmaDevice == nil &&
                client.connectedTrustedRoute?.linkClass == expectedLink,
            "the trusted client updates the exact connected route after a control retry, named by the link the transport was measured to run over where it could name one")
    }

    // The trusted routes of one request run against each other. Every
    // gate here is a semaphore or a counter, never a sleep the timing has
    // to be lucky about: what one candidate waits for is another
    // candidate having reached a named point.
    private static func testRacedTrustedRouteWalk() throws {
        // The tie window cannot run out within a test wherever the proof
        // is that one candidate ran while another was still in flight
        // rather than that the window expired.
        let patientPolicy = TLConnectionTransportRacePolicy(
            staggerSeconds: 0.05, tieWindowSeconds: 600)
        let policy = TLConnectionTransportRacePolicy(
            staggerSeconds: 0.05, tieWindowSeconds: 0.3)
        let racedPeer = trustedPeer(state: .active, routeHints: [
            RotorFSPeerRouteHint(
                host: "wired.local.", controlPort: 19_819,
                directAddress: nil, rdmaDevice: nil,
                authenticatedAt: now, linkClass: .ethernet),
            RotorFSPeerRouteHint(
                host: "wifi.local.", controlPort: 19_819,
                directAddress: nil, rdmaDevice: nil,
                authenticatedAt: now.addingTimeInterval(100),
                linkClass: .wifi),
        ])

        // A route still connecting does not hold the next one back, and
        // the walk's order rather than the footrace decides between two
        // that answer inside the tie window: the worse-ordered one
        // answers first and still loses.
        let entries = RotorFSPeerControlCounter()
        let exits = RotorFSPeerControlCounter()
        let answers = RotorFSPeerControlJournal<String>()
        let wifiAnswered = DispatchSemaphore(value: 0)
        let staggered = try RotorFSPeerControlClient(
            trustedPeer: racedPeer, racePolicy: patientPolicy,
            candidateDiscovery: { [] },
            transportFactory: { candidate, _, _ in
                entries.increment()
                defer { exits.increment() }
                guard candidate.host == "wired.local." else {
                    answers.record(candidate.host)
                    wifiAnswered.signal()
                    return RotorFSPeerControlIdleTransport()
                }
                guard wifiAnswered.wait(
                    timeout: .now() + .seconds(TLSLoopbackPair.boundSeconds)
                ) == .success else {
                    throw TLPinnedTLSError.connection(
                        "the next route never started")
                }
                answers.record(candidate.host)
                return RotorFSPeerControlIdleTransport()
            })
        try check(
            staggered.connectedTrustedRoute?.host == "wired.local." &&
                answers.recorded == ["wifi.local.", "wired.local."] &&
                entries.value == 2 && exits.value == entries.value,
            "a route still connecting does not hold the next one back, and the walk's order decides when two routes answer inside the stagger")
        staggered.cancel()

        // A candidate that answers after the walk has taken another is
        // ended by the cancellation that adopted it, the winner's
        // transport is the one left open, and the walk it lost is
        // resumable: nothing proved that candidate, so the next request
        // tries it before it walks on.
        let walkEntries = RotorFSPeerControlCounter()
        let walkExits = RotorFSPeerControlCounter()
        let wiredAttempts = RotorFSPeerControlCounter()
        let observedCancel = RotorFSPeerControlCounter()
        let lateTransport = RotorFSPeerControlIdleTransport()
        let client = try RotorFSPeerControlClient(
            trustedPeer: racedPeer, racePolicy: policy,
            candidateDiscovery: { [] },
            transportFactory: { candidate, _, stopped in
                walkEntries.increment()
                defer { walkExits.increment() }
                guard candidate.host == "wired.local." else {
                    return RotorFSPeerControlScriptedTransport(
                        readFailure: TLPinnedTLSError.transport(
                            "the Wi-Fi route was lost"),
                        observe: { _ in })
                }
                guard wiredAttempts.increment() > 1 else {
                    // The first wired attempt is still connecting when
                    // the tie window hands the walk to Wi-Fi, and answers
                    // only once the walk has ended it.
                    guard awaitEnded(stopped) else {
                        throw TLPinnedTLSError.connection(
                            "the walk never ended the first wired attempt")
                    }
                    observedCancel.increment()
                    return lateTransport
                }
                return RotorFSPeerControlScriptedTransport(
                    observe: { _ in },
                    response: { request in
                        RotorFSPeerControlEnvelope(
                            requestID: request.requestID,
                            message: .describeResponse(description()))
                    })
            })
        try check(
            client.connectedTrustedRoute?.host == "wifi.local." &&
                observedCancel.value == 1 && lateTransport.cancelled &&
                walkEntries.value == 2 && walkExits.value == walkEntries.value,
            "a better-ordered route still in flight loses after the tie window, and every route the walk started has ended and been joined before it returns")
        let described = try client.describe()
        try check(
            described.identityFingerprint == fingerprint &&
                client.connectedTrustedRoute?.host == "wired.local." &&
                wiredAttempts.value == 2,
            "a candidate the race cancelled without proving is tried first by the next request")
        client.cancel()

        // The browse that fills the walk's middle stage is entered only
        // once nothing this call started is still connecting. It runs on
        // the coordinator's own thread for a second or more, and a walk
        // blind to its own board for that long would leave a saved route
        // that answered waiting behind a browse it no longer needs. The
        // walk asks whether to stop at the top of each turn, and those
        // asks are counted. The walk has no stagger here, so every turn
        // after the first, which starts the direct route, is one in which
        // a walk that only counted staggers would browse. The direct route
        // holds the walk until its third turn has begun, so the second
        // has run to its end, and then looks for a browse.
        let directPeer = trustedPeer(state: .active, routeHints: [
            RotorFSPeerRouteHint(
                host: "direct.local.", controlPort: 19_819,
                directAddress: "10.0.20.1", rdmaDevice: "rdma_en2",
                authenticatedAt: now),
        ])
        let turns = RotorFSPeerControlCounter()
        let browses = RotorFSPeerControlCounter()
        let browsedWhileConnecting = RotorFSPeerControlCounter()
        let turnsMissed = RotorFSPeerControlCounter()
        let holding = try RotorFSPeerControlClient(
            trustedPeer: directPeer,
            racePolicy: TLConnectionTransportRacePolicy(
                staggerSeconds: 0, tieWindowSeconds: 0.3),
            stopRequested: {
                turns.increment()
                return false
            },
            candidateDiscovery: {
                browses.increment()
                return [endpoint(
                    id: discoveryID, name: "Studio WiFi",
                    address: "192.168.1.50", interfaceIndex: 4,
                    linkClass: .wifi)]
            },
            transportFactory: { candidate, _, _ in
                guard candidate.source == .directRDMA else {
                    return RotorFSPeerControlIdleTransport()
                }
                guard turns.wait(untilAtLeast: 3) else {
                    turnsMissed.increment()
                    throw TLPinnedTLSError.connection(
                        "the walk took no turn while the direct route connected")
                }
                if browses.value > 0 { browsedWhileConnecting.increment() }
                throw TLPinnedTLSError.connection(candidate.host)
            })
        try check(
            turnsMissed.value == 0,
            "the walk took no turn while the direct route connected")
        try check(
            browsedWhileConnecting.value == 0 && browses.value == 1 &&
                holding.connectedTrustedRoute?.source == .bonjour,
            "the browse waits for the routes already started to settle, and runs as soon as they have")
        holding.cancel()

        // The stop ends the walk where it stands, and every candidate it
        // started has ended before it reports.
        let stopRequested = RotorFSPeerControlCounter()
        let stopEntries = RotorFSPeerControlCounter()
        let stopExits = RotorFSPeerControlCounter()
        do {
            _ = try RotorFSPeerControlClient(
                trustedPeer: racedPeer, racePolicy: policy,
                stopRequested: { stopRequested.value > 0 },
                candidateDiscovery: { [] },
                transportFactory: { _, _, stopped in
                    stopEntries.increment()
                    defer { stopExits.increment() }
                    stopRequested.increment()
                    guard awaitEnded(stopped) else {
                        throw TLPinnedTLSError.connection(
                            "the stopped walk never ended the route")
                    }
                    throw TLPinnedTLSError.connection("the route was ended")
                })
            throw RotorFSPeerControlTestFailure(
                description: "a stopped walk still connected a route")
        } catch let error as TLPinnedTLSError {
            guard case .connection(let detail) = error else { throw error }
            try check(
                detail == "the route was ended",
                "a stopped walk reported \"\(detail)\" rather than the failure of the route it started")
        }
        try check(
            stopEntries.value >= 1 && stopExits.value == stopEntries.value,
            "a stopped walk ends every route it started")
    }

    /// Waits until the walk has ended the candidate `stopped` belongs to.
    /// A candidate learns it was ended only by asking, so it asks every 10
    /// ms; false if the hang guard passes first.
    private static func awaitEnded(_ stopped: () -> Bool) -> Bool {
        let deadline = DispatchTime.now() +
            .seconds(TLSLoopbackPair.boundSeconds)
        while !stopped() {
            guard DispatchTime.now() < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return true
    }

    private static func testLocalNetworkDenialShortCircuitsRoutes() throws {
        let peer = trustedPeer(state: .active)
        let attempts = RotorFSPeerControlCounter()
        let discoveries = RotorFSPeerControlCounter()
        do {
            _ = try RotorFSPeerControlClient(
                trustedPeer: peer, racePolicy: serialRacePolicy,
                candidateDiscovery: {
                    discoveries.increment()
                    return []
                },
                transportFactory: { _, _, _ in
                    attempts.increment()
                    throw TLPinnedTLSError.localNetworkDenied
                })
            throw RotorFSPeerControlTestFailure(
                description: "a denied local network still connected")
        } catch let error as TLPinnedTLSError {
            guard case .localNetworkDenied = error else { throw error }
            try check(
                error.localizedDescription ==
                    RotorFSLocalNetworkPermission.guidance,
                "the denial error carries the privacy-setting guidance")
        }
        try check(
            attempts.value == 1 && discoveries.value == 0,
            "a local network denial stops the candidate walk immediately")
    }

    private static func testLocalNetworkDenialClassification() throws {
        let policyDenied = DNSServiceErrorType(kDNSServiceErr_PolicyDenied)
        try check(
            RotorFSPeerDiscoveryError.browseFailure(policyDenied)
                == .localNetworkDenied,
            "DNS-SD PolicyDenied maps to the local network denial")
        try check(
            RotorFSPeerDiscoveryError.browseFailure(
                Int32(kDNSServiceErr_Unknown))
                == .browseFailed(Int32(kDNSServiceErr_Unknown)),
            "other DNS-SD failures keep their raw code")
        try check(
            RotorFSPeerDiscoveryError.localNetworkDenied.localizedDescription
                .contains("Privacy & Security > Local Network"),
            "the discovery denial names the privacy setting")
        try check(
            RotorFSLocalNetworkPermission.denies(NWError.dns(policyDenied)),
            "a DNS PolicyDenied NWError counts as denied")
        try check(
            !RotorFSLocalNetworkPermission.denies(
                NWError.posix(.ECONNREFUSED)),
            "a refused connection is not a privacy denial")
        try check(
            !RotorFSLocalNetworkPermission.denies(nil as NWError?),
            "a missing error is not a privacy denial")
    }

    private static func testDiscoveryDenialSurvivesRouteWalk() throws {
        let peer = trustedPeer(state: .active)
        let attempts = RotorFSPeerControlCounter()
        do {
            _ = try RotorFSPeerControlClient(
                trustedPeer: peer, racePolicy: serialRacePolicy,
                candidateDiscovery: {
                    throw RotorFSPeerDiscoveryError.localNetworkDenied
                },
                transportFactory: { _, _, _ in
                    attempts.increment()
                    throw TLPinnedTLSError.connection("unreachable")
                })
            throw RotorFSPeerControlTestFailure(
                description: "a denied discovery still connected")
        } catch let error as TLPinnedTLSError {
            guard case .localNetworkDenied = error else { throw error }
        }
        try check(
            attempts.value > 0,
            "stored candidates are still attempted before the denial verdict")
    }

    private static func testResolutionDenialPropagates() throws {
        let record = RotorFSPeerDNSServiceRecord(
            name: "denied-service",
            type: RotorFSPeerControlConstants.serviceType,
            domain: RotorFSPeerControlConstants.serviceDomain,
            interfaceIndex: 27)
        do {
            _ = try RotorFSPeerDNSServiceBrowser.resolveRecords(
                [record], requestedInterfaceIndex: 27,
                identity: .pairing,
                totalDeadline: now.addingTimeInterval(5), now: { now },
                resolve: { _, _ in
                    throw RotorFSPeerDiscoveryError.localNetworkDenied
                },
                lookupAddresses: { _, _, _ in [] })
            throw RotorFSPeerControlTestFailure(
                description: "a denied resolve was silently skipped")
        } catch RotorFSPeerDiscoveryError.localNetworkDenied {}
        do {
            _ = try RotorFSPeerDNSServiceBrowser.resolveRecords(
                [record], requestedInterfaceIndex: 27,
                identity: .pairing,
                totalDeadline: now.addingTimeInterval(5), now: { now },
                resolve: { _, _ in
                    RotorFSPeerResolvedService(
                        hostName: "denied.local.",
                        port: RotorFSPeerControlConstants.controlPort,
                        txt: dnsTXT([
                            "v=1",
                            "id=" + UUID().uuidString,
                            "ll=36:a0:02:0c:0d:40",
                            "fp=" + String(repeating: "d", count: 64),
                        ]),
                        interfaceIndex: 27)
                },
                lookupAddresses: { _, _, _ in
                    throw RotorFSPeerDiscoveryError.localNetworkDenied
                })
            throw RotorFSPeerControlTestFailure(
                description: "a denied address lookup was silently skipped")
        } catch RotorFSPeerDiscoveryError.localNetworkDenied {}
    }

    private static func testResolvedDiscoveryInterfaceSelection() throws {
        try check(
            RotorFSPeerDiscovery.resolvedInterfaceIndex(
                requested: 0, observed: 12) == 12,
            "all-interface roaming browse keeps the concrete resolved interface")
        try check(
            RotorFSPeerDiscovery.resolvedInterfaceIndex(
                requested: 7, observed: 7) == 7,
            "bridge-scoped browse keeps its exact resolved interface")
        try check(
            RotorFSPeerDiscovery.resolvedInterfaceIndex(
                requested: 7, observed: 8) == nil &&
                RotorFSPeerDiscovery.resolvedInterfaceIndex(
                    requested: 0, observed: 0) == nil,
            "discovery rejects a mismatched or unknown resolved interface")
    }

    private static func testDNSServiceAddressBatchesAndRemoval() throws {
        let context = RotorFSPeerAddressContext()
        let add = UInt32(kDNSServiceFlagsAdd)
        context.update(
            address: "fe80::2%bridge0", flags: add,
            error: Int32(kDNSServiceErr_NoError))
        try check(
            context.snapshot().addresses == ["fe80::2%bridge0"],
            "address collection keeps an IPv6 result after its callback batch")

        context.update(
            address: "10.0.20.2", flags: add,
            error: Int32(kDNSServiceErr_NoError))
        try check(
            context.snapshot().addresses == ["10.0.20.2", "fe80::2%bridge0"],
            "address collection accepts a later IPv4 callback batch")

        context.update(
            address: "fe80::2%bridge0", flags: 0,
            error: Int32(kDNSServiceErr_NoError))
        try check(
            context.snapshot().addresses == ["10.0.20.2"],
            "address collection removes a withdrawn DNS-SD address")

        context.update(
            address: nil, flags: 0,
            error: Int32(kDNSServiceErr_Timeout))
        context.update(
            address: "10.0.20.3", flags: add,
            error: Int32(kDNSServiceErr_NoError))
        let failed = context.snapshot()
        try check(
            failed.error == Int32(kDNSServiceErr_Timeout) &&
                failed.addresses == ["10.0.20.2"],
            "address collection retains its first error and stops later mutations")

        // A browse of one port for a trusted Mac ends its lookup when it
        // holds the cable's address, a link-local one with its interface,
        // and the answers that came with it are all in.
        let cable = RotorFSPeerAddressContext()
        let more = UInt32(kDNSServiceFlagsMoreComing)
        try check(!cable.holdsCableAddress, "a lookup with no answer holds no cable address")
        cable.update(
            address: "169.254.7.2", flags: add,
            error: Int32(kDNSServiceErr_NoError))
        cable.update(
            address: "fd00::2", flags: add,
            error: Int32(kDNSServiceErr_NoError))
        try check(
            !cable.holdsCableAddress,
            "an IPv4 or a routable IPv6 address is not the cable's")
        cable.update(
            address: "FE80::2%en5", flags: add | more,
            error: Int32(kDNSServiceErr_NoError))
        try check(
            !cable.holdsCableAddress,
            "the cable's address is not taken while another answer follows it")
        cable.update(
            address: "10.0.20.2", flags: add,
            error: Int32(kDNSServiceErr_NoError))
        try check(
            cable.holdsCableAddress,
            "the cable's address is held once its batch of answers has ended")
        cable.update(
            address: "FE80::2%en5", flags: 0,
            error: Int32(kDNSServiceErr_NoError))
        try check(
            !cable.holdsCableAddress,
            "a withdrawn cable address is no longer held")
    }

    private static func testFairDNSServiceResolution() throws {
        let stalled = RotorFSPeerDNSServiceRecord(
            name: "00-stalled",
            type: RotorFSPeerControlConstants.serviceType,
            domain: RotorFSPeerControlConstants.serviceDomain,
            interfaceIndex: 27)
        let fallbackName = RotorFSPeerDNSServiceRecord(
            name: "Lab. East\\RDMA",
            type: RotorFSPeerControlConstants.serviceType,
            domain: RotorFSPeerControlConstants.serviceDomain,
            interfaceIndex: 27)
        let named = RotorFSPeerDNSServiceRecord(
            name: "Studio-service",
            type: RotorFSPeerControlConstants.serviceType,
            domain: RotorFSPeerControlConstants.serviceDomain,
            interfaceIndex: 27)
        let fallbackID = UUID(
            uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let namedID = UUID(
            uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let deadline = now.addingTimeInterval(12)
        var clock = now
        var resolvedNames = [String]()
        var addressHosts = [String]()

        let endpoints = try RotorFSPeerDNSServiceBrowser.resolveRecords(
            [named, stalled, fallbackName], requestedInterfaceIndex: 27,
            identity: .pairing,
            totalDeadline: deadline, now: { clock },
            resolve: { record, recordDeadline
                -> RotorFSPeerResolvedService? in
                resolvedNames.append(record.name)
                if record == stalled {
                    clock = recordDeadline
                    return nil
                }
                let isFallback = record == fallbackName
                return RotorFSPeerResolvedService(
                    hostName: isFallback
                        ? "lab-east.local." : "peer-a.local.",
                    port: RotorFSPeerControlConstants.controlPort,
                    txt: dnsTXT([
                        "v=1",
                        "id=\((isFallback ? fallbackID : namedID).uuidString)",
                        isFallback ? nil : "name=Studio Ω",
                        isFallback ? nil : "model=Mac15,14",
                        "ll=" + (isFallback
                            ? "36:a0:02:0c:0d:40"
                            : "36:a0:02:0c:0d:41"),
                        "fp=" + String(
                            repeating: isFallback ? "b" : "c", count: 64),
                    ].compactMap { $0 }),
                    interfaceIndex: 27)
            },
            lookupAddresses: { host, _, recordDeadline in
                addressHosts.append(host)
                clock = recordDeadline
                return [host == "lab-east.local."
                    ? "10.0.20.2" : "10.0.20.3"]
            })

        try check(
            resolvedNames == [
                "00-stalled", "Lab. East\\RDMA", "Studio-service",
            ],
            "a stalled first resolve does not hide later service records")
        try check(
            addressHosts == ["lab-east.local.", "peer-a.local."],
            "each valid record receives its own bounded address lookup")
        try check(
            endpoints.map(\.displayName) == ["Lab. East\\RDMA", "Studio Ω"] &&
                endpoints.map(\.address) == ["10.0.20.2", "10.0.20.3"] &&
                endpoints.map(\.linkLayerAddresses) == [
                    ["36:a0:02:0c:0d:40"], ["36:a0:02:0c:0d:41"],
                ] &&
                endpoints.map(\.hardwareModel) == [nil, "Mac15,14"],
            "fair resolution keeps both valid peers and the exact service name")
        try check(
            clock == deadline,
            "fair service resolution stays inside the total browse deadline")

        let invalidPhysical = try RotorFSPeerDNSServiceBrowser.resolveRecords(
            [named], requestedInterfaceIndex: 27,
            identity: .pairing,
            totalDeadline: deadline, now: { now },
            resolve: { _, _ in
                RotorFSPeerResolvedService(
                    hostName: "peer-a.local.", port: 19_819,
                    txt: dnsTXT([
                        "v=1", "id=\(namedID.uuidString)",
                        "name=Studio", "ll=02:00:00:00:00:00",
                        "fp=" + String(repeating: "c", count: 64),
                    ]), interfaceIndex: 27)
            },
            lookupAddresses: { _, _, _ in ["10.0.20.3"] })
        try check(
            invalidPhysical.isEmpty,
            "a privacy-redacted bridge-member address was accepted from DNS-SD")

        for unboundedModel in [
            "model=" + String(repeating: "M", count: 65), "model=", "model= Mac",
        ] {
            let unbounded = try RotorFSPeerDNSServiceBrowser.resolveRecords(
                [named], requestedInterfaceIndex: 27,
                identity: .pairing,
                totalDeadline: deadline, now: { now },
                resolve: { _, _ in
                    RotorFSPeerResolvedService(
                        hostName: "peer-a.local.", port: 19_819,
                        txt: dnsTXT([
                            "v=1", "id=\(namedID.uuidString)",
                            "name=Studio", "ll=36:a0:02:0c:0d:41",
                            unboundedModel,
                            "fp=" + String(repeating: "c", count: 64),
                        ]), interfaceIndex: 27)
                },
                lookupAddresses: { _, _, _ in ["10.0.20.3"] })
            try check(
                unbounded.isEmpty,
                "an unbounded TXT model was accepted from DNS-SD")
        }
    }

    /// Whose a record is depends on the browse. Pairing reads the identity
    /// a Thunderbolt record names; a trusted browse reads only the contact
    /// tag, which is all an Ethernet or Wi-Fi record carries, and which
    /// only the fingerprint that made it recognizes.
    private static func testContactTagAttribution() throws {
        let trusted = String(repeating: "c", count: 64)
        let stranger = String(repeating: "d", count: 64)
        guard let contact = RotorFSPeerContactTag.fresh(fingerprint: trusted),
              let other = RotorFSPeerContactTag.fresh(fingerprint: trusted),
              let discoveryID = RotorFSPeerControlConstants.discoveryID(
                fingerprint: trusted) else {
            throw RotorFSPeerControlTestFailure(
                description: "a canonical fingerprint made no contact tag")
        }
        try check(
            contact.identifies(fingerprint: trusted) &&
                !contact.identifies(fingerprint: stranger) &&
                contact.nonce != other.nonce && contact.tag != other.tag &&
                contact.nonce.utf8.count == 32 && contact.tag.utf8.count == 32 &&
                RotorFSPeerContactTag.fresh(fingerprint: "c") == nil &&
                RotorFSPeerContactTag(nonce: contact.nonce, tag: contact.tag) ==
                    contact &&
                RotorFSPeerContactTag(
                    nonce: contact.nonce.uppercased(), tag: contact.tag) == nil &&
                RotorFSPeerContactTag(
                    nonce: String(contact.nonce.dropLast()),
                    tag: contact.tag) == nil,
            "the contact tag is not a fresh 128-bit HMAC only its fingerprint recognizes")
        // HMAC-SHA256 keyed by the fingerprint's 32 bytes over the nonce's
        // 16, cut to 16 bytes, computed outside Swift; and the discovery ID
        // is the fingerprint's first 16 bytes shaped as a version 5 UUID.
        let known = RotorFSPeerContactTag(
            nonce: "000102030405060708090a0b0c0d0e0f",
            tag: "e74d6b5fa0ba5c3284a6fb360a2c220a")
        try check(
            known?.identifies(fingerprint: trusted) == true &&
                known?.identifies(fingerprint: stranger) == false &&
                discoveryID == UUID(
                    uuidString: "cccccccc-cccc-5ccc-8ccc-cccccccccccc"),
            "the contact tag or the discovery ID is not the documented derivation")

        let record = RotorFSPeerDNSServiceRecord(
            name: "rfs-\(contact.nonce)", type: "_rotorfs._tcp",
            domain: "local.", interfaceIndex: 8)
        func resolved(
            _ fields: [String], identity: RotorFSPeerBrowseIdentity
        ) throws -> [RotorFSPeerServiceEndpoint] {
            try RotorFSPeerDNSServiceBrowser.resolveRecords(
                [record], requestedInterfaceIndex: 0, identity: identity,
                totalDeadline: now.addingTimeInterval(5), now: { now },
                resolve: { _, _ in
                    RotorFSPeerResolvedService(
                        hostName: "peer-a.local.", port: 19_819,
                        txt: dnsTXT(fields), interfaceIndex: 8)
                },
                lookupAddresses: { _, _, _ in ["192.168.1.8"] })
        }
        let network = [
            "v=\(RotorFSPeerControlConstants.version)",
            "n=\(contact.nonce)", "t=\(contact.tag)",
        ]
        let found = try resolved(
            network, identity: .trusted(fingerprint: trusted))
        try check(
            found.only?.identityFingerprint == trusted &&
                found.only?.discoveryID == discoveryID &&
                found.only?.displayName == record.name &&
                found.only?.interfaceIndex == 8 &&
                found.only?.address == "192.168.1.8" &&
                found.only?.linkLayerAddresses.isEmpty == true &&
                found.only?.hardwareModel == nil,
            "a trusted browse did not know an Ethernet or Wi-Fi record by its tag")
        try check(
            try resolved(
                network, identity: .trusted(fingerprint: stranger)).isEmpty &&
                (try resolved(network, identity: .pairing)).isEmpty,
            "a record that names no identity was given one")

        let cable = network + [
            "id=\(discoveryID.uuidString)", "name=Studio",
            "fp=\(trusted)", "ll=36:a0:02:0c:0d:41",
        ]
        let paired = try resolved(cable, identity: .pairing)
        let trustedOnCable = try resolved(
            cable, identity: .trusted(fingerprint: trusted))
        try check(
            paired.only?.identityFingerprint == trusted &&
                paired.only?.displayName == "Studio" &&
                trustedOnCable.only?.identityFingerprint == trusted &&
                trustedOnCable.only?.linkLayerAddresses == [
                    "36:a0:02:0c:0d:41",
                ],
            "a Thunderbolt record was not read by its identity and its tag alike")
        // A tag copied beside another Mac's fingerprint is no record of
        // either Mac's.
        let copied = network + [
            "id=\(discoveryID.uuidString)", "name=Studio", "fp=\(stranger)",
        ]
        try check(
            try resolved(
                copied, identity: .trusted(fingerprint: trusted)).isEmpty &&
                (try resolved(
                    copied, identity: .trusted(fingerprint: stranger))).isEmpty,
            "a record whose tag and fingerprint disagree was attributed")
        // A record of the previous version names no tag and still reaches
        // the pairing scan, which shows it as needing a compatible build.
        let previous = [
            "v=3", "id=\(discoveryID.uuidString)", "name=Studio",
            "fp=\(trusted)",
        ]
        try check(
            (try resolved(previous, identity: .pairing)).only?
                .protocolVersion == 3 &&
                (try resolved(
                    previous, identity: .trusted(fingerprint: trusted))).isEmpty,
            "a record without a tag was refused by pairing, or found by a trusted browse")
        for malformed in [
            ["n=\(contact.nonce)"], ["t=\(contact.tag)"],
            ["n=\(contact.nonce.uppercased())", "t=\(contact.tag)"],
            ["n=\(contact.nonce)", "t=\(contact.tag)00"],
        ] {
            let fields = cable.filter {
                !$0.hasPrefix("n=") && !$0.hasPrefix("t=")
            } + malformed
            try check(
                (try resolved(fields, identity: .pairing)).isEmpty &&
                    (try resolved(
                        fields, identity: .trusted(fingerprint: trusted))).isEmpty,
                "a record with a malformed contact tag was accepted")
        }
    }

    private static func testAllOperationsRoundTrip() throws {
        let state = transaction(.prepared)
        let reference = RotorFSPeerControlTransactionReference(
            transactionID: transactionID, trustID: trustID)
        let messages: [RotorFSPeerControlMessage] = [
            .describeRequest,
            .describeResponse(description()),
            .describeResponse(description(hardwareModel: "Mac15,14")),
            .catalogRequest(RotorFSPeerControlCatalogRequest(trustID: nil)),
            .catalogResponse(catalog()),
            .prepareRequest(RotorFSPeerControlPrepareRequest(
                transactionID: transactionID, proposedTrustID: trustID,
                requesterName: "MacBook", requesterFingerprint: fingerprint,
                responderName: "Studio", responderFingerprint: fingerprint,
                requesterBridgeMemberLinkLayerAddresses: [
                    "36:a0:02:0c:0d:40",
                ],
                physicalAddress: "10.0.20.1",
                physicalProofChallenge: String(repeating: "b", count: 64),
                createdAt: now, expiresAt: now.addingTimeInterval(60))),
            .prepareResponse(RotorFSPeerControlPrepareResult(
                transaction: state, peer: trustedPeer(),
                physicalProof: physicalProof())),
            .commitRequest(RotorFSPeerControlCommitRequest(
                reference: reference,
                physicalProofReceipt: RotorFSPeerPhysicalProofReceipt(
                    transactionID: transactionID, trustID: trustID,
                    peerCertificateFingerprint: fingerprint,
                    receiptID: requesterPreparationReceipt),
                requesterActivationCommitment:
                    requesterActivationCommitment)),
            .commitResponse(transaction(.committed)),
            .statusRequest(reference),
            .statusResponse(state),
            .resolveRequest(reference),
            .resolveResponse(RotorFSPeerControlResolution(
                transaction: transaction(.resolved),
                peer: trustedPeer())),
            .revokeRequest(RotorFSPeerControlRevokeRequest(
                transactionID: transactionID, trustID: trustID,
                peerFingerprint: fingerprint)),
            .revokeResponse(transaction(.revoking)),
            .revokeAckRequest(RotorFSPeerControlRevokeAcknowledgement(
                transactionID: transactionID, trustID: trustID,
                revokedAt: now)),
            .revokeAckResponse(transaction(.revoked)),
        ]
        try check(
            Set(messages.map(\.operation)) == Set([
                .describe, .catalog, .prepare, .commit, .status,
                .resolve, .revoke, .revokeAck,
            ]),
            "every peer-control operation is represented")
        for message in messages {
            let envelope = RotorFSPeerControlEnvelope(
                requestID: transactionID, message: message)
            let frame = try RotorFSPeerControlCodec.encode(envelope)
            let declaredLength = frame.prefix(4).reduce(UInt32(0)) {
                ($0 << 8) | UInt32($1)
            }
            try check(
                declaredLength == frame.count - 4,
                "frame uses a four-byte big-endian payload length")
            var decoder = RotorFSPeerControlFrameDecoder()
            try check(
                try decoder.append(Data(frame.prefix(1))).isEmpty,
                "partial length prefix waits for more data")
            try check(
                try decoder.append(Data(frame.dropFirst(1).prefix(7))).isEmpty,
                "partial payload waits for more data")
            let decoded = try decoder.append(Data(frame.dropFirst(8)))
            try check(decoded == [envelope], "\(message.operation) round-trips")
            try check(try decoder.append(frame) == [envelope],
                      "a second response on one connection uses the buffer's current indices")
            try check(try decoder.append(frame + frame) == [envelope, envelope],
                      "coalesced responses decode after earlier frames were consumed")
        }
        let legacyDescribe = try JSONDecoder().decode(
            RotorFSPeerControlDescription.self,
            from: Data(("{\"discoveryID\":\"\(discoveryID.uuidString)\"," +
                "\"displayName\":\"Studio\",\"hostName\":\"peer-a.local.\"," +
                "\"identityFingerprint\":\"\(fingerprint)\"," +
                "\"controlPort\":19819,\"protocolVersion\":" +
                "\(RotorFSPeerControlConstants.version)}").utf8))
        try check(
            legacyDescribe == description(),
            "a describe response without a hardware model decodes as nil")
    }

    private static func testFrameBounds() throws {
        var decoder = RotorFSPeerControlFrameDecoder()
        let oversized = UInt32(
            RotorFSPeerControlConstants.maximumFrameBytes + 1)
        let prefix = Data([
            UInt8(truncatingIfNeeded: oversized >> 24),
            UInt8(truncatingIfNeeded: oversized >> 16),
            UInt8(truncatingIfNeeded: oversized >> 8),
            UInt8(truncatingIfNeeded: oversized),
        ])
        do {
            _ = try decoder.append(prefix)
            throw RotorFSPeerControlTestFailure(
                description: "oversized frame prefix was accepted")
        } catch RotorFSPeerControlContractError.frameTooLarge { }

        let shares = (0..<129).map { index in
            RotorFSRemoteShare(
                id: UUID(uuidString: String(
                    format: "00000000-0000-4000-8000-%012x", index + 1))!,
                name: "Share \(index)", port: 19_820,
                access: .readOnly, desiredState: .running,
                available: true, unavailableReason: nil)
        }
        do {
            _ = try RotorFSPeerControlCodec.encode(
                RotorFSPeerControlEnvelope(message: .catalogResponse(
                    RotorFSPeerControlCatalog(
                        revision: 1, observedAt: now, shares: shares))))
            throw RotorFSPeerControlTestFailure(
                description: "oversized catalog was accepted")
        } catch RotorFSPeerControlContractError.invalidValue { }

        // A paired Mac's list of its Thunderbolt ports is bounded like the
        // rest of what it sends. A catalog with no list encodes no key for
        // it, which is the frame a Mac on an earlier version sends and
        // reads; one with a list comes back as it went.
        func ported(_ ports: [RotorFSPeerPort]?) -> RotorFSPeerControlEnvelope {
            var served = catalog()
            served.ports = ports
            return RotorFSPeerControlEnvelope(message: .catalogResponse(served))
        }
        let bare = try RotorFSPeerControlCodec.encode(ported(nil))
        try check(
            !String(decoding: bare, as: UTF8.self).contains("ports"),
            "a catalog with no port list must be the frame an earlier version sends")
        let listedEnvelope = ported(somePorts())
        let listed = try RotorFSPeerControlCodec.encode(listedEnvelope)
        var listedDecoder = RotorFSPeerControlFrameDecoder()
        try check(
            try listedDecoder.append(listed) == [listedEnvelope],
            "a catalog's port list did not come back as it went")
        func port(
            _ receptacle: Int, face: String? = "back", slot: String? = "left",
            address: String? = nil
        ) -> RotorFSPeerPort {
            RotorFSPeerPort(
                receptacle: receptacle, face: face, slot: slot,
                linkLayerAddress: address, isOff: false)
        }
        let refusedLists: [(String, [RotorFSPeerPort])] = [
            ("more ports than a Mac has", (0...RotorFSPeerControlConstants
                .maximumCatalogPorts).map { port($0) }),
            ("one receptacle twice", [port(1), port(1)]),
            ("a negative receptacle", [port(-1)]),
            ("a receptacle past the bound", [port(256)]),
            ("a face that is not a word", [port(1, face: "Back")]),
            ("an empty slot", [port(1, slot: "")]),
            ("a slot that is a sentence", [port(1, slot: "left of the middle one")]),
            ("an address that is not canonical",
             [port(1, address: "36:A0:02:0C:0D:40")]),
            ("the address macOS shows in place of a real one",
             [port(1, address: "02:00:00:00:00:00")]),
            ("one address on two ports", [
                port(1, address: "36:a0:02:0c:0d:40"),
                port(2, address: "36:a0:02:0c:0d:40"),
            ]),
        ]
        // A list that breaks its bounds is one this Mac cannot use, and it
        // costs nothing else: the frame that carries it still goes out and
        // comes in with its folders, the reader takes it for no list, and
        // a sender leaves it out.
        for (what, ports) in refusedLists {
            do {
                try RotorFSPeerControlCodec.validatePorts(ports)
                throw RotorFSPeerControlTestFailure(
                    description: "a port list with \(what) was accepted")
            } catch RotorFSPeerControlContractError.invalidValue { }
            let carried = ported(ports)
            var decoder = RotorFSPeerControlFrameDecoder()
            guard let arrived = try decoder.append(
                    RotorFSPeerControlCodec.encode(carried)).only,
                  case .catalogResponse(let read) = arrived.message else {
                throw RotorFSPeerControlTestFailure(
                    description: "a port list with \(what) cost the catalog its frame")
            }
            try check(
                read.shares == catalog().shares && read.validPorts == nil &&
                    read.sendable == catalog(),
                "a port list with \(what) must read as no list and leave the folders")
        }
        var kept = catalog()
        kept.ports = somePorts()
        try check(
            kept.validPorts == somePorts() && kept.sendable == kept &&
                catalog().validPorts == nil,
            "a port list within its bounds is read and sent as it is")

        for addresses in [
            [],
            ["36:a0:02:0c:0d:41", "36:a0:02:0c:0d:40"],
            ["02:00:00:00:00:00"],
            ["37:a0:02:0c:0d:40"],
            ["36:A0:02:0C:0D:40"],
            ["36:a0:02:0c:0d:40", "36:a0:02:0c:0d:40"],
            (0...RotorFSPeerControlConstants
                .maximumAdvertisedLinkLayerAddresses).map {
                    String(format: "36:a0:02:0c:0d:%02x", 0x40 + $0)
                },
        ] {
            let request = RotorFSPeerControlPrepareRequest(
                transactionID: transactionID, proposedTrustID: trustID,
                requesterName: "MacBook",
                requesterFingerprint: fingerprint,
                responderName: "Studio", responderFingerprint: fingerprint,
                requesterBridgeMemberLinkLayerAddresses: addresses,
                physicalAddress: "10.0.20.1",
                physicalProofChallenge: String(repeating: "b", count: 64),
                createdAt: now, expiresAt: now.addingTimeInterval(60))
            do {
                _ = try RotorFSPeerControlCodec.encode(
                    RotorFSPeerControlEnvelope(
                        message: .prepareRequest(request)))
                throw RotorFSPeerControlTestFailure(
                    description:
                        "invalid requester bridge-member addresses were accepted")
            } catch RotorFSPeerControlContractError.invalidValue { }
        }
        let maximumAddresses = (0..<RotorFSPeerControlConstants
            .maximumAdvertisedLinkLayerAddresses).map {
                String(format: "36:a0:02:0c:0d:%02x", 0x40 + $0)
            }
        let maximumRequest = RotorFSPeerControlPrepareRequest(
            transactionID: transactionID, proposedTrustID: trustID,
            requesterName: "MacBook", requesterFingerprint: fingerprint,
            responderName: "Studio", responderFingerprint: fingerprint,
            requesterBridgeMemberLinkLayerAddresses: maximumAddresses,
            physicalAddress: "10.0.20.1",
            physicalProofChallenge: String(repeating: "b", count: 64),
            createdAt: now, expiresAt: now.addingTimeInterval(60))
        _ = try RotorFSPeerControlCodec.encode(
            RotorFSPeerControlEnvelope(message: .prepareRequest(maximumRequest)))

        for unboundedModel in [
            String(repeating: "M", count: 65), "Mac\nStudio", " Mac Studio", "",
        ] {
            do {
                _ = try RotorFSPeerControlCodec.encode(
                    RotorFSPeerControlEnvelope(message: .describeResponse(
                        description(hardwareModel: unboundedModel))))
                throw RotorFSPeerControlTestFailure(
                    description: "an unbounded hardware model was accepted")
            } catch RotorFSPeerControlContractError.invalidValue { }
        }
        _ = try RotorFSPeerControlCodec.encode(
            RotorFSPeerControlEnvelope(message: .describeResponse(
                description(hardwareModel: String(repeating: "M", count: 64)))))

        // A Mac that describes another protocol version is refused in
        // words a person can act on: the other Mac runs a different
        // RotorFS, not a version number from the wire.
        do {
            _ = try RotorFSPeerControlCodec.encode(
                RotorFSPeerControlEnvelope(message: .describeResponse(
                    description(protocolVersion: 1))))
            throw RotorFSPeerControlTestFailure(
                description: "a describe response of another version was accepted")
        } catch let error as RotorFSPeerControlContractError {
            let text = error.localizedDescription
            guard case .invalidValue = error,
                  text.contains("different version of RotorFS"),
                  !text.contains("version 1") else {
                throw RotorFSPeerControlTestFailure(
                    description: "another version is refused as: \(text)")
            }
        }

        // The trusted-peer row of a prepare or resolve response is bounded
        // like the describe field, and carries neither a catalog nor this
        // Mac's own unanswered question.
        _ = try RotorFSPeerControlCodec.encode(
            RotorFSPeerControlEnvelope(message: .resolveResponse(
                RotorFSPeerControlResolution(
                    transaction: transaction(.resolved),
                    peer: trustedPeer(
                        hardwareModel: String(repeating: "M", count: 64))))))
        for unboundedRow in [
            trustedPeer(hardwareModel: String(repeating: "M", count: 65)),
            trustedPeer(hardwareModel: "Mac\nStudio"),
            trustedPeer(catalog: RotorFSPeerCatalogSnapshot(
                observedAt: now, shares: [remoteShare()])),
            trustedPeer(catalog: RotorFSPeerCatalogSnapshot(
                observedAt: now, shares: [])),
            trustedPeer(pendingApproval: .awaitingLocalApproval),
            trustedPeer(pendingApproval: .awaitingRemoteApproval),
        ] {
            do {
                _ = try RotorFSPeerControlCodec.encode(
                    RotorFSPeerControlEnvelope(message: .resolveResponse(
                        RotorFSPeerControlResolution(
                            transaction: transaction(.resolved),
                            peer: unboundedRow))))
                throw RotorFSPeerControlTestFailure(
                    description: "a trusted peer row carried a catalog, a pending approval, or an unbounded model")
            } catch RotorFSPeerControlContractError.invalidValue { }
            do {
                _ = try RotorFSPeerControlCodec.encode(
                    RotorFSPeerControlEnvelope(message: .prepareResponse(
                        RotorFSPeerControlPrepareResult(
                            transaction: transaction(.prepared),
                            peer: unboundedRow,
                            physicalProof: physicalProof()))))
                throw RotorFSPeerControlTestFailure(
                    description: "a prepared peer row carried a catalog, a pending approval, or an unbounded model")
            } catch RotorFSPeerControlContractError.invalidValue { }
        }

        // The wire refuses a zero share ID before the store ever sees it.
        do {
            _ = try RotorFSPeerControlCodec.encode(
                RotorFSPeerControlEnvelope(message: .catalogResponse(
                    RotorFSPeerControlCatalog(
                        revision: 1, observedAt: now,
                        shares: [RotorFSRemoteShare(
                            id: UUID(uuidString:
                                "00000000-0000-0000-0000-000000000000")!,
                            name: "Zero", port: 19_820,
                            access: .readOnly, desiredState: .running,
                            available: true, unavailableReason: nil)]))))
            throw RotorFSPeerControlTestFailure(
                description: "a zero share ID was accepted")
        } catch RotorFSPeerControlContractError.invalidValue { }

        let stoppedButAvailable = RotorFSRemoteShare(
            id: shareID, name: "Stopped", port: 19_820,
            access: .readOnly, desiredState: .stopped,
            available: true, unavailableReason: nil)
        do {
            _ = try RotorFSPeerControlCodec.encode(
                RotorFSPeerControlEnvelope(message: .catalogResponse(
                    RotorFSPeerControlCatalog(
                        revision: 1, observedAt: now,
                        shares: [stoppedButAvailable]))))
            throw RotorFSPeerControlTestFailure(
                description: "a stopped share was marked available")
        } catch RotorFSPeerControlContractError.invalidValue { }
    }

    private static func testSecretFreeDTOs() throws {
        let stopped = RotorFSRemoteShare(
            id: shareID, name: "Archive", port: 19_820,
            access: .readOnly, desiredState: .stopped,
            available: false, unavailableReason: "Stopped by its owner.")
        let data = try JSONEncoder().encode(stopped)
        let object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        try check(
            object["path"] == nil && object["localPath"] == nil,
            "remote catalog DTO omits local paths")
        try check(
            object["desiredState"] as? String == "stopped" &&
                object["available"] as? Bool == false,
            "remote catalog keeps stopped shares visible and unavailable")

        let result = RotorFSTrustAndConnectResult(
            peer: trustedPeer(), share: remoteShare(),
            connection: RotorFSConnectionRecord(
                id: connectionID, peerTrustID: trustID,
                remoteShareID: shareID,
                cachedPeerName: "Studio", cachedShareName: "Files",
                cachedPort: 19_820,
                mountPath: "/Users/test/RotorFS/Files", mounted: false,
                cachedAccess: .readOnly, catalogObservedAt: now,
                trustState: "active",
                runtimeTransport: nil, routeClass: nil),
            transaction: transaction(.resolved),
            outcome: .trustActiveMountStarted, mountError: nil)
        try check(
            try JSONDecoder().decode(
                RotorFSTrustAndConnectResult.self,
                from: JSONEncoder().encode(result)) == result,
            "new trust-and-connect result returns its durable transaction")
        let activeTrustResult = RotorFSTrustAndConnectResult(
            peer: result.peer, share: result.share,
            connection: result.connection, transaction: nil,
            outcome: result.outcome, mountError: result.mountError)
        let activeTrustData = try JSONEncoder().encode(activeTrustResult)
        let activeTrustObject = try JSONSerialization.jsonObject(
            with: activeTrustData) as! [String: Any]
        try check(
            try JSONDecoder().decode(
                RotorFSTrustAndConnectResult.self,
                from: activeTrustData) == activeTrustResult &&
                activeTrustObject["transaction"] == nil,
            "an already-active trust returns no invented transaction")
    }

    private static func testInjectedDiscovery() throws {
        let secondID = UUID(
            uuidString: "66666666-6666-4666-8666-666666666666")!
        let endpoints = [
            endpoint(
                id: discoveryID, name: "Studio", address: "10.0.20.1",
                linkLayerAddresses: ["36:a0:02:0c:0d:40"],
                hardwareModel: "Mac15,14"),
            endpoint(
                id: secondID, name: "Lab", address: "10.0.20.5",
                fingerprint: String(repeating: "b", count: 64),
                linkLayerAddresses: ["36:a0:02:0c:0d:41"]),
        ]
        let bridge = """
            bridge0: flags=8863<UP,RUNNING>
            member: en2 flags=3<LEARNING,DISCOVER>
            member: en3 flags=3<LEARNING,DISCOVER>
            Address cache:
                36:a0:2:c:d:40 Vlan1 en2 100 flags=0<>
                36:a0:2:c:d:41 Vlan1 en3 100 flags=0<>
            nd6 options=201<PERFORMNUD,DAD>
            status: active
            """
        let rdma = rdmaOutput(active: ["rdma_en2", "rdma_en3"])
        let wifiService = RotorFSPeerServiceEndpoint(
            discoveryID: discoveryID, displayName: "Studio",
            serviceName: "rfs-\(discoveryID.uuidString.lowercased())-en0",
            hostName: "peer-a.local.", address: "192.168.1.22",
            identityFingerprint: fingerprint, port: 19_819,
            protocolVersion: RotorFSPeerControlConstants.version,
            interfaceIndex: 27)
        let recorder = RotorFSPeerCommandRecorder()
        let system = RotorFSPeerDiscoverySystem(
            interfaceIndex: { $0 == "bridge0" ? 27 : 0 },
            browse: { index, type, domain, _, identity in
                try check(
                    index == 27 && type == "_rotorfs._tcp" &&
                        domain == "local." && identity == .pairing,
                    "DNS-SD browse is scoped to bridge0, the RotorFS type and the identities records name")
                return endpoints + [wifiService]
            },
            commandOutput: { executable, arguments in
                recorder.record(executable)
                switch executable {
                case "/sbin/ifconfig": return bridge
                default: return nil
                }
            },
            activeRDMADevices: {
                recorder.record("rdma-devices")
                return TLDirectConnectionProfile.activeRDMADevices(in: rdma)
            },
            linkClass: { _ in .unknown })
        let peers = try RotorFSPeerDiscovery(system: system).discover()
        try check(peers.count == 2, "discovery keeps multiple physical peers")
        try check(
            peers.first { $0.discoveryID == discoveryID }?.hardwareModel ==
                "Mac15,14" &&
                peers.first { $0.discoveryID == secondID }?.hardwareModel == nil,
            "the advertised hardware model rides the mapped physical peer")
        try check(
            Set(peers.compactMap(\.rdmaDevice)) == Set(["rdma_en2", "rdma_en3"]) &&
                peers.allSatisfy(\.isEnabled),
            "each DNS-SD endpoint maps through MAC and bridge member to RDMA")
        try check(
            !peers.contains { $0.address == "10.0.20.99" },
            "a bridge cache entry without a Bonjour endpoint cannot become a peer")
        try check(
            recorder.snapshot() == ["/sbin/ifconfig", "rdma-devices"],
            "physical discovery reads the bridge and enumerates devices in-process, never ARP or NDP")

        let bridgeOnly = RotorFSPeerDiscovery.map(
            endpoints: [endpoints[0], wifiService], bridgeIndex: 27,
            bridgeOutput: bridge, activeRDMADevices: Set(TLDirectConnectionProfile.activeRDMADevices(in: rdma)))
        try check(
            bridgeOnly.only?.mappingState == .ready &&
                bridgeOnly.only?.rdmaDevice == "rdma_en2",
            "physical discovery ignores non-bridge service instances seen on bridge0")
        try check(
            RotorFSPeerDiscovery.map(
                endpoints: [wifiService], bridgeIndex: 27,
                bridgeOutput: bridge, activeRDMADevices: Set(TLDirectConnectionProfile.activeRDMADevices(in: rdma))).isEmpty,
            "a non-bridge service instance cannot become a physical peer")

        let advertisedLink = endpoint(
            id: discoveryID, name: "Studio", address: "10.0.20.1",
            linkLayerAddresses: [
                "36:a0:02:0c:0d:40", "36:a0:02:0c:0d:90",
            ])
        let advertisedLinkPeers = RotorFSPeerDiscovery.map(
            endpoints: [advertisedLink], bridgeIndex: 27,
            bridgeOutput: bridge, activeRDMADevices: Set(TLDirectConnectionProfile.activeRDMADevices(in: rdma)))
        try check(
            advertisedLinkPeers.only?.mappingState == .ready &&
                advertisedLinkPeers.only?.bridgeMember == "en2" &&
                advertisedLinkPeers.only?.rdmaDevice == "rdma_en2",
            "one advertised member MAC maps through the local bridge cache")

        let staleBridge = """
            bridge0: flags=8863<UP,RUNNING>
            member: en3 flags=3<LEARNING,DISCOVER>
            Address cache:
                36:a0:2:c:d:40 Vlan1 en2 100 flags=0<>
                36:a0:2:c:d:41 Vlan1 en3 100 flags=0<>
            status: active
            """
        let staleOnly = RotorFSPeerDiscovery.map(
            endpoints: [endpoints[0]], bridgeIndex: 27,
            bridgeOutput: staleBridge,
            activeRDMADevices: Set(["rdma_en2"]))
        try check(
            staleOnly.only?.mappingState == .bridgeMemberUnavailable &&
                staleOnly.only?.isEnabled == false,
            "a stale cache row for a removed bridge member enabled a peer")
        try check(
            RotorFSPeerDiscovery.physicalRoute(
                linkLayerAddresses: ["36:a0:02:0c:0d:40"],
                bridgeOutput: staleBridge,
                activeRDMADevices: Set(["rdma_en2"])) == nil,
            "a stale cache row selected an active RDMA device")

        let staleFirstEndpoint = endpoint(
            id: discoveryID, name: "Studio", address: "10.0.20.1",
            linkLayerAddresses: [
                "36:a0:02:0c:0d:40", "36:a0:02:0c:0d:41",
            ])
        let staleFirst = RotorFSPeerDiscovery.map(
            endpoints: [staleFirstEndpoint], bridgeIndex: 27,
            bridgeOutput: staleBridge,
            activeRDMADevices: Set(["rdma_en2", "rdma_en3"]))
        try check(
            staleFirst.only?.mappingState == .ready &&
                staleFirst.only?.linkLayerAddress == "36:a0:02:0c:0d:41" &&
                staleFirst.only?.bridgeMember == "en3" &&
                staleFirst.only?.rdmaDevice == "rdma_en3",
            "a stale first cache row hid the later current bridge mapping")
        try check(
            RotorFSPeerDiscovery.physicalRoute(
                linkLayerAddresses: [
                    "36:a0:02:0c:0d:40", "36:a0:02:0c:0d:41",
                ], bridgeOutput: staleBridge,
                activeRDMADevices: Set(["rdma_en2", "rdma_en3"])) ==
                RotorFSPeerPhysicalRouteBinding(
                    peerLinkLayerAddress: "36:a0:02:0c:0d:41",
                    bridgeMember: "en3", rdmaDevice: "rdma_en3"),
            "a stale first cache row hid the later current physical route")
        let peersWithoutSelf = try RotorFSPeerDiscovery(system: system).discover(
            excludingFingerprint: fingerprint)
        try check(
            peersWithoutSelf.count == 1 &&
                peersWithoutSelf[0].displayName == "Lab" &&
                peersWithoutSelf[0].identityFingerprint != fingerprint,
            "physical discovery excludes this Mac by its exact SPKI fingerprint")

        let roamingSystem = RotorFSPeerDiscoverySystem(
            interfaceIndex: { _ in 0 },
            browse: { index, _, _, _, identity in
                try check(
                    index == 0 && identity == .trusted(fingerprint: fingerprint),
                    "trusted roaming browses all interfaces for the trusted Mac's tag")
                return endpoints + [endpoint(
                    id: secondID, name: "Spoof", address: "192.168.1.9",
                    fingerprint: String(repeating: "c", count: 64)),
                    RotorFSPeerServiceEndpoint(
                        discoveryID: discoveryID, displayName: "Studio",
                        serviceName: "rfs-trusted-en0",
                        hostName: "peer-a.local.", address: "192.168.1.8",
                        identityFingerprint: fingerprint, port: 19_819,
                        protocolVersion: RotorFSPeerControlConstants.version,
                        interfaceIndex: 8)]
            },
            commandOutput: { _, _ in nil },
            activeRDMADevices: { nil },
            // The interface the record arrived on is classified here, and
            // the class, not the index, is what orders the candidates.
            linkClass: { $0 == 8 ? .ethernet : .wifi })
        let roaming = try RotorFSPeerDiscovery(
            system: roamingSystem).trustedCandidates(fingerprint: fingerprint)
        try check(
            roaming.map(\.address) == ["192.168.1.8", "10.0.20.1"],
            "trusted roaming accepts the stored SPKI on non-bridge services without link-layer TXT")

        let ipv6 = endpoint(
            id: secondID, name: "Lab", address: "fe80::2%bridge0",
            fingerprint: String(repeating: "b", count: 64))
        let ipv6Peers = RotorFSPeerDiscovery.map(
            endpoints: [ipv6], bridgeIndex: 27,
            bridgeOutput: bridge, activeRDMADevices: Set(TLDirectConnectionProfile.activeRDMADevices(in: rdma)))
        try check(
            ipv6Peers.only?.mappingState == .rdmaUnavailable &&
                ipv6Peers.only?.isEnabled == false &&
                ipv6Peers.only?.disabledReason == "This Thunderbolt connection is not ready for pairing.",
            "an IPv6-only DNS-SD endpoint stays visible but cannot enter an IPv4-only data path")

        let dualStackPeers = RotorFSPeerDiscovery.map(
            endpoints: [ipv6, endpoints[1]], bridgeIndex: 27,
            bridgeOutput: bridge, activeRDMADevices: Set(TLDirectConnectionProfile.activeRDMADevices(in: rdma)))
        try check(
            dualStackPeers.only?.address == "10.0.20.5" &&
                dualStackPeers.only?.rdmaDevice == "rdma_en3" &&
                dualStackPeers.only?.isEnabled == true,
            "a dual-stack peer selects its usable IPv4 Thunderbolt endpoint")
    }

    private static func testAmbiguousDiscovery() throws {
        let endpoints = [
            endpoint(
                id: discoveryID, name: "Studio", address: "10.0.20.1",
                linkLayerAddresses: ["36:a0:02:0c:0d:40"]),
            endpoint(
                id: discoveryID, name: "Studio", address: "10.0.20.5",
                linkLayerAddresses: ["36:a0:02:0c:0d:41"]),
        ]
        let peers = RotorFSPeerDiscovery.map(
            endpoints: endpoints, bridgeIndex: 27,
            bridgeOutput: """
                member: en2 flags=3<LEARNING,DISCOVER>
                member: en3 flags=3<LEARNING,DISCOVER>
                Address cache:
                    36:a0:2:c:d:40 Vlan1 en2 100 flags=0<>
                    36:a0:2:c:d:41 Vlan1 en3 100 flags=0<>
                nd6 options=201<PERFORMNUD,DAD>
                """,
            activeRDMADevices: Set(["rdma_en2", "rdma_en3"]))
        try check(
            peers.only?.mappingState == .ambiguous &&
                peers.only?.isEnabled == false &&
                peers.only?.rdmaDevice == nil,
            "one discovery identity on two links stays visible but disabled")

        let sameMemberPeers = RotorFSPeerDiscovery.map(
            endpoints: endpoints, bridgeIndex: 27,
            bridgeOutput: """
                member: en2 flags=3<LEARNING,DISCOVER>
                Address cache:
                    36:a0:2:c:d:40 Vlan1 en2 100 flags=0<>
                    36:a0:2:c:d:41 Vlan1 en2 100 flags=0<>
                nd6 options=201<PERFORMNUD,DAD>
                """,
            activeRDMADevices: Set(["rdma_en2"]))
        try check(
            sameMemberPeers.only?.mappingState == .ambiguous,
            "one discovery identity claiming two peer MACs on one member was selected")

        let otherID = UUID(
            uuidString: "77777777-7777-4777-8777-777777777777")!
        let crossIdentity = RotorFSPeerDiscovery.map(
            endpoints: [
                endpoints[0],
                endpoint(
                    id: otherID, name: "Other", address: "10.0.20.9",
                    fingerprint: String(repeating: "d", count: 64),
                    linkLayerAddresses: ["36:a0:02:0c:0d:40"]),
            ], bridgeIndex: 27,
            bridgeOutput: """
                member: en2 flags=3<LEARNING,DISCOVER>
                Address cache:
                    36:a0:2:c:d:40 Vlan1 en2 100 flags=0<>
                nd6 options=201<PERFORMNUD,DAD>
                """,
            activeRDMADevices: Set(["rdma_en2"]))
        try check(
            crossIdentity.count == 2 &&
                crossIdentity.allSatisfy { $0.mappingState == .ambiguous },
            "different discovery identities claiming one physical route were selected")

        let crossIdentityAddress = RotorFSPeerDiscovery.map(
            endpoints: [
                endpoints[0],
                endpoint(
                    id: otherID, name: "Other", address: "10.0.20.1",
                    fingerprint: String(repeating: "d", count: 64),
                    linkLayerAddresses: ["36:a0:02:0c:0d:41"]),
            ], bridgeIndex: 27,
            bridgeOutput: """
                member: en2 flags=3<LEARNING,DISCOVER>
                member: en3 flags=3<LEARNING,DISCOVER>
                Address cache:
                    36:a0:2:c:d:40 Vlan1 en2 100 flags=0<>
                    36:a0:2:c:d:41 Vlan1 en3 100 flags=0<>
                nd6 options=201<PERFORMNUD,DAD>
                """,
            activeRDMADevices: Set(["rdma_en2", "rdma_en3"]))
        try check(
            crossIdentityAddress.count == 2 &&
                crossIdentityAddress.allSatisfy {
                    $0.mappingState == .ambiguous
                },
            "different discovery identities claiming one address were selected")

        let sharedMember = RotorFSPeerDiscovery.map(
            endpoints: [endpoints[0], endpoint(
                id: otherID, name: "Other", address: "10.0.20.9",
                fingerprint: String(repeating: "d", count: 64),
                linkLayerAddresses: ["36:a0:02:0c:0d:41"])],
            bridgeIndex: 27,
            bridgeOutput: """
                member: en2 flags=3<LEARNING,DISCOVER>
                Address cache:
                    36:a0:2:c:d:40 Vlan1 en2 100 flags=0<>
                    36:a0:2:c:d:41 Vlan1 en2 100 flags=0<>
                nd6 options=201<PERFORMNUD,DAD>
                """,
            activeRDMADevices: Set(["rdma_en2"]))
        try check(
            sharedMember.count == 2 &&
                sharedMember.allSatisfy { $0.mappingState == .ready },
            "distinct peers sharing one bridged member were treated as one peer")

        let wrongPort = RotorFSPeerServiceEndpoint(
            discoveryID: discoveryID, displayName: "Wrong Port",
            serviceName: RotorFSPeerControlConstants.physicalServiceName(
                discoveryID: discoveryID), hostName: "wrong.local.",
            address: "10.0.20.1", identityFingerprint: fingerprint,
            port: 19_820,
            protocolVersion: RotorFSPeerControlConstants.version,
            interfaceIndex: 27)
        try check(
            RotorFSPeerDiscovery.map(
                endpoints: [wrongPort], bridgeIndex: 27,
                bridgeOutput: "", activeRDMADevices: []).isEmpty,
            "DNS-SD records outside fixed control port 19819 are rejected")

        let futureVersion = RotorFSPeerControlConstants.version + 1
        let incompatible = RotorFSPeerServiceEndpoint(
            discoveryID: discoveryID, displayName: "Future Mac",
            serviceName: RotorFSPeerControlConstants.physicalServiceName(
                discoveryID: discoveryID), hostName: "future.local.",
            address: "10.0.20.1", identityFingerprint: fingerprint,
            port: 19_819, protocolVersion: futureVersion, interfaceIndex: 27)
        let incompatiblePeers = RotorFSPeerDiscovery.map(
            endpoints: [incompatible], bridgeIndex: 27,
            bridgeOutput: "", activeRDMADevices: [])
        try check(
            incompatiblePeers.only?.mappingState == .incompatibleVersion &&
                incompatiblePeers.only?.protocolVersion == futureVersion &&
                incompatiblePeers.only?.isEnabled == false,
            "an incompatible DNS-SD peer stays visible but disabled")

        let unavailable = try RotorFSPeerDiscovery(system:
            RotorFSPeerDiscoverySystem(
                interfaceIndex: { _ in 0 },
                browse: { _, _, _, _, _ in [] },
                commandOutput: { _, _ in nil },
                activeRDMADevices: { nil },
                linkClass: { _ in .unknown })).scan()
        try check(
            unavailable.status == .bridgeUnavailable,
            "a missing bridge is distinct from an empty compatible result")
        let noLink = try RotorFSPeerDiscovery(system:
            RotorFSPeerDiscoverySystem(
                interfaceIndex: { _ in 27 },
                browse: { _, _, _, _, _ in
                    throw RotorFSPeerControlTestFailure(
                        description: "no-link discovery started DNS-SD")
                },
                commandOutput: { executable, _ in
                    executable == "/sbin/ifconfig"
                        ? "bridge0: flags=0<>\nstatus: inactive\n" : nil
                },
                activeRDMADevices: { nil },
                linkClass: { _ in .unknown })).scan()
        try check(
            noLink.status == .noLink,
            "an inactive bridge is distinct from an empty compatible result")

        let missingMap = try RotorFSPeerDiscovery(system:
            RotorFSPeerDiscoverySystem(
                interfaceIndex: { _ in 27 },
                browse: { _, _, _, _, _ in [endpoint(
                    id: discoveryID, name: "Studio",
                    address: "10.0.20.1", linkLayerAddresses: [])] },
                commandOutput: { executable, _ in
                    executable == "/sbin/ifconfig"
                        ? "bridge0: flags=8863<UP,RUNNING>\nstatus: active\n" : nil
                },
                activeRDMADevices: { [] },
                linkClass: { _ in .unknown })).scan()
        try check(
            missingMap.peers.only?.mappingState == .neighborUnavailable &&
                missingMap.peers.only?.isEnabled == false,
            "a successful empty neighbor query leaves the peer visible and disabled")
    }

    private static func testSuccessfulEmptyCommandOutput() throws {
        try check(
            RotorFSPeerReadOnlyCommand.output(
                "/usr/bin/true", [],
                timeout: .seconds(TLSLoopbackPair.boundSeconds)) == "",
            "a successful command with no output is not an execution failure")
    }

    private static func testControlClientAndHandler() throws {
        let transport = RotorFSPeerControlFixtureTransport { request in
            try check(
                request.message == .catalogRequest(
                    RotorFSPeerControlCatalogRequest(trustID: nil)),
                "control client sends the catalog operation")
            return RotorFSPeerControlEnvelope(
                requestID: request.requestID,
                message: .catalogResponse(catalog()))
        }
        var client: RotorFSPeerControlClient? = RotorFSPeerControlClient(
            transport: transport, timeoutSeconds: 7)
        try check(
            try client?.catalog() == catalog(),
            "control client correlates and decodes a split framed response")
        try check(
            transport.writeTimeouts == [7],
            "control client bounds its request's write as it bounds the reply's read")
        client = nil
        try check(transport.cancelled, "control client closes its TLS transport")

        let handler = RotorFSPeerControlServiceHandler(handlers: handlers())
        let mismatched = RotorFSPeerControlEnvelope(
            requestID: transactionID,
            message: .prepareRequest(RotorFSPeerControlPrepareRequest(
                transactionID: transactionID, proposedTrustID: trustID,
                requesterName: "MacBook", requesterFingerprint: fingerprint,
                responderName: "Studio", responderFingerprint: fingerprint,
                requesterBridgeMemberLinkLayerAddresses: [
                    "36:a0:02:0c:0d:40",
                ],
                physicalAddress: "10.0.20.1",
                physicalProofChallenge: String(repeating: "b", count: 64),
                createdAt: now, expiresAt: now.addingTimeInterval(60))))
        let rejected = handler.response(
            to: mismatched,
            context: authenticatedContext(
                fingerprint: String(repeating: "b", count: 64)))
        guard case .failure(.prepare, let failure) = rejected.message else {
            throw RotorFSPeerControlTestFailure(
                description: "prepare fingerprint mismatch did not fail closed")
        }
        try check(
            failure.code == "request_rejected" && !failure.retryable,
            "handler binds prepare identity to authenticated TLS")

        let wifiRejected = handler.response(
            to: RotorFSPeerControlEnvelope(
                requestID: transactionID, message: .describeRequest),
            context: authenticatedContext(interfaceName: "en0"))
        guard case .failure(.describe, _) = wifiRejected.message else {
            throw RotorFSPeerControlTestFailure(
                description: "unknown Wi-Fi peer was allowed before trust")
        }
        let bareWifiCatalog = handler.response(
            to: RotorFSPeerControlEnvelope(
                requestID: transactionID,
                message: .catalogRequest(
                    RotorFSPeerControlCatalogRequest(trustID: nil))),
            context: authenticatedContext(interfaceName: "en0"))
        guard case .failure(.catalog, _) = bareWifiCatalog.message else {
            throw RotorFSPeerControlTestFailure(
                description: "bare Wi-Fi catalog request was allowed")
        }
        let trustedHandler = RotorFSPeerControlServiceHandler(
            handlers: handlers(peer: trustedPeer(state: .active)))
        let trustedWifiCatalog = trustedHandler.response(
            to: RotorFSPeerControlEnvelope(
                requestID: transactionID,
                message: .catalogRequest(
                    RotorFSPeerControlCatalogRequest(trustID: trustID))),
            context: authenticatedContext(interfaceName: "en0"))
        guard case .catalogResponse = trustedWifiCatalog.message else {
            throw RotorFSPeerControlTestFailure(
                description: "exact active trust epoch could not browse over Wi-Fi")
        }
        // This Mac's Thunderbolt ports are for a Mac it is paired with. A
        // catalog asked for under an active pairing carries them, over
        // whatever link; one asked for with no pairing named, which the
        // cable allows before there is one, carries the folders alone.
        let portedHandler = RotorFSPeerControlServiceHandler(
            handlers: handlers(
                peer: trustedPeer(state: .active), ports: somePorts()))
        let pairedCatalog = portedHandler.response(
            to: RotorFSPeerControlEnvelope(
                requestID: transactionID,
                message: .catalogRequest(
                    RotorFSPeerControlCatalogRequest(trustID: trustID))),
            context: authenticatedContext(interfaceName: "en0"))
        guard case .catalogResponse(let paired) = pairedCatalog.message,
              paired.ports == somePorts(), paired.shares == catalog().shares else {
            throw RotorFSPeerControlTestFailure(
                description: "a paired Mac was not told this Mac's Thunderbolt ports")
        }
        let unpairedCatalog = portedHandler.response(
            to: RotorFSPeerControlEnvelope(
                requestID: transactionID,
                message: .catalogRequest(
                    RotorFSPeerControlCatalogRequest(trustID: nil))),
            context: authenticatedContext(interfaceName: "bridge0"))
        guard case .catalogResponse(let unpaired) = unpairedCatalog.message,
              unpaired.ports == nil, unpaired == catalog() else {
            throw RotorFSPeerControlTestFailure(
                description: "a Mac that named no pairing was told this Mac's Thunderbolt ports")
        }

        // The asking Mac's own ports, in a catalog request: taken under
        // the pairing it names, not without one, and not when the list
        // breaks its bounds, in which case the folders are still served.
        // The request with a list round-trips, and one without a list
        // encodes no key for it, which is the frame a Mac on an earlier
        // version sends.
        final class Told: @unchecked Sendable {
            private let lock = NSLock()
            private var lists: [[RotorFSPeerPort]] = []
            var value: [[RotorFSPeerPort]] { lock.withLock { lists } }
            func add(_ list: [RotorFSPeerPort]) { lock.withLock { lists.append(list) } }
        }
        let told = Told()
        var listening = handlers(peer: trustedPeer(state: .active))
        listening.peerPorts = { context, ports in
            if context.fingerprint == trustedPeer().fingerprint { told.add(ports) }
        }
        let listeningHandler = RotorFSPeerControlServiceHandler(handlers: listening)
        func asked(
            trust: UUID?, ports: [RotorFSPeerPort]?, interface: String
        ) -> RotorFSPeerControlMessage {
            listeningHandler.response(
                to: RotorFSPeerControlEnvelope(
                    requestID: transactionID,
                    message: .catalogRequest(RotorFSPeerControlCatalogRequest(
                        trustID: trust, ports: ports))),
                context: authenticatedContext(interfaceName: interface)).message
        }
        guard case .catalogResponse = asked(
                trust: trustID, ports: somePorts(), interface: "en0"),
              told.value == [somePorts()] else {
            throw RotorFSPeerControlTestFailure(
                description: "a paired Mac's own ports were not taken from its catalog request")
        }
        guard case .catalogResponse = asked(
                trust: nil, ports: somePorts(), interface: "bridge0"),
              case .catalogResponse = asked(
                trust: trustID, ports: somePorts() + somePorts(), interface: "en0"),
              case .catalogResponse = asked(
                trust: trustID, ports: nil, interface: "en0"),
              told.value.count == 1 else {
            throw RotorFSPeerControlTestFailure(
                description: "ports were taken with no pairing named, or out of their bounds, or the folders were not served")
        }
        let portedRequest = RotorFSPeerControlEnvelope(
            requestID: transactionID,
            message: .catalogRequest(RotorFSPeerControlCatalogRequest(
                trustID: trustID, ports: somePorts())))
        let portedFrame = try RotorFSPeerControlCodec.encode(portedRequest)
        var portedDecoder = RotorFSPeerControlFrameDecoder()
        guard try portedDecoder.append(portedFrame) == [portedRequest] else {
            throw RotorFSPeerControlTestFailure(
                description: "a catalog request with a port list did not round-trip")
        }
        let plainFrame = try RotorFSPeerControlCodec.encode(
            RotorFSPeerControlEnvelope(
                requestID: transactionID,
                message: .catalogRequest(
                    RotorFSPeerControlCatalogRequest(trustID: trustID))))
        guard String(decoding: plainFrame, as: UTF8.self)
                .contains("\"ports\"") == false else {
            throw RotorFSPeerControlTestFailure(
                description: "a catalog request with no list names one")
        }

        let pendingHandler = RotorFSPeerControlServiceHandler(
            handlers: handlers(
                peer: trustedPeer(state: .activePendingConfirmation)))
        let pendingContext = authenticatedContext(interfaceName: "en0")
        for message in [
            RotorFSPeerControlMessage.statusRequest(
                RotorFSPeerControlTransactionReference(
                    transactionID: transactionID, trustID: trustID)),
            .resolveRequest(RotorFSPeerControlTransactionReference(
                transactionID: transactionID, trustID: trustID)),
        ] {
            let response = pendingHandler.response(
                to: RotorFSPeerControlEnvelope(
                    requestID: transactionID, message: message),
                context: pendingContext)
            guard response.message.operation == message.operation,
                  response.message.direction == .response else {
                throw RotorFSPeerControlTestFailure(
                    description:
                        "an exact committed trust could not recover over a pinned non-bridge route")
            }
        }
        let pendingDeniedMessages: [RotorFSPeerControlMessage] = [
            .describeRequest,
            .catalogRequest(RotorFSPeerControlCatalogRequest(trustID: trustID)),
            .prepareRequest(RotorFSPeerControlPrepareRequest(
                transactionID: transactionID, proposedTrustID: trustID,
                requesterName: "MacBook", requesterFingerprint: fingerprint,
                responderName: "Studio", responderFingerprint: fingerprint,
                requesterBridgeMemberLinkLayerAddresses: [
                    "36:a0:02:0c:0d:40",
                ],
                physicalAddress: "10.0.20.1",
                physicalProofChallenge: String(repeating: "b", count: 64),
                createdAt: now, expiresAt: now.addingTimeInterval(60))),
            .commitRequest(RotorFSPeerControlCommitRequest(
                reference: RotorFSPeerControlTransactionReference(
                    transactionID: transactionID, trustID: trustID),
                physicalProofReceipt: RotorFSPeerPhysicalProofReceipt(
                    transactionID: transactionID, trustID: trustID,
                    peerCertificateFingerprint: fingerprint,
                    receiptID: requesterPreparationReceipt),
                requesterActivationCommitment:
                    requesterActivationCommitment)),
        ]
        for message in pendingDeniedMessages {
            let response = pendingHandler.response(
                to: RotorFSPeerControlEnvelope(
                    requestID: transactionID, message: message),
                context: pendingContext)
            guard case .failure(let operation, _) = response.message,
                  operation == message.operation else {
                throw RotorFSPeerControlTestFailure(
                    description:
                        "pending trust recovery authorized a non-recovery operation")
            }
        }
    }

    private static func testStandalonePairingAuthorization() throws {
        let context = RotorFSPeerAuthenticatedContext(
            fingerprint: fingerprint, interfaceName: "en7",
            localEndpoint: "[fe80::1%en7]:19819",
            remoteEndpoint: "[fe80::2%en7]:50000")
        let reference = RotorFSPeerControlTransactionReference(
            transactionID: transactionID, trustID: trustID)
        // The requester names its own scope. The responder must localize
        // that scope when resolving the binding, not copy it as en7.
        let prepare = RotorFSPeerControlPrepareRequest(
            transactionID: transactionID, proposedTrustID: trustID,
            requesterName: "MacBook", requesterFingerprint: fingerprint,
            responderName: "Studio", responderFingerprint: fingerprint,
            requesterBridgeMemberLinkLayerAddresses: ["36:a0:02:0c:0d:40"],
            physicalAddress: "fe80::1%en6",
            physicalProofChallenge: String(repeating: "b", count: 64),
            createdAt: now, expiresAt: now.addingTimeInterval(60))
        let messages: [RotorFSPeerControlMessage] = [
            .describeRequest,
            .catalogRequest(RotorFSPeerControlCatalogRequest(trustID: nil)),
            .prepareRequest(prepare), .statusRequest(reference),
            .commitRequest(RotorFSPeerControlCommitRequest(
                reference: reference,
                physicalProofReceipt: RotorFSPeerPhysicalProofReceipt(
                    transactionID: transactionID, trustID: trustID,
                    peerCertificateFingerprint: fingerprint,
                    receiptID: requesterPreparationReceipt),
                requesterActivationCommitment: requesterActivationCommitment)),
            .resolveRequest(reference),
        ]
        let closed = RotorFSPeerControlServiceHandler(
            handlers: handlers(peer: trustedPeer()))
        var admitted = handlers(peer: trustedPeer())
        admitted.standalonePairingAllowed = { $0 == context }
        let physical = RotorFSPeerControlServiceHandler(handlers: admitted)
        for message in messages {
            let request = RotorFSPeerControlEnvelope(
                requestID: transactionID, message: message)
            var decoder = RotorFSPeerControlFrameDecoder()
            let decoded = try decoder.append(RotorFSPeerControlCodec.encode(request))
            try check(decoded.only == request,
                      "the scoped IPv6 pairing request did not round-trip")
            guard case .failure = closed.response(to: request, context: context).message else {
                throw RotorFSPeerControlTestFailure(
                    description: "an en interface authorized pairing without physical evidence")
            }
            if case .failure = physical.response(to: request, context: context).message {
                throw RotorFSPeerControlTestFailure(
                    description: "verified standalone evidence did not admit \(message.operation)")
            }
            let otherPath = RotorFSPeerAuthenticatedContext(
                fingerprint: fingerprint, interfaceName: "en8",
                localEndpoint: context.localEndpoint,
                remoteEndpoint: context.remoteEndpoint)
            guard case .failure = physical.response(to: request, context: otherPath).message else {
                throw RotorFSPeerControlTestFailure(
                    description: "physical evidence authorized a different observed path")
            }
        }
        let untrusted = RotorFSPeerControlServiceHandler(handlers: {
            var value = handlers()
            value.standalonePairingAllowed = { $0 == context }
            return value
        }())
        guard case .failure(.commit, _) = untrusted.response(
            to: RotorFSPeerControlEnvelope(requestID: transactionID, message: messages[4]),
            context: context).message else {
            throw RotorFSPeerControlTestFailure(
                description: "physical evidence bypassed the exact prepared trust required for commit")
        }
        let changedIdentity = RotorFSPeerAuthenticatedContext(
            fingerprint: String(repeating: "b", count: 64),
            interfaceName: context.interfaceName,
            localEndpoint: context.localEndpoint,
            remoteEndpoint: context.remoteEndpoint)
        var physicalButWrongIdentity = handlers()
        physicalButWrongIdentity.standalonePairingAllowed = { _ in true }
        guard case .failure(.prepare, _) = RotorFSPeerControlServiceHandler(
            handlers: physicalButWrongIdentity).response(
                to: RotorFSPeerControlEnvelope(
                    requestID: transactionID, message: .prepareRequest(prepare)),
                context: changedIdentity).message else {
            throw RotorFSPeerControlTestFailure(
                description: "physical evidence bypassed the prepare TLS identity check")
        }
    }

    private static func somePorts() -> [RotorFSPeerPort] {
        [
            RotorFSPeerPort(
                receptacle: 1, face: "back", slot: "left",
                linkLayerAddress: "36:a0:02:0c:0d:40", isOff: false),
            RotorFSPeerPort(
                receptacle: 2, face: "back", slot: "leftmiddle",
                linkLayerAddress: "36:a0:02:0c:0d:44", isOff: true),
            RotorFSPeerPort(
                receptacle: 5, face: nil, slot: nil,
                linkLayerAddress: nil, isOff: false),
        ]
    }

    private static func handlers(
        peer: RotorFSTrustedPeer? = nil, ports: [RotorFSPeerPort]? = nil
    ) -> RotorFSPeerControlServiceHandlers {
        RotorFSPeerControlServiceHandlers(
            peerTrust: { trustID, fingerprint in
                guard let peer, peer.fingerprint == fingerprint,
                      trustID == nil || trustID == peer.id else { return nil }
                return peer
            },
            describe: { _ in description() },
            catalog: { _ in
                var served = catalog()
                served.ports = ports
                return served
            },
            prepare: { _, _, _ in RotorFSPeerControlPrepareResult(
                transaction: transaction(.prepared),
                peer: trustedPeer(), physicalProof: physicalProof()) },
            commit: { _, _, _ in transaction(.committed) },
            status: { _, _ in transaction(.prepared) },
            resolve: { _, _ in RotorFSPeerControlResolution(
                transaction: transaction(.resolved),
                peer: trustedPeer()) },
            revoke: { _, _ in transaction(.revoking) },
            revokeAck: { _, _ in transaction(.revoked) })
    }

    private static func description(
        hardwareModel: String? = nil,
        protocolVersion: UInt16 = RotorFSPeerControlConstants.version
    ) -> RotorFSPeerControlDescription {
        RotorFSPeerControlDescription(
            discoveryID: discoveryID, displayName: "Studio",
            hostName: "peer-a.local.", identityFingerprint: fingerprint,
            controlPort: 19_819,
            protocolVersion: protocolVersion,
            hardwareModel: hardwareModel)
    }

    private static func remoteShare() -> RotorFSRemoteShare {
        RotorFSRemoteShare(
            id: shareID, name: "Files", port: 19_820,
            access: .readOnly, desiredState: .running,
            available: true, unavailableReason: nil)
    }

    private static func catalog() -> RotorFSPeerControlCatalog {
        RotorFSPeerControlCatalog(
            revision: 7, observedAt: now, shares: [remoteShare()])
    }

    private static func trustedPeer(
        state: RotorFSTrustedPeerState = .prepared,
        routeHints: [RotorFSPeerRouteHint]? = nil,
        hardwareModel: String? = nil,
        catalog: RotorFSPeerCatalogSnapshot? = nil,
        pendingApproval: RotorFSTrustPendingApproval? = nil
    ) -> RotorFSTrustedPeer {
        RotorFSTrustedPeer(
            id: trustID, displayName: "Studio", fingerprint: fingerprint,
            state: state, createdAt: now,
            activatedAt: nil, revokedAt: nil,
            remoteRevocationAcknowledgedAt: nil,
            routeHints: routeHints ?? [RotorFSPeerRouteHint(
                host: "peer-a.local.", controlPort: 19_819,
                directAddress: "10.0.20.1", rdmaDevice: "rdma_en2",
                authenticatedAt: now)],
            hardwareModel: hardwareModel, catalog: catalog,
            pendingApproval: pendingApproval)
    }

    private static func transaction(
        _ phase: RotorFSPeerControlTransactionPhase
    ) -> RotorFSPeerControlTransactionState {
        RotorFSPeerControlTransactionState(
            transactionID: transactionID, trustID: trustID,
            phase: phase,
            requesterPreparationReceipt: requesterPreparationReceipt,
            responderPreparationReceipt: responderPreparationReceipt,
            requesterActivationCommitment: requesterActivationCommitment,
            responderActivationCommitment: responderActivationCommitment,
            updatedAt: now, expiresAt: now.addingTimeInterval(60),
            detail: nil)
    }

    private static func authenticatedContext(
        fingerprint: String = fingerprint,
        interfaceName: String = "bridge0"
    ) -> RotorFSPeerAuthenticatedContext {
        RotorFSPeerAuthenticatedContext(
            fingerprint: fingerprint, interfaceName: interfaceName,
            localEndpoint: "10.0.20.1:19819",
            remoteEndpoint: "10.0.20.2:50000")
    }

    private static func physicalProof() -> RotorFSPeerPhysicalProofDescriptor {
        RotorFSPeerPhysicalProofDescriptor(
            transactionID: transactionID, port: 49_152,
            challenge: String(repeating: "ab", count: 32))
    }

    private static func endpoint(
        id: UUID, name: String, address: String,
        fingerprint: String = fingerprint,
        interfaceIndex: UInt32 = 27,
        linkLayerAddresses: [String] = ["36:a0:02:0c:0d:40"],
        hardwareModel: String? = nil,
        linkClass: RotorFSLinkClass = .unknown
    ) -> RotorFSPeerServiceEndpoint {
        RotorFSPeerServiceEndpoint(
            discoveryID: id, displayName: name,
            serviceName: RotorFSPeerControlConstants.physicalServiceName(
                discoveryID: id),
            hostName: "\(name.lowercased()).local.", address: address,
            identityFingerprint: fingerprint, port: 19_819,
            protocolVersion: RotorFSPeerControlConstants.version,
            interfaceIndex: interfaceIndex,
            linkLayerAddresses: linkLayerAddresses,
            hardwareModel: hardwareModel, linkClass: linkClass)
    }

    private static func bound(
        _ endpoint: RotorFSPeerServiceEndpoint, to interface: String
    ) -> RotorFSPeerServiceEndpoint {
        var bound = endpoint
        bound.requiredInterface = interface
        return bound
    }

    private static func rdmaOutput(active devices: [String]) -> String {
        devices.map {
            """
            hca_id: \($0)
                transport: Thunderbolt (100)
                port: 1
                    state: PORT_ACTIVE (4)
            """
        }.joined(separator: "\n")
    }

    private static func dnsTXT(_ fields: [String]) -> Data {
        var data = Data()
        for field in fields {
            let bytes = Array(field.utf8)
            precondition(bytes.count <= 255)
            data.append(UInt8(bytes.count))
            data.append(contentsOf: bytes)
        }
        return data
    }

    private static func check(
        _ condition: @autoclosure () throws -> Bool,
        _ description: String
    ) throws {
        guard try condition() else {
            throw RotorFSPeerControlTestFailure(description: description)
        }
    }
}
