import Darwin
import Dispatch
import Foundation
import os
import Security

// The TLS layer's in-process perf screen, run by script/tls_perf_screen.sh
// and never by the gate: bulk throughput through an accepted channel in each
// direction over loopback mutual TLS, and the cost of the two liveness checks
// RDMA lanes make between polls on an idle channel. The Swift layer is
// called through the channel table the hosts hand Rust
// (`RotorFSTLSChannels.io`).

/// One end of a screened channel, called the way the share server calls it.
private struct PerfChannel: @unchecked Sendable {
    let read: (UnsafeMutableRawPointer, Int) -> Int
    let write: (UnsafeRawPointer, Int) -> Int32
    let waitReadable: () -> Int32
    let peerClosed: () -> Int32
    let cancel: () -> Void
}

private struct PerfPair {
    let client: PerfChannel
    let server: PerfChannel
    let close: () -> Void
}

/// One implementation under screen: how it opens a connected pair, and its
/// liveness loops, which call it through C function pointers as the channel
/// table does: each named cost in nanoseconds per call.
private struct PerfImplementation {
    let name: String
    let pair: () -> PerfPair
    let liveness: (Int) -> KeyValuePairs<String, Double>
}

/// Nanoseconds per call of `wait(handle, 0)` and of `closed(handle)` on an
/// idle channel.
private func livenessCosts(
    _ handle: UnsafeMutableRawPointer, iterations: Int,
    wait: @convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32,
    closed: @convention(c) (UnsafeMutableRawPointer?) -> Int32
) -> (Double, Double) {
    var sink: Int32 = 0
    let waited = nanoseconds {
        for _ in 0..<iterations { sink |= wait(handle, 0) }
    }
    let probed = nanoseconds {
        for _ in 0..<iterations { sink |= closed(handle) }
    }
    precondition(sink == 0, "an idle channel reported \(sink)")
    return (Double(waited) / Double(iterations), Double(probed) / Double(iterations))
}

private struct PerfIdentity: @unchecked Sendable {
    let identity: SecIdentity
    let fingerprint: TLSPKIFingerprint

    init() {
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey([
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
        ] as CFDictionary, &error),
              let der = try? TLX509Certificate.makeSelfSigned(privateKey: key),
              let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let identity = SecIdentityCreate(nil, certificate, key),
              let fingerprint = try? TLSPKIFingerprint.certificateFingerprint(certificate)
        else { fatalError("could not create the perf identity") }
        self.identity = identity
        self.fingerprint = fingerprint
    }
}

private func nanoseconds(_ body: () -> Void) -> UInt64 {
    let start = DispatchTime.now().uptimeNanoseconds
    body()
    return DispatchTime.now().uptimeNanoseconds - start
}

private func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    return sorted[sorted.count / 2]
}

// MARK: - Swift

/// A channel called through the table, on the retained handle the table's
/// release drops when the screen cancels it.
private func swiftChannel(_ channel: RotorFSTLSChannel) -> PerfChannel {
    let io = RotorFSTLSChannels.io
    let handle = RotorFSTLSChannels.retainedHandle(channel)
    return PerfChannel(
        read: { io.read!(handle, $0, $1, 10_000) },
        write: { io.write!(handle, $0, $1, 10_000) },
        waitReadable: { io.waitReadable!(handle, 0) },
        peerClosed: { io.peerClosed!(handle) },
        cancel: {
            io.cancel!(handle)
            io.release!(handle)
        })
}

/// A listener, a client pinned to it, and the channel it accepted.
private func swiftPair(
    _ identity: PerfIdentity
) -> (RotorFSTLSListener, RotorFSTLSChannel, RotorFSTLSChannel) {
    do {
        let listener = try RotorFSTLSListener(
            address: "127.0.0.1", port: 0, identity: identity.identity)
        let client = try RotorFSTLSChannel.connect(
            host: "127.0.0.1", port: listener.port, identity: identity.identity,
            expectedPeer: identity.fingerprint, timeoutMilliseconds: 5000)
        return (listener, client, try listener.accept(timeoutMilliseconds: 5000))
    } catch {
        fatalError("Swift pair failed: \(error)")
    }
}

