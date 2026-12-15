import CryptoKit
import Foundation
import Security

struct TLSPKIFingerprint: Codable, Hashable, Sendable, CustomStringConvertible {
    static let byteCount = 32
    let rawValue: String

    init(_ value: String) throws {
        let canonical = value.lowercased()
        guard canonical.utf8.count == Self.byteCount * 2,
              canonical.allSatisfy({ $0.isHexDigit }) else {
            throw TLIdentityError.invalidFingerprint
        }
        rawValue = canonical
    }

    var description: String { rawValue }

    init(from decoder: Decoder) throws {
        try self.init(try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    static func certificateFingerprint(_ certificate: SecCertificate) throws -> Self {
        guard let key = SecCertificateCopyKey(certificate) else {
            throw TLIdentityError.invalidCertificate
        }
        return try publicKeyFingerprint(key)
    }

    static func publicKeyFingerprint(_ key: SecKey) throws -> Self {
        guard let attributes = SecKeyCopyAttributes(key) as? [CFString: Any],
              attributes[kSecAttrKeyType] as? String ==
                (kSecAttrKeyTypeECSECPrimeRandom as String),
              attributes[kSecAttrKeySizeInBits] as? Int == 256 else {
            throw TLIdentityError.invalidKey
        }
        var error: Unmanaged<CFError>?
        guard let representation = SecKeyCopyExternalRepresentation(key, &error) as Data?,
              representation.count == 65, representation.first == 0x04 else {
            throw TLIdentityError.securityFailure(
                error?.takeRetainedValue().localizedDescription ??
                    "the public key is not an exportable P-256 key")
        }
        let digest = SHA256.hash(data: try TLX509Certificate.subjectPublicKeyInfo(
            publicKey: representation))
        return try TLSPKIFingerprint(digest.map { String(format: "%02x", $0) }.joined())
    }
}

enum TLIdentityReadinessStatus: String, Codable, Sendable {
    case configured
    case notConfigured = "not_configured"
    case inaccessible
}

struct TLIdentityReadiness: Codable, Equatable, Sendable {
    var status: TLIdentityReadinessStatus
    var fingerprint: TLSPKIFingerprint?
    var detail: String?
}

struct TLPeerIdentity: Sendable {
    var fingerprint: TLSPKIFingerprint
    var certificateDER: Data
}

enum TLIdentityError: LocalizedError {
    case notConfigured
    case invalidFingerprint
    case invalidKey
    case invalidCertificate
    case missingAccessGroup
    case securityFailure(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "The RotorFS identity of this Mac isn’t set up."
        case .invalidFingerprint:
            return "The peer fingerprint must be exactly 64 hexadecimal characters."
        case .invalidKey:
            return "The RotorFS identity key is not a P-256 key."
        case .invalidCertificate:
            return "The RotorFS identity certificate is invalid or does not match its key."
        case .missingAccessGroup:
            return "This copy of RotorFS is missing the shared identity Keychain entitlement."
        case .securityFailure(let detail):
            return "RotorFS identity is inaccessible: \(detail)"
        }
    }
}

final class TLIdentityStore {
    static let keyApplicationTag = "com.dev7a.RotorFS.identity.v1"
    static let certificateLabel = "com.dev7a.RotorFS.identity.v1"
    static let accessGroupSuffix = ".com.dev7a.RotorFS.identity"

    func readiness() -> TLIdentityReadiness {
        do {
            let identity = try loadIdentity()
            return TLIdentityReadiness(
                status: .configured,
                fingerprint: identity.peerIdentity.fingerprint,
                detail: nil)
        } catch TLIdentityError.notConfigured {
            return TLIdentityReadiness(status: .notConfigured)
        } catch {
            return TLIdentityReadiness(
                status: .inaccessible,
                detail: error.localizedDescription)
        }
    }

    @discardableResult
    func create() throws -> TLPeerIdentity {
        try withExclusiveIdentityMutation {
            try createLocked()
        }
    }

