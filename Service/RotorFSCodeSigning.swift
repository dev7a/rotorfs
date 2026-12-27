import Foundation
import Security

/// A code-signing read that failed, with the Security status it failed
/// with, 0 when no call reported one. The description can name a bundle
/// or a signing identifier, so a log keeps it private; the error's domain
/// is fixed and its code is the status, which names nothing, so a log
/// shows them public.
enum RotorFSCodeSigningError: LocalizedError, CustomNSError {
    case unavailable(String, status: OSStatus = 0)

    static var errorDomain: String { "com.dev7a.RotorFS.CodeSigning" }

    var errorCode: Int {
        switch self {
        case .unavailable(_, let status): return Int(status)
        }
    }

    var errorDescription: String? {
        switch self {
        case .unavailable(let detail, _): return detail
        }
    }
}

/// What one piece of signed code is: its unique hash — the hash of its
/// code directory, which any change to the executable, its Info.plist or
/// its sealed resources changes — and the team and signing identifier it
/// was signed with. The team is nil for an ad hoc or unsigned build. The
/// hash and the identifier are nil only for a running image whose file was
/// replaced before they could be read (`runningCodeIdentity()`): unknown,
/// so the hash equals no installed one.
struct RotorFSCodeIdentity: Equatable, Sendable {
    let uniqueHash: Data?
    let teamIdentifier: String?
    let signingIdentifier: String?
}

