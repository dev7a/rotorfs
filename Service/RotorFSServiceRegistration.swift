import Foundation
import ServiceManagement

enum RotorFSInstallationError: LocalizedError {
    case applicationNotInstalled

    var errorDescription: String? {
        switch self {
        case .applicationNotInstalled:
            return "Move RotorFS to \(rotorFSInstalledApplicationPath), eject the disk image, and open the installed copy before enabling its service."
        }
    }
}

enum RotorFSInstallation {
    static let applicationURL = URL(
        fileURLWithPath: rotorFSInstalledApplicationPath,
        isDirectory: true)

    static func isInstalledApplication(
        at bundleURL: URL = Bundle.main.bundleURL
    ) -> Bool {
        let installedURL = applicationURL.standardizedFileURL
        return bundleURL.standardizedFileURL == installedURL &&
            installedURL.resolvingSymlinksInPath() == installedURL
    }

    static func fileSystemExtensionURL(
        in bundleURL: URL = Bundle.main.bundleURL
    ) -> URL {
        bundleURL.appendingPathComponent(
            "Contents/Helpers/RotorFSAgent.app/Contents/Extensions/RotorFSFileSystem.appex",
            isDirectory: true)
    }

    static func isPackagedFileSystemExtension(
        at extensionURL: URL,
        in bundleURL: URL = Bundle.main.bundleURL
    ) -> Bool {
        let packagedURL = fileSystemExtensionURL(
            in: bundleURL).standardizedFileURL
        return extensionURL.standardizedFileURL == packagedURL &&
            packagedURL.resolvingSymlinksInPath() == packagedURL
    }

    static func requireInstalledApplication(
        at bundleURL: URL = Bundle.main.bundleURL
    ) throws {
        guard isInstalledApplication(at: bundleURL) else {
            throw RotorFSInstallationError.applicationNotInstalled
        }
    }
}

enum RotorFSRegistrationChange: Equatable {
    case none
    case register
    case unregister

    static func required(
        current: RotorFSServiceRegistrationState, enabled: Bool
    ) -> RotorFSRegistrationChange {
        switch (current, enabled) {
        case (.notRegistered, true), (.notFound, true):
            return .register
        case (.enabled, false), (.requiresApproval, false):
            return .unregister
        case (.enabled, true), (.requiresApproval, true),
             (.notRegistered, false), (.notFound, false):
            return .none
        }
    }
}

enum RotorFSServiceRegistration {
    private static var service: SMAppService {
        SMAppService.agent(plistName: rotorFSAgentPlistName)
    }

    static var state: RotorFSServiceRegistrationState {
        registrationState(for: service)
    }

    @discardableResult
    static func register() throws -> RotorFSServiceRegistrationState {
        try RotorFSInstallation.requireInstalledApplication()
        // Opening the UI must never stop an enabled Agent. An unavailable
        // handshake is not evidence that replacing a live service is safe.
        // An Agent the app was replaced under retires itself once nothing
        // is in use, and launchd starts the installed one; the installer
        // unregisters the old Agent only after its in-use checks, and the
        // app only for a job that names a copy that is not installed
        // (`reregister()`).
        return try setRegistration(service, enabled: true)
    }

    @discardableResult
    static func unregister() throws -> RotorFSServiceRegistrationState {
        try setRegistration(service, enabled: false)
    }

    /// The one time the app unregisters an enabled Agent: launchd's job
    /// names a copy of RotorFS that is not the installed one
    /// (`RotorFSServiceStrayAgentMarker`), or launchd has no job at all
    /// although the registration is enabled (`agentJobIsMissing()`), and
    /// only the job submitted again from the installed copy starts the
    /// Agent before the next login. Neither job runs an Agent that shares,
    /// so stopping it costs nothing.
    @discardableResult
    static func reregister() throws -> RotorFSServiceRegistrationState {
        try RotorFSInstallation.requireInstalledApplication()
        _ = try setRegistration(service, enabled: false)
        return try setRegistration(service, enabled: true)
    }

    /// Whether the registration is enabled and launchd has no job that
    /// advertises the Agent's service. A login with the app in the Trash
    /// can leave it so, and nothing loads the job again before the next
    /// login: `register()` sees it enabled. A job launchd holds without
    /// running, even one it cannot start, still advertises the service, and
    /// so does an Agent from before an update. False when it cannot be
    /// told.
    static func agentJobIsMissing() -> Bool {
        guard state == .enabled,
              let team = try? RotorFSCodeSigning.currentTeamIdentifier(),
              let advertised = isAdvertised(
                rotorFSAgentMachServiceName(teamIdentifier: team))
        else { return false }
        return !advertised
    }

    /// Whether a job in this session advertises the Mach service `name`,
    /// asked of the bootstrap server as an XPC connection would ask it;
    /// nil when the lookup cannot be made. `bootstrap_look_up` is in
    /// libSystem but not in Swift's Darwin module.
    static func isAdvertised(_ name: String) -> Bool? {
        typealias LookUp = @convention(c) (
            mach_port_t, UnsafePointer<CChar>, UnsafeMutablePointer<mach_port_t>
        ) -> kern_return_t
        let unknownService: kern_return_t = 1102  // BOOTSTRAP_UNKNOWN_SERVICE
        var bootstrap: mach_port_t = 0
        guard let symbol = dlsym(
                UnsafeMutableRawPointer(bitPattern: -2),  // RTLD_DEFAULT
                "bootstrap_look_up"),
              task_get_special_port(
                mach_task_self_, TASK_BOOTSTRAP_PORT, &bootstrap) == KERN_SUCCESS
        else { return nil }
        defer { mach_port_deallocate(mach_task_self_, bootstrap) }
        let lookUp = unsafeBitCast(symbol, to: LookUp.self)
        var port: mach_port_t = 0
        let result = name.withCString { lookUp(bootstrap, $0, &port) }
        switch result {
        case KERN_SUCCESS:
            mach_port_deallocate(mach_task_self_, port)
            return true
        case unknownService:
            return false
        default:
            return nil
        }
    }

    /// `--service-register` verification only, as the installer runs it:
    /// retry startup without replacing the Agent or changing its
    /// registration when it is slow or unavailable.
    static func verifyRunningAgent() throws {
        for attempt in 0..<3 {
            do {
                _ = try RotorFSServiceClient()
                return
            } catch {
                if attempt == 2 { throw error }
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }
}

enum RotorFSUIStartupRegistration {
    private static var service: SMAppService { SMAppService.mainApp }

    static var state: RotorFSServiceRegistrationState {
        registrationState(for: service)
    }

    static func isRequested(
        in state: RotorFSServiceRegistrationState
    ) -> Bool {
        state == .enabled || state == .requiresApproval
    }

    @discardableResult
    static func setLaunchAtLogin(
        _ enabled: Bool
    ) throws -> RotorFSServiceRegistrationState {
        try setRegistration(service, enabled: enabled)
    }
}

private func registrationState(
    for service: SMAppService
) -> RotorFSServiceRegistrationState {
    switch service.status {
    case .notRegistered: return .notRegistered
    case .enabled: return .enabled
    case .requiresApproval: return .requiresApproval
    case .notFound: return .notFound
    @unknown default: return .notFound
    }
}

private func setRegistration(
    _ service: SMAppService, enabled: Bool
) throws -> RotorFSServiceRegistrationState {
    let current = registrationState(for: service)
    switch RotorFSRegistrationChange.required(
        current: current, enabled: enabled) {
    case .none:
        break
    case .register:
        try service.register()
    case .unregister:
        try service.unregister()
    }
    return registrationState(for: service)
}