    private func createLocked() throws -> TLPeerIdentity {
        let current = readiness()
        switch current.status {
        case .configured:
            return try loadIdentity().peerIdentity
        case .inaccessible:
            throw TLIdentityError.securityFailure(
                current.detail ?? "the existing identity could not be read")
        case .notConfigured:
            break
        }

        let accessGroup = try Self.currentAccessGroup()
        if let privateKey = try Self.storedPrivateKey(accessGroup: accessGroup) {
            guard try Self.storedCertificate(accessGroup: accessGroup) == nil else {
                throw TLIdentityError.invalidCertificate
            }
            return try Self.installCertificate(
                for: privateKey, accessGroup: accessGroup)
        }
        guard try Self.storedCertificate(accessGroup: accessGroup) == nil else {
            throw TLIdentityError.securityFailure(
                "an identity certificate exists without its private key")
        }

        let tag = Data(Self.keyApplicationTag.utf8)
        let privateAttributes: [CFString: Any] = [
            kSecAttrIsPermanent: true,
            kSecAttrApplicationTag: tag,
            kSecAttrAccessGroup: accessGroup,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
            kSecPrivateKeyAttrs: privateAttributes,
            kSecUseDataProtectionKeychain: true,
        ]
        var keyError: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &keyError) else {
            throw TLIdentityError.securityFailure(
                keyError?.takeRetainedValue().localizedDescription ??
                    "Security.framework could not create the private key")
        }
        do {
            return try Self.installCertificate(
                for: privateKey, accessGroup: accessGroup)
        } catch {
            SecItemDelete(Self.keyQuery(accessGroup: accessGroup) as CFDictionary)
            SecItemDelete(Self.certificateQuery(accessGroup: accessGroup) as CFDictionary)
            throw error
        }
    }

    func renewCertificateWhileLocked() throws -> TLPeerIdentity {
        let accessGroup = try Self.currentAccessGroup()
        let loaded: (
            secIdentity: SecIdentity, privateKey: SecKey, peerIdentity: TLPeerIdentity
        )
        do {
            loaded = try loadIdentity(requireCurrentCertificate: false)
        } catch TLIdentityError.notConfigured {
            if let privateKey = try Self.storedPrivateKey(accessGroup: accessGroup) {
                guard try Self.storedCertificate(accessGroup: accessGroup) == nil else {
                    throw TLIdentityError.invalidCertificate
                }
                return try Self.installCertificate(
                    for: privateKey, accessGroup: accessGroup)
            }
            guard try Self.storedCertificate(accessGroup: accessGroup) == nil else {
                throw TLIdentityError.securityFailure(
                    "an identity certificate exists without its private key")
            }
            throw TLIdentityError.notConfigured
        }
        let newDER = try TLX509Certificate.makeSelfSigned(privateKey: loaded.privateKey)
        guard let newCertificate = SecCertificateCreateWithData(
            kCFAllocatorDefault, newDER as CFData) else {
            throw TLIdentityError.invalidCertificate
        }
        let oldDER = loaded.peerIdentity.certificateDER
        let query = Self.certificateQuery(accessGroup: accessGroup)
        let deleteStatus = SecItemDelete(query as CFDictionary)
        guard deleteStatus == errSecSuccess else {
            throw TLIdentityError.securityFailure(
                SecCopyErrorMessageString(deleteStatus, nil) as String? ??
                    "the old certificate could not be removed")
        }
        do {
            try Self.addCertificate(newCertificate, accessGroup: accessGroup)
        } catch {
            if let oldCertificate = SecCertificateCreateWithData(
                kCFAllocatorDefault, oldDER as CFData) {
                try? Self.addCertificate(oldCertificate, accessGroup: accessGroup)
            }
            throw error
        }
        let renewed = try loadIdentity().peerIdentity
        guard renewed.fingerprint == loaded.peerIdentity.fingerprint else {
            throw TLIdentityError.invalidCertificate
        }
        return renewed
    }

    func withExclusiveIdentityMutation<Result>(
        _ mutation: () throws -> Result
    ) throws -> Result {
        let store = TLProductStore(configurationURL:
            TLProductStore.defaultConfigurationURL(environment: [:]))
        try store.prepareConfigurationDirectory()
        let lease = try TLRuntimeLease(
            lockURL: store.configurationURL.deletingLastPathComponent()
                .appendingPathComponent(".identity.lock", isDirectory: false),
            unavailableMessage:
                "The RotorFS identity is changing. Try the command again.",
            inheritedByExec: false)
        return try withExtendedLifetime(lease) {
            try mutation()
        }
    }

    func loadIdentity() throws -> (
        secIdentity: SecIdentity, privateKey: SecKey, peerIdentity: TLPeerIdentity
    ) {
        try loadIdentity(requireCurrentCertificate: true)
    }

    private func loadIdentity(
        requireCurrentCertificate: Bool
    ) throws -> (
        secIdentity: SecIdentity, privateKey: SecKey, peerIdentity: TLPeerIdentity
    ) {
        let accessGroup = try Self.currentAccessGroup()
        guard let privateKey = try Self.storedPrivateKey(accessGroup: accessGroup),
              let certificate = try Self.storedCertificate(accessGroup: accessGroup) else {
            throw TLIdentityError.notConfigured
        }
        return try Self.identityMaterial(
            privateKey: privateKey, certificate: certificate,
            requireCurrentCertificate: requireCurrentCertificate)
    }

