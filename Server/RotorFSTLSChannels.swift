import Darwin
import Foundation
import RotorFSCore
import Security

/// The channel table over `RotorFSTLSChannel` (`RotorFSChannelIO`,
/// Core/RotorFSCore.h) through which the Rust share server, peer
/// proof and route probe reach the authenticated channels their Swift host
/// opens. A channel crosses as the unmanaged pointer of its object, carrying
/// a retain its holder owns (`retainedHandle`). Every entry but retain and
/// release borrows that retain for the call, so a call adds no reference
/// counting of its own and the liveness checks cost what the channel's own
/// do. Each entry returns the channel's errno; none crosses into Rust
/// through errno.
enum RotorFSTLSChannels {
    static let io = RotorFSChannelIO(
        read: { channel, bytes, length, timeout in
            guard let bytes else { return -Int(EINVAL) }
            return borrow(channel, otherwise: -Int(EINVAL)) {
                $0.read(into: bytes, count: length, timeoutMilliseconds: timeout)
            }
        },
        write: { channel, bytes, length, timeout in
            guard let bytes else { return EINVAL }
            return borrow(channel, otherwise: EINVAL) {
                $0.write(bytes, count: length, timeoutMilliseconds: timeout)
            }
        },
        finish: { channel, timeout in
            borrow(channel, otherwise: EINVAL) { $0.finish(timeoutMilliseconds: timeout) }
        },
        waitReadable: { channel, timeout in
            borrow(channel, otherwise: -EINVAL) {
                $0.waitReadable(timeoutMilliseconds: timeout)
            }
        },
        peerClosed: { channel in borrow(channel, otherwise: EINVAL) { $0.peerClosed() } },
        cancel: { channel in borrow(channel, otherwise: ()) { $0.cancel() } },
        retain: { channel in
            guard let channel else { return nil }
            _ = Unmanaged<RotorFSTLSChannel>.fromOpaque(channel).retain()
            return channel
        },
        release: { channel in
            guard let channel else { return }
            Unmanaged<RotorFSTLSChannel>.fromOpaque(channel).release()
        },
        linkClass: { channel in
            borrow(channel, otherwise: nil) { linkClassName($0.linkClass) }
        },
        peerFingerprint: { channel, fingerprint in
            guard let fingerprint else { return EINVAL }
            return borrow(channel, otherwise: EINVAL) { channel in
                let digits = channel.peerFingerprint.rawValue
                let count = TLSPKIFingerprint.byteCount * 2
                guard digits.utf8.count == count else { return EACCES }
                // The digits and their NUL.
                digits.withCString { _ = memcpy(fingerprint, $0, count + 1) }
                return 0
            }
        },
        peerCertificate: { channel, certificate, certificateBytes in
            guard let certificateBytes else { return EINVAL }
            return borrow(channel, otherwise: EINVAL) {
                copy($0.peerCertificate, to: certificate, bytes: certificateBytes)
            }
        },
        arrivalInterface: { channel, name in
            guard let name else { return EINVAL }
            return borrow(channel, otherwise: EINVAL) { channel in
                guard let interface = channel.arrivalInterface else { return ENOENT }
                let count = interface.utf8.count
                // An interface's name and its NUL fit IF_NAMESIZE.
                guard count > 0, count < Int(IF_NAMESIZE) else { return ENOENT }
                interface.withCString { _ = memcpy(name, $0, count + 1) }
                return 0
            }
        })

    /// The table's pointer for `channel`, carrying one new retain, which the
    /// table's release drops.
    static func retainedHandle(_ channel: RotorFSTLSChannel) -> UnsafeMutableRawPointer {
        Unmanaged.passRetained(channel).toOpaque()
    }

    /// The identity this Mac presents over TLS, and its certificate's DER,
    /// from the identity store: the Keychain identity. EACCES with the
    /// store's text when it cannot be loaded or its certificate is not
    /// valid now.
    static func localIdentity() throws(RotorFSTLSError) -> (
        identity: SecIdentity, certificate: Data
    ) {
        do {
            let loaded = try TLIdentityStore().loadIdentity()
            return (loaded.secIdentity, loaded.peerIdentity.certificateDER)
        } catch {
            throw RotorFSTLSError(EACCES, error.localizedDescription)
        }
    }

    /// Copies `der` to `certificate`, `*bytes` in and out: 0, or EMSGSIZE
    /// with `*bytes` set to its size when it does not fit.
    static func copy(
        _ der: Data, to certificate: UnsafeMutablePointer<UInt8>?,
        bytes: UnsafeMutablePointer<Int>
    ) -> Int32 {
        guard let certificate, bytes.pointee >= der.count else {
            bytes.pointee = der.count
            return EMSGSIZE
        }
        der.copyBytes(to: certificate, count: der.count)
        bytes.pointee = der.count
        return 0
    }

    /// Runs `body` on the channel behind `channel` without a retain of its
    /// own: the caller's retain keeps it alive for the call.
    @inline(__always)
    private static func borrow<Result>(
        _ channel: UnsafeMutableRawPointer?, otherwise: Result,
        _ body: (RotorFSTLSChannel) -> Result
    ) -> Result {
        guard let channel else { return otherwise }
        return Unmanaged<RotorFSTLSChannel>.fromOpaque(channel)._withUnsafeGuaranteedRef(body)
    }

    /// A link's wire name, a NUL-terminated constant of the image, or nil
    /// without evidence.
    static func linkClassName(_ linkClass: RotorFSLinkClass) -> UnsafePointer<CChar>? {
        let name: StaticString
        switch linkClass {
        case .ethernet: name = "ethernet"
        case .wifi: name = "wifi"
        case .thunderbolt: name = "thunderbolt"
        case .unknown: return nil
        }
        return UnsafeRawPointer(name.utf8Start).assumingMemoryBound(to: CChar.self)
    }
}
