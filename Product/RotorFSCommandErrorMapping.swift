import Foundation

/// The presentation of a product error as the bounded, secret-free command
/// error the App shows. The Agent presents the App's verbs' failures
/// through it.
enum RotorFSCommandErrorMapping {
    static func commandError(
        _ error: Error, step: String
    ) -> RotorFSCommandError {
        if let commandError = error as? RotorFSCommandError {
            return commandError
        }
        if let multiLink = error as? RotorFSMultiLinkConnectionFailure {
            return multiLink.commandError(step: step)
        }
        if let queuePairs = error as? RotorFSQueuePairsUnavailable {
            return queuePairs.commandError
        }
        if let identity = error as? TLIdentityError {
            let code: String
            let recovery: String
            switch identity {
            case .notConfigured:
                code = "identity_not_configured"
                recovery = "Wait for RotorFS to set up the identity of this Mac, then try again."
            case .missingAccessGroup:
                code = "helper_authentication_failed"
                recovery = "Reinstall the complete signed RotorFS app bundle."
            case .invalidFingerprint, .invalidKey, .invalidCertificate:
                code = "identity_invalid"
                recovery = "Stop and review the RotorFS identity of this Mac before retrying."
            case .securityFailure:
                code = "identity_inaccessible"
                recovery = "Unlock the login Keychain and retry."
            }
            return .init(
                code: code, step: step, message: error.localizedDescription,
                recovery: recovery)
        }
        if let tls = error as? TLPinnedTLSError {
            let code: String
            switch tls {
            case .configuration: code = "tls_configuration_failed"
            case .connection: code = "authenticated_connection_failed"
            case .transport: code = "authenticated_transport_lost"
            case .localNetworkDenied:
                return .init(
                    code: "local_network_access_denied", step: step,
                    message: RotorFSLocalNetworkPermission.diagnosis,
                    recovery: RotorFSLocalNetworkPermission.action)
            }
            return .init(
                code: code, step: step, message: error.localizedDescription,
                recovery: "Check that the other Mac is awake and connected, then try again.")
        }
        let code: String
        switch error as? TLProductError {
        case .invalidName: code = "invalid_name"
        case .invalidPath: code = "invalid_path"
        case .invalidAddress: code = "invalid_address"
        case .duplicateName: code = "duplicate_name"
        case .duplicatePort: code = "duplicate_port"
        case .notFound: code = "not_found"
        case .invalidConfiguration: code = "invalid_configuration"
        case .staleState: code = "stale_state"
        case .conflictingRequest: code = "conflicting_request"
        // A held lease needs no code of its own: its sentence says what is
        // busy, and nothing that reads these codes answers it differently.
        case .busy, .system: code = "system_error"
        case nil: code = "command_failed"
        }
        return .init(
            code: code, step: step, message: error.localizedDescription,
            recovery: recovery(for: code, step: step))
    }

    /// The App has no Refresh: it reads the Agent again by itself every
    /// few seconds, so a refusal that newer state may answer asks for a
    /// moment's wait.
    static let waitForUpdateRecovery =
        "Wait a few seconds for RotorFS to update, then try again."

    static func recovery(for code: String, step: String) -> String {
        switch code {
        case "duplicate_name":
            return "Choose a different name and retry."
        case "invalid_path" where step == "share_access":
            return "Make sure you can write to the shared folder, then try again."
        case "invalid_name", "invalid_path", "invalid_address":
            return "Correct the highlighted value and retry."
        case "not_found", "invalid_configuration":
            // A configuration nothing can read never gets this far: the
            // Agent refuses the verb with the configuration-problem
            // sentence, whose remedy is Reset RotorFS…. What is left is a
            // request the saved state no longer matches.
            return waitForUpdateRecovery
        case "stale_state":
            return "Wait a few seconds for RotorFS to update, then try again if the change is still needed."
        case "conflicting_request":
            // The sentence names no dialog; the Share a Folder sheet
            // replaces it with its own wording.
            return "The folder is already shared under this request. Change the existing share's access instead of creating another."
        default:
            if step == "share_access" {
                return waitForUpdateRecovery
            }
            return "Retry the operation."
        }
    }
}