enum RotorFSCodeSigning {
    static func currentTeamIdentifier() throws -> String {
        var code: SecCode?
        let copySelfStatus = SecCodeCopySelf([], &code)
        guard copySelfStatus == errSecSuccess, let code else {
            throw RotorFSCodeSigningError.unavailable(
                "Could not inspect the current code signature (status \(copySelfStatus)).",
                status: copySelfStatus)
        }
        var staticCode: SecStaticCode?
        let copyStaticStatus = SecCodeCopyStaticCode(code, [], &staticCode)
        guard copyStaticStatus == errSecSuccess, let staticCode else {
            throw RotorFSCodeSigningError.unavailable(
                "Could not inspect the current static code signature (status \(copyStaticStatus)).",
                status: copyStaticStatus)
        }
        var information: CFDictionary?
        let copyInfoStatus = SecCodeCopySigningInformation(
            staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
        guard copyInfoStatus == errSecSuccess,
              let values = information as? [CFString: Any],
              let teamIdentifier = values[kSecCodeInfoTeamIdentifier] as? String,
              teamIdentifier.range(
                of: #"^[A-Z0-9]+$"#, options: .regularExpression) != nil
        else {
            throw RotorFSCodeSigningError.unavailable(
                "RotorFS service control requires an Apple-signed build with a Team ID.",
                status: copyInfoStatus)
        }
        return teamIdentifier
    }

    static func agentRequirement(teamIdentifier: String) -> String {
        requirement(
            teamIdentifier: teamIdentifier,
            identifiers: [rotorFSAgentSigningIdentifier])
    }

    /// The clients of the Agent's first service: the App alone.
    static func controlClientRequirement(teamIdentifier: String) -> String {
        let identifiers = [rotorFSAppSigningIdentifier]
        return requirement(
            teamIdentifier: teamIdentifier, identifiers: identifiers)
    }

    /// The clients of the Agent's second service: the `rotorfs` command
    /// alone, in every build.
    static func commandClientRequirement(teamIdentifier: String) -> String {
        requirement(
            teamIdentifier: teamIdentifier,
            identifiers: [rotorFSCommandSigningIdentifier])
    }


    /// The code this process is running, read from its static code: its
    /// unique hash and what it was signed as. The Agent takes it once, at
    /// startup, and the App once at launch; see the decision below.
    static func runningCodeIdentity() throws -> RotorFSCodeIdentity {
        var code: SecCode?
        let copySelfStatus = SecCodeCopySelf([], &code)
        guard copySelfStatus == errSecSuccess, let code else {
            throw RotorFSCodeSigningError.unavailable(
                "Could not inspect the running code (status \(copySelfStatus)).",
                status: copySelfStatus)
        }
        return try runningCodeIdentity(
            validityStatus: SecCodeCheckValidity(code, [], nil),
            staticIdentity: {
                var staticCode: SecStaticCode?
                let copyStaticStatus = SecCodeCopyStaticCode(
                    code, [], &staticCode)
                guard copyStaticStatus == errSecSuccess, let staticCode else {
                    throw RotorFSCodeSigningError.unavailable(
                        "Could not inspect the running static code (status \(copyStaticStatus)).",
                        status: copyStaticStatus)
                }
                let signature = try signingInformation(of: staticCode)
                return RotorFSCodeIdentity(
                    uniqueHash: signature.uniqueHash,
                    teamIdentifier: signature.teamIdentifier,
                    signingIdentifier: signature.signingIdentifier)
            },
            entitledTeam: entitledTeamIdentifier)
    }

    /// The running identity from what validating the running code said.
    /// Valid: the file the process was launched from still is the code it
    /// runs, so its static code says what that is. `errSecCSStaticCodeChanged`:
    /// the file was replaced after the process started — an update that
    /// landed between exec and this read, which is all that status says —
    /// and now hashes to the replacement, so the hash and the identifier
    /// are unknown, and the team comes from the entitlements the kernel
    /// holds for the process, which no file written since can change. An
    /// unknown hash equals no installed one, so an Agent in that state
    /// retires like any other replaced Agent once the installed build
    /// validates against that team, and the relaunched one reads its own
    /// hash. Any other failure throws, and the Agent then never retires,
    /// so a build that never validates cannot relaunch in a loop.
    static func runningCodeIdentity(
        validityStatus: OSStatus,
        staticIdentity: () throws -> RotorFSCodeIdentity,
        entitledTeam: () -> String?
    ) throws -> RotorFSCodeIdentity {
        switch validityStatus {
        case errSecSuccess:
            return try staticIdentity()
        case errSecCSStaticCodeChanged:
            return RotorFSCodeIdentity(
                uniqueHash: nil, teamIdentifier: entitledTeam(),
                signingIdentifier: nil)
        default:
            throw RotorFSCodeSigningError.unavailable(
                "The running code does not validate (status \(validityStatus)).",
                status: validityStatus)
        }
    }

    /// The team in this process's own entitlements, as the kernel holds
    /// them for the running image. The signed builds carry it; an ad hoc
    /// build has none.
    static func entitledTeamIdentifier() -> String? {
        guard let task = SecTaskCreateFromSelf(nil),
              let team = SecTaskCopyValueForEntitlement(
                task, "com.apple.developer.team-identifier" as CFString, nil)
                as? String,
              team.range(of: #"^[A-Z0-9]+$"#, options: .regularExpression)
                != nil else {
            return nil
        }
        return team
    }

    /// The unique hash the code at `url` claims in its signature, read
    /// without validating it: cheap enough to ask every few seconds. It
    /// only ever tells the Agent that nothing changed; a hash that differs
    /// from the running one is validated before anything acts on it. A
    /// missing, unsigned or unreadable bundle throws.
    static func claimedUniqueHash(at url: URL) throws -> Data {
        // The unique hash is basic information: no certificate chain is
        // read for it.
        try signingInformation(of: staticCode(at: url), flags: []).uniqueHash
    }

    /// Validates the bundle at `url` as `signingIdentifier` signed by
    /// `teamIdentifier`, every architecture and strictly, its nested code
    /// too when asked, and answers the unique hash of the code it
    /// validated. A bundle that is missing, partly copied, or signed by
    /// anyone else throws.
    static func validatedUniqueHash(
        at url: URL, teamIdentifier: String, signingIdentifier: String,
        checkingNestedCode: Bool
    ) throws -> Data {
        let code = try staticCode(at: url)
        var requirement: SecRequirement?
        let requirementText = Self.requirement(
            teamIdentifier: teamIdentifier,
            identifiers: [signingIdentifier]) as CFString
        let requirementStatus = SecRequirementCreateWithString(
            requirementText, [], &requirement)
        guard requirementStatus == errSecSuccess, let requirement else {
            throw RotorFSCodeSigningError.unavailable(
                "Could not construct the requirement for \(signingIdentifier) (status \(requirementStatus)).",
                status: requirementStatus)
        }
        var flags = kSecCSCheckAllArchitectures | kSecCSStrictValidate
        if checkingNestedCode { flags |= kSecCSCheckNestedCode }
        let validityStatus = SecStaticCodeCheckValidity(
            code, SecCSFlags(rawValue: flags), requirement)
        guard validityStatus == errSecSuccess else {
            throw RotorFSCodeSigningError.unavailable(
                "\(url.lastPathComponent) does not validate as \(signingIdentifier) (status \(validityStatus)).",
                status: validityStatus)
        }
        return try signingInformation(of: code).uniqueHash
    }

    private static func staticCode(at url: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        let status = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        guard status == errSecSuccess, let code else {
            throw RotorFSCodeSigningError.unavailable(
                "Could not inspect \(url.lastPathComponent) (status \(status)).",
                status: status)
        }
        return code
    }

    private static func signingInformation(
        of code: SecStaticCode,
        flags: SecCSFlags = SecCSFlags(rawValue: kSecCSSigningInformation)
    ) throws -> (
        uniqueHash: Data, teamIdentifier: String?, signingIdentifier: String?
    ) {
        var information: CFDictionary?
        let status = SecCodeCopySigningInformation(code, flags, &information)
        guard status == errSecSuccess,
              let values = information as? [CFString: Any],
              let unique = values[kSecCodeInfoUnique] as? Data,
              !unique.isEmpty else {
            throw RotorFSCodeSigningError.unavailable(
                "The code is not signed (status \(status)).",
                status: status)
        }
        let team = (values[kSecCodeInfoTeamIdentifier] as? String)
            .flatMap { $0.isEmpty ? nil : $0 }
        return (
            unique, team, values[kSecCodeInfoIdentifier] as? String)
    }

    private static func requirement(
        teamIdentifier: String, identifiers: [String]
    ) -> String {
        let identifierRequirement = identifiers
            .map { "identifier \"\($0)\"" }
            .joined(separator: " or ")
        return "anchor apple generic and certificate leaf[subject.OU] = \"\(teamIdentifier)\" and (\(identifierRequirement))"
    }
}
