import AppKit
import SwiftUI

/// What a cable between the two columns is doing, drawn from the Map's
/// cards: nothing on it, a Mac found but not trusted, a trusted Mac with
/// some number of folders open, or bytes moving right now. One card draws
/// the single link, `current(cards:hasLiveConnection:hasTrustRecord:)`
/// over all of them; more than one draws a segment per card,
/// `segment(card:hasLiveConnection:)` over that card alone.
enum RotorFSMapLinkState: Equatable, Sendable {
    /// No Mac on the cable and nothing live: dashed, grey. `everTrusted`
    /// is true once this Mac has recorded a trust — one the Agent still
    /// keeps, removed ones included, or a card that speaks for one — and
    /// the second line drops the "yet" that only makes sense before the
    /// first one.
    case noCable(everTrusted: Bool)
    /// A Mac is on the cable but not trusted: dashed, tinted. No speed is
    /// claimed, since nothing has been measured over it.
    case discovered
    /// A trusted Mac is online; `openFolders` of its folders are open, and
    /// `toEject` more are still in Finder waiting for an eject.
    case trusted(openFolders: Int, toEject: Int)
    /// Something is moving bytes: the live rate and the sparkline show.
    case live
    /// A segment whose own Mac is not on the cable and has nothing live.
    /// The single link says `No Mac on the cable`, which a segment cannot:
    /// it belongs to a Mac drawn right beside it, and that card says
    /// `Not connected`, so the segment says the same.
    case offline

    /// The link for these cards. Live wins whatever the cards say, since
    /// a session over the network moves bytes without a cable.
    /// `hasTrustRecord` is `snapshot.hasEverTrustedAMac`, which outlives
    /// the cards: removing the last trust leaves no card at all, and the
    /// link would otherwise go back to waiting for its first Mac.
    static func current(
        cards: [RotorFSMacCardPresentation], hasLiveConnection: Bool,
        hasTrustRecord: Bool
    ) -> Self {
        if hasLiveConnection { return .live }
        let online = cards.filter(\.isOnline)
        if online.contains(where: \.isTrusted) {
            return .trusted(
                openFolders: online.reduce(0) {
                    $0 + ($1.route?.openFolders ?? 0)
                },
                toEject: online.reduce(0) { $0 + $1.foldersToEject })
        }
        // A Mac found on the cable is on it whether nothing is trusted yet
        // or a trust is still being prepared or confirmed.
        if online.contains(where: { $0.kind == .discovered || $0.kind == .pending }) {
            return .discovered
        }
        return .noCable(
            everTrusted: hasTrustRecord || everTrusted(cards: cards))
    }

    /// Whether the cards themselves speak for a trust: a trusted or
    /// pending card, or a discovered card that still carries the rows of a
    /// revoked trust's saved connections. The trust records answer first;
    /// this clause still counts a card whose record status does not list
    /// at all. A Map that has never had one is still waiting for its first
    /// Mac, which is what "yet" says; after one, an empty cable is a plain
    /// fact.
    static func everTrusted(cards: [RotorFSMacCardPresentation]) -> Bool {
        cards.contains { $0.kind != .discovered || !$0.folders.isEmpty }
    }

    /// The segment for one card. Live wins as it does for the whole link:
    /// a session over the network moves bytes without a cable. A Mac found
    /// on the cable is on it whether nothing is trusted yet or a trust is
    /// still being prepared or confirmed; a Mac that is not on it, and has
    /// nothing live, is `Not connected`. `hasLiveConnection` is that Mac's
    /// own — `snapshot.hasLiveConnection(with:)`, which answers for a Mac
    /// its own card calls online and for no other — so an idle Mac beside
    /// a busy one draws no rates, and a Mac whose card reads
    /// `Not connected` draws none either.
    static func segment(
        card: RotorFSMacCardPresentation, hasLiveConnection: Bool
    ) -> Self {
        if hasLiveConnection { return .live }
        guard card.isOnline else { return .offline }
        if card.isTrusted {
            return .trusted(
                openFolders: card.route?.openFolders ?? 0,
                toEject: card.foldersToEject)
        }
        return .discovered
    }

    var isSolid: Bool {
        switch self {
        case .trusted, .live: return true
        case .noCable, .discovered, .offline: return false
        }
    }

    /// The second line under the label, for every state but live.
    var subtitle: String? {
        switch self {
        case .noCable(let everTrusted):
            return everTrusted
                ? "No Mac on the cable" : "No Mac on the cable yet"
        case .discovered: return "Cable connected"
        case .trusted(let openFolders, let toEject):
            // The route writes this sentence: one writer for every
            // surface that counts a Mac's folders.
            return RotorFSMacRoute.openFoldersLine(
                openFolders, toEject: toEject)
        case .live: return nil
        case .offline: return "Not connected"
        }
    }
}

