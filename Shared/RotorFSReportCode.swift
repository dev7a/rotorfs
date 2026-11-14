import Foundation

/// Public report vocabulary is deliberately independent of wire error taxonomy.
/// Only authored templates may enter a pasteable report; matching a sentence
/// never makes its interpolated values or its trailing diagnostic text safe.
struct RotorFSReportCode: Equatable, Sendable {
    let code: String
    let message: String
    let recovery: String

    private static let orderedCatalog = catalog.sorted { $0.message.count > $1.message.count }

    static func matching(_ sentence: String) -> Self? {
        if let exact = catalog.first(where: { $0.message == sentence }) { return exact }
        return orderedCatalog.first {
            sentence.range(of: $0.pattern(capturingMac: false), options: .regularExpression) != nil
        }
    }

    /// Match the straight and typographic apostrophes the UI already uses
    /// without changing a displayed sentence or a Mac name.
    private func pattern(capturingMac: Bool) -> String {
        func literal(_ value: String) -> String {
            value.components(separatedBy: CharacterSet(charactersIn: "'’"))
                .map(NSRegularExpression.escapedPattern(for:))
                .joined(separator: "['’]")
        }
        let body = message.components(separatedBy: "<").enumerated().map { index, part in
            guard index > 0, let end = part.firstIndex(of: ">") else { return literal(part) }
            let capture = capturingMac && part[..<end] == "Mac" ? "(.*?)" : ".*?"
            return capture + literal(String(part[part.index(after: end)...]))
        }.joined()
        return "^" + body + (capturingMac ? "\\z" : "(?:$| )")
    }

    /// Only the catalog's explicitly named Mac substitution is metadata.
    /// Other substitutions remain private, and fields() sanitizes this name
    /// before it enters a report.
    func mac(in sentence: String) -> String? {
        guard message.contains("<Mac>"),
              let expression = try? NSRegularExpression(pattern: pattern(capturingMac: true)),
              let match = expression.firstMatch(in: sentence,
                  range: NSRange(sentence.startIndex..., in: sentence)),
              let range = Range(match.range(at: 1), in: sentence) else { return nil }
        return String(sentence[range])
    }

    /// The sentence as a person reads it: itself, or the authored one that
    /// stands in for a sentence the background service wrote for a log.
    /// Never the code. A surface that reports a problem draws the code
    /// beside the sentence, as something to press, and a report is
    /// assembled from the catalog, not from this.
    static func display(_ sentence: String) -> String {
        matching(sentence).flatMap { shownAs[$0.code] } ?? sentence
    }

    /// The route is a vocabulary, never an address or an interface name.
    enum Route: String, Sendable {
        case thunderbolt = "Thunderbolt", ethernet = "Ethernet"
        case wifi = "Wi-Fi", network = "Network", notConnected = "Not connected"
        init(_ value: String?) { self = Self(rawValue: value ?? "") ?? .notConnected }
        init(transport: String?, routeClass: String?) {
            switch routeClass {
            case "thunderbolt": self = .thunderbolt
            case "ethernet": self = .ethernet
            case "wifi": self = .wifi
            case "unknown": self = .network
            default:
                switch transport {
                case "rdma": self = .thunderbolt
                case "authenticated_tcp": self = .network
                default: self = .notConnected
                }
            }
        }

    }

    /// A runtime detail may already contain the recovery, especially after
    /// an asynchronous multi-link failure. Select its authored suffix, never
    /// copy the raw detail or silently substitute Connect for Reconnect.
    func recoveryIn(_ sentence: String) -> String? {
        (Self.recoveryVariants + Self.catalog.map(\.recovery))
            .filter { !$0.isEmpty }.sorted { $0.count > $1.count }
            .first { sentence.hasSuffix($0) }
    }