private func swiftImplementation(_ identity: PerfIdentity) -> PerfImplementation {
    PerfImplementation(
        name: "swift",
        pair: {
            let (listener, client, server) = swiftPair(identity)
            return PerfPair(
                client: swiftChannel(client), server: swiftChannel(server),
                close: { listener.cancel() })
        },
        liveness: { iterations in
            let (listener, client, server) = swiftPair(identity)
            let handle = RotorFSTLSChannels.retainedHandle(server)
            defer {
                client.cancel()
                RotorFSTLSChannels.io.cancel!(handle)
                RotorFSTLSChannels.io.release!(handle)
                listener.cancel()
            }
            let (wait, closed) = livenessCosts(
                handle, iterations: iterations,
                wait: RotorFSTLSChannels.io.waitReadable!,
                closed: RotorFSTLSChannels.io.peerClosed!)
            return ["waitReadable(0) ns": wait, "peerClosed ns": closed]
        })
}

// MARK: - Screen

/// Seconds to move `bytes` from `sender` to `receiver`, written in 1 MiB
/// calls and read in calls of up to 1 MiB.
private func transfer(bytes: Int, from sender: PerfChannel, to receiver: PerfChannel) -> Double {
    let chunk = 1024 * 1024
    let source = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
    let sink = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
    defer {
        source.deallocate()
        sink.deallocate()
    }
    source.initializeMemory(as: UInt8.self, repeating: 0x5a, count: chunk)
    let sending = UInt(bitPattern: source)
    let written = DispatchSemaphore(value: 0)
    let start = DispatchTime.now().uptimeNanoseconds
    DispatchQueue.global(qos: .userInitiated).async {
        var done = 0
        while done < bytes {
            let count = min(chunk, bytes - done)
            precondition(
                sender.write(UnsafeRawPointer(bitPattern: sending)!, count) == 0,
                "a perf write failed")
            done += count
        }
        written.signal()
    }
    var received = 0
    while received < bytes {
        let count = receiver.read(sink, min(chunk, bytes - received))
        precondition(count > 0, "a perf read failed: \(count)")
        received += count
    }
    let elapsed = DispatchTime.now().uptimeNanoseconds - start
    written.wait()
    return Double(elapsed) / 1e9
}

@main
private enum RotorFSTLSPerfScreen {
    static func main() {
        let arguments = CommandLine.arguments
        let gibibytes = arguments.count > 1 ? Int(arguments[1]) ?? 2 : 2
        let rounds = arguments.count > 2 ? Int(arguments[2]) ?? 3 : 3
        let iterations = 10_000_000
        let bytes = gibibytes << 30
        let identity = PerfIdentity()
        let implementations = [swiftImplementation(identity)]
        var download: [String: [Double]] = [:]
        var upload: [String: [Double]] = [:]
        var liveness: [String: [String: [Double]]] = [:]
        var livenessNames: [String: [String]] = [:]
        print("bytes per direction: \(bytes), rounds: \(rounds), liveness calls: \(iterations)")
        for round in 0..<rounds {
            for implementation in implementations {
                let pair = implementation.pair()
                let down = Double(bytes) / transfer(
                    bytes: bytes, from: pair.server, to: pair.client) / 1e6
                let up = Double(bytes) / transfer(
                    bytes: bytes, from: pair.client, to: pair.server) / 1e6
                pair.client.cancel()
                pair.server.cancel()
                pair.close()
                let costs = implementation.liveness(iterations)
                download[implementation.name, default: []].append(down)
                upload[implementation.name, default: []].append(up)
                livenessNames[implementation.name] = costs.map(\.key)
                for (name, cost) in costs {
                    liveness[implementation.name, default: [:]][name, default: []].append(cost)
                }
                print(String(
                    format: "round %d %@: server->client %.0f MB/s, client->server %.0f MB/s, ",
                    round + 1, implementation.name, down, up) +
                    costs.map { String(format: "%@ %.1f", $0.key, $0.value) }
                    .joined(separator: ", "))
            }
        }
        for implementation in implementations {
            let name = implementation.name
            print(String(
                format: "median %@: server->client %.0f MB/s, client->server %.0f MB/s, ",
                name, median(download[name]!), median(upload[name]!)) +
                livenessNames[name]!.map {
                    String(format: "%@ %.1f", $0, median(liveness[name]![$0]!))
                }.joined(separator: ", "))
        }
    }
}