/// The link between This Mac and a Mac card: one cable with the node in
/// the middle, dashed until the two Macs trust each other, solid in the
/// app's own colours after, and carrying the live rates while bytes move.
///
/// One view draws both shapes the Map has. With one card it is the single
/// link, the centre of the window: the two rates are its largest figures,
/// and the last minute is drawn under them. With more than one card
/// `RotorFSMapLinkColumn` draws one of these per card, naming the Mac it
/// belongs to: then the rates and the label are that Mac's own, the
/// figures are a size smaller, the minute is Monitoring's to draw, and the
/// cable begins at its elbow.
struct RotorFSLinkView: View {
    static let width: CGFloat = 240
    /// The space over the node, which puts the cable level with the
    /// middle of the picture in a card's header.
    static let topPadding: CGFloat = 16
    /// Where a cable sits inside a segment: the padding over the node plus
    /// half the node's resting ring — a breathing ring widens over the
    /// cable and is laid out at neither width. A card's header puts the
    /// middle of its picture at the same 40 pt, and the spine that joins
    /// the segments is drawn against this, so the drop leaves one cable and
    /// the elbows land on the others.
    nonisolated static let cableCenter: CGFloat = 40
    /// The single link's history: wider and twice as tall as a row's.
    static let historySize = CGSize(width: 208, height: 66)