    static func identityMaterial(
        privateKey: SecKey, certificate: SecCertificate,
        requireCurrentCertificate: Bool
    ) throws -> (
        secIdentity: SecIdentity, privateKey: SecKey, peerIdentity: TLPeerIdentity
    ) {
        let certificateFingerprint = try TLSPKIFingerprint.certificateFingerprint(
            certificate)
        guard let publicKey = SecKeyCopyPublicKey(privateKey),
              certificateFingerprint == (try TLSPKIFingerprint.publicKeyFingerprint(
                  publicKey)) else {
            throw TLIdentityError.invalidCertificate
        }
        guard let identity = SecIdentityCreate(kCFAllocatorDefault, certificate, privateKey) else {
            throw TLIdentityError.invalidCertificate
        }
        let certificateDER = SecCertificateCopyData(certificate) as Data
        if requireCurrentCertificate {
            try Self.validateCertificate(certificate)
        }
        return (
            identity,
            privateKey,
            TLPeerIdentity(
                fingerprint: certificateFingerprint,
                certificateDER: certificateDER))
    }

    static func currentAccessGroup() throws -> String {
        guard let task = SecTaskCreateFromSelf(kCFAllocatorDefault) else {
            throw TLIdentityError.missingAccessGroup
        }
        var error: Unmanaged<CFError>?
        let value = SecTaskCopyValueForEntitlement(
            task, "keychain-access-groups" as CFString, &error)
        guard let groups = value as? [String],
              let group = groups.first(where: { $0.hasSuffix(accessGroupSuffix) }) else {
            throw TLIdentityError.securityFailure(
                error?.takeRetainedValue().localizedDescription ??
                    TLIdentityError.missingAccessGroup.localizedDescription)
        }
        return group
    }

    private static func storedPrivateKey(accessGroup: String) throws -> SecKey? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(
            keyQuery(accessGroup: accessGroup, returnReference: true) as CFDictionary,
            &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let privateKey = result as! SecKey? else {
            throw TLIdentityError.securityFailure(
                SecCopyErrorMessageString(status, nil) as String? ??
                    "private-key lookup failed")
        }
        return privateKey
    }

    private static func storedCertificate(
        accessGroup: String
    ) throws -> SecCertificate? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(
            certificateQuery(
                accessGroup: accessGroup, returnReference: true) as CFDictionary,
            &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let certificate = result as! SecCertificate? else {
            throw TLIdentityError.securityFailure(
                SecCopyErrorMessageString(status, nil) as String? ??
                    "certificate lookup failed")
        }
        return certificate
    }

    private static func installCertificate(
        for privateKey: SecKey, accessGroup: String
    ) throws -> TLPeerIdentity {
        let certificateDER = try TLX509Certificate.makeSelfSigned(privateKey: privateKey)
        guard let certificate = SecCertificateCreateWithData(
            kCFAllocatorDefault, certificateDER as CFData) else {
            throw TLIdentityError.invalidCertificate
        }
        try addCertificate(certificate, accessGroup: accessGroup)
        do {
            guard SecIdentityCreate(kCFAllocatorDefault, certificate, privateKey) != nil else {
                throw TLIdentityError.invalidCertificate
            }
            return TLPeerIdentity(
                fingerprint: try TLSPKIFingerprint.certificateFingerprint(certificate),
                certificateDER: certificateDER)
        } catch {
            SecItemDelete(certificateQuery(accessGroup: accessGroup) as CFDictionary)
            throw error
        }
    }

    private static func addCertificate(
        _ certificate: SecCertificate, accessGroup: String
    ) throws {
        let attributes: [CFString: Any] = [
            kSecClass: kSecClassCertificate,
            kSecAttrLabel: certificateLabel,
            kSecAttrAccessGroup: accessGroup,
            kSecValueRef: certificate,
            kSecUseDataProtectionKeychain: true,
        ]
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw TLIdentityError.securityFailure(
                SecCopyErrorMessageString(status, nil) as String? ??
                    "certificate storage failed")
        }
    }

    private static func keyQuery(
        accessGroup: String, returnReference: Bool = false
    ) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassKey,
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrApplicationTag: Data(keyApplicationTag.utf8),
            kSecAttrAccessGroup: accessGroup,
            kSecUseDataProtectionKeychain: true,
        ]
        if returnReference {
            query[kSecReturnRef] = true
            query[kSecMatchLimit] = kSecMatchLimitOne
        }
        return query
    }

    private static func certificateQuery(
        accessGroup: String, returnReference: Bool = false
    ) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassCertificate,
            kSecAttrLabel: certificateLabel,
            kSecAttrAccessGroup: accessGroup,
            kSecUseDataProtectionKeychain: true,
        ]
        if returnReference {
            query[kSecReturnRef] = true
            query[kSecMatchLimit] = kSecMatchLimitOne
        }
        return query
    }

    private static func validateCertificate(_ certificate: SecCertificate) throws {
        let policy = SecPolicyCreateBasicX509()
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificate, policy, &trust) == errSecSuccess,
              let trust else {
            throw TLIdentityError.invalidCertificate
        }
        SecTrustSetAnchorCertificates(trust, [certificate] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        var error: CFError?
        guard SecTrustEvaluateWithError(trust, &error) else {
            throw TLIdentityError.securityFailure(
                error?.localizedDescription ?? "the identity certificate is expired or invalid")
        }
    }
}

