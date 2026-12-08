import Darwin
import Foundation
import RotorFSCore
import Security
import Synchronization

/// Why a helper mode failed: its errno, and its message, empty when the
/// errno alone describes the failure.
struct RotorFSHelperFailure: Error, Equatable, CustomStringConvertible {
    let code: Int32
    let text: String

    /// The text, or the errno's own when there is none: what a hosted mode
    /// reports as its failure.
    var description: String {
        text.isEmpty ? String(cString: strerror(code)) : text
    }
}

/// One bounded helper mode (`RotorFSHelperCommand`) run on the calling
/// thread. This host loads this Mac's identity once, before the mode
/// starts, and opens the authenticated TLS channels over it, the proof
/// client's connect, the proof server's listener and accept loop, and each
/// route probe attempt's pinned connect; the Rust engines
/// (Core/RotorFSCore.h) run the mode over them through the shared
/// channel table (`RotorFSTLSChannels`) and write its JSON records to the
/// event descriptor. The Agent runs one on a thread of its own for each
/// proof or probe.
final class RotorFSHelperHost: @unchecked Sendable {
    /// A waiting proof server sees a stop request within this long.
    private static let acceptPollMilliseconds: Int32 = 250
    /// The room for an engine's failure text.
    private static let failureBytes = 512

    let command: RotorFSHelperCommand
    private let stopped = Atomic<Bool>(false)
    /// The flag the Rust engine polls, as long as the host lives. Only
    /// `RotorFSHelperRequestStop` writes it once it is initialized, and
    /// atomically.
    private let engineStop: UnsafeMutablePointer<Int32>

    /// A host for a command the helper can run.
    init(command: RotorFSHelperCommand) throws {
        try command.validate()
        self.command = command
        engineStop = .allocate(capacity: 1)
        engineStop.initialize(to: 0)
    }

    deinit {
        engineStop.deinitialize(count: 1)
        engineStop.deallocate()
    }

    /// Asks `run` to stop. Safe from any thread, and idempotent.
    func requestStop() {
        stopped.store(true, ordering: .sequentiallyConsistent)
        RotorFSHelperRequestStop(OpaquePointer(engineStop))
    }

    var stopRequested: Bool {
        stopped.load(ordering: .sequentiallyConsistent)
    }

    /// Runs the mode until it completes or is stopped, writing its records
    /// to `events`, which stays open: nil, or why it failed. Every blocking
    /// step checks the stop request at least every 250 ms or ends within
    /// `TLControlPhaseTimeoutSeconds`.
    func run(events: Int32) -> RotorFSHelperFailure? {
        switch command {
        case .peerProof(let proof): return runPeerProof(proof, events: events)
        case .routeProbe(let probe): return runRouteProbe(probe, events: events)
        }
    }

    /// Runs the peer proof over one identity: the TLS channel presents it,
    /// and the proof frame carries its certificate, which the other Mac
    /// checks against the certificate its TLS peer presented.
    private func runPeerProof(
        _ proof: RotorFSPeerProofHelperCommand, events: Int32
    ) -> RotorFSHelperFailure? {
        let local: (identity: SecIdentity, certificate: Data)
        do throws(RotorFSTLSError) {
            local = try RotorFSTLSChannels.localIdentity()
        } catch {
            return RotorFSHelperFailure(code: error.code, text: error.message)
        }
        let challenge = proof.challengeBytes ?? []
        return withUnsafePointer(to: local.certificate) { certificate in
            proof.rdmaDevice.withCString { device in
                withUnsafePointer(to: RotorFSTLSChannels.io) { io in
                    var config = RotorFSPeerProofConfig()
                    config.device = device
                    withUnsafeBytes(of: proof.transactionID.uuid) { source in
                        withUnsafeMutableBytes(of: &config.transaction) {
                            $0.copyMemory(from: source)
                        }
                    }
                    withUnsafeBytes(of: proof.trustID.uuid) { source in
                        withUnsafeMutableBytes(of: &config.trust) {
                            $0.copyMemory(from: source)
                        }
                    }
                    withUnsafeMutableBytes(of: &config.challenge) {
                        $0.copyBytes(from: challenge)
                    }
                    config.server = proof.mode == .server
                    config.events = events
                    config.channelIO = io
                    config.stop = OpaquePointer(engineStop)
                    config.context = UnsafeMutableRawPointer(mutating: certificate)
                    config.localCertificate = rotorFSHelperLocalCertificate
                    return proof.mode == .client
                        ? proveAsClient(proof, identity: local.identity, config: &config)
                        : proveAsServer(proof, identity: local.identity, config: &config)
                }
            }
        }
    }

