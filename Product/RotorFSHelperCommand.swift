import Foundation
import RotorFSCore

/// One bounded mode of the RDMA helper: the physical peer proof, as the
/// client or the server, or the authenticated RDMA route probe toward one
/// share. The Agent runs it on a thread of its own through the Swift helper
/// host (Server/RotorFSHelperHost.swift).
enum RotorFSHelperCommand: Equatable, Sendable {
    case peerProof(RotorFSPeerProofHelperCommand)
    case routeProbe(TLShareRouteProbeCommand)

    /// Why a command was refused: the one value that is wrong.
    enum Failure: Error, Equatable, CustomStringConvertible {
        case invalid(String)

        var description: String {
            switch self {
            case .invalid(let detail): return detail
            }
        }
    }

    /// Refuses a command the helper cannot run, with the parser's text.
    func validate() throws {
        switch self {
        case .peerProof(let command): try command.validate()
        case .routeProbe(let command): try command.validate()
        }
    }

    /// 64 hexadecimal digits, either case.
    static func fingerprintValid(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy(\.isHexDigit)
    }

    static func nonzero(_ identifier: UUID) -> Bool {
        withUnsafeBytes(of: identifier.uuid) { $0.contains { $0 != 0 } }
    }

    /// Text C reads whole: no NUL inside.
    static func cText(_ text: String) -> Bool {
        !text.utf8.contains(0)
    }
}

enum RotorFSPeerProofHelperMode: Equatable, Sendable {
    case client
    case server
}

/// One physical peer proof: the client connects to `address` and `port`,
/// the server listens on `address` and `port`, 0 for one the kernel picks;
/// either proves this Mac over its RDMA device `rdmaDevice` for the
/// transaction, the trust ID and the 32-byte challenge as 64 hexadecimal
/// digits.
struct RotorFSPeerProofHelperCommand: Equatable, Sendable {
    let mode: RotorFSPeerProofHelperMode
    let address: String
    let rdmaDevice: String
    let port: UInt16
    let transactionID: UUID
    let trustID: UUID
    let challenge: String

    static let transactionRefusal = "transaction-id must be a nonzero UUID"
    static let trustRefusal = "trust-id must be a nonzero UUID"

    /// The challenge's 32 bytes, or nil unless it is exactly 64
    /// hexadecimal digits, either case.
    var challengeBytes: [UInt8]? {
        let digits = Array(challenge.utf8)
        guard digits.count == 2 * Int(TLPeerProofChallengeBytes) else {
            return nil
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Int(TLPeerProofChallengeBytes))
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let high = digits[index].hexValue,
                  let low = digits[index + 1].hexValue else { return nil }
            bytes.append(high << 4 | low)
        }
        return bytes
    }

    /// Refuses a proof the helper cannot run: identifiers that are zero or
    /// equal, a challenge that is not 64 hexadecimal digits, a client
    /// without a port, or an address or device C would read cut short.
    func validate() throws {
        guard RotorFSHelperCommand.nonzero(transactionID) else {
            throw RotorFSHelperCommand.Failure.invalid(Self.transactionRefusal)
        }
        guard RotorFSHelperCommand.nonzero(trustID) else {
            throw RotorFSHelperCommand.Failure.invalid(Self.trustRefusal)
        }
        guard transactionID != trustID else {
            throw RotorFSHelperCommand.Failure.invalid(
                "transaction-id and trust-id must be distinct")
        }
        guard challengeBytes != nil else {
            throw RotorFSHelperCommand.Failure.invalid(
                "challenge must contain exactly 64 hexadecimal digits")
        }
        guard port != 0 || mode == .server else {
            throw RotorFSHelperCommand.Failure.invalid(
                "requested dimensions exceed safety limits")
        }
        guard RotorFSHelperCommand.cText(address),
              RotorFSHelperCommand.cText(rdmaDevice) else {
            throw RotorFSHelperCommand.Failure.invalid(
                "the address and device must be text without NUL")
        }
    }
}

/// The authenticated RDMA route probe toward one share: the server's
/// address and share port, the server's SPKI fingerprint the channels are
/// pinned to, the trust and share it asks under, and the exact local RDMA
/// device whose routes it proves.
struct TLShareRouteProbeCommand: Equatable, Sendable {
    let address: String
    let port: UInt16
    let rdmaDevice: String
    let peerFingerprint: String
    let trustID: UUID
    let shareID: UUID

    static let identitiesRefusal =
        "route probe requires valid trust, share and device identities"

    /// Refuses a probe the helper cannot run: a zero trust or share, a
    /// device that is not 1 to 63 letters, digits and underscores, a
    /// fingerprint that is not 64 hexadecimal digits, port 0, or an address
    /// C would read cut short.
    func validate() throws {
        let device = rdmaDevice.utf8
        guard RotorFSHelperCommand.nonzero(trustID),
              RotorFSHelperCommand.nonzero(shareID),
              !device.isEmpty, device.count < Int(TLShareRDMADeviceBytes),
              device.allSatisfy({ $0.isLetterOrDigit || $0 == UInt8(ascii: "_") })
        else {
            throw RotorFSHelperCommand.Failure.invalid(Self.identitiesRefusal)
        }
        guard RotorFSHelperCommand.fingerprintValid(peerFingerprint) else {
            throw RotorFSHelperCommand.Failure.invalid(
                "peer-fingerprint must contain exactly 64 hexadecimal digits")
        }
        guard port != 0 else {
            throw RotorFSHelperCommand.Failure.invalid(
                "requested dimensions exceed safety limits")
        }
        guard RotorFSHelperCommand.cText(address) else {
            throw RotorFSHelperCommand.Failure.invalid(
                "the address and device must be text without NUL")
        }
    }
}

private extension UInt8 {
    var hexValue: UInt8? {
        switch self {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return self - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return self - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return self - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}