enum TLX509Certificate {
    private static let signatureAlgorithm = sequence(
        objectIdentifier([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]))
    private static let commonName = sequence(
        set(sequence(
            objectIdentifier([0x55, 0x04, 0x03]),
            tagged(0x0C, Data("RotorFS Device".utf8)))))

    static func makeSelfSigned(privateKey: SecKey, now: Date = Date()) throws -> Data {
        guard let publicKey = SecKeyCopyPublicKey(privateKey) else {
            throw TLIdentityError.invalidKey
        }
        var keyError: Unmanaged<CFError>?
        guard let publicBytes = SecKeyCopyExternalRepresentation(
            publicKey, &keyError) as Data?, publicBytes.count == 65 else {
            throw TLIdentityError.securityFailure(
                keyError?.takeRetainedValue().localizedDescription ??
                    "the P-256 public key could not be exported")
        }
        var serial = Data(count: 16)
        let randomStatus = serial.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, bytes.count, bytes.baseAddress!)
        }
        guard randomStatus == errSecSuccess else {
            throw TLIdentityError.securityFailure("certificate serial generation failed")
        }
        serial[serial.startIndex] &= 0x7F
        if serial.allSatisfy({ $0 == 0 }) { serial[serial.startIndex] = 1 }

        let notBefore = now.addingTimeInterval(-300)
        let notAfter = Calendar(identifier: .gregorian).date(
            byAdding: .year, value: 10, to: now)!
        let tbs = sequence(
            tagged(0xA0, integer(Data([2]))),
            integer(serial),
            signatureAlgorithm,
            commonName,
            sequence(generalizedTime(notBefore), generalizedTime(notAfter)),
            commonName,
            try subjectPublicKeyInfo(publicKey: publicBytes))
        var signError: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            privateKey,
            .ecdsaSignatureMessageX962SHA256,
            tbs as CFData,
            &signError) as Data? else {
            throw TLIdentityError.securityFailure(
                signError?.takeRetainedValue().localizedDescription ??
                    "certificate signing failed")
        }
        return sequence(tbs, signatureAlgorithm, bitString(signature))
    }

    static func subjectPublicKeyInfo(publicKey: Data) throws -> Data {
        guard publicKey.count == 65, publicKey.first == 0x04 else {
            throw TLIdentityError.invalidKey
        }
        return sequence(
            sequence(
                objectIdentifier([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]),
                objectIdentifier([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07])),
            bitString(publicKey))
    }

    private static func sequence(_ values: Data...) -> Data {
        tagged(0x30, values.reduce(into: Data()) { $0.append($1) })
    }

    private static func set(_ value: Data) -> Data { tagged(0x31, value) }

    private static func integer(_ value: Data) -> Data {
        var canonical = value.drop(while: { $0 == 0 })
        if canonical.isEmpty { canonical = Data([0])[...] }
        var bytes = Data(canonical)
        if bytes.first! & 0x80 != 0 { bytes.insert(0, at: 0) }
        return tagged(0x02, bytes)
    }

    private static func objectIdentifier(_ bytes: [UInt8]) -> Data {
        tagged(0x06, Data(bytes))
    }

    private static func bitString(_ bytes: Data) -> Data {
        tagged(0x03, Data([0]) + bytes)
    }

    private static func generalizedTime(_ date: Date) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss'Z'"
        return tagged(0x18, Data(formatter.string(from: date).utf8))
    }

    private static func tagged(_ tag: UInt8, _ content: Data) -> Data {
        Data([tag]) + length(content.count) + content
    }

    private static func length(_ count: Int) -> Data {
        if count < 0x80 { return Data([UInt8(count)]) }
        var value = count
        var bytes: [UInt8] = []
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }
}