    /// Connects to the proof server, whose fingerprint the proof authorizes
    /// (deferred peer authorization), and proves over the channel.
    private func proveAsClient(
        _ proof: RotorFSPeerProofHelperCommand, identity: SecIdentity,
        config: inout RotorFSPeerProofConfig
    ) -> RotorFSHelperFailure? {
        let channel: RotorFSTLSChannel
        do throws(RotorFSTLSError) {
            channel = try RotorFSTLSChannel.connect(
                host: proof.address, port: proof.port, identity: identity,
                expectedPeer: nil,
                timeoutMilliseconds: Int32(TLControlPhaseTimeoutSeconds) * 1000)
        } catch {
            return RotorFSHelperFailure(code: error.code, text: error.message)
        }
        return prove(over: channel, config: &config)
    }

    /// Listens, writes peer_proof_ready for the bound port, and proves the
    /// first peer the listener admits; a refused admission leaves it
    /// waiting for another.
    private func proveAsServer(
        _ proof: RotorFSPeerProofHelperCommand, identity: SecIdentity,
        config: inout RotorFSPeerProofConfig
    ) -> RotorFSHelperFailure? {
        let listener: RotorFSTLSListener
        do throws(RotorFSTLSError) {
            listener = try RotorFSTLSListener(
                address: proof.address, port: proof.port, identity: identity)
        } catch {
            return RotorFSHelperFailure(code: error.code, text: error.message)
        }
        defer { listener.cancel() }
        let ready = listener.port == 0 ? EINVAL : RotorFSPeerProofReady(&config, listener.port)
        guard ready == 0 else { return RotorFSHelperFailure(code: ready, text: "") }
        var failure: RotorFSHelperFailure?
        while !stopRequested {
            let channel: RotorFSTLSChannel
            do throws(RotorFSTLSError) {
                channel = try listener.accept(timeoutMilliseconds: Self.acceptPollMilliseconds)
            } catch {
                let code = error.code
                if code == ETIMEDOUT || code == EINTR || code == EAGAIN || code == EACCES {
                    continue
                }
                failure = RotorFSHelperFailure(code: code, text: error.message)
                break
            }
            return prove(over: channel, config: &config)
        }
        if stopRequested || failure == nil {
            return RotorFSHelperFailure(
                code: EINTR, text: "the peer proof was stopped")
        }
        return failure
    }

    /// Runs the proof over one authenticated channel, which Rust borrows,
    /// then cancels it.
    private func prove(
        over channel: RotorFSTLSChannel, config: inout RotorFSPeerProofConfig
    ) -> RotorFSHelperFailure? {
        config.channel = Unmanaged.passUnretained(channel).toOpaque()
        var failure = [CChar](repeating: 0, count: Self.failureBytes)
        let code = RotorFSPeerProofRun(&config, &failure, failure.count)
        config.channel = nil
        // The cancel follows the run, so the channel lives through it.
        channel.cancel()
        return code == 0
            ? nil : RotorFSHelperFailure(code: code, text: String(cString: failure))
    }

    /// Runs the route probe, whose every connect presents one identity,
    /// loaded before the probe opens its RDMA device: each attempt's
    /// timeout then bounds its connect alone.
    private func runRouteProbe(
        _ probe: TLShareRouteProbeCommand, events: Int32
    ) -> RotorFSHelperFailure? {
        let identity: SecIdentity
        do throws(RotorFSTLSError) {
            identity = try RotorFSTLSChannels.localIdentity().identity
        } catch {
            return RotorFSHelperFailure(code: error.code, text: error.message)
        }
        return withUnsafePointer(to: identity) { identity in
            probe.address.withCString { address in
                probe.rdmaDevice.withCString { device in
                    probe.peerFingerprint.withCString { fingerprint in
                        withUnsafePointer(to: RotorFSTLSChannels.io) { io in
                            var config = RotorFSRouteProbeConfig()
                            config.address = address
                            config.port = probe.port
                            config.device = device
                            config.peerFingerprint = fingerprint
                            withUnsafeBytes(of: probe.trustID.uuid) { source in
                                withUnsafeMutableBytes(of: &config.trust) {
                                    $0.copyMemory(from: source)
                                }
                            }
                            withUnsafeBytes(of: probe.shareID.uuid) { source in
                                withUnsafeMutableBytes(of: &config.share) {
                                    $0.copyMemory(from: source)
                                }
                            }
                            config.events = events
                            config.channelIO = io
                            config.context = UnsafeMutableRawPointer(mutating: identity)
                            config.connect = rotorFSHelperConnect
                            config.stop = OpaquePointer(engineStop)
                            var failure = [CChar](repeating: 0, count: Self.failureBytes)
                            let code = RotorFSRouteProbeRun(&config, &failure, failure.count)
                            return code == 0 ? nil : RotorFSHelperFailure(
                                code: code, text: String(cString: failure))
                        }
                    }
                }
            }
        }
    }
}