    let link: RotorFSMapLinkState
    let performance: RotorFSPerformanceModel
    /// The Mac this segment belongs to: its own rate, never the link's.
    /// Nil is the single link, which draws the aggregate because there is
    /// only one Mac to attribute it to.
    var trustID: UUID?
    /// The Mac this segment is aligned to, so VoiceOver reads it as that
    /// Mac's cable rather than as "the link".
    var macName: String?
    /// The route this Mac is reached by while it is online (the card's own
    /// `route`). The single link takes the one card's route too — a
    /// folder open over the network is not on a cable while it sits idle
    /// — but where its samples carry more than one transport it names
    /// those instead, which can read `Thunderbolt + Network`: true of the
    /// link, and a lie under one Mac's cable, which is why a segment
    /// never falls back to it. A card with no route yet leaves this nil
    /// and the label falls back to the cable's own name.
    var route: RotorFSMacRoute?
    /// The card's `thunderboltLinks`, which the label counts while it
    /// names the cable.
    var thunderboltLinks = 1
    /// A further segment's cable begins at the elbow that reaches it, not
    /// at the column's edge, so no cable starts in the background. It is
    /// hidden rather than laid out short: the cable keeps the segment's
    /// whole width, so every node sits on the same vertical line down the
    /// column and under the middle of its own label, as the multi-Mac
    /// layout places it.
    var cableInset: CGFloat = 0
    /// Which way this Mac's traffic with the Mac under this cable runs,
    /// where it can only run one way (`RotorFSLinkFlow.basis`). Nil where
    /// it cannot be told, and then the cable carries no highlight: a
    /// streak travelling the wrong way would be worse than none.
    var flowBasis: RotorFSLinkFlow.Basis?
    var identifier = "link-view"
    var ratesIdentifier = "link-rates"
    /// The highlight as drawn. It starts and stops with the bytes at
    /// once, and changes its pace or its direction only once the new one
    /// has held for a few seconds, so a rate hovering at a step does not
    /// restart it every second.
    @State private var shownFlow: RotorFSLinkFlow?
    static let flowSettleSeconds = 3.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.rotorFSWindowIsOnScreen) private var isOnScreen

    var body: some View {
        VStack(spacing: 8) {
            cable
            Text(title)
                .font(.callout.weight(.semibold))
                .foregroundStyle(link.isSolid ? .primary : .secondary)
                .accessibilityLabel(spokenTitle)
            // Folders of this Mac's that run over a lesser link than the
            // one the cable is named for: "1 over Wi-Fi". The Map is the
            // one place that names a Mac's links.
            if let lesser = route?.lesserLinkLine {
                Text(lesser)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.top, -4)
                    .accessibilityIdentifier("link-lesser")
            }
            if isSingleLink {
                // The single link's rates and history keep their place
                // while nothing is open, drawn clear. The Map sits in the
                // middle of the window, and a column that grew when the
                // first folder opened moved both cards with it.
                ZStack(alignment: .top) {
                    VStack(spacing: 8) {
                        rates
                            .padding(.top, 6)
                        RotorFSSparkline(
                            model: performance, size: Self.historySize)
                            .padding(.top, 6)
                        Text("Last 60 seconds")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.top, -2)
                    }
                    .opacity(link == .live ? 1 : 0)
                    .accessibilityHidden(link != .live)
                    if link != .live { subtitle }
                }
            } else if link == .live {
                rates
            } else {
                subtitle
            }
        }
        .frame(width: Self.width)
        .padding(.top, Self.topPadding)
        .task(id: flow) {
            let next = flow
            guard next != nil, shownFlow != nil else {
                shownFlow = next
                return
            }
            try? await Task.sleep(for: .seconds(Self.flowSettleSeconds))
            if !Task.isCancelled { shownFlow = next }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityIdentifier(identifier)
    }

    /// Whether this is the Map's one link rather than one Mac's segment.
    private var isSingleLink: Bool { trustID == nil }

    /// What a link that carries nothing says under its name.
    @ViewBuilder private var subtitle: some View {
        if let subtitle = link.subtitle {
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 200)
                .padding(.top, -4)
        }
    }

    /// The transport the cable under this label is reached by: the card's
    /// own route, while its folders are busy and while they sit idle
    /// alike, since a folder open over authenticated TCP is not on a
    /// cable between rates. The single link keeps the transport the
    /// performance model has sampled where those samples carry more than
    /// one, which one card's route cannot say, and where the card names
    /// no route at all; the cable's name otherwise.
    ///
    /// A segment never falls back to the model's title. That title is the
    /// whole link's — with one Mac on the cable and another over the
    /// network it reads `Thunderbolt + Network` — and a segment stands
    /// under one Mac's cable, where naming both is simply wrong. A segment
    /// whose card carries no route yet says `Thunderbolt`, as the states
    /// about the cable itself — no Mac on it, one found on it, one that
    /// has left it — do.
    private var transportTitle: String {
        switch link {
        case .live:
            guard trustID == nil else { return route?.title ?? "Thunderbolt" }
            // The samples' own title speaks for the link when it carries
            // more than one transport, which one card's route cannot say.
            if performance.transports.count > 1 {
                return performance.transportShortTitle
            }
            guard let title = route?.title else {
                return performance.transports.isEmpty
                    ? "Thunderbolt" : performance.transportShortTitle
            }
            return title
        case .trusted:
            return route?.title ?? "Thunderbolt"
        case .noCable, .discovered, .offline:
            return "Thunderbolt"
        }
    }

    /// The label under the cable: the transport, and how many Thunderbolt
    /// links reach the Mac when that transport is the cable and there is
    /// more than one. One line drawn and the count in words, rather than a
    /// line per cable, which reads as two routes.
    private var title: String {
        Self.title(transport: transportTitle, thunderboltLinks: thunderboltLinks)
    }

    static func title(transport: String, thunderboltLinks: Int) -> String {
        guard transport == "Thunderbolt", thunderboltLinks > 1 else {
            return transport
        }
        return "Thunderbolt · \(thunderboltLinks) links"
    }

    /// The label as VoiceOver says it: "Thunderbolt, 2 links", without
    /// the middle dot the drawn label carries.
    private var spokenTitle: String {
        Self.spokenTitle(transport: transportTitle, thunderboltLinks: thunderboltLinks)
    }

    static func spokenTitle(transport: String, thunderboltLinks: Int) -> String {
        guard transport == "Thunderbolt", thunderboltLinks > 1 else {
            return transport
        }
        return "Thunderbolt, \(thunderboltLinks) links"
    }

    /// The cable and its node. A trusted link is one solid line from card
    /// to card, under the node; a link with no trust on it is a dashed
    /// line either side of an outline, which is hollow and so keeps the
    /// dashes out of its middle. The solid line arrives by drawing itself
    /// out from the node, which is what the moment two Macs pair looks
    /// like on the Map.
    private var cable: some View {
        ZStack {
            if link.isSolid {
                RotorFSMapCable(flow: shownFlow)
                    .transition(reduceMotion ? .identity : .rotorFSCableDraw)
            } else {
                HStack(spacing: 0) {
                    RotorFSMapDashedLine()
                    Color.clear.frame(width: RotorFSMapLinkNode.discDiameter)
                    RotorFSMapDashedLine()
                }
            }
            RotorFSMapLinkNode(
                isSolid: link.isSolid, linkClass: glyphLink,
                motion: nodeMotion)
        }
        .animation(
            reduceMotion ? nil : .smooth(duration: 0.6), value: link.isSolid)
        .frame(height: RotorFSMapLinkNode.ringDiameter)
        .mask(alignment: .leading) {
            HStack(spacing: 0) {
                Color.clear.frame(width: cableInset)
                Rectangle()
            }
            // The mask hides the cable up to the elbow and nothing else,
            // so it is drawn as tall as the widest the ring ever is: a
            // ring breathing past the band would otherwise be cut off
            // level with the cable.
            .frame(height: RotorFSMapLinkNode.pulseRingDiameter)
        }
        .accessibilityHidden(true)
    }

    /// The link the node's glyph stands for: the label right under it,
    /// read back as the link it names. The word is already the one
    /// decision about which link this cable is — the card's own route
    /// wherever a Mac is named, the cable's name everywhere else — so the
    /// picture is taken from the word rather than chosen a second time,
    /// and the two cannot come apart. A label that names no single link
    /// resolves to nothing and keeps the bolt: the samples' own
    /// `Thunderbolt + Network`, and a transport standing in for the cable.
    private var glyphLink: RotorFSLinkClass? {
        RotorFSLinkClass.allCases.first { $0.routeTitle == title }
    }

    /// What the node's ring does under this cable. It breathes while this
    /// Mac is moving bytes and the window is on screen to show it; a user
    /// who has asked for less motion gets the breath's wide end held still
    /// instead, so the same state still shows without anything moving,
    /// and so does a window nobody can see.
    private var nodeMotion: RotorFSLinkNodeMotion {
        guard isMovingBytes else { return .rest }
        return reduceMotion || !isOnScreen ? .held : .pulsing
    }

    /// The highlight on the cable: which way most of the bytes are going,
    /// and how fast it travels. It runs on the terms the breath does, and
    /// where the breath is held there is no highlight at all — a streak
    /// standing still on the line would say nothing.
    private var flow: RotorFSLinkFlow? {
        guard nodeMotion == .pulsing else { return nil }
        return RotorFSLinkFlow(
            basis: flowBasis, read: rate.read, write: rate.write)
    }

    /// Whether the Mac under this cable is moving bytes right now. The
    /// performance model already answers that question — a sample that
    /// moved bytes is `.active` and one that did not is `.idle` — and a
    /// segment asks it of its own Mac: the rate it prints, from that
    /// Mac's own entry in `ratesByTrust`, so a Mac sitting idle beside a
    /// busy one does not breathe with it. The single link has no Mac to
    /// attribute anything to and takes the model's own state, which is
    /// the aggregate it already draws. Nothing but a live cable pulses.
    var isMovingBytes: Bool {
        guard link == .live else { return false }
        guard trustID != nil else { return performance.state == .active }
        return rate.read > 0 || rate.write > 0
    }

    /// The two numbers under the label: this Mac's own rate where a
    /// segment names one, the link aggregate where it does not. A Mac
    /// whose counter has no delta yet is at zero, exactly as the single
    /// link reads in that moment.
    private var rate: (read: Double, write: Double) {
        guard let trustID else {
            return (
                performance.readBytesPerSecond,
                performance.writeBytesPerSecond)
        }
        let value = performance.ratesByTrust[trustID] ?? .zero
        return (value.readBytesPerSecond, value.writeBytesPerSecond)
    }

    private var rates: some View {
        HStack(alignment: .top, spacing: isSingleLink ? 22 : 14) {
            RotorFSRateFigure(
                series: .read, rate: rate.read,
                size: isSingleLink ? .single : .segment)
            RotorFSRateFigure(
                series: .write, rate: rate.write,
                size: isSingleLink ? .single : .segment)
        }
        .accessibilityIdentifier(ratesIdentifier)
    }

    private var accessibilitySummary: String {
        let head = [macName, spokenTitle, route?.lesserLinkLine]
            .compactMap { $0 }.joined(separator: ", ")
        switch link {
        case .live:
            return "\(head), reading \(RotorFSPerformanceUnits.compactRate(rate.read)), writing \(RotorFSPerformanceUnits.compactRate(rate.write))"
        default:
            return [head, link.subtitle].compactMap { $0 }
                .joined(separator: ", ")
        }
    }
}

