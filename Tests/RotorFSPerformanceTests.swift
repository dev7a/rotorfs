import Foundation

@main
@MainActor
private enum RotorFSPerformanceTests {
    static func main() async {
        let firstSource = UUID()
        let secondSource = UUID()
        let firstSession = UUID()
        let secondSession = UUID()
        let model = RotorFSPerformanceModel()

        model.consume(sample(
            at: 1_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 10_000, write: 20_000, transport: "rdma"),
                counter(
                    source: secondSource, session: secondSession,
                    read: 30_000, write: 40_000,
                    transport: "authenticated_tcp"),
            ]))
        check(model.state == .idle, "first cumulative sample establishes baselines")

        model.consume(sample(
            at: 2_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 11_000, write: 22_000, transport: "rdma"),
                counter(
                    source: secondSource, session: secondSession,
                    read: 33_000, write: 44_000,
                    transport: "authenticated_tcp"),
            ]))
        check(
            model.readBytesPerSecond == 4_000 &&
                model.writeBytesPerSecond == 6_000,
            "rates aggregate independent cumulative session deltas")
        check(model.state == .active, "nonzero deltas are active")
        check(
            model.transportShortTitle ==
                "Thunderbolt + Network",
            "multiple current transports remain explicit")

        let confirmedHistory = model.minute.link.points
        let confirmedReadBytes = model.minute.link.readBytes
        let confirmedWrittenBytes = model.minute.link.writtenBytes
        model.markPollingFailure(
            "service unavailable", sampledAtNanoseconds: 2_500_000_000)
        check(
            model.state == .stale(
                "The last performance sample is stale: service unavailable") &&
                model.readBytesPerSecond == 0 &&
                model.writeBytesPerSecond == 0 &&
                model.minute.link.points == confirmedHistory &&
                model.minute.link.readBytes == confirmedReadBytes &&
                model.minute.link.writtenBytes == confirmedWrittenBytes &&
                model.transportShortTitle ==
                    "Thunderbolt + Network",
            "polling failure clears current gauges while preserving confirmed history and context")

        model.consume(sample(
            at: 3_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 11_000, write: 22_000, transport: "rdma"),
                counter(
                    source: secondSource, session: secondSession,
                    read: 33_000, write: 44_000,
                    transport: "authenticated_tcp"),
            ]))
        check(
            model.state == .idle && model.readBytesPerSecond == 0 &&
                model.writeBytesPerSecond == 0,
            "a fresh unchanged sample decays immediately to idle")

        let wrap = RotorFSPerformanceModel()
        wrap.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: UInt64.max - 4, write: UInt64.max - 1,
                transport: "rdma")]))
        wrap.consume(sample(
            at: 2_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 5, write: 3, transport: "rdma")]))
        check(
            wrap.readBytesPerSecond == 10 &&
                wrap.writeBytesPerSecond == 5,
            "UInt64 counter wrap derives the modular delta")

        let resetSession = UUID()
        wrap.consume(sample(
            at: 3_000_000_000,
            counters: [counter(
                source: firstSource, session: resetSession,
                read: 1, write: 2, transport: "rdma")]))
        check(
            wrap.readBytesPerSecond == 0 && wrap.writeBytesPerSecond == 0,
            "a new telemetry session token resets without a rate spike")

        let staleTimestamp = RotorFSPerformanceModel()
        staleTimestamp.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 0, write: 0, transport: "rdma")]))
        staleTimestamp.consume(sample(
            at: 2_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 100, write: 50, transport: "rdma")]))
        let staleTimestampHistory = staleTimestamp.minute.link.points
        staleTimestamp.consume(sample(
            at: 2_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 200, write: 100, transport: "rdma")]))
        check(
            staleTimestamp.state == .stale(
                "The last performance sample is stale: its timestamp did not advance.") &&
                staleTimestamp.readBytesPerSecond == 0 &&
                staleTimestamp.writeBytesPerSecond == 0 &&
                staleTimestamp.minute.link.points == staleTimestampHistory &&
                staleTimestamp.minute.link.readBytes == 100 &&
                staleTimestamp.minute.link.writtenBytes == 50 &&
                staleTimestamp.transportShortTitle == "Thunderbolt",
            "a non-advancing sample clears current gauges without replacing history")

        let reconnect = RotorFSPerformanceModel()
        reconnect.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 1_000, write: 2_000, transport: "rdma")]))
        reconnect.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 2_000_000_000,
            state: .disconnected, counters: [], transports: [], detail: nil))
        check(
            reconnect.state == .disconnected &&
                reconnect.transportShortTitle == "Not connected",
            "disconnect clears current rates and transport")
        reconnect.consume(sample(
            at: 3_000_000_000,
            counters: [counter(
                source: firstSource, session: resetSession,
                read: 50_000, write: 60_000,
                transport: "authenticated_tcp")]))
        check(
            reconnect.state == .idle && reconnect.readBytesPerSecond == 0,
            "reconnect starts a fresh baseline")

        let bounded = RotorFSPerformanceModel()
        for second in 1...65 {
            bounded.consume(sample(
                at: UInt64(second) * 1_000_000_000,
                counters: [counter(
                    source: firstSource, session: firstSession,
                    read: UInt64(second), write: UInt64(second),
                    transport: "rdma")]))
        }
        check(
            bounded.minute.link.points.count == 60 &&
                bounded.minute.link.points.first?.sampledAtNanoseconds == 6_000_000_000,
            "normal one-second polling retains 60 complete history intervals")

        bounded.markPollingFailure(
            "service unavailable", sampledAtNanoseconds: 66_000_000_000)
        check(
            bounded.state == .stale(
                "The last performance sample is stale: service unavailable") &&
                bounded.minute.link.points.count == 59 &&
                bounded.minute.link.points.first?.sampledAtNanoseconds == 7_000_000_000 &&
                bounded.transportShortTitle == "Thunderbolt",
            "polling failure ages history while preserving last-known transport")
        bounded.markPollingFailure(
            "service unavailable", sampledAtNanoseconds: 125_000_000_000)
        check(
            bounded.minute.link.points.isEmpty && bounded.readBytesPerSecond == 0 &&
                bounded.writeBytesPerSecond == 0 &&
                bounded.minute.link.readBytes == 0 && bounded.minute.link.writtenBytes == 0,
            "stale polling prunes samples once they leave the last 60 seconds")

        let unavailable = RotorFSPerformanceModel()
        unavailable.markPollingFailure(
            "no service", sampledAtNanoseconds: 1_000_000_000)
        check(
            unavailable.state == .unavailable("no service") &&
                unavailable.readBytesPerSecond == 0 &&
                unavailable.writeBytesPerSecond == 0 &&
                unavailable.minute.link.points.isEmpty &&
                unavailable.minute.link.readBytes == 0 &&
                unavailable.minute.link.writtenBytes == 0 &&
                unavailable.transportShortTitle == "Not connected",
            "failure before any sample is unavailable rather than stale")
        unavailable.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 1, state: .unavailable,
            counters: [], transports: ["rdma"],
            detail: "counter file invalid"))
        check(
            unavailable.state == .unavailable("counter file invalid") &&
                unavailable.transportShortTitle == "Thunderbolt",
            "counter failure preserves independent active transport truth")
        unavailable.markPollingFailure(
            "service stopped responding", sampledAtNanoseconds: 2_000_000_000)
        check(
            unavailable.state == .stale(
                "The last performance sample is stale: service stopped responding") &&
                unavailable.transportShortTitle == "Thunderbolt",
            "polling failure retains transport confirmed by an unavailable sample")

        let shortSession = RotorFSPerformanceModel()
        shortSession.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 1_000_000_000,
            state: .disconnected, counters: [], transports: [], detail: nil))
        let finalized = counter(
            source: firstSource, session: firstSession,
            read: 9_000, write: 4_000, transport: "rdma",
            completedAtNanoseconds: 2_000_000_000, isFinal: true)
        let acquired = counter(
            source: firstSource, session: firstSession,
            read: 0, write: 0, transport: "rdma",
            completedAtNanoseconds: 1_000_000_000,
            isFinal: false)
        shortSession.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 2_000_000_000,
            state: .disconnected,
            counters: [acquired.counter, finalized.counter],
            transports: [], detail: nil))
        check(
            shortSession.readBytesPerSecond == 0 &&
                shortSession.writeBytesPerSecond == 0 &&
                shortSession.minute.link.points.last?.readBytesPerSecond == 9_000 &&
                shortSession.minute.link.points.last?.writeBytesPerSecond == 4_000 &&
                shortSession.minute.link.readBytes == 9_000 &&
                shortSession.minute.link.writtenBytes == 4_000 &&
                shortSession.state == .disconnected &&
                shortSession.transportShortTitle == "Not connected",
            "a finalized short session is recorded while disconnected remains truthful")
        shortSession.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 3_000_000_000,
            state: .disconnected, counters: [], transports: [], detail: nil))
        check(
            shortSession.minute.link.readBytes == 9_000 &&
                shortSession.state == .disconnected,
            "disconnect preserves the final interval in recent history")

        let coalescedProducerTimes = RotorFSPerformanceModel()
        coalescedProducerTimes.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 50_000_000_000,
            state: .disconnected,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 1_000, write: 2_000, transport: "rdma",
                    kind: .share,
                    completedAtNanoseconds: 30_000_000_000,
                    isFinal: false).counter,
                counter(
                    source: firstSource, session: firstSession,
                    read: 1_100, write: 2_200, transport: "rdma",
                    kind: .share,
                    completedAtNanoseconds: 40_000_000_000,
                    isFinal: true).counter,
            ], transports: [], detail: nil))
        check(
            coalescedProducerTimes.state == .disconnected &&
                coalescedProducerTimes.readBytesPerSecond == 0 &&
                coalescedProducerTimes.writeBytesPerSecond == 0 &&
                coalescedProducerTimes.minute.link.readBytes == 100 &&
                coalescedProducerTimes.minute.link.writtenBytes == 200 &&
                coalescedProducerTimes.minute.link.points.count == 1 &&
                coalescedProducerTimes.minute.link.points[0].sampledAtNanoseconds ==
                    40_000_000_000 &&
                coalescedProducerTimes.minute.link.points[0].readBytesPerSecond == 10 &&
                coalescedProducerTimes.minute.link.points[0].writeBytesPerSecond == 20,
            "distinct producer timestamps preserve a coalesced short transfer's rate and history placement")

        let finalInterval = RotorFSPerformanceModel()
        finalInterval.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 10_000, write: 20_000, transport: "rdma")]))
        let finalIntervalCounter = counter(
            source: firstSource, session: firstSession,
            read: 13_000, write: 24_000, transport: "rdma",
            completedAtNanoseconds: 2_000_000_000, isFinal: true)
        finalInterval.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 2_000_000_000,
            state: .disconnected,
            counters: [finalIntervalCounter.counter],
            transports: [], detail: nil))
        check(
            finalInterval.minute.link.points.last?.readBytes == 3_000 &&
                finalInterval.minute.link.points.last?.writtenBytes == 4_000 &&
                finalInterval.minute.link.points.last?.readBytesPerSecond == 3_000 &&
                finalInterval.minute.link.points.last?.writeBytesPerSecond == 4_000,
            "a disconnect snapshot preserves the last cumulative interval")

        let queuedShortSessions = RotorFSPerformanceModel()
        queuedShortSessions.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 1_000_000_000,
            state: .disconnected, counters: [], transports: [], detail: nil))
        let firstBaseline = counter(
            source: firstSource, session: firstSession,
            read: 0, write: 0, transport: "rdma",
            completedAtNanoseconds: 1_000_000_000,
            isFinal: false)
        let firstFinal = counter(
            source: firstSource, session: firstSession,
            read: 100, write: 200, transport: "rdma",
            completedAtNanoseconds: 2_000_000_000, isFinal: true)
        let secondBaseline = counter(
            source: firstSource, session: secondSession,
            read: 0, write: 0, transport: "rdma",
            completedAtNanoseconds: 3_000_000_000,
            isFinal: false)
        let secondFinal = counter(
            source: firstSource, session: secondSession,
            read: 300, write: 400, transport: "rdma",
            completedAtNanoseconds: 4_000_000_000, isFinal: true)
        queuedShortSessions.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 4_000_000_000,
            state: .disconnected,
            counters: [
                firstBaseline.counter, firstFinal.counter,
                secondBaseline.counter, secondFinal.counter,
            ],
            transports: [], detail: nil))
        check(
            queuedShortSessions.minute.link.readBytes == 400 &&
                queuedShortSessions.minute.link.writtenBytes == 600 &&
                queuedShortSessions.minute.link.points.filter {
                    $0.readBytes != 0 || $0.writtenBytes != 0
                }.count == 2,
            "multiple completed short sessions survive between UI polls")

        let unbaselinedConnection = RotorFSPerformanceModel()
        unbaselinedConnection.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 60_000_000_000,
            state: .disconnected,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 9_000_000, write: 8_000_000,
                transport: "rdma", kind: .connection,
                completedAtNanoseconds: 59_000_000_000,
                isFinal: true).counter],
            transports: [], detail: nil))
        check(
            unbaselinedConnection.minute.link.readBytes == 0 &&
                unbaselinedConnection.minute.link.writtenBytes == 0 &&
                unbaselinedConnection.minute.link.points.isEmpty,
            "an unbaselined connection final cannot contribute lifetime counters")

        let freshConnection = RotorFSPerformanceModel()
        let connectionLifetimeRead: UInt64 = 12_000_000
        let connectionLifetimeWrite: UInt64 = 13_000_000
        freshConnection.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 61_000_000_000,
            state: .disconnected,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: connectionLifetimeRead,
                    write: connectionLifetimeWrite,
                    transport: "rdma", kind: .connection,
                    completedAtNanoseconds: 2_000_000_000,
                    isFinal: false).counter,
                counter(
                    source: firstSource, session: firstSession,
                    read: connectionLifetimeRead + 50,
                    write: connectionLifetimeWrite + 75,
                    transport: "rdma", kind: .connection,
                    completedAtNanoseconds: 60_000_000_000,
                    isFinal: true).counter,
            ], transports: [], detail: nil))
        check(
            freshConnection.minute.link.readBytes == 50 &&
                freshConnection.minute.link.writtenBytes == 75 &&
                freshConnection.minute.link.points.count == 1 &&
                freshConnection.minute.link.points[0].sampledAtNanoseconds ==
                    60_000_000_000,
            "an in-window connection acquisition baseline contributes only its final delta")

        let freshShareEpochs = RotorFSPerformanceModel()
        let lifetimeRead: UInt64 = 9_000_000
        let lifetimeWrite: UInt64 = 8_000_000
        freshShareEpochs.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 62_000_000_000,
            state: .disconnected,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: lifetimeRead, write: lifetimeWrite,
                    transport: "rdma", kind: .share,
                    completedAtNanoseconds: 1_000_000_000,
                    isFinal: false).counter,
                counter(
                    source: firstSource, session: firstSession,
                    read: lifetimeRead + 100,
                    write: lifetimeWrite + 200,
                    transport: "rdma", kind: .share,
                    completedAtNanoseconds: 2_000_000_000,
                    isFinal: true).counter,
                counter(
                    source: firstSource, session: firstSession,
                    read: lifetimeRead + 100,
                    write: lifetimeWrite + 200,
                    transport: "rdma", kind: .share,
                    completedAtNanoseconds: 59_000_000_000,
                    isFinal: false).counter,
                counter(
                    source: firstSource, session: firstSession,
                    read: lifetimeRead + 150,
                    write: lifetimeWrite + 275,
                    transport: "rdma", kind: .share,
                    completedAtNanoseconds: 60_000_000_000,
                    isFinal: true).counter,
            ], transports: [], detail: nil))
        check(
            freshShareEpochs.state == .disconnected &&
                freshShareEpochs.readBytesPerSecond == 0 &&
                freshShareEpochs.writeBytesPerSecond == 0 &&
                freshShareEpochs.minute.link.readBytes == 50 &&
                freshShareEpochs.minute.link.writtenBytes == 75 &&
                freshShareEpochs.minute.link.points.count == 1 &&
                freshShareEpochs.minute.link.points[0].sampledAtNanoseconds ==
                    60_000_000_000 &&
                freshShareEpochs.minute.link.points[0].readBytes == 50 &&
                freshShareEpochs.minute.link.points[0].writtenBytes == 75,
            "a fresh model records only the recent share epoch delta, never process-lifetime bytes")

        let changedShareCheckpoints = RotorFSPerformanceModel()
        changedShareCheckpoints.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 61_000_000_000,
            state: .disconnected,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 1_000, write: 2_000, transport: "rdma",
                    kind: .share,
                    completedAtNanoseconds: 1_000_000_000,
                    isFinal: true).counter,
                counter(
                    source: firstSource, session: firstSession,
                    read: 1_100, write: 2_150, transport: "rdma",
                    kind: .share,
                    completedAtNanoseconds: 60_000_000_000,
                    isFinal: true).counter,
                counter(
                    source: firstSource, session: firstSession,
                    read: 1_150, write: 2_225, transport: "rdma",
                    kind: .share,
                    completedAtNanoseconds: 61_000_000_000,
                    isFinal: true).counter,
            ], transports: [], detail: nil))
        check(
            changedShareCheckpoints.minute.link.readBytes == 150 &&
                changedShareCheckpoints.minute.link.writtenBytes == 225 &&
                changedShareCheckpoints.minute.link.points.count == 2 &&
                changedShareCheckpoints.minute.link.points[0].sampledAtNanoseconds ==
                    60_000_000_000 &&
                changedShareCheckpoints.minute.link.points[1].sampledAtNanoseconds ==
                    61_000_000_000,
            "a boundary-starting checkpoint remains alongside a wholly recent checkpoint")

        let agedFinal = RotorFSPerformanceModel()
        agedFinal.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 1_000_000_000,
            state: .disconnected, counters: [], transports: [], detail: nil))
        let fiftyNineSecondOldFinal = counter(
            source: firstSource, session: firstSession,
            read: 900, write: 400, transport: "rdma",
            completedAtNanoseconds: 2_000_000_000, isFinal: true)
        agedFinal.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 61_000_000_000,
            state: .disconnected,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 0, write: 0, transport: "rdma",
                    completedAtNanoseconds: 2_000_000_000,
                    isFinal: false).counter,
                fiftyNineSecondOldFinal.counter,
            ],
            transports: [], detail: nil))
        check(
            agedFinal.state == .disconnected &&
                agedFinal.readBytesPerSecond == 0 &&
                agedFinal.writeBytesPerSecond == 0 &&
                agedFinal.minute.link.points.last?.sampledAtNanoseconds == 2_000_000_000 &&
                agedFinal.minute.link.readBytes == 900 &&
                agedFinal.minute.link.writtenBytes == 400,
            "an in-window final is attributed to completion without changing current gauges")
        agedFinal.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 62_000_000_000,
            state: .disconnected, counters: [], transports: [], detail: nil))
        check(
            agedFinal.minute.link.readBytes == 900 &&
                agedFinal.minute.link.writtenBytes == 400 &&
                agedFinal.minute.link.points.contains(where: {
                    $0.sampledAtNanoseconds == 2_000_000_000
                }),
            "a final remains when its start is exactly 60 seconds old")
        agedFinal.markPollingFailure(
            "poll delayed", sampledAtNanoseconds: 62_000_000_001)
        check(
            agedFinal.minute.link.readBytes == 0 &&
                agedFinal.minute.link.writtenBytes == 0 &&
                !agedFinal.minute.link.points.contains(where: {
                    $0.sampledAtNanoseconds == 2_000_000_000
                }),
            "a final expires one nanosecond beyond the start boundary")

        let agedFinalWithActive = RotorFSPerformanceModel()
        agedFinalWithActive.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 0, write: 0, transport: "rdma",
                kind: .share)]))
        agedFinalWithActive.consume(sample(
            at: 63_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 100, write: 200, transport: "rdma",
                    kind: .share,
                    completedAtNanoseconds: 2_000_000_000,
                    isFinal: true),
                counter(
                    source: firstSource, session: firstSession,
                    read: 100, write: 200, transport: "rdma",
                    kind: .share,
                    completedAtNanoseconds: 62_000_000_000,
                    isFinal: false),
                counter(
                    source: firstSource, session: firstSession,
                    read: 200, write: 300, transport: "rdma",
                    kind: .share),
            ]))
        check(
            agedFinalWithActive.state == .active &&
                agedFinalWithActive.readBytesPerSecond == 100 &&
                agedFinalWithActive.writeBytesPerSecond == 100 &&
                agedFinalWithActive.minute.link.readBytes == 100 &&
                agedFinalWithActive.minute.link.writtenBytes == 100 &&
                agedFinalWithActive.minute.link.points.count == 1 &&
                agedFinalWithActive.minute.link.points[0].sampledAtNanoseconds ==
                    63_000_000_000,
            "an aged same-session final advances only the active baseline and cannot inflate recent history")

        let staleFinalThenActive = RotorFSPerformanceModel()
        staleFinalThenActive.consume(sample(
            at: 63_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 100, write: 200, transport: "rdma",
                    kind: .share,
                    completedAtNanoseconds: 2_000_000_000,
                    isFinal: true),
                counter(
                    source: firstSource, session: firstSession,
                    read: 161, write: 322, transport: "rdma",
                    kind: .share),
            ]))
        check(
            staleFinalThenActive.state == .idle &&
                staleFinalThenActive.minute.link.readBytes == 0 &&
                staleFinalThenActive.minute.link.writtenBytes == 0 &&
                staleFinalThenActive.readBytesPerSecond == 0 &&
                staleFinalThenActive.writeBytesPerSecond == 0,
            "an aged final advances a fresh same-session active baseline without entering recent history")
        staleFinalThenActive.consume(sample(
            at: 64_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 211, write: 397, transport: "rdma",
                kind: .share)]))
        check(
            staleFinalThenActive.state == .active &&
                staleFinalThenActive.minute.link.readBytes == 50 &&
                staleFinalThenActive.minute.link.writtenBytes == 75,
            "a recent active delta survives after an aged-final rebaseline")

        let staleInterval = RotorFSPerformanceModel()
        let staleIntervalRead: UInt64 = 4_000_000
        let staleIntervalWrite: UInt64 = 5_000_000
        staleInterval.consume(sample(
            at: 3_601_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: staleIntervalRead,
                    write: staleIntervalWrite,
                    transport: "rdma", kind: .share,
                    completedAtNanoseconds: 1_000_000_000,
                    isFinal: false),
                counter(
                    source: firstSource, session: firstSession,
                    read: staleIntervalRead + 10_000,
                    write: staleIntervalWrite + 20_000,
                    transport: "rdma", kind: .share),
            ]))
        check(
            staleInterval.state == .idle &&
                staleInterval.readBytesPerSecond == 0 &&
                staleInterval.writeBytesPerSecond == 0 &&
                staleInterval.minute.link.readBytes == 0 &&
                staleInterval.minute.link.writtenBytes == 0,
            "a multi-hour active interval rebaselines without emitting old bytes or a long-term rate")
        staleInterval.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 3_602_000_000_000,
            state: .disconnected,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: staleIntervalRead + 10_050,
                write: staleIntervalWrite + 20_075,
                transport: "rdma", kind: .share,
                completedAtNanoseconds: 3_602_000_000_000,
                isFinal: true).counter],
            transports: [], detail: nil))
        check(
            staleInterval.minute.link.readBytes == 50 &&
                staleInterval.minute.link.writtenBytes == 75 &&
                staleInterval.minute.link.points.last?.readBytes == 50 &&
                staleInterval.minute.link.points.last?.writtenBytes == 75,
            "a recent final delta survives after a stale active interval rebaseline")

        let horizonRebaseline = RotorFSPerformanceModel()
        horizonRebaseline.consume(sample(
            at: 61_000_000_000,
            counters: [
                counter(
                    source: secondSource, session: secondSession,
                    read: 1_000, write: 2_000, transport: "rdma",
                    kind: .share,
                    completedAtNanoseconds: 1_000_000_000,
                    isFinal: false),
                counter(
                    source: secondSource, session: secondSession,
                    read: 1_100, write: 2_200, transport: "rdma",
                    kind: .share),
            ]))
        check(
            horizonRebaseline.state == .idle &&
                horizonRebaseline.minute.link.readBytes == 0 &&
                horizonRebaseline.minute.link.writtenBytes == 0,
            "an interval exactly at the 60-second horizon is rebaseline-only")
        horizonRebaseline.consume(sample(
            at: 62_000_000_000,
            counters: [counter(
                source: secondSource, session: secondSession,
                read: 1_150, write: 2_275, transport: "rdma",
                kind: .share)]))
        check(
            horizonRebaseline.minute.link.readBytes == 50 &&
                horizonRebaseline.minute.link.writtenBytes == 75,
            "a recent delta works after exact-horizon rebaselining")

        let baselineChurn = RotorFSPerformanceModel()
        var churnSources: [(UUID, UUID)] = []
        for index in 1...300 {
            let source = UUID()
            let session = UUID()
            churnSources.append((source, session))
            baselineChurn.consume(RotorFSServicePerformanceSnapshot(
                sampledAtNanoseconds: UInt64(index),
                state: .disconnected,
                counters: [counter(
                    source: source, session: session,
                    read: 100, write: 200, transport: "rdma",
                    kind: .share,
                    completedAtNanoseconds: UInt64(index),
                    isFinal: false).counter],
                transports: [], detail: nil))
        }
        let churnedSource = churnSources[0]
        baselineChurn.consume(sample(
            at: 301,
            counters: [counter(
                source: churnedSource.0, session: churnedSource.1,
                read: 200, write: 300, transport: "rdma",
                kind: .share)]))
        check(
            baselineChurn.state == .idle &&
                baselineChurn.minute.link.readBytes == 0 &&
                baselineChurn.minute.link.writtenBytes == 0,
            "unique-source churn evicts an old inactive baseline instead of attributing its lifetime delta")
        baselineChurn.consume(sample(
            at: 302,
            counters: [counter(
                source: churnedSource.0, session: churnedSource.1,
                read: 250, write: 375, transport: "rdma",
                kind: .share)]))
        check(
            baselineChurn.state == .active &&
                baselineChurn.minute.link.readBytes == 50 &&
                baselineChurn.minute.link.writtenBytes == 75,
            "baseline eviction preserves subsequent active-source delta math")

        // A share's last session leaves and a new one connects at the
        // same instant: the final and the new epoch's baseline checkpoint
        // arrive together, and the live counter continues from the latter.
        let sameSourceMixed = RotorFSPerformanceModel()
        sameSourceMixed.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 0, write: 0, transport: "rdma",
                kind: .share)]))
        sameSourceMixed.consume(sample(
            at: 3_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 100, write: 200, transport: "rdma",
                    kind: .share,
                    completedAtNanoseconds: 2_000_000_000,
                    isFinal: true),
                counter(
                    source: firstSource, session: firstSession,
                    read: 100, write: 200, transport: "rdma",
                    kind: .share,
                    completedAtNanoseconds: 2_000_000_000,
                    isFinal: false),
                counter(
                    source: firstSource, session: firstSession,
                    read: 200, write: 300, transport: "rdma",
                    kind: .share),
            ]))
        check(
            sameSourceMixed.state == .active &&
                sameSourceMixed.readBytesPerSecond == 100 &&
                sameSourceMixed.writeBytesPerSecond == 100 &&
                sameSourceMixed.minute.link.readBytes == 200 &&
                sameSourceMixed.minute.link.writtenBytes == 300 &&
                sameSourceMixed.minute.link.points[1].readBytes == 100 &&
                sameSourceMixed.minute.link.points[2].readBytes == 100,
            "same-session final and active rates use their per-source checkpoint intervals")

        let sequentialSameBucket = RotorFSPerformanceModel()
        let sequentialSource = UUID()
        let sequentialSession = UUID()
        sequentialSameBucket.consume(sample(
            at: 750_000_000,
            counters: [counter(
                source: sequentialSource, session: sequentialSession,
                read: 0, write: 0, transport: "rdma")]))
        sequentialSameBucket.consume(sample(
            at: 1_250_000_000,
            counters: [counter(
                source: sequentialSource, session: sequentialSession,
                read: 50, write: 25, transport: "rdma")]))
        sequentialSameBucket.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 2_000_000_000,
            state: .disconnected,
            counters: [counter(
                source: sequentialSource, session: sequentialSession,
                read: 100, write: 50, transport: "rdma",
                completedAtNanoseconds: 1_750_000_000,
                isFinal: true).counter],
            transports: [], detail: nil))
        check(
            sequentialSameBucket.minute.link.readBytes == 100 &&
                sequentialSameBucket.minute.link.writtenBytes == 50 &&
                sequentialSameBucket.minute.link.points.last?.sampledAtNanoseconds ==
                    1_750_000_000 &&
                sequentialSameBucket.minute.link.points.last?.readBytesPerSecond == 100 &&
                sequentialSameBucket.minute.link.points.last?.writeBytesPerSecond == 50,
            "sequential same-source active and final intervals are duration-weighted within one bucket")

        let concurrentSameBucket = RotorFSPerformanceModel()
        let concurrentFirstSource = UUID()
        let concurrentSecondSource = UUID()
        let concurrentFirstSession = UUID()
        let concurrentSecondSession = UUID()
        concurrentSameBucket.consume(sample(
            at: 750_000_000,
            counters: [
                counter(
                    source: concurrentFirstSource,
                    session: concurrentFirstSession,
                    read: 0, write: 0, transport: "rdma"),
                counter(
                    source: concurrentSecondSource,
                    session: concurrentSecondSession,
                    read: 0, write: 0, transport: "rdma"),
            ]))
        concurrentSameBucket.consume(sample(
            at: 1_250_000_000,
            counters: [
                counter(
                    source: concurrentFirstSource,
                    session: concurrentFirstSession,
                    read: 50, write: 25, transport: "rdma"),
                counter(
                    source: concurrentSecondSource,
                    session: concurrentSecondSession,
                    read: 75, write: 50, transport: "rdma"),
            ]))
        check(
            concurrentSameBucket.minute.link.points.last?.readBytes == 125 &&
                concurrentSameBucket.minute.link.points.last?.writtenBytes == 75 &&
                concurrentSameBucket.minute.link.points.last?.readBytesPerSecond == 250 &&
                concurrentSameBucket.minute.link.points.last?.writeBytesPerSecond == 150,
            "concurrent distinct-source rates still sum within one bucket")

        let durationWeightedBucket = RotorFSPerformanceModel()
        let weightedSource = UUID()
        let weightedSession = UUID()
        durationWeightedBucket.consume(sample(
            at: 750_000_000,
            counters: [counter(
                source: weightedSource, session: weightedSession,
                read: 0, write: 0, transport: "rdma")]))
        durationWeightedBucket.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: weightedSource, session: weightedSession,
                read: 25, write: 0, transport: "rdma")]))
        durationWeightedBucket.consume(sample(
            at: 1_250_000_000,
            counters: [counter(
                source: weightedSource, session: weightedSession,
                read: 100, write: 0, transport: "rdma")]))
        durationWeightedBucket.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 2_000_000_000,
            state: .disconnected,
            counters: [counter(
                source: weightedSource, session: weightedSession,
                read: 150, write: 0, transport: "rdma",
                completedAtNanoseconds: 1_750_000_000,
                isFinal: true).counter],
            transports: [], detail: nil))
        durationWeightedBucket.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 4_000_000_000,
            state: .disconnected, counters: [], transports: [], detail: nil))
        check(
            durationWeightedBucket.minute.link.readBytes == 150 &&
                durationWeightedBucket.minute.link.points.count == 3 &&
                durationWeightedBucket.minute.link.points[1].sampledAtNanoseconds ==
                    1_750_000_000 &&
                durationWeightedBucket.minute.link.points[1].readBytes == 150 &&
                durationWeightedBucket.minute.link.points[1].readBytesPerSecond == 150 &&
                durationWeightedBucket.minute.link.points[2].sampledAtNanoseconds ==
                    4_000_000_000,
            "multiple sequential intervals stay duration-weighted with bounded timestamp buckets")

        let overlappingWindow = RotorFSPerformanceModel()
        let overlappingSource = UUID()
        let overlappingSession = UUID()
        overlappingWindow.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: overlappingSource, session: overlappingSession,
                read: 0, write: 0, transport: "rdma")]))
        overlappingWindow.consume(sample(
            at: 60_000_000_000,
            counters: [counter(
                source: overlappingSource, session: overlappingSession,
                read: 5_900, write: 2_950, transport: "rdma")]))
        overlappingWindow.markPollingFailure(
            "poll delayed", sampledAtNanoseconds: 61_000_000_000)
        check(
            overlappingWindow.minute.link.points.map(\.sampledAtNanoseconds) == [
                1_000_000_000, 60_000_000_000,
            ] &&
                overlappingWindow.minute.link.readBytes == 5_900 &&
                overlappingWindow.minute.link.writtenBytes == 2_950,
            "an endpoint-recent interval remains when its start equals the window boundary")
        overlappingWindow.markPollingFailure(
            "poll delayed", sampledAtNanoseconds: 61_000_000_001)
        check(
            overlappingWindow.minute.link.points.isEmpty &&
                overlappingWindow.minute.link.readBytes == 0 &&
                overlappingWindow.minute.link.writtenBytes == 0,
            "an endpoint-recent interval expires one nanosecond beyond its start boundary")
        overlappingWindow.consume(sample(
            at: 62_000_000_000,
            counters: [counter(
                source: overlappingSource, session: overlappingSession,
                read: 6_100, write: 3_050, transport: "rdma")]))
        check(
            overlappingWindow.state == .active &&
                overlappingWindow.minute.link.readBytes == 200 &&
                overlappingWindow.minute.link.writtenBytes == 100 &&
                overlappingWindow.minute.link.points.count == 1 &&
                overlappingWindow.minute.link.points[0].readBytesPerSecond == 100 &&
                overlappingWindow.minute.link.points[0].writeBytesPerSecond == 50,
            "baseline advancement preserves a subsequent wholly recent interval exactly")

        let unchangedFinal = RotorFSPerformanceModel()
        let unchangedSource = UUID()
        let unchangedSession = UUID()
        unchangedFinal.consume(sample(
            at: 750_000_000,
            counters: [counter(
                source: unchangedSource, session: unchangedSession,
                read: 0, write: 0, transport: "rdma")]))
        unchangedFinal.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: unchangedSource, session: unchangedSession,
                read: 100, write: 50, transport: "rdma")]))
        unchangedFinal.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 2_000_000_000,
            state: .disconnected,
            counters: [counter(
                source: unchangedSource, session: unchangedSession,
                read: 100, write: 50, transport: "rdma",
                completedAtNanoseconds: 1_750_000_000,
                isFinal: true).counter],
            transports: [], detail: nil))
        check(
            unchangedFinal.minute.link.readBytes == 100 &&
                unchangedFinal.minute.link.writtenBytes == 50 &&
                unchangedFinal.minute.link.points.last?.sampledAtNanoseconds ==
                    1_750_000_000 &&
                unchangedFinal.minute.link.points.last?.readBytesPerSecond == 100 &&
                unchangedFinal.minute.link.points.last?.writeBytesPerSecond == 50,
            "a zero-byte final retains elapsed duration and the final boundary timestamp")

        let equalTimestampFinal = RotorFSPerformanceModel()
        equalTimestampFinal.consume(sample(
            at: 2_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 100, write: 200, transport: "rdma",
                kind: .share)]))
        equalTimestampFinal.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 3_000_000_000,
            state: .disconnected,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 150, write: 275, transport: "rdma",
                kind: .share,
                completedAtNanoseconds: 2_000_000_000,
                isFinal: true).counter],
            transports: [], detail: nil))
        check(
            equalTimestampFinal.minute.link.readBytes == 50 &&
                equalTimestampFinal.minute.link.writtenBytes == 75 &&
                equalTimestampFinal.minute.link.points.last?.readBytesPerSecond == 0 &&
                equalTimestampFinal.minute.link.points.last?.writeBytesPerSecond == 0,
            "an equal-time final preserves byte deltas while its rate remains zero")

        let boundaryDeliveredFinal = RotorFSPerformanceModel()
        let boundarySource = UUID()
        let boundarySession = UUID()
        boundaryDeliveredFinal.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 62_000_000_000,
            state: .disconnected,
            counters: [
                counter(
                    source: boundarySource, session: boundarySession,
                    read: 1_000, write: 2_000, transport: "rdma",
                    completedAtNanoseconds: 2_000_000_000,
                    isFinal: false).counter,
                counter(
                    source: boundarySource, session: boundarySession,
                    read: 1_050, write: 2_075, transport: "rdma",
                    completedAtNanoseconds: 2_000_000_000,
                    isFinal: true).counter,
            ],
            transports: [], detail: nil))
        check(
            boundaryDeliveredFinal.minute.link.readBytes == 50 &&
                boundaryDeliveredFinal.minute.link.writtenBytes == 75 &&
                boundaryDeliveredFinal.minute.link.points.count == 1 &&
                boundaryDeliveredFinal.minute.link.points[0].sampledAtNanoseconds ==
                    2_000_000_000 &&
                boundaryDeliveredFinal.minute.link.points[0].readBytesPerSecond == 0 &&
                boundaryDeliveredFinal.minute.link.points[0].writeBytesPerSecond == 0,
            "an equal-time final first delivered at 60 seconds remains visible with zero rates")
        boundaryDeliveredFinal.markPollingFailure(
            "poll delayed", sampledAtNanoseconds: 62_000_000_001)
        check(
            boundaryDeliveredFinal.minute.link.readBytes == 0 &&
                boundaryDeliveredFinal.minute.link.writtenBytes == 0 &&
                boundaryDeliveredFinal.minute.link.points.isEmpty,
            "a boundary-delivered final expires one nanosecond later")

        let beyondBoundaryFinal = RotorFSPerformanceModel()
        beyondBoundaryFinal.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 62_000_000_001,
            state: .disconnected,
            counters: [
                counter(
                    source: boundarySource, session: boundarySession,
                    read: 1_000, write: 2_000, transport: "rdma",
                    completedAtNanoseconds: 2_000_000_000,
                    isFinal: false).counter,
                counter(
                    source: boundarySource, session: boundarySession,
                    read: 1_050, write: 2_075, transport: "rdma",
                    completedAtNanoseconds: 2_000_000_000,
                    isFinal: true).counter,
            ],
            transports: [], detail: nil))
        check(
            beyondBoundaryFinal.minute.link.readBytes == 0 &&
                beyondBoundaryFinal.minute.link.writtenBytes == 0 &&
                beyondBoundaryFinal.minute.link.points.isEmpty,
            "a final first delivered beyond 60 seconds is excluded")

        let firstTrust = UUID()
        let secondTrust = UUID()
        let mixedActiveAndFinal = RotorFSPerformanceModel()
        mixedActiveAndFinal.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 100, write: 200, transport: "rdma",
                trustID: firstTrust)]))
        mixedActiveAndFinal.consume(sample(
            at: 3_000_000_000,
            counters: [
                counter(
                    source: secondSource, session: secondSession,
                    read: 0, write: 0, transport: "rdma",
                    completedAtNanoseconds: 1_500_000_000,
                    isFinal: false),
                counter(
                    source: secondSource, session: secondSession,
                    read: 50, write: 70, transport: "rdma",
                    completedAtNanoseconds: 2_000_000_000, isFinal: true),
                counter(
                    source: firstSource, session: firstSession,
                    read: 300, write: 500, transport: "rdma",
                    trustID: firstTrust),
            ]))
        check(
            mixedActiveAndFinal.state == .active &&
                mixedActiveAndFinal.readBytesPerSecond == 100 &&
                mixedActiveAndFinal.writeBytesPerSecond == 150 &&
                mixedActiveAndFinal.minute.link.readBytes == 250 &&
                mixedActiveAndFinal.minute.link.writtenBytes == 370 &&
                mixedActiveAndFinal.minute.link.points.map(\.sampledAtNanoseconds) == [
                    1_000_000_000, 2_000_000_000, 3_000_000_000,
                ] &&
                mixedActiveAndFinal.minute.link.points[1].readBytes == 50 &&
                mixedActiveAndFinal.minute.link.points[2].readBytes == 200,
            "mixed active and final counters separate current gauges from recent totals")
        check(
            mixedActiveAndFinal.ratesByTrust == [
                firstTrust: RotorFSPerformanceRate(
                    readBytesPerSecond: 100, writeBytesPerSecond: 150),
            ] && mixedActiveAndFinal.unattributedRate == .zero,
            "a checkpoint counter reaches the history but never a Mac's rate")

        let futureFinal = RotorFSPerformanceModel()
        futureFinal.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 1_000_000_000,
            state: .disconnected, counters: [], transports: [], detail: nil))
        futureFinal.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 2_000_000_000,
            state: .disconnected,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 500, write: 600, transport: "rdma",
                completedAtNanoseconds: 3_000_000_000,
                isFinal: true).counter],
            transports: [], detail: nil))
        check(
            futureFinal.state == .unavailable(
                "RotorFS returned invalid performance telemetry.") &&
                futureFinal.minute.link.readBytes == 0 &&
                futureFinal.minute.link.writtenBytes == 0,
            "a future completion timestamp is rejected without unsigned underflow")

        let collidingNamespaces = RotorFSPerformanceModel()
        collidingNamespaces.consume(sample(
            at: 1_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 100, write: 200, transport: "rdma",
                    kind: .connection),
                counter(
                    source: firstSource, session: secondSession,
                    read: 300, write: 400,
                    transport: "authenticated_tcp", kind: .share),
            ]))
        collidingNamespaces.consume(sample(
            at: 2_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 110, write: 220, transport: "rdma",
                    kind: .connection),
                counter(
                    source: firstSource, session: secondSession,
                    read: 330, write: 440,
                    transport: "authenticated_tcp", kind: .share),
            ]))
        check(
            collidingNamespaces.readBytesPerSecond == 40 &&
                collidingNamespaces.writeBytesPerSecond == 60,
            "share and connection UUID namespaces retain separate baselines")

        // Figures follow the person's locale; these checks pin the United
        // States' so they read the same on any Mac.
        RotorFSPerformanceUnits.$locale.withValue(Locale(identifier: "en_US")) {
            check(
                RotorFSPerformanceUnits.rate(1_000_000_000) == "1.00 GB/s" &&
                    RotorFSPerformanceUnits.rate(1_000_000) == "1.00 MB/s" &&
                    RotorFSPerformanceUnits.bytes(1_000_000_000) == "1.00 GB",
                "display units use defined decimal SI bytes")
            check(
                RotorFSPerformanceUnits.sharedScale(maximum: 7_260_000_000) ==
                    10_000_000_000,
                "read and write share one rounded gauge scale")
            check(
                RotorFSPerformanceUnits.rate(7_190_000_000) == "7.19 GB/s" &&
                    RotorFSPerformanceUnits.rate(512) == "512 B/s" &&
                    RotorFSPerformanceUnits.rate(203_400_000) == "203.40 MB/s" &&
                    RotorFSPerformanceUnits.compactRate(118_000_000) == "118 MB/s" &&
                    RotorFSPerformanceUnits.compactRate(512) == "512 B/s",
                "a rate prints two decimals, a compact rate three significant digits")
            check(
                RotorFSPerformanceUnits.compactRate(5_630_000_000) == "5.63 GB/s" &&
                    RotorFSPerformanceUnits.compactRate(12_400) == "12.4 kB/s" &&
                    RotorFSPerformanceUnits.rate(5_630_000_000) == "5.63 GB/s",
                "the menu and Monitoring's dials and rows share one compact rate of three significant digits; the Connections view and the chart keep two decimals")
            check(
                [0, 999, 1_000, 999_999, 1_000_000, 999_999_999, 1_000_000_000].map(
                    RotorFSPerformanceUnits.rate) ==
                    ["0 B/s", "999 B/s", "1.00 kB/s", "1,000.00 kB/s", "1.00 MB/s",
                     "1,000.00 MB/s", "1.00 GB/s"] &&
                    [0, 999, 1_000, 999_999, 1_000_000, 999_999_999, 1_000_000_000].map(
                        RotorFSPerformanceUnits.compactRate) ==
                        ["0 B/s", "999 B/s", "1.00 kB/s", "1.00 MB/s", "1.00 MB/s",
                         "1.00 GB/s", "1.00 GB/s"],
                "the two-decimal form changes unit where it always has, and the compact form keeps three significant digits across the edge: a rate that rounds to a thousand of one unit is one of the next")
            check(
                RotorFSPerformanceUnits.axisTicks(scale: 10_000_000_000) ==
                    [0, 2_500_000_000, 5_000_000_000, 7_500_000_000, 10_000_000_000] &&
                    RotorFSPerformanceUnits.axisTicks(scale: 2_000_000_000) ==
                        [0, 500_000_000, 1_000_000_000, 1_500_000_000, 2_000_000_000] &&
                    RotorFSPerformanceUnits.axisTicks(scale: 5_000_000) ==
                        [0, 1_000_000, 2_000_000, 3_000_000, 4_000_000, 5_000_000] &&
                    RotorFSPerformanceUnits.axisTicks(scale: 1_000_000) ==
                        [0, 250_000, 500_000, 750_000, 1_000_000],
                "the value axis cuts every shared scale into round ticks")
            check(
                RotorFSPerformanceUnits.axisTicks(scale: 10_000_000_000).map(
                    RotorFSPerformanceUnits.axisRate) ==
                    ["0", "2.5 GB/s", "5 GB/s", "7.5 GB/s", "10 GB/s"] &&
                    RotorFSPerformanceUnits.axisTicks(scale: 2_000_000_000).map(
                        RotorFSPerformanceUnits.axisRate) ==
                        ["0", "500 MB/s", "1 GB/s", "1.5 GB/s", "2 GB/s"] &&
                    RotorFSPerformanceUnits.axisRate(250_000) == "250 kB/s",
                "an axis tick prints its rate without trailing zeros")
        }
        RotorFSPerformanceUnits.$locale.withValue(Locale(identifier: "en_DE")) {
            check(
                RotorFSPerformanceUnits.rate(7_190_000_000) == "7,19 GB/s" &&
                    RotorFSPerformanceUnits.compactRate(12_400) == "12,4 kB/s" &&
                    RotorFSPerformanceUnits.rate(999_999) == "1.000,00 kB/s" &&
                    RotorFSPerformanceUnits.axisRate(2_500_000_000) == "2,5 GB/s" &&
                    RotorFSPerformanceUnits.bytes(5_891_930_000_000) == "5,89 TB",
                "rates and sizes take the locale's decimal and grouping separators")
        }

        let perTrust = RotorFSPerformanceModel()
        perTrust.consume(sample(
            at: 1_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 1_000, write: 2_000, transport: "rdma",
                    trustID: firstTrust),
                counter(
                    source: secondSource, session: secondSession,
                    read: 5_000, write: 6_000, transport: "rdma",
                    trustID: secondTrust),
            ]))
        check(
            perTrust.ratesByTrust == [
                firstTrust: .zero, secondTrust: .zero,
            ] && perTrust.unattributedRate == .zero,
            "a fresh baseline lists each attributed Mac at zero")
        perTrust.consume(sample(
            at: 3_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 1_200, write: 2_400, transport: "rdma",
                    trustID: firstTrust),
                counter(
                    source: secondSource, session: secondSession,
                    read: 5_600, write: 6_800, transport: "rdma",
                    trustID: secondTrust),
            ]))
        check(
            perTrust.ratesByTrust == [
                firstTrust: RotorFSPerformanceRate(
                    readBytesPerSecond: 100, writeBytesPerSecond: 200),
                secondTrust: RotorFSPerformanceRate(
                    readBytesPerSecond: 300, writeBytesPerSecond: 400),
            ] &&
                perTrust.unattributedRate == .zero &&
                perTrust.readBytesPerSecond == 400 &&
                perTrust.writeBytesPerSecond == 600,
            "per-Mac rates split the link aggregate exactly")

        // The same split over the window, kept per Mac: each Mac's line is
        // its own counters, and the link's is still every counter, second
        // for second.
        let firstLine = perTrust.minute.byTrust[firstTrust]?.points ?? []
        let secondLine = perTrust.minute.byTrust[secondTrust]?.points ?? []
        check(
            firstLine.count == 2 && secondLine.count == 2 &&
                firstLine.last?.readBytesPerSecond == 100 &&
                firstLine.last?.writeBytesPerSecond == 200 &&
                firstLine.last?.readBytes == 200 &&
                firstLine.last?.writtenBytes == 400 &&
                secondLine.last?.readBytesPerSecond == 300 &&
                secondLine.last?.writeBytesPerSecond == 400 &&
                secondLine.last?.readBytes == 600 &&
                secondLine.last?.writtenBytes == 800 &&
                perTrust.minute.link.points.last?.readBytesPerSecond == 400 &&
                perTrust.minute.link.points.last?.writeBytesPerSecond == 600 &&
                perTrust.minute.link.points.last?.readBytes == 800 &&
                perTrust.minute.link.points.last?.writtenBytes == 1_200,
            "a Mac's history is its own counters, and the link's is every counter")
        check(
            perTrust.minute.byTrust[firstTrust]?.peak == 200 &&
                perTrust.minute.byTrust[secondTrust]?.peak == 400 &&
                perTrust.minute.link.peak == 600 &&
                perTrust.minute.byTrust[UUID()] == nil,
            "a Mac's peak is its own, not the link's")

        let sharedShare = RotorFSPerformanceModel()
        sharedShare.consume(sample(
            at: 1_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 0, write: 0, transport: "rdma", kind: .share),
                counter(
                    source: secondSource, session: secondSession,
                    read: 0, write: 0, transport: "rdma",
                    trustID: firstTrust),
            ]))
        sharedShare.consume(sample(
            at: 2_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 700, write: 800, transport: "rdma", kind: .share),
                counter(
                    source: secondSource, session: secondSession,
                    read: 10, write: 20, transport: "rdma",
                    trustID: firstTrust),
            ]))
        check(
            sharedShare.ratesByTrust == [
                firstTrust: RotorFSPerformanceRate(
                    readBytesPerSecond: 10, writeBytesPerSecond: 20),
            ] &&
                sharedShare.unattributedRate == RotorFSPerformanceRate(
                    readBytesPerSecond: 700, writeBytesPerSecond: 800) &&
                sharedShare.readBytesPerSecond == 710 &&
                sharedShare.writeBytesPerSecond == 820,
            "a share with two sessions reaches the aggregate but no Mac")
        check(
            sharedShare.minute.byTrust.count == 1 &&
                sharedShare.minute.byTrust[firstTrust]?.points.last?
                    .readBytesPerSecond == 10 &&
                sharedShare.minute.link.points.last?.readBytesPerSecond == 710,
            "a share serving two Macs reaches the link's history and no Mac's")

        // A recorded checkpoint names no Mac, even where the counter that
        // carries it does: the bytes up to a change of owner count in the
        // link's total and in no Mac's, like every byte no Mac owns.
        let checkpointed = RotorFSPerformanceModel()
        checkpointed.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 1_000_000_000,
            state: .disconnected, counters: [], transports: [], detail: nil))
        checkpointed.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 2_000_000_000,
            state: .disconnected,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 0, write: 0, transport: "rdma",
                    completedAtNanoseconds: 1_000_000_000,
                    trustID: firstTrust).counter,
                counter(
                    source: firstSource, session: firstSession,
                    read: 900, write: 400, transport: "rdma",
                    completedAtNanoseconds: 2_000_000_000, isFinal: true,
                    trustID: firstTrust).counter,
            ],
            transports: [], detail: nil))
        check(
            checkpointed.minute.link.points.last?.readBytesPerSecond == 900 &&
                checkpointed.minute.link.points.last?.writeBytesPerSecond == 400 &&
                checkpointed.minute.byTrust.isEmpty,
            "the bytes a checkpoint closes stay the link's and reach no Mac's line")

        // One Mac's source ends and comes back while the other carries on:
        // the boundary belongs to the line of the Mac that re-baselined.
        let reconnectedMac = RotorFSPerformanceModel()
        reconnectedMac.consume(sample(
            at: 1_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 0, write: 0, transport: "rdma", kind: .share,
                    trustID: firstTrust),
                counter(
                    source: secondSource, session: secondSession,
                    read: 0, write: 0, transport: "rdma",
                    trustID: secondTrust),
            ]))
        reconnectedMac.consume(sample(
            at: 2_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 100, write: 200, transport: "rdma", kind: .share,
                    completedAtNanoseconds: 2_000_000_000, isFinal: true),
                counter(
                    source: secondSource, session: secondSession,
                    read: 100, write: 100, transport: "rdma",
                    trustID: secondTrust),
            ]))
        reconnectedMac.consume(sample(
            at: 3_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 400, write: 600, transport: "rdma", kind: .share,
                    trustID: firstTrust),
                counter(
                    source: secondSource, session: secondSession,
                    read: 200, write: 200, transport: "rdma",
                    trustID: secondTrust),
            ]))
        check(
            reconnectedMac.minute.byTrust[firstTrust]?.points.last?.beginsEpoch == true &&
                (reconnectedMac.minute.byTrust[secondTrust]?.points ?? [])
                    .allSatisfy({ !$0.beginsEpoch }) &&
                reconnectedMac.minute.link.points.last?.beginsEpoch == false,
            "a Mac's reconnection breaks its own line and no one else's")

        // A disconnection a minute later ages every contribution out of
        // the window: the link keeps the zero it records for itself, and
        // no Mac is left with a line of its own.
        reconnectedMac.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 200_000_000_000,
            state: .disconnected, counters: [], transports: [], detail: nil))
        check(
            reconnectedMac.minute.byTrust.isEmpty &&
                reconnectedMac.minute.link.points.count == 1 &&
                reconnectedMac.minute.byTrust[firstTrust] == nil,
            "a window every Mac has aged out of leaves no Mac a line")


        let rebaselined = RotorFSPerformanceModel()
        rebaselined.consume(sample(
            at: 1_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 100, write: 100, transport: "rdma",
                    trustID: firstTrust),
                counter(
                    source: secondSource, session: secondSession,
                    read: 100, write: 100, transport: "rdma",
                    trustID: secondTrust),
            ]))
        rebaselined.consume(sample(
            at: 2_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: resetSession,
                    read: 5, write: 5, transport: "rdma",
                    trustID: firstTrust),
                counter(
                    source: secondSource, session: secondSession,
                    read: 150, write: 160, transport: "rdma",
                    trustID: secondTrust),
            ]))
        check(
            rebaselined.ratesByTrust == [
                firstTrust: .zero,
                secondTrust: RotorFSPerformanceRate(
                    readBytesPerSecond: 50, writeBytesPerSecond: 60),
            ] &&
                rebaselined.readBytesPerSecond == 50 &&
                rebaselined.writeBytesPerSecond == 60,
            "a new session on one Mac re-baselines that Mac alone")
        rebaselined.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 3_000_000_000,
            state: .disconnected, counters: [], transports: [], detail: nil))
        check(
            rebaselined.ratesByTrust.isEmpty &&
                rebaselined.unattributedRate == .zero,
            "disconnect clears the per-Mac rates with the gauges")

        let ownershipNarrowed = RotorFSPerformanceModel()
        ownershipNarrowed.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 100, write: 100, transport: "rdma", kind: .share)]))
        ownershipNarrowed.consume(sample(
            at: 2_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 700, write: 800, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        check(
            ownershipNarrowed.state == .idle &&
                ownershipNarrowed.ratesByTrust == [firstTrust: .zero] &&
                ownershipNarrowed.unattributedRate == .zero &&
                ownershipNarrowed.readBytesPerSecond == 0 &&
                ownershipNarrowed.writeBytesPerSecond == 0 &&
                ownershipNarrowed.minute.link.readBytes == 0 &&
                ownershipNarrowed.minute.link.writtenBytes == 0,
            "a share narrowing from several sessions to one Mac re-baselines instead of charging that Mac for the shared interval")
        ownershipNarrowed.consume(sample(
            at: 3_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 750, write: 860, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        check(
            ownershipNarrowed.ratesByTrust == [
                firstTrust: RotorFSPerformanceRate(
                    readBytesPerSecond: 50, writeBytesPerSecond: 60),
            ] &&
                ownershipNarrowed.readBytesPerSecond == 50 &&
                ownershipNarrowed.writeBytesPerSecond == 60 &&
                ownershipNarrowed.minute.link.readBytes == 50 &&
                ownershipNarrowed.minute.link.writtenBytes == 60,
            "the next same-owner sample charges the sole Mac exactly")

        let ownerChanged = RotorFSPerformanceModel()
        ownerChanged.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 0, write: 0, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        ownerChanged.consume(sample(
            at: 2_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 100, write: 200, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        ownerChanged.consume(sample(
            at: 3_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 1_000, write: 2_000, transport: "rdma", kind: .share,
                trustID: secondTrust)]))
        check(
            ownerChanged.state == .idle &&
                ownerChanged.ratesByTrust == [secondTrust: .zero] &&
                ownerChanged.unattributedRate == .zero &&
                ownerChanged.readBytesPerSecond == 0 &&
                ownerChanged.writeBytesPerSecond == 0 &&
                ownerChanged.minute.link.readBytes == 100 &&
                ownerChanged.minute.link.writtenBytes == 200 &&
                ownerChanged.minute.link.points.allSatisfy({ !$0.beginsEpoch }),
            "a share whose sole session moves to another Mac re-baselines instead of charging the new Mac for the old interval, and the link's history runs on through it")
        ownerChanged.consume(sample(
            at: 4_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 1_010, write: 2_020, transport: "rdma", kind: .share,
                trustID: secondTrust)]))
        check(
            ownerChanged.ratesByTrust == [
                secondTrust: RotorFSPerformanceRate(
                    readBytesPerSecond: 10, writeBytesPerSecond: 20),
            ] &&
                ownerChanged.readBytesPerSecond == 10 &&
                ownerChanged.writeBytesPerSecond == 20 &&
                ownerChanged.minute.link.readBytes == 110 &&
                ownerChanged.minute.link.writtenBytes == 220,
            "the next same-owner sample charges the new Mac exactly")

        let widened = RotorFSPerformanceModel()
        widened.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 0, write: 0, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        widened.consume(sample(
            at: 2_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 100, write: 200, transport: "rdma", kind: .share)]))
        check(
            widened.ratesByTrust.isEmpty &&
                widened.unattributedRate == .zero &&
                widened.readBytesPerSecond == 0 &&
                widened.minute.link.readBytes == 0,
            "a share widening from one Mac to several re-baselines its unattributed rate")

        let checkpointThenOwned = RotorFSPerformanceModel()
        checkpointThenOwned.consume(sample(
            at: 2_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 0, write: 0, transport: "rdma",
                    completedAtNanoseconds: 1_500_000_000,
                    isFinal: false),
                counter(
                    source: firstSource, session: firstSession,
                    read: 100, write: 200, transport: "rdma",
                    trustID: firstTrust),
            ]))
        check(
            checkpointThenOwned.ratesByTrust == [
                firstTrust: RotorFSPerformanceRate(
                    readBytesPerSecond: 200, writeBytesPerSecond: 400),
            ] &&
                checkpointThenOwned.readBytesPerSecond == 200 &&
                checkpointThenOwned.minute.link.readBytes == 100,
            "a recorded checkpoint names no Mac, so the first live counter continues from it")

        // A share owned by one Mac at both samples that passed through two
        // Macs in between: the Agent records a checkpoint at each change
        // of the session set, so the shared interval never reaches A.
        let ownerCycledThroughShared = RotorFSPerformanceModel()
        ownerCycledThroughShared.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 0, write: 0, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        ownerCycledThroughShared.consume(sample(
            at: 2_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 300, write: 500, transport: "rdma", kind: .share,
                    completedAtNanoseconds: 1_750_000_000,
                    isFinal: false),
                counter(
                    source: firstSource, session: firstSession,
                    read: 100, write: 200, transport: "rdma", kind: .share,
                    completedAtNanoseconds: 1_250_000_000,
                    isFinal: false),
                counter(
                    source: firstSource, session: firstSession,
                    read: 400, write: 600, transport: "rdma", kind: .share,
                    trustID: firstTrust),
            ]))
        check(
            ownerCycledThroughShared.state == .active &&
                ownerCycledThroughShared.ratesByTrust == [
                    firstTrust: RotorFSPerformanceRate(
                        readBytesPerSecond: 400, writeBytesPerSecond: 400),
                ] &&
                ownerCycledThroughShared.unattributedRate == .zero &&
                ownerCycledThroughShared.readBytesPerSecond == 400 &&
                ownerCycledThroughShared.writeBytesPerSecond == 400 &&
                ownerCycledThroughShared.minute.link.readBytes == 400 &&
                ownerCycledThroughShared.minute.link.writtenBytes == 600 &&
                ownerCycledThroughShared.minute.link.points.count == 2 &&
                ownerCycledThroughShared.minute.link.points[0].readBytes == 300 &&
                ownerCycledThroughShared.minute.link.points[0].writtenBytes == 500 &&
                ownerCycledThroughShared.minute.link.points[0].readBytesPerSecond == 400 &&
                ownerCycledThroughShared.minute.link.points[1].readBytes == 100 &&
                ownerCycledThroughShared.minute.link.points[1].readBytesPerSecond == 400,
            "a share that passed from one Mac through several and back within one interval charges that Mac only from the last checkpoint, while every segment reaches the aggregate history")

        // The same Mac at both samples, with another Mac alone in between:
        // two sessions ended and two began, so two final and two baseline
        // checkpoints arrive in one sample.
        let ownerCycledThroughOther = RotorFSPerformanceModel()
        ownerCycledThroughOther.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 0, write: 0, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        ownerCycledThroughOther.consume(sample(
            at: 2_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 100, write: 200, transport: "rdma", kind: .share,
                    completedAtNanoseconds: 1_250_000_000,
                    isFinal: true),
                counter(
                    source: firstSource, session: firstSession,
                    read: 100, write: 200, transport: "rdma", kind: .share,
                    completedAtNanoseconds: 1_500_000_000,
                    isFinal: false),
                counter(
                    source: firstSource, session: firstSession,
                    read: 300, write: 500, transport: "rdma", kind: .share,
                    completedAtNanoseconds: 1_750_000_000,
                    isFinal: true),
                counter(
                    source: firstSource, session: firstSession,
                    read: 300, write: 500, transport: "rdma", kind: .share,
                    completedAtNanoseconds: 1_875_000_000,
                    isFinal: false),
                counter(
                    source: firstSource, session: firstSession,
                    read: 400, write: 600, transport: "rdma", kind: .share,
                    trustID: firstTrust),
            ]))
        check(
            ownerCycledThroughOther.state == .active &&
                ownerCycledThroughOther.ratesByTrust == [
                    firstTrust: RotorFSPerformanceRate(
                        readBytesPerSecond: 800, writeBytesPerSecond: 800),
                ] &&
                ownerCycledThroughOther.unattributedRate == .zero &&
                ownerCycledThroughOther.readBytesPerSecond == 800 &&
                ownerCycledThroughOther.writeBytesPerSecond == 800 &&
                ownerCycledThroughOther.minute.link.readBytes == 400 &&
                ownerCycledThroughOther.minute.link.writtenBytes == 600 &&
                ownerCycledThroughOther.minute.link.points.count == 2 &&
                ownerCycledThroughOther.minute.link.points[0].readBytes == 300 &&
                ownerCycledThroughOther.minute.link.points[0].writtenBytes == 500 &&
                ownerCycledThroughOther.minute.link.points[1].readBytes == 100 &&
                ownerCycledThroughOther.minute.link.points[1].writtenBytes == 100,
            "a share that passed from one Mac to another and back within one interval charges the first Mac only from its new session's checkpoint; the other Mac's bytes reach the aggregate history alone")

        // One Mac hands the share to another within the interval: the new
        // owner is charged from its own checkpoint, and the bytes before it
        // are the aggregate's.
        let ownerHandedOver = RotorFSPerformanceModel()
        ownerHandedOver.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 0, write: 0, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        ownerHandedOver.consume(sample(
            at: 2_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 100, write: 200, transport: "rdma", kind: .share,
                    completedAtNanoseconds: 1_500_000_000,
                    isFinal: true),
                counter(
                    source: firstSource, session: firstSession,
                    read: 100, write: 200, transport: "rdma", kind: .share,
                    completedAtNanoseconds: 1_750_000_000,
                    isFinal: false),
                counter(
                    source: firstSource, session: firstSession,
                    read: 150, write: 300, transport: "rdma", kind: .share,
                    trustID: secondTrust),
            ]))
        check(
            ownerHandedOver.ratesByTrust == [
                secondTrust: RotorFSPerformanceRate(
                    readBytesPerSecond: 200, writeBytesPerSecond: 400),
            ] &&
                ownerHandedOver.readBytesPerSecond == 200 &&
                ownerHandedOver.minute.link.readBytes == 150 &&
                ownerHandedOver.minute.link.writtenBytes == 300,
            "a share handed from one Mac to another within one interval charges the new Mac from its checkpoint and keeps the old Mac's bytes in the aggregate")

        // A checkpoint older than the history window still re-baselines but
        // records nothing, and the live counter's interval past the window
        // records nothing either.
        let staleCheckpoint = RotorFSPerformanceModel()
        staleCheckpoint.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 0, write: 0, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        staleCheckpoint.consume(sample(
            at: 62_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 100, write: 200, transport: "rdma", kind: .share,
                    completedAtNanoseconds: 1_500_000_000,
                    isFinal: false),
                counter(
                    source: firstSource, session: firstSession,
                    read: 400, write: 600, transport: "rdma", kind: .share,
                    trustID: firstTrust),
            ]))
        check(
            staleCheckpoint.state == .idle &&
                staleCheckpoint.ratesByTrust == [firstTrust: .zero] &&
                staleCheckpoint.readBytesPerSecond == 0 &&
                staleCheckpoint.minute.link.readBytes == 0 &&
                staleCheckpoint.minute.link.writtenBytes == 0,
            "a checkpoint older than the history window is ignored")

        // The final checkpoint was consumed and the new epoch's baseline
        // checkpoint never reached the App: the returning share's page
        // could not be read at the sample that should have carried it, so
        // that sample reported the share unavailable and kept the
        // checkpoints it held. The next live counter carries the same
        // source and session with larger counters: nothing bridges the
        // ended epoch into it, so the interval is re-baselined, and the
        // sample after that is measured from the re-baseline alone.
        let endedThenLive = RotorFSPerformanceModel()
        endedThenLive.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 0, write: 0, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        endedThenLive.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 2_000_000_000,
            state: .disconnected,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 100, write: 200, transport: "rdma", kind: .share,
                completedAtNanoseconds: 1_500_000_000,
                isFinal: true).counter],
            transports: [], detail: nil))
        check(
            endedThenLive.state == .disconnected &&
                endedThenLive.minute.link.readBytes == 100 &&
                endedThenLive.minute.link.writtenBytes == 200 &&
                endedThenLive.minute.link.points.count == 1 &&
                endedThenLive.minute.link.points[0].sampledAtNanoseconds ==
                    1_500_000_000 &&
                endedThenLive.minute.link.points[0].readBytesPerSecond == 200,
            "the final checkpoint's segment reaches the history before the checkpoint is lost")
        endedThenLive.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 3_000_000_000,
            state: .unavailable, counters: [], transports: ["rdma"],
            detail: "Performance telemetry is unavailable for Renders."))
        let endedHistory = endedThenLive.minute.link.points
        endedThenLive.consume(sample(
            at: 4_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 400, write: 600, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        check(
            endedThenLive.state == .idle &&
                endedThenLive.readBytesPerSecond == 0 &&
                endedThenLive.writeBytesPerSecond == 0 &&
                endedThenLive.ratesByTrust == [firstTrust: .zero] &&
                endedThenLive.unattributedRate == .zero &&
                endedThenLive.minute.link.readBytes == 100 &&
                endedThenLive.minute.link.writtenBytes == 200 &&
                endedThenLive.minute.link.points.count == endedHistory.count + 1 &&
                endedThenLive.minute.link.points.last?.sampledAtNanoseconds ==
                    4_000_000_000 &&
                endedThenLive.minute.link.points.last?.readBytes == 0 &&
                endedThenLive.minute.link.points.last?.writtenBytes == 0 &&
                endedThenLive.minute.link.points.last?.readBytesPerSecond == 0 &&
                endedThenLive.minute.link.points.last?.writeBytesPerSecond == 0 &&
                endedThenLive.minute.link.points.last?.beginsEpoch == true &&
                endedThenLive.minute.link.points.dropLast().allSatisfy({
                    !$0.beginsEpoch
                }),
            "an ended source never bridges into a later live counter: the same source and session re-baseline with no delta, no rate, and no history bytes, and the re-baselined point begins a new epoch")
        endedThenLive.consume(sample(
            at: 5_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 450, write: 675, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        check(
            endedThenLive.state == .active &&
                endedThenLive.ratesByTrust == [
                    firstTrust: RotorFSPerformanceRate(
                        readBytesPerSecond: 50, writeBytesPerSecond: 75),
                ] &&
                endedThenLive.unattributedRate == .zero &&
                endedThenLive.readBytesPerSecond == 50 &&
                endedThenLive.writeBytesPerSecond == 75 &&
                endedThenLive.minute.link.readBytes == 150 &&
                endedThenLive.minute.link.writtenBytes == 275 &&
                endedThenLive.minute.link.points.last?.readBytes == 50 &&
                endedThenLive.minute.link.points.last?.readBytesPerSecond == 50 &&
                endedThenLive.minute.link.points.last?.beginsEpoch == false,
            "the sample after the re-baseline is measured from the re-baseline alone, and continues its epoch")

        // A capture failure discards the checkpoints the Agent was
        // holding, so a share that changed hands and changed back between
        // two samples — its Mac, then its Mac and another, then its Mac
        // alone — leaves no record of the change at all. The sample says
        // the checkpoints are gone, so the counter that follows
        // re-baselines instead of charging the other Mac's bytes to the
        // one that survived the interval. The link never stopped, so the
        // point continues the run rather than beginning an epoch.
        let discardedCheckpoints = RotorFSPerformanceModel()
        discardedCheckpoints.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 1_000, write: 2_000, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        discardedCheckpoints.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 2_000_000_000,
            state: .unavailable, counters: [], transports: ["rdma"],
            detail: "A RotorFS data plane did not provide its performance counters at a session change.",
            discardedCheckpoints: true))
        discardedCheckpoints.consume(sample(
            at: 3_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 5_000, write: 8_000, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        check(
            discardedCheckpoints.state == .idle &&
                discardedCheckpoints.readBytesPerSecond == 0 &&
                discardedCheckpoints.writeBytesPerSecond == 0 &&
                discardedCheckpoints.ratesByTrust == [firstTrust: .zero] &&
                discardedCheckpoints.unattributedRate == .zero &&
                discardedCheckpoints.minute.link.readBytes == 0 &&
                discardedCheckpoints.minute.link.writtenBytes == 0 &&
                discardedCheckpoints.minute.link.points.last?.sampledAtNanoseconds ==
                    3_000_000_000 &&
                discardedCheckpoints.minute.link.points.last?.readBytes == 0 &&
                discardedCheckpoints.minute.link.points.allSatisfy({
                    !$0.beginsEpoch
                }),
            "a sample whose checkpoints the Agent discarded strands every baseline: the counter after it re-baselines, charges nobody for the interval, and breaks no run")
        discardedCheckpoints.consume(sample(
            at: 4_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 5_500, write: 8_400, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        check(
            discardedCheckpoints.state == .active &&
                discardedCheckpoints.ratesByTrust == [
                    firstTrust: RotorFSPerformanceRate(
                        readBytesPerSecond: 500, writeBytesPerSecond: 400),
                ] &&
                discardedCheckpoints.minute.link.readBytes == 500 &&
                discardedCheckpoints.minute.link.writtenBytes == 400,
            "the interval after the discarded checkpoints is measured from the re-baseline alone")

        // The other unavailable samples keep what the Agent held, so they
        // are no break at all: the counters that follow them measure the
        // bytes that moved across them, as they do across a failed poll.
        let keptCheckpoints = RotorFSPerformanceModel()
        keptCheckpoints.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 1_000, write: 2_000, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        keptCheckpoints.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 2_000_000_000,
            state: .unavailable, counters: [], transports: ["rdma"],
            detail: "Performance telemetry is unavailable for Renders."))
        keptCheckpoints.consume(sample(
            at: 3_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 5_000, write: 8_000, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        check(
            keptCheckpoints.state == .active &&
                keptCheckpoints.ratesByTrust == [
                    firstTrust: RotorFSPerformanceRate(
                        readBytesPerSecond: 2_000,
                        writeBytesPerSecond: 3_000),
                ] &&
                keptCheckpoints.minute.link.readBytes == 4_000 &&
                keptCheckpoints.minute.link.writtenBytes == 6_000 &&
                keptCheckpoints.minute.link.points.allSatisfy({ !$0.beginsEpoch }),
            "an unavailable sample that kept its checkpoints is no break: the counter after it measures the bytes that moved across it")

        // Only a snapshot that reports nothing discards the checkpoints
        // the Agent was holding, so the flag on any other state is a
        // sample no Agent could have written. It is refused with every
        // other broken contract rather than silently stranding the
        // baselines the measurement rests on.
        let impossibleDiscard = RotorFSPerformanceModel()
        impossibleDiscard.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 1_000, write: 2_000, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        impossibleDiscard.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 2_000_000_000,
            state: .available,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 3_000, write: 4_000, transport: "rdma", kind: .share,
                trustID: firstTrust).counter],
            transports: ["rdma"], detail: nil,
            discardedCheckpoints: true))
        check(
            impossibleDiscard.state == .unavailable(
                "RotorFS returned invalid performance telemetry.") &&
                impossibleDiscard.readBytesPerSecond == 0 &&
                impossibleDiscard.ratesByTrust.isEmpty,
            "a sample that claims discarded checkpoints while reporting counters is refused, not applied")
        impossibleDiscard.consume(sample(
            at: 3_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 3_000, write: 4_000, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        check(
            impossibleDiscard.state == .active &&
                impossibleDiscard.ratesByTrust == [
                    firstTrust: RotorFSPerformanceRate(
                        readBytesPerSecond: 1_000,
                        writeBytesPerSecond: 1_000),
                ],
            "the refused sample stranded no baseline: the next counter is measured from the one before it")

        // The same loss within one sample: a final followed by the live
        // counter of the same source and session, with no baseline
        // checkpoint between them.
        let endedThenLiveTogether = RotorFSPerformanceModel()
        endedThenLiveTogether.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 0, write: 0, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        endedThenLiveTogether.consume(sample(
            at: 3_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 100, write: 200, transport: "rdma", kind: .share,
                    completedAtNanoseconds: 2_000_000_000,
                    isFinal: true),
                counter(
                    source: firstSource, session: firstSession,
                    read: 400, write: 600, transport: "rdma", kind: .share,
                    trustID: firstTrust),
            ]))
        check(
            endedThenLiveTogether.state == .idle &&
                endedThenLiveTogether.readBytesPerSecond == 0 &&
                endedThenLiveTogether.writeBytesPerSecond == 0 &&
                endedThenLiveTogether.ratesByTrust == [firstTrust: .zero] &&
                endedThenLiveTogether.minute.link.readBytes == 100 &&
                endedThenLiveTogether.minute.link.writtenBytes == 200 &&
                endedThenLiveTogether.minute.link.points.count == 3 &&
                endedThenLiveTogether.minute.link.points[1].sampledAtNanoseconds ==
                    2_000_000_000 &&
                endedThenLiveTogether.minute.link.points[1].readBytes == 100 &&
                endedThenLiveTogether.minute.link.points[1].readBytesPerSecond == 100 &&
                endedThenLiveTogether.minute.link.points[2].sampledAtNanoseconds ==
                    3_000_000_000 &&
                endedThenLiveTogether.minute.link.points[2].readBytes == 0 &&
                endedThenLiveTogether.minute.link.points[2].readBytesPerSecond == 0 &&
                !endedThenLiveTogether.minute.link.points[1].beginsEpoch &&
                endedThenLiveTogether.minute.link.points[2].beginsEpoch,
            "a final delivered with a live counter of the same session, and no checkpoint between them, keeps the final's segment and re-baselines the live counter into a new epoch")

        // The same pair inside one second: the old epoch's final lands at
        // 2.0 s and the returning session's live counter at 2.5 s, so one
        // point carries both. The final's segment carries on the run
        // before it but ends there, so it does not vote the second's
        // epoch away, and the chart breaks before the reconnection
        // instead of drawing a line across it.
        let returnedInsideTheFinalSecond = RotorFSPerformanceModel()
        returnedInsideTheFinalSecond.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 0, write: 0, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        returnedInsideTheFinalSecond.consume(sample(
            at: 2_500_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 100, write: 200, transport: "rdma", kind: .share,
                    completedAtNanoseconds: 2_000_000_000,
                    isFinal: true),
                counter(
                    source: firstSource, session: firstSession,
                    read: 400, write: 600, transport: "rdma", kind: .share,
                    trustID: firstTrust),
            ]))
        check(
            returnedInsideTheFinalSecond.state == .idle &&
                returnedInsideTheFinalSecond.readBytesPerSecond == 0 &&
                returnedInsideTheFinalSecond.minute.link.points.count == 2 &&
                !returnedInsideTheFinalSecond.minute.link.points[0].beginsEpoch &&
                returnedInsideTheFinalSecond.minute.link.points[1]
                    .sampledAtNanoseconds == 2_500_000_000 &&
                returnedInsideTheFinalSecond.minute.link.points[1].readBytes == 100 &&
                returnedInsideTheFinalSecond.minute.link.points[1]
                    .readBytesPerSecond == 100 &&
                returnedInsideTheFinalSecond.minute.link.points[1]
                    .writeBytesPerSecond == 200 &&
                returnedInsideTheFinalSecond.minute.link.points[1].beginsEpoch,
            "a session that returns inside the same second as the old epoch's final begins that second's epoch, keeping the final's own segment in it")
        // The Mac's own minute carries the same boundary: the final's
        // bytes are the link's, so only the live contribution reaches it.
        check(
            returnedInsideTheFinalSecond.minute.byTrust[firstTrust]?.points.last?
                .beginsEpoch == true,
            "the returning Mac's own history begins its epoch in that second too")
        returnedInsideTheFinalSecond.consume(sample(
            at: 3_500_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 500, write: 700, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        check(
            returnedInsideTheFinalSecond.minute.link.points.count == 3 &&
                returnedInsideTheFinalSecond.minute.link.points[2].readBytes == 100 &&
                !returnedInsideTheFinalSecond.minute.link.points[2].beginsEpoch,
            "the second after it continues the epoch the reconnection opened")

        // A whole connection inside one second — its epoch opened by the
        // checkpoint of a session that follows a final one, and closed by
        // its own final — still begins that second's epoch: a final votes
        // no epoch away, but it carries one it opened itself.
        let wholeSessionInOneSecond = RotorFSPerformanceModel()
        wholeSessionInOneSecond.consume(sample(
            at: 1_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 0, write: 0, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        wholeSessionInOneSecond.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 2_000_000_000,
            state: .disconnected,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 100, write: 200, transport: "rdma", kind: .share,
                completedAtNanoseconds: 1_500_000_000,
                isFinal: true).counter],
            transports: [], detail: nil))
        wholeSessionInOneSecond.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 4_000_000_000,
            state: .disconnected,
            counters: [
                counter(
                    source: firstSource, session: secondSession,
                    read: 0, write: 0, transport: "rdma", kind: .share,
                    completedAtNanoseconds: 3_200_000_000,
                    isFinal: false).counter,
                counter(
                    source: firstSource, session: secondSession,
                    read: 300, write: 400, transport: "rdma", kind: .share,
                    completedAtNanoseconds: 3_800_000_000,
                    isFinal: true).counter,
            ],
            transports: [], detail: nil))
        check(
            wholeSessionInOneSecond.minute.link.points.count == 2 &&
                !wholeSessionInOneSecond.minute.link.points[0].beginsEpoch &&
                wholeSessionInOneSecond.minute.link.points[1]
                    .sampledAtNanoseconds == 3_800_000_000 &&
                wholeSessionInOneSecond.minute.link.points[1].readBytes == 300 &&
                wholeSessionInOneSecond.minute.link.points[1].beginsEpoch,
            "a session that connected and ended inside one second begins that second's epoch from its own checkpoint")

        // An unobserved link drops and comes back between two five-second
        // checks: the final checkpoint lands at second 1 and the next live
        // counter at second 5. Four seconds is inside the chart's gap
        // threshold, so only the epoch flag keeps the two epochs apart.
        let reconnected = RotorFSPerformanceModel()
        reconnected.consume(sample(
            at: 500_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 0, write: 0, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        reconnected.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 1_000_000_000,
            state: .disconnected,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 1_000, write: 2_000, transport: "rdma", kind: .share,
                completedAtNanoseconds: 1_000_000_000,
                isFinal: true).counter],
            transports: [], detail: nil))
        reconnected.consume(sample(
            at: 5_000_000_000,
            counters: [counter(
                source: firstSource, session: secondSession,
                read: 0, write: 0, transport: "rdma", kind: .share,
                trustID: secondTrust)]))
        check(
            reconnected.minute.link.points.count == 3 &&
                reconnected.minute.link.points[1].sampledAtNanoseconds ==
                    1_000_000_000 &&
                reconnected.minute.link.points[1].readBytes == 1_000 &&
                !reconnected.minute.link.points[0].beginsEpoch &&
                !reconnected.minute.link.points[1].beginsEpoch &&
                reconnected.minute.link.points[2].sampledAtNanoseconds ==
                    5_000_000_000 &&
                reconnected.minute.link.points[2].beginsEpoch,
            "a session that begins after the link reported nothing connected opens a new epoch, four seconds after the final checkpoint of the last one")
        reconnected.consume(sample(
            at: 6_000_000_000,
            counters: [counter(
                source: firstSource, session: secondSession,
                read: 300, write: 400, transport: "rdma", kind: .share,
                trustID: secondTrust)]))
        reconnected.consume(sample(
            at: 7_000_000_000,
            counters: [counter(
                source: firstSource, session: secondSession,
                read: 600, write: 800, transport: "rdma", kind: .share,
                trustID: secondTrust)]))
        check(
            reconnected.minute.link.points.count == 5 &&
                reconnected.minute.link.points[3].readBytesPerSecond == 300 &&
                reconnected.minute.link.points[4].readBytesPerSecond == 300 &&
                reconnected.minute.link.points.filter({ $0.beginsEpoch }).count == 1,
            "a continuous series never begins an epoch: the one boundary is the point that followed the downtime")

        // The plainest disconnect the Agent reports: nothing connected and
        // no counters at all. It reports that whenever nothing is active,
        // and it drops a connection out of its active set with no final
        // checkpoint, so no `.ended` baseline marks this boundary — only
        // the sample that said the link was gone.
        let silentDrop = RotorFSPerformanceModel()
        silentDrop.consume(sample(
            at: 500_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 0, write: 0, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        silentDrop.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 1_000_000_000, state: .disconnected,
            counters: [], transports: [], detail: nil))
        silentDrop.consume(sample(
            at: 5_000_000_000,
            counters: [counter(
                source: firstSource, session: secondSession,
                read: 0, write: 0, transport: "rdma", kind: .share,
                trustID: secondTrust)]))
        check(
            silentDrop.minute.link.points.count == 3 &&
                !silentDrop.minute.link.points[0].beginsEpoch &&
                !silentDrop.minute.link.points[1].beginsEpoch &&
                silentDrop.minute.link.points[2].sampledAtNanoseconds ==
                    5_000_000_000 &&
                silentDrop.minute.link.points[2].beginsEpoch,
            "a disconnected sample carrying no counter at all ends the epoch: the session that follows it begins a new one")

        // The same silent drop, and the counter that returns names the
        // session that was live before it: its interval straddles the
        // downtime, so it re-baselines instead of charging those bytes to
        // the second the link came back.
        let silentDropSameSession = RotorFSPerformanceModel()
        silentDropSameSession.consume(sample(
            at: 500_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 0, write: 0, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        silentDropSameSession.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 1_000_000_000, state: .disconnected,
            counters: [], transports: [], detail: nil))
        silentDropSameSession.consume(sample(
            at: 5_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 4_000, write: 6_000, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        check(
            silentDropSameSession.minute.link.points.count == 3 &&
                silentDropSameSession.minute.link.points[2].beginsEpoch &&
                silentDropSameSession.minute.link.points[2].readBytes == 0 &&
                silentDropSameSession.minute.link.points[2].writtenBytes == 0 &&
                silentDropSameSession.minute.link.points[2].readBytesPerSecond == 0 &&
                silentDropSameSession.minute.link.readBytes == 0 &&
                silentDropSameSession.minute.link.writtenBytes == 0 &&
                silentDropSameSession.readBytesPerSecond == 0 &&
                silentDropSameSession.ratesByTrust == [firstTrust: .zero],
            "a counter that returns after the link reported nothing connected re-baselines, even naming the session that was live before it, and begins a new epoch")
        silentDropSameSession.consume(sample(
            at: 6_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 4_500, write: 6_500, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        check(
            silentDropSameSession.minute.link.points.count == 4 &&
                !silentDropSameSession.minute.link.points[3].beginsEpoch &&
                silentDropSameSession.minute.link.points[3].readBytes == 500 &&
                silentDropSameSession.minute.link.points[3].readBytesPerSecond == 500,
            "the sample after that re-baseline is measured from the re-baseline alone")

        // The link returns inside the second the poller reported it gone:
        // `beginObserving` cancels the poller's pause, so a surface opened
        // right after an unobserved check samples at once. The zero of the
        // disconnected sample shares that second with the new epoch's
        // first counter and must not swallow the boundary.
        let returnedSameSecond = RotorFSPerformanceModel()
        returnedSameSecond.consume(sample(
            at: 500_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 0, write: 0, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        returnedSameSecond.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 5_000_000_000, state: .disconnected,
            counters: [], transports: [], detail: nil))
        returnedSameSecond.consume(sample(
            at: 5_400_000_000,
            counters: [counter(
                source: firstSource, session: secondSession,
                read: 0, write: 0, transport: "rdma", kind: .share,
                trustID: secondTrust)]))
        check(
            returnedSameSecond.minute.link.points.count == 2 &&
                !returnedSameSecond.minute.link.points[0].beginsEpoch &&
                returnedSameSecond.minute.link.points[1].sampledAtNanoseconds ==
                    5_400_000_000 &&
                returnedSameSecond.minute.link.points[1].beginsEpoch,
            "a link that returns in the same second as the report of its loss still begins a new epoch there")

        // The link returns and the share's first session is checkpointed
        // after the report of nothing connected. That checkpoint is the
        // new epoch's own baseline: the segment from it to the live
        // counter moved wholly after the link came back, so the counter
        // continues from it rather than re-baselining, and carries the
        // epoch the checkpoint opened.
        let checkpointAfterDrop = RotorFSPerformanceModel()
        checkpointAfterDrop.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 1_000_000_000, state: .disconnected,
            counters: [], transports: [], detail: nil))
        checkpointAfterDrop.consume(sample(
            at: 3_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 0, write: 0, transport: "rdma", kind: .share,
                    completedAtNanoseconds: 2_000_000_000,
                    isFinal: false),
                counter(
                    source: firstSource, session: firstSession,
                    read: 1_000_000, write: 500_000, transport: "rdma",
                    kind: .share, trustID: firstTrust),
            ]))
        check(
            checkpointAfterDrop.state == .active &&
                checkpointAfterDrop.readBytesPerSecond == 1_000_000 &&
                checkpointAfterDrop.writeBytesPerSecond == 500_000 &&
                checkpointAfterDrop.ratesByTrust == [
                    firstTrust: RotorFSPerformanceRate(
                        readBytesPerSecond: 1_000_000,
                        writeBytesPerSecond: 500_000),
                ] &&
                checkpointAfterDrop.unattributedRate == .zero &&
                checkpointAfterDrop.minute.link.readBytes == 1_000_000 &&
                checkpointAfterDrop.minute.link.writtenBytes == 500_000 &&
                checkpointAfterDrop.minute.link.points.count == 2 &&
                !checkpointAfterDrop.minute.link.points[0].beginsEpoch &&
                checkpointAfterDrop.minute.link.points[1].sampledAtNanoseconds ==
                    3_000_000_000 &&
                checkpointAfterDrop.minute.link.points[1].readBytes == 1_000_000 &&
                checkpointAfterDrop.minute.link.points[1].writtenBytes == 500_000 &&
                checkpointAfterDrop.minute.link.points[1].readBytesPerSecond ==
                    1_000_000 &&
                checkpointAfterDrop.minute.link.points[1].beginsEpoch,
            "a live counter measured from the checkpoint of its own new session keeps that interval's rate and bytes, and begins the epoch there")
        checkpointAfterDrop.consume(sample(
            at: 4_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 1_500_000, write: 800_000, transport: "rdma",
                kind: .share, trustID: firstTrust)]))
        check(
            checkpointAfterDrop.state == .active &&
                checkpointAfterDrop.readBytesPerSecond == 500_000 &&
                checkpointAfterDrop.writeBytesPerSecond == 300_000 &&
                checkpointAfterDrop.minute.link.readBytes == 1_500_000 &&
                checkpointAfterDrop.minute.link.writtenBytes == 800_000 &&
                checkpointAfterDrop.minute.link.points.count == 3 &&
                !checkpointAfterDrop.minute.link.points[2].beginsEpoch &&
                checkpointAfterDrop.minute.link.points[2].readBytes == 500_000,
            "the sample after that continues the new epoch")

        // A checkpoint whose own segment spans the report instead: its
        // baseline was live before the downtime and it was recorded
        // after, so its difference is neither epoch's traffic. It
        // re-baselines and opens the new epoch, and the live counter
        // measured from it keeps only what moved after it.
        let checkpointSpansDrop = RotorFSPerformanceModel()
        checkpointSpansDrop.consume(sample(
            at: 500_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 0, write: 0, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        checkpointSpansDrop.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 1_000_000_000, state: .disconnected,
            counters: [], transports: [], detail: nil))
        checkpointSpansDrop.consume(sample(
            at: 4_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 1_000, write: 2_000, transport: "rdma",
                    kind: .share,
                    completedAtNanoseconds: 2_000_000_000,
                    isFinal: false),
                counter(
                    source: firstSource, session: firstSession,
                    read: 1_500, write: 2_600, transport: "rdma",
                    kind: .share, trustID: firstTrust),
            ]))
        check(
            checkpointSpansDrop.state == .active &&
                checkpointSpansDrop.readBytesPerSecond == 250 &&
                checkpointSpansDrop.writeBytesPerSecond == 300 &&
                checkpointSpansDrop.minute.link.readBytes == 500 &&
                checkpointSpansDrop.minute.link.writtenBytes == 600 &&
                checkpointSpansDrop.minute.link.points.count == 3 &&
                !checkpointSpansDrop.minute.link.points[0].beginsEpoch &&
                !checkpointSpansDrop.minute.link.points[1].beginsEpoch &&
                checkpointSpansDrop.minute.link.points[2].sampledAtNanoseconds ==
                    4_000_000_000 &&
                checkpointSpansDrop.minute.link.points[2].readBytes == 500 &&
                checkpointSpansDrop.minute.link.points[2].readBytesPerSecond == 250 &&
                checkpointSpansDrop.minute.link.points[2].beginsEpoch,
            "a checkpoint recorded after the report of nothing connected, from a baseline taken before it, moves no bytes across the downtime and opens the new epoch for the counter that follows it")

        // A reconnection whose whole return lands in one second: the
        // checkpoint that strands the pre-downtime baseline, the second
        // checkpoint of the same session that measures from it, and the
        // live counter that follows them all fall in the same second. The
        // epoch the first of them opened is the one the other two belong
        // to, so they report it rather than voting it away, and the second
        // still begins a new run.
        let returnWithinOneSecond = RotorFSPerformanceModel()
        returnWithinOneSecond.consume(sample(
            at: 900_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 0, write: 0, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        returnWithinOneSecond.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 1_900_000_000, state: .disconnected,
            counters: [], transports: [], detail: nil))
        returnWithinOneSecond.consume(sample(
            at: 2_900_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 0, write: 0, transport: "rdma", kind: .share,
                    completedAtNanoseconds: 2_400_000_000,
                    isFinal: false),
                counter(
                    source: firstSource, session: firstSession,
                    read: 1_000, write: 500, transport: "rdma",
                    kind: .share,
                    completedAtNanoseconds: 2_600_000_000,
                    isFinal: false),
                counter(
                    source: firstSource, session: firstSession,
                    read: 4_000, write: 2_000, transport: "rdma",
                    kind: .share, trustID: firstTrust),
            ]))
        check(
            returnWithinOneSecond.state == .active &&
                returnWithinOneSecond.readBytesPerSecond == 10_000 &&
                returnWithinOneSecond.writeBytesPerSecond == 5_000 &&
                returnWithinOneSecond.minute.link.readBytes == 4_000 &&
                returnWithinOneSecond.minute.link.writtenBytes == 2_000 &&
                returnWithinOneSecond.minute.link.points.count == 3 &&
                !returnWithinOneSecond.minute.link.points[0].beginsEpoch &&
                !returnWithinOneSecond.minute.link.points[1].beginsEpoch &&
                returnWithinOneSecond.minute.link.points[2].sampledAtNanoseconds ==
                    2_900_000_000 &&
                returnWithinOneSecond.minute.link.points[2].readBytes == 4_000 &&
                returnWithinOneSecond.minute.link.points[2].writtenBytes == 2_000 &&
                returnWithinOneSecond.minute.link.points[2].readBytesPerSecond ==
                    8_000 &&
                returnWithinOneSecond.minute.link.points[2].writeBytesPerSecond ==
                    4_000 &&
                returnWithinOneSecond.minute.link.points[2].beginsEpoch,
            "two checkpoints of the returning session and the live counter that follows them, all inside one second, still begin that second's epoch")
        returnWithinOneSecond.consume(sample(
            at: 3_900_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 10_000, write: 5_000, transport: "rdma",
                kind: .share, trustID: firstTrust)]))
        check(
            returnWithinOneSecond.readBytesPerSecond == 6_000 &&
                returnWithinOneSecond.minute.link.points.count == 4 &&
                returnWithinOneSecond.minute.link.points[3].readBytes == 6_000 &&
                returnWithinOneSecond.minute.link.points[3].readBytesPerSecond ==
                    6_000 &&
                !returnWithinOneSecond.minute.link.points[3].beginsEpoch,
            "the second after that reconnection continues its epoch rather than beginning another")

        // Two shares are lost together and come back a sample apart. The
        // report of nothing connected outlives the first return: the share
        // that comes back later still has a baseline taken before the
        // downtime, and the segment from it to this counter is neither
        // epoch's traffic however long the other share has been live.
        let staggeredReturn = RotorFSPerformanceModel()
        staggeredReturn.consume(sample(
            at: 500_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 0, write: 0, transport: "rdma", kind: .share,
                    trustID: firstTrust),
                counter(
                    source: secondSource, session: secondSession,
                    read: 0, write: 0, transport: "rdma", kind: .share,
                    trustID: secondTrust),
            ]))
        staggeredReturn.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 1_000_000_000, state: .disconnected,
            counters: [], transports: [], detail: nil))
        staggeredReturn.consume(sample(
            at: 2_000_000_000,
            counters: [counter(
                source: firstSource, session: firstSession,
                read: 100, write: 50, transport: "rdma", kind: .share,
                trustID: firstTrust)]))
        check(
            staggeredReturn.readBytesPerSecond == 0 &&
                staggeredReturn.minute.link.readBytes == 0 &&
                staggeredReturn.minute.link.points.count == 3 &&
                staggeredReturn.minute.link.points[2].sampledAtNanoseconds ==
                    2_000_000_000 &&
                staggeredReturn.minute.link.points[2].beginsEpoch,
            "the first share back re-baselines and begins the new epoch")
        staggeredReturn.consume(sample(
            at: 3_000_000_000,
            counters: [
                counter(
                    source: firstSource, session: firstSession,
                    read: 300, write: 150, transport: "rdma", kind: .share,
                    trustID: firstTrust),
                counter(
                    source: secondSource, session: secondSession,
                    read: 8_000_000, write: 4_000_000, transport: "rdma",
                    kind: .share, trustID: secondTrust),
            ]))
        check(
            staggeredReturn.readBytesPerSecond == 200 &&
                staggeredReturn.writeBytesPerSecond == 100 &&
                staggeredReturn.ratesByTrust == [
                    firstTrust: RotorFSPerformanceRate(
                        readBytesPerSecond: 200,
                        writeBytesPerSecond: 100),
                    secondTrust: .zero,
                ] &&
                staggeredReturn.minute.link.readBytes == 200 &&
                staggeredReturn.minute.link.writtenBytes == 100 &&
                staggeredReturn.minute.link.points.count == 4 &&
                staggeredReturn.minute.link.points[3].sampledAtNanoseconds ==
                    3_000_000_000 &&
                staggeredReturn.minute.link.points[3].readBytes == 200 &&
                staggeredReturn.minute.link.points[3].readBytesPerSecond == 200 &&
                !staggeredReturn.minute.link.points[3].beginsEpoch,
            "a share that returns a sample after the first still re-baselines: its bytes never cross the downtime, and the second it lands in is no boundary because the other share carried on through it")

        check(
            RotorFSPerformanceModel.shouldFetch(
                observerCount: 0, state: .loading) &&
                RotorFSPerformanceModel.shouldFetch(
                    observerCount: 0, state: .idle) &&
                !RotorFSPerformanceModel.shouldFetch(
                    observerCount: 0, state: .disconnected) &&
                RotorFSPerformanceModel.shouldFetch(
                    observerCount: 1, state: .disconnected),
            "the poller stops asking only while unobserved and disconnected")
        check(
            RotorFSPerformanceModel.pollingInterval(
                observerCount: 1, state: .active) == .seconds(1) &&
                RotorFSPerformanceModel.pollingInterval(
                    observerCount: 1, state: .disconnected) == .seconds(1) &&
                RotorFSPerformanceModel.pollingInterval(
                    observerCount: 0, state: .active) == .seconds(5) &&
                RotorFSPerformanceModel.pollingInterval(
                    observerCount: 0, state: .disconnected) == .seconds(5),
            "one-second sampling follows the observer, not the link")

        // The model's clock reads 62 seconds, so a sample stamped at its
        // first second is past the minute the model keeps.
        let frozen = RotorFSPerformanceModel(now: { 62_000_000_000 })
        frozen.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 1_000_000_000,
            state: .disconnected, counters: [], transports: [], detail: nil))
        check(
            frozen.minute.link.points.count == 1,
            "a disconnected sample leaves one zero point in the history")
        frozen.beginObserving()
        check(frozen.observerCount == 1, "the first observer is counted")
        check(
            frozen.minute.link.points.isEmpty,
            "the first observer expires the history the idle poller left behind")

        // The gate holds each of the poller's pauses until the test releases
        // it or the pause is cancelled, so the test, not the clock, decides
        // when a check interval has passed.
        let pauses = PauseGate()
        let gated = RotorFSPerformanceModel(pause: { await pauses.hold($0) })
        let disconnectedSample = RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 1_000_000_000,
            state: .disconnected, counters: [], transports: [], detail: nil)
        let fetches = CancellationObservation()
        let gatedTask = Task { @MainActor in
            await gated.monitor { _ in
                fetches.record(Task.isCancelled)
                return disconnectedSample
            }
        }
        let unobservedPause = Duration.seconds(
            RotorFSPerformanceModel.unobservedCheckSeconds)
        // The poller pauses only once it has consumed its poll.
        await pauses.waitForEntries(1, "the poller pauses after its first poll")
        check(
            fetches.values.count == 1 && gated.state == .disconnected &&
                pauses.durations == [unobservedPause],
            "the first poll runs unobserved so the model learns whether anything is live")
        // Releasing the first pause stands for its check interval running
        // out. The second pause shows the poller went round without a fetch.
        pauses.release(1)
        await pauses.waitForEntries(
            2, "the poller pauses again once its check interval has passed")
        check(
            fetches.values.count == 1 &&
                pauses.durations == [unobservedPause, unobservedPause],
            "an unobserved model that saw a disconnected snapshot stops fetching, even past its check interval")
        // The test never releases the second pause, so only the observer
        // can end it.
        gated.beginObserving()
        await pauses.waitForEntries(3, "the poller pauses after the observer's poll")
        check(
            fetches.values.count == 2 && gated.observerCount == 1 &&
                pauses.durations == [
                    unobservedPause, unobservedPause,
                    .seconds(RotorFSPerformanceModel.pollingSeconds),
                ],
            "the first observer ends the unobserved pause, so the poller samples at once and then every second")
        gated.endObserving()
        gated.endObserving()
        check(gated.observerCount == 0, "the observer count never goes negative")
        // The test never releases the third pause, so only the monitor's
        // cancellation can end it.
        gatedTask.cancel()
        await withHangGuard("the canceled monitor ends its gated pause") {
            await gatedTask.value
        }

        let canceledMonitor = RotorFSPerformanceModel()
        let lateSample = sample(at: 1_000_000_000, counters: [])
        let fetchStarted = AsyncStream<Void>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        let releaseFetch = DispatchSemaphore(value: 0)
        let cancellation = CancellationObservation()
        let monitorTask = Task { @MainActor in
            await canceledMonitor.monitor { _ in
                fetchStarted.continuation.yield(())
                releaseFetch.wait()
                cancellation.record(Task.isCancelled)
                return lateSample
            }
        }
        var fetchEvents = fetchStarted.stream.makeAsyncIterator()
        _ = await fetchEvents.next()
        monitorTask.cancel()
        releaseFetch.signal()
        await monitorTask.value
        check(
            cancellation.values == (count: 1, sawCancellation: true) &&
                canceledMonitor.state == .loading && canceledMonitor.minute.link.points.isEmpty,
            "a canceled monitor cancels its worker and rejects a late fetch result")

        testMonitoringRanges()
        print("RotorFSPerformanceTests passed")
    }

    private static func testMonitoringRanges() {
        let recorder = RotorFSPerformanceModel(retentionSeconds: 3600)
        let source = UUID(), session = UUID(), peer = UUID()
        let sharedSource = UUID(), sharedSession = UUID()
        // An hour collected without any presentation observer, a sample
        // every five seconds. Every range boundary below falls on a sample
        // and the checks count whole intervals, so the Agent's sample a
        // second would add nothing to them but five times the samples,
        // each of which re-sorts the hour the model keeps.
        for second in stride(from: 0, through: 3605, by: 5) {
            recorder.consume(sample(at: UInt64(second + 1000) * 1_000_000_000,
                counters: [
                    counter(source: source, session: session,
                        read: UInt64(second) * 100, write: UInt64(second) * 20,
                        transport: "rdma", trustID: peer),
                    counter(source: sharedSource, session: sharedSession,
                        read: UInt64(second) * 50, write: 0,
                        transport: "rdma", kind: .share),
                ]))
        }
        check(recorder.observerCount == 0, "retention requires no UI observer")
        for seconds: UInt64 in [60, 300, 600, 1800, 3600] {
            let projection = recorder.projection(seconds: seconds)
            check(projection.link.readBytes == seconds * 150 &&
                projection.link.writtenBytes == seconds * 20,
                "range totals include exactly the complete intervals inside each boundary")
            check(projection.byTrust[peer]?.readBytes == seconds * 100,
                "unattributed traffic remains aggregate-only for every range")
            check(projection.link.peak == 150 && projection.byTrust[peer]?.peak == 100,
                "range peaks are measured before rendering reduction")
            check(projection.link.points.count <= 241 &&
                (projection.byTrust[peer]?.points.count ?? 0) <= 241,
                "an hour has bounded rendering work")
        }
        check(recorder.minute.link.points.count <= 61 && recorder.minute.link.readBytes == 9000,
            "the live minute stays separate from the hour the ranges read")
        check(recorder.projection(seconds: 42).seconds == 60,
            "unsupported wire ranges use the default minute")

        RotorFSPerformanceUnits.$locale.withValue(Locale(identifier: "en_US")) {
            check(RotorFSPerformanceUnits.bytes(5_891_930_000_000) == "5.89 TB",
                "hour-scale totals use compact decimal terabytes")
        }
        var reply = RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 4605_000_000_000, state: .available,
            counters: [], transports: ["rdma"], detail: nil)
        reply.minute = recorder.projection(seconds: 60)
        reply.monitoring = recorder.projection(seconds: 3600)
        reply.live = RotorFSPerformanceLive(
            total: RotorFSPerformanceRate(readBytesPerSecond: 150, writeBytesPerSecond: 20),
            byTrust: recorder.ratesByTrust, unattributed: recorder.unattributedRate)
        let data = try! JSONEncoder().encode(reply)
        let decoded = try! JSONDecoder().decode(RotorFSServicePerformanceSnapshot.self, from: data)
        let reopened = RotorFSPerformanceModel()
        reopened.consume(decoded)
        check(reopened.monitoring?.link.readBytes == 540_000 &&
            reopened.historyWindowEndNanoseconds == decoded.minute?.endNanoseconds &&
            reopened.readBytesPerSecond == 150,
            "a newly opened UI hydrates hour history, the minute's end, and current speed over the wire")
        reopened.markPollingFailure("fixture failure", sampledAtNanoseconds: 4610_000_000_000)
        check(reopened.monitoring == nil && reopened.readBytesPerSecond == 0,
            "a failed UI fetch cannot leave an old range or speed labelled current")

        var disconnectedReply = RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: decoded.sampledAtNanoseconds,
            state: .disconnected, counters: [], transports: [], detail: nil)
        disconnectedReply.minute = decoded.minute
        disconnectedReply.monitoring = decoded.monitoring
        disconnectedReply.live = RotorFSPerformanceLive(
            total: RotorFSPerformanceRate(readBytesPerSecond: 0, writeBytesPerSecond: 0),
            byTrust: [:], unattributed: RotorFSPerformanceRate(
                readBytesPerSecond: 0, writeBytesPerSecond: 0))
        let resumed = RotorFSPerformanceModel()
        resumed.consume(disconnectedReply)
        check(resumed.monitoring != nil,
            "the disconnected Agent reply retains its last measured window")
        resumed.beginObserving()
        check(resumed.monitoring == nil,
            "the first observer clears the frozen Agent window before the next request completes")
        resumed.consume(disconnectedReply)
        resumed.beginObserving()
        check(resumed.monitoring != nil,
            "an additional observer preserves the refreshed Agent window")
        resumed.endObserving()
        resumed.endObserving()
        resumed.beginObserving()
        check(resumed.monitoring == nil,
            "resuming after all observers leave invalidates the projection again")

        // The range boundary cuts a 1.5-second measured interval: exclude
        // it wholly instead of inventing the bytes in its final half second.
        let boundary = RotorFSPerformanceModel(retentionSeconds: 3600)
        for (time, bytes): (UInt64, UInt64) in [
            (10_000_000_000, 0), (11_500_000_000, 1500), (71_000_000_000, 61000)
        ] {
            boundary.consume(sample(at: time, counters: [counter(
                source: source, session: session, read: bytes, write: 0,
                transport: "rdma", trustID: peer)]))
        }
        check(boundary.projection(seconds: 60).link.readBytes == 59500 &&
            boundary.projection(seconds: 300).link.readBytes == 61000,
            "partial edge intervals are not prorated or charged to the wrong range")

        let points = [
            RotorFSPerformancePoint(sampledAtNanoseconds: 1_000_000_000,
                readBytesPerSecond: 900, writeBytesPerSecond: 1,
                readBytes: 900, writtenBytes: 1, beginsEpoch: false),
            RotorFSPerformancePoint(sampledAtNanoseconds: 10_000_000_000,
                readBytesPerSecond: 2, writeBytesPerSecond: 800,
                readBytes: 2, writtenBytes: 800, beginsEpoch: true),
            RotorFSPerformancePoint(sampledAtNanoseconds: 16_000_000_000,
                readBytesPerSecond: 3, writeBytesPerSecond: 4,
                readBytes: 3, writtenBytes: 4, beginsEpoch: false),
        ]
        let reduced = RotorFSPerformanceModel.displayPoints(points, seconds: 3600)
        check(reduced.count == 2 && reduced[0].readBytesPerSecond == 900 &&
            reduced[0].writeBytesPerSecond == 800 && reduced.allSatisfy(\.beginsEpoch),
            "aggregation preserves independent peaks and isolates bins containing gaps or epochs")
        let reset = UUID()
        recorder.consume(sample(at: 4606_000_000_000, counters: [counter(
            source: source, session: reset, read: 3, write: 1,
            transport: "rdma", trustID: peer)]))
        check(recorder.readBytesPerSecond == 0,
            "a new counter session establishes a baseline instead of wrapping its reset")
        recorder.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 8207_000_000_000, state: .disconnected,
            counters: [], transports: [], detail: nil))
        check(recorder.projection(seconds: 3600).link.readBytes == 0 &&
            recorder.projection(seconds: 3600).byTrust.isEmpty,
            "hour retention expires bytes and peer histories after disconnection")
        check(RotorFSPerformanceModel(retentionSeconds: 3600)
            .projection(seconds: 3600).link.points.isEmpty,
            "Agent restart begins without fabricated or persisted history")
    }

    private static func sample(
        at nanoseconds: UInt64,
        counters: [CounterFixture]
    ) -> RotorFSServicePerformanceSnapshot {
        var transports: [String] = []
        for counter in counters where !transports.contains(counter.transport) {
            transports.append(counter.transport)
        }
        return RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: nanoseconds, state: .available,
            counters: counters.map(\.counter), transports: transports,
            detail: nil)
    }

    private struct CounterFixture {
        let counter: RotorFSServicePerformanceCounter
        let transport: String
    }

    /// The poller's pause in the gated monitor test. It counts its entries
    /// and holds each one until the test releases it or the pause's task is
    /// cancelled.
    private final class PauseGate: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(duration: Duration, release: AsyncStream<Void>.Continuation)] = []
        private var waiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

        var durations: [Duration] { lock.withLock { entries.map(\.duration) } }

        func hold(_ duration: Duration) async {
            let (released, release) = AsyncStream<Void>.makeStream()
            let reached = lock.withLock {
                entries.append((duration, release))
                let count = entries.count
                let reached = waiters.filter { $0.count <= count }
                waiters.removeAll { $0.count <= count }
                return reached
            }
            reached.forEach { $0.continuation.resume() }
            // The stream ends when the test finishes it or this task is
            // cancelled.
            for await _ in released {}
        }

        /// Ends the pause the gate took as its `entry`th, counting from one.
        func release(_ entry: Int) {
            lock.withLock { entries[entry - 1].release }.finish()
        }

        /// Waits until the gate has taken `count` pauses.
        func waitForEntries(_ count: Int, _ what: String) async {
            await withHangGuard(what) {
                await withCheckedContinuation { continuation in
                    let reached = lock.withLock {
                        guard entries.count < count else { return true }
                        waiters.append((count, continuation))
                        return false
                    }
                    if reached { continuation.resume() }
                }
            }
        }
    }

    /// Runs `body`, and fails the test with `what` if `body` has not returned
    /// within 60 seconds. The 60 seconds only guard a hang.
    private nonisolated static func withHangGuard(
        _ what: String, _ body: @Sendable () async -> Void
    ) async {
        let hangGuard = Task.detached {
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled else { return }
            fatalError("Failed: \(what) (not within 60 seconds)")
        }
        await body()
        hangGuard.cancel()
    }

    private final class CancellationObservation: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var sawCancellation = false

        var values: (count: Int, sawCancellation: Bool) {
            lock.withLock { (count, sawCancellation) }
        }

        func record(_ isCancelled: Bool) {
            lock.withLock {
                count += 1
                sawCancellation = sawCancellation || isCancelled
            }
        }
    }

    private static func counter(
        source: UUID, session: UUID, read: UInt64, write: UInt64,
        transport: String,
        kind: RotorFSServicePerformanceSourceKind = .connection,
        completedAtNanoseconds: UInt64? = nil,
        isFinal: Bool = false,
        trustID: UUID? = nil
    ) -> CounterFixture {
        CounterFixture(
            counter: RotorFSServicePerformanceCounter(
                sourceID: source, sessionID: session, kind: kind,
                readBytes: read, writtenBytes: write,
                completedAtNanoseconds: completedAtNanoseconds,
                isFinal: isFinal, trustID: trustID),
            transport: transport)
    }

    private static func check(
        _ condition: @autoclosure () -> Bool, _ message: String
    ) {
        guard condition() else { fatalError("Failed: \(message)") }
    }
}

/// The minute the Agent sends the App, as the model projects it from its
/// own samples.
extension RotorFSPerformanceModel {
    fileprivate var minute: RotorFSMonitoringHistory { projection(seconds: 60) }
}