/// The certificate this Mac presents over TLS, for its peer proof frame:
/// `context` is the run's certificate DER (`Data`).
private func rotorFSHelperLocalCertificate(
    _ context: UnsafeMutableRawPointer?,
    _ certificate: UnsafeMutablePointer<UInt8>?,
    _ certificateBytes: UnsafeMutablePointer<Int>?,
    _ message: UnsafeMutablePointer<CChar>?, _ messageBytes: Int
) -> Int32 {
    guard let context, let certificateBytes else { return EINVAL }
    return RotorFSTLSChannels.copy(
        context.assumingMemoryBound(to: Data.self).pointee, to: certificate,
        bytes: certificateBytes)
}

extension TLAgentLinks {
    /// The Agent's links, made over this host's authenticated channels: an
    /// attach that has to make a link opens its link hello's channel as a
    /// route probe opens its own, pinned to the peer's fingerprint and
    /// presenting the request's identity, and ends its waits once `stop` is
    /// requested, and at the request's deadline.
    static func hosted(stop: TLEngineStopFlag) -> TLAgentLinks {
        TLAgentLinks { request in
            var attachment = RotorFSLinkAttachment()
            let code = withUnsafePointer(to: request.identity) { identity in
                request.address.withCString { address in
                    request.device.withCString { device in
                        request.peerFingerprint.withCString { fingerprint in
                            request.regionName.withCString { regionName in
                                withUnsafePointer(to: RotorFSTLSChannels.io) { io in
                                    var config = RotorFSLinkConfig()
                                    config.address = address
                                    config.port = request.port
                                    config.device = device
                                    config.peerFingerprint = fingerprint
                                    withUnsafeMutableBytes(of: &config.localGID) {
                                        $0.copyBytes(from: request.localGID.prefix($0.count))
                                    }
                                    withUnsafeMutableBytes(of: &config.remoteGID) {
                                        $0.copyBytes(from: request.remoteGID.prefix($0.count))
                                    }
                                    withUnsafeBytes(of: request.trustID.uuid) { source in
                                        withUnsafeMutableBytes(of: &config.trust) {
                                            $0.copyMemory(from: source)
                                        }
                                    }
                                    withUnsafeBytes(of: request.shareID.uuid) { source in
                                        withUnsafeMutableBytes(of: &config.share) {
                                            $0.copyMemory(from: source)
                                        }
                                    }
                                    config.regionName = regionName
                                    config.channelIO = io
                                    config.context = UnsafeMutableRawPointer(mutating: identity)
                                    config.connect = rotorFSHelperConnect
                                    config.stop = stop.pointer
                                    config.deadline = request.deadline
                                    return request.writes
                                        ? RotorFSLinkAttachWriter(&config, &attachment)
                                        : RotorFSLinkAttach(&config, &attachment)
                                }
                            }
                        }
                    }
                }
            }
            return (code, attachment)
        }
    }
}

/// One route probe attempt's channel to the server, or one link hello's,
/// pinned to its fingerprint and retained for Rust, which cancels and
/// releases it: `context` is the run's identity (`SecIdentity`).
private func rotorFSHelperConnect(
    _ context: UnsafeMutableRawPointer?, _ address: UnsafePointer<CChar>?,
    _ port: UInt16, _ fingerprint: UnsafePointer<CChar>?, _ timeout: Int32,
    _ code: UnsafeMutablePointer<Int32>?
) -> UnsafeMutableRawPointer? {
    do throws(RotorFSTLSError) {
        guard let context, let address, let fingerprint,
              let expected = try? TLSPKIFingerprint(String(cString: fingerprint)) else {
            throw RotorFSTLSError(EINVAL)
        }
        let channel = try RotorFSTLSChannel.connect(
            host: String(cString: address), port: port,
            identity: context.assumingMemoryBound(to: SecIdentity.self).pointee,
            expectedPeer: expected, timeoutMilliseconds: timeout)
        code?.pointee = 0
        return RotorFSTLSChannels.retainedHandle(channel)
    } catch {
        code?.pointee = error.code
        return nil
    }
}