// MARK: - Rates

/// One of the two things a link carries. The arrow, its colour, the word
/// and what VoiceOver says of a rate are one decision wherever RotorFS
/// prints one.
enum RotorFSRateSeries: Sendable {
    case read
    case write

    var systemImage: String { self == .read ? "arrow.down" : "arrow.up" }
    func tint(_ colors: RotorFSLinkColors) -> Color {
        self == .read ? colors.read : colors.write
    }
    var title: String { self == .read ? "Read" : "Write" }
    var spokenPrefix: String { self == .read ? "Reading" : "Writing" }
}

/// "↓ 5.63 GB/s": the arrow in the series colour, the number in tabular
/// digits, in the compact form the menu's Mac line uses too. Drawn down
/// Monitoring's By Mac rows.
struct RotorFSRatePair: View {
    let series: RotorFSRateSeries
    let rate: Double
    @Environment(\.rotorFSLinkColors) private var colors

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: series.systemImage)
                .font(.caption.weight(.bold))
                .foregroundStyle(series.tint(colors))
                .accessibilityHidden(true)
            Text(RotorFSPerformanceUnits.compactRate(rate))
                .font(.callout.monospacedDigit())
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(series.spokenPrefix) \(RotorFSPerformanceUnits.compactRate(rate))")
    }
}

/// A rate as the Map's figure: the number in the rounded face, its unit
/// small beside it. The single link's are the largest type in the window,
/// with the arrow and the word under each; a segment's are a size down,
/// with the arrow in front, so three Macs' rates fit one column.
///
/// The digits roll to a new value where the system lets them. A user who
/// has asked for less motion gets the new number in place of the old.
struct RotorFSRateFigure: View {
    enum Size: Sendable {
        case single
        case segment
    }