    func fields(
        build: String, mac: String, route: Route, time: Date = Date(),
        recovery proposedRecovery: String? = nil
    ) -> RotorFSPublicReport {
        // Mac names are allowed report metadata, but a path, address or
        // fingerprint must not sneak through by masquerading as a name.
        let plainMac = mac.components(separatedBy: CharacterSet.controlCharacters.union(.newlines)).joined(separator: " ")
        let unsafeMac = plainMac.contains("/") || plainMac.contains("\\") || plainMac.contains(":") ||
            plainMac.range(of: #"(?:\d{1,3}\.){3}\d{1,3}|[0-9a-fA-F]{32,}"#,
                           options: .regularExpression) != nil
        let safeMac = unsafeMac ? "Mac" : plainMac
        let safeBuild = build.range(of: #"\A[A-Za-z0-9._-]{1,128}\z"#,
                                    options: .regularExpression) == nil ? "Unavailable" : build
        let approved = Self.catalog.map(\.recovery) + Self.recoveryVariants
        let safeRecovery = proposedRecovery.flatMap { proposed in
            approved.first { template in
                template == proposed || template.replacingOccurrences(of: "<Mac>", with: mac) == proposed
            }
        } ?? recovery
        return RotorFSPublicReport(code: code,
            message: message.replacingOccurrences(of: "<Mac>", with: safeMac),
            recovery: safeRecovery.replacingOccurrences(of: "<Mac>", with: safeMac),
            build: safeBuild, mac: safeMac, route: route.rawValue, time: time.ISO8601Format())
    }

    func report(
        build: String, mac: String, route: Route, time: Date = Date(),
        recovery: String? = nil
    ) -> String {
        fields(build: build, mac: mac, route: route, time: time, recovery: recovery).line
    }

}

/// The same allowlist is used by UI Copy.
struct RotorFSPublicReport: Codable, Equatable, Sendable {
    let code: String
    let message: String
    let recovery: String
    let build: String
    let mac: String
    let route: String
    let time: String

    var line: String {
        [code, message, recovery, "Build: \(build)", "Mac: \(mac)",
         "Route: \(route)", "Time: \(time)"]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

extension RotorFSReportCode {
    /// The folder row's sentence: mount and trust evidence select it, while
    /// the catalog supplies its stable public code.
    static func interruptionSentence(
        _ interruption: RotorFSConnectionInterruption,
        trustRemoved: Bool, mac: String
    ) -> String {
        // Who ended it, where that is known: a connection the other Mac
        // closed is not one that dropped, and calling it unexpected put a
        // fault on this Mac's screen for something a person there chose
        // to do. A pairing that is gone keeps the unexpected form, whose
        // advice is to pair again.
        let lead = interruption.cause == .serverEnded && !trustRemoved
            ? "\(mac) ended the connection." : "Disconnected unexpectedly."
        if interruption.mountOutcome == .exactPresent && interruption.resumable {
            return interruption.reconnectsAutomatically
                ? "\(lead) RotorFS keeps trying to reconnect it."
                : "\(lead) Reconnect to use it again."
        }
        // A restart is not an unexpected disconnect: it is RotorFS's own,
        // and the volume it left is the user's to eject. A trust that is
        // gone keeps its own sentence, which names the way back.
        if interruption.cause == .agentRestarted, !trustRemoved {
            switch interruption.mountOutcome {
            case .exactPresent:
                return "RotorFS restarted. Eject it in Finder, then connect again."
            case .exactAbsent:
                return "RotorFS restarted while this folder was open."
            case .unproved:
                break
            }
        }
        let advice: String
        switch interruption.mountOutcome {
        case .exactAbsent:
            advice = trustRemoved ? "Pairing with \(mac) again makes its folders available." : "Connect to open it again."
        case .exactPresent:
            advice = trustRemoved ? "Eject it in Finder; pairing with \(mac) again makes its folders available." : "Eject it in Finder, then connect again."
        case .unproved:
            advice = trustRemoved ? "If it is still in Finder, eject it; pairing with \(mac) again makes its folders available." : "If it is still in Finder, eject it, then connect again."
        }
        return "\(lead) \(advice)"
    }

    static func readableMessage(_ message: String) -> String {
        let prefix = "Invalid RotorFS configuration: "
        guard message.hasPrefix(prefix) else { return message }
        let detail = message.dropFirst(prefix.count)
        guard let first = detail.first else { return message }
        let sentence = first.uppercased() + detail.dropFirst()
        return sentence.last.map { ".!?…".contains($0) } == true ? sentence : sentence + "."
    }
}