    let series: RotorFSRateSeries
    let rate: Double
    var size = Size.single
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.rotorFSLinkColors) private var colors

    var body: some View {
        let parts = RotorFSPerformanceUnits.compactRateParts(rate)
        Group {
            switch size {
            case .single:
                VStack(spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        number(parts.value, style: .largeTitle)
                        unit(parts.unit)
                    }
                    HStack(spacing: 4) {
                        arrow
                        Text(series.title)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            case .segment:
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    arrow
                    number(parts.value, style: .title2)
                    unit(parts.unit)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(series.spokenPrefix) \(RotorFSPerformanceUnits.compactRate(rate))")
    }

    private var arrow: some View {
        Image(systemName: series.systemImage)
            .font(.caption.weight(.bold))
            .foregroundStyle(series.tint(colors))
    }

    private func number(_ value: String, style: Font.TextStyle) -> some View {
        Text(value)
            .font(.system(style, design: .rounded, weight: .semibold))
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
            .contentTransition(
                reduceMotion ? .identity : .numericText(value: rate))
            .animation(
                reduceMotion ? nil : .snappy(duration: 0.3), value: value)
    }

    private func unit(_ unit: String) -> some View {
        Text(unit)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
    }
}

// MARK: - The cable

/// Which way most of a link's bytes are going, and how quickly the
/// highlight on its cable travels. Outward is away from This Mac, towards
/// the card on the right: another Mac reading a folder this one shares,
/// or this Mac writing to a folder it has open.
///
/// The pace has three steps and not a curve, so the highlight changes its
/// speed a few times in a transfer rather than once a second, and every
/// step is slow: the highlight says that bytes are moving, and the figures
/// under it say how many.
struct RotorFSLinkFlow: Hashable, Sendable {
    enum Direction: Hashable, Sendable {
        case outward
        case inward
    }

    enum Pace: Hashable, Sendable {
        case slow
        case steady
        case quick

        /// How long the highlight takes to travel its own length.
        var seconds: Double {
            switch self {
            case .slow: return 2.8
            case .steady: return 2.0
            case .quick: return 1.4
            }
        }
    }

    /// What this Mac is to the other, where it is only one thing. A read
    /// and a write say what was done to a folder, not which way its bytes
    /// went: a Mac serving its own folders sends what the other reads,
    /// and a Mac with the other's folders open receives what it reads.
    /// The rates the app is given are sums over both, so the direction
    /// is known only while one of the two is all there is.
    enum Basis: Hashable, Sendable {
        /// The other Mac has folders of this Mac's open, and this Mac has
        /// none of its.
        case serving
        /// This Mac has folders of the other Mac's open, and it has none
        /// of this Mac's.
        case opening
    }

    let direction: Direction
    let pace: Pace

    /// Nil while nothing moves, and where the direction cannot be told.
    /// As much read as written is drawn the way the reads go: it has to
    /// be one of them.
    init?(basis: Basis?, read: Double, write: Double) {
        let bytesPerSecond = read + write
        guard let basis, bytesPerSecond > 0 else { return nil }
        switch basis {
        case .serving: direction = read >= write ? .outward : .inward
        case .opening: direction = read >= write ? .inward : .outward
        }
        switch bytesPerSecond {
        case ..<(100 * RotorFSPerformanceUnits.bytesPerMegabyte):
            pace = .slow
        case ..<(2 * RotorFSPerformanceUnits.bytesPerGigabyte):
            pace = .steady
        default:
            pace = .quick
        }
    }
}

extension RotorFSLinkFlow {
    /// What this Mac is to the Mac on `card`, from what is open between
    /// them now: the folders of this Mac's that Mac has open, and the
    /// folders of that Mac's open here. Nil with neither, and nil with
    /// both, since the rates do not say how much went each way.
    static func basis(
        for card: RotorFSMacCardPresentation?,
        shares: [RotorFSSharePresentation]
    ) -> Basis? {
        guard let card, let trustID = card.trustID else { return nil }
        let serves = shares.contains { share in
            share.runtimeSessions.contains { $0.trustID == trustID }
        }
        let opens = card.folders.contains(where: \.occupiesSessionOrVolume)
        switch (serves, opens) {
        case (true, false): return .serving
        case (false, true): return .opening
        default: return nil
        }
    }
}

/// A trusted link's cable: one line from card to card in the app icon's
/// colours, cyan at This Mac and violet at the other, whatever the user's
/// accent. A link made of two Thunderbolt cables is still one line; its
/// label counts them. While bytes move a highlight travels along it, the
/// way most of them are going.
private struct RotorFSMapCable: View {
    static let thickness: CGFloat = 4

    /// Nil draws the line and nothing on it.
    let flow: RotorFSLinkFlow?
    @Environment(\.rotorFSLinkColors) private var colors

    /// Square at both ends: the cable runs from one card's edge to the
    /// other's, and a further segment's is cut where its elbow meets it.
    var body: some View {
        Rectangle()
            .fill(LinearGradient(
                colors: colors.cable,
                startPoint: .leading, endPoint: .trailing))
            .overlay {
                if let flow {
                    // A highlight handed another flow is another
                    // highlight, and starts over: an animation in flight
                    // cannot be given a new speed or turned round.
                    RotorFSMapCableHighlight(flow: flow)
                        .id(flow)
                }
            }
            .clipped()
            .frame(maxWidth: .infinity)
            .frame(height: Self.thickness)
    }
}

/// The highlight on a cable: a soft streak every 56 pt, travelling one of
/// those lengths and starting again, so the line it leaves is the line it
/// began with and the loop has no seam. Like the node's ring it begins at
/// rest and is moved once it is on screen.
private struct RotorFSMapCableHighlight: View {
    static let length: CGFloat = 56

    let flow: RotorFSLinkFlow
    @State private var hasTravelled = false
    @Environment(\.rotorFSLinkColors) private var colors

    var body: some View {
        GeometryReader { proxy in
            let count = Int((proxy.size.width / Self.length).rounded(.up)) + 1
            HStack(spacing: 0) {
                ForEach(0..<count, id: \.self) { _ in
                    LinearGradient(
                        colors: [
                            colors.cableHighlight.opacity(0),
                            colors.cableHighlight.opacity(
                                colors.cableHighlightStrength),
                            colors.cableHighlight.opacity(0),
                        ],
                        startPoint: .leading, endPoint: .trailing)
                        .frame(width: Self.length)
                }
            }
            .frame(width: proxy.size.width, alignment: .leading)
            .offset(x: offset)
        }
        .onAppear {
            withAnimation(
                .linear(duration: flow.pace.seconds)
                    .repeatForever(autoreverses: false)
            ) { hasTravelled = true }
        }
    }

    /// One length to the left of where it ends, whichever way it goes.
    private var offset: CGFloat {
        switch flow.direction {
        case .outward: return hasTravelled ? 0 : -Self.length
        case .inward: return hasTravelled ? -Self.length : 0
        }
    }
}

/// Half of a cable nothing is trusted on: a 2 pt dashed line in grey.
private struct RotorFSMapDashedLine: View {
    var body: some View {
        RotorFSMapLinkLineShape()
            .stroke(
                .tertiary,
                style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [5, 5]))
            .frame(maxWidth: .infinity)
            .frame(height: 2)
    }
}

private struct RotorFSMapLinkLineShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return path
    }
}

/// How a solid cable arrives: drawn out from the node to both cards.
private struct RotorFSCableDraw: ViewModifier {
    let progress: CGFloat

    func body(content: Content) -> some View {
        content.mask {
            Rectangle().scaleEffect(x: progress, y: 1, anchor: .center)
        }
    }
}

extension AnyTransition {
    static var rotorFSCableDraw: AnyTransition {
        .modifier(
            active: RotorFSCableDraw(progress: 0),
            identity: RotorFSCableDraw(progress: 1))
    }
}

/// Whether the window a view is drawn in can be seen. Motion that only
/// says "bytes are moving" has nobody to say it to in a window that is
/// minimized or behind every other, so it stops there. True wherever
/// nothing sets it, which is every surface but the RotorFS window.
extension EnvironmentValues {
    @Entry var rotorFSWindowIsOnScreen = true
}

/// What the node's ring is doing. The cable decides it: a Mac moving
/// bytes breathes, a Mac that has stopped rests, and a user who has asked
/// for less motion is held at the breath's wide end rather than animated,
/// so the state is as legible standing still as it is moving.
enum RotorFSLinkNodeMotion: Hashable, Sendable {
    case rest
    case pulsing
    case held
}

/// The node in the middle of the cable, wearing the link's glyph: a disc
/// in the cable's colours with a soft ring once the link is trusted, an
/// outline while it is not. The Trust sheet draws the same node between
/// the two Macs it joins.
///
/// The ring is the one part of the node that moves. While the Mac under
/// this cable is moving bytes it eases one step wider and one step
/// stronger and back again, over and over, on a slow breath; the glyph
/// never moves, and the node is laid out at its resting width in every
/// state, so a breath widens over the cable rather than pushing it about.
struct RotorFSMapLinkNode: View {
    /// The disc the glyph sits on.
    nonisolated static let discDiameter: CGFloat = 36
    /// The ring at rest, which is also the node's laid-out size, and the
    /// one step wider a breath reaches.
    nonisolated static let ringDiameter: CGFloat = 48
    nonisolated static let pulseRingDiameter: CGFloat = 54
    /// The ring's own weight at rest and at the top of the breath.
    nonisolated static let ringOpacity = 0.18
    nonisolated static let pulseRingOpacity = 0.34
    /// One breath: out and back.
    nonisolated static let pulseSeconds = 2.4

    /// The Ethernet glyph this system actually holds. The cable connector
    /// is the picture the link deserves, and the name it goes by has
    /// changed between symbol sets, so the set is asked rather than
    /// guessed at: a name that resolves to nothing would draw a blank
    /// circle on the cable. Asked once, since the answer cannot change
    /// while the app runs.
    static let ethernetSymbolName: String = {
        let names = ["cable.connector.horizontal", "cable.connector"]
        for name in names where NSImage(
            systemSymbolName: name, accessibilityDescription: nil) != nil {
            return name
        }
        return "network"
    }()

    let isSolid: Bool
    /// The link this node stands for, which chooses its glyph. Nil is the
    /// cable itself — every state labelled `Thunderbolt` whatever is on
    /// it — and draws the bolt.
    var linkClass: RotorFSLinkClass?
    /// What the ring does: nothing, breathe, or stand at the breath's
    /// wide end. The cable decides it; the Trust sheet's node rests.
    var motion: RotorFSLinkNodeMotion = .rest
    @Environment(\.rotorFSLinkColors) private var colors

    var body: some View {
        ZStack {
            if isSolid {
                // The ring is built anew whenever the motion changes,
                // which is what ends a breath already in flight: a Mac
                // that stops moving bytes, and a user who asks for less
                // motion part-way through a transfer, both get a ring
                // standing still from the next frame rather than one
                // still breathing under a drawing that says it is held.
                RotorFSMapLinkNodeRing(motion: motion)
                    .id(motion)
                Circle()
                    .fill(LinearGradient(
                        colors: colors.cable,
                        startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: Self.discDiameter, height: Self.discDiameter)
                Image(systemName: Self.glyph(for: linkClass))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(colors.nodeGlyph)
            } else {
                Circle()
                    .strokeBorder(
                        .secondary,
                        style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
                    .frame(width: Self.discDiameter, height: Self.discDiameter)
                Image(systemName: "bolt")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: Self.ringDiameter, height: Self.ringDiameter)
    }

    /// The glyph in a filled node: the link the cable is, in the four
    /// pictures the app has for one. A link with no name of its own wears
    /// the bolt, as every state about the cable itself does — the label
    /// above it says `Thunderbolt` there, and the picture says what the
    /// label says. An outline node is a cable with nothing trusted on it,
    /// which is one of those states, and keeps the bolt too.
    static func glyph(for linkClass: RotorFSLinkClass?) -> String {
        switch linkClass {
        case .thunderbolt: return "bolt.fill"
        case .ethernet: return ethernetSymbolName
        case .wifi: return "wifi"
        case .unknown, nil: return "bolt.fill"
        }
    }
}

/// The soft ring around a filled node, and the breath it takes.
///
/// The ring starts every life at rest and is moved from there once it is
/// on screen, rather than being drawn from the motion it was handed: an
/// animation attached to a value has no earlier value to move from on the
/// frame a view is inserted, so a node that arrives while its Mac is
/// already moving bytes would stand at the wide end for good — a halo
/// that never breathes, which is the one thing this is not. Both of the
/// ways back to the Map insert one: returning from Monitoring builds
/// the Map again, and so does reopening a window while the bytes
/// are moving.
private struct RotorFSMapLinkNodeRing: View {
    /// What this ring does. The node identifies the ring by it, so a ring
    /// handed a different one is a different ring and starts over.
    let motion: RotorFSLinkNodeMotion
    /// Whether the ring is at the wide end of the breath: the top of
    /// every cycle, and where a held ring stands. It is the value the
    /// breath moves, which is why it begins where every ring begins.
    @State private var isWide = false
    @Environment(\.rotorFSLinkColors) private var colors

    var body: some View {
        Circle()
            .fill(colors.cableMiddle)
            .opacity(
                isWide
                    ? RotorFSMapLinkNode.pulseRingOpacity
                    : RotorFSMapLinkNode.ringOpacity)
            .frame(width: diameter, height: diameter)
            .onAppear(perform: settle)
    }

    private var diameter: CGFloat {
        isWide
            ? RotorFSMapLinkNode.pulseRingDiameter
            : RotorFSMapLinkNode.ringDiameter
    }

    /// Where this ring goes when it appears, and whether it moves to get
    /// there: half a cycle out, reversed back, repeating. The breath is
    /// declared for a ring that is pulsing and for nothing else, so a held
    /// ring — what a request for less motion leaves of the breath while
    /// the bytes move — is simply set at the wide end and never moves,
    /// and a resting ring is already where it belongs.
    private func settle() {
        switch motion {
        case .rest:
            break
        case .held:
            isWide = true
        case .pulsing:
            withAnimation(
                .easeInOut(duration: RotorFSMapLinkNode.pulseSeconds / 2)
                    .repeatForever(autoreverses: true)
            ) { isWide = true }
        }
    }
}

// MARK: - A segment per card

/// The Map's right side once more than one Mac is on the cable: a row per
/// card, each holding the segment that belongs to it and the card itself.
/// A segment is aligned to its card, so the two are laid out as one row.
///
/// The further Macs hang off the first cable. A drop leaves it 10 pt from
/// This Mac, runs down through the 16 pt row gap, and turns into each
/// further segment with a 12 pt elbow, the way a tree connector branches.
/// The spine is structure rather than a live cable, so it keeps one quiet
/// colour whatever the segments do, and a further segment's own cable
/// begins at its elbow so no cable starts in the background.
///
/// The column is the same 540 pt the 240 pt link and the 300 pt Mac column
/// take between them, so the window's content is one width however many
/// Macs it holds.
struct RotorFSMapLinkColumn: View {
    /// How far from This Mac the drop leaves the first cable.
    nonisolated static let dropX: CGFloat = 10
    /// The radius of the corner that turns the drop into a segment.
    nonisolated static let elbowRadius: CGFloat = 12
    /// The gap between rows, which the drop crosses.
    static let rowSpacing: CGFloat = 16
    /// A Mac card's width.
    static let cardWidth: CGFloat = 300

    @Bindable var store: RotorFSUIStore
    let performance: RotorFSPerformanceModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.rotorFSLinkColors) private var colors

    var body: some View {
        let cards = store.macCards
        VStack(spacing: Self.rowSpacing) {
            ForEach(Array(cards.enumerated()), id: \.element.id) {
                index, card in
                row(
                    card, isFirst: index == 0,
                    isLast: index == cards.count - 1)
                    .transition(.rotorFSArrival(reduceMotion))
            }
        }
        .animation(
            reduceMotion ? nil : .smooth(duration: 0.35),
            value: cards.map(\.id))
        .frame(width: RotorFSLinkView.width + Self.cardWidth)
        .accessibilityIdentifier("mac-column")
    }

    private func row(
        _ card: RotorFSMacCardPresentation, isFirst: Bool, isLast: Bool
    ) -> some View {
        HStack(alignment: .top, spacing: 0) {
            segment(card, isFirst: isFirst)
            RotorFSMacCard(card: card, store: store)
                .frame(width: Self.cardWidth)
        }
        // The spine bleeds into the row gap, which is why it is drawn per
        // row behind it rather than measured across the column: nothing
        // here clips, so a negative bottom inset is all it takes for the
        // drop to reach the row below.
        .background(alignment: .topLeading) {
            RotorFSMapLinkSpine(isFirst: isFirst, isLast: isLast)
                .stroke(
                    colors.spine,
                    style: StrokeStyle(
                        lineWidth: RotorFSMapCable.thickness, lineCap: .round))
                .padding(.bottom, -Self.rowSpacing)
                .accessibilityHidden(true)
        }
    }

    private func segment(
        _ card: RotorFSMacCardPresentation, isFirst: Bool
    ) -> some View {
        let isLive = card.trustID.map {
            store.snapshot.hasLiveConnection(with: $0)
        } ?? false
        return RotorFSLinkView(
            link: .segment(card: card, hasLiveConnection: isLive),
            performance: performance,
            trustID: card.trustID,
            macName: card.displayName,
            route: card.route,
            thunderboltLinks: card.thunderboltLinks,
            cableInset: isFirst ? 0 : Self.dropX + Self.elbowRadius,
            flowBasis: RotorFSLinkFlow.basis(
                for: card, shares: store.snapshot.shares),
            identifier: "link-segment-\(card.id)",
            ratesIdentifier: "link-rates-\(card.id)")
    }
}

/// The drop and the elbow behind one row: the first row's cable sends the
/// drop down through the gap, and every further row catches it and turns it
/// into its own cable. The last row keeps the corner and lets the drop end
/// there, so nothing hangs below the bottom card.
private struct RotorFSMapLinkSpine: Shape {
    let isFirst: Bool
    let isLast: Bool

    func path(in rect: CGRect) -> Path {
        let x = RotorFSMapLinkColumn.dropX
        let radius = RotorFSMapLinkColumn.elbowRadius
        let cable = RotorFSLinkView.cableCenter
        var path = Path()
        if isFirst {
            // One row needs no spine, and the single link is what a Map
            // with one card draws anyway.
            guard !isLast else { return path }
            path.move(to: CGPoint(x: x, y: cable))
            path.addLine(to: CGPoint(x: x, y: rect.maxY))
            return path
        }
        path.move(to: CGPoint(x: x, y: rect.minY))
        path.addArc(
            tangent1End: CGPoint(x: x, y: cable),
            tangent2End: CGPoint(x: x + radius, y: cable),
            radius: radius)
        path.addLine(to: CGPoint(x: x + radius, y: cable))
        guard !isLast else { return path }
        path.move(to: CGPoint(x: x, y: cable - radius))
        path.addLine(to: CGPoint(x: x, y: rect.maxY))
        return path
    }
}
