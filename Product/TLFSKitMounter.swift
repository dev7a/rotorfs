import FSKit
import Foundation

// The FSClient mount runs on a worker thread of the Agent's connect session
// that asked for it; the mount itself outlives its caller.
private final class TLFSKitMountOutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<String, Error>?

    func set(_ value: Result<String, Error>) {
        lock.lock()
        defer { lock.unlock() }
        if stored == nil { stored = value }
    }

    var value: Result<String, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

enum TLFSKitMounter {
    static let extensionBundleID = "com.dev7a.RotorFS.agent.filesystem"

    // Asks fskitd to mount the resource as a single-volume filesystem and
    // waits for the outcome with no deadline: the caller owns the request
    // until fskitd reports its outcome, so a mount can never publish after
    // the caller stopped watching for it. The system chooses and creates
    // the mount point under /Volumes. Requires
    // com.apple.developer.fskit.mount.
    static func mount(resourceURL: URL) -> Result<String, Error> {
        let completed = DispatchSemaphore(value: 0)
        let outcome = TLFSKitMountOutcomeBox()
        FSClient.shared.mountSingleVolume(
            resource: FSGenericURLResource(url: resourceURL),
            bundleID: extensionBundleID,
            options: []
        ) { mountPath, error in
            if let mountPath {
                outcome.set(.success(mountPath.path))
            } else {
                outcome.set(.failure(error ?? TLProductError.system(
                    "The system did not report a mount outcome.")))
            }
            completed.signal()
        }
        completed.wait()
        return outcome.value ?? .failure(TLProductError.system(
            "The system did not report a mount outcome."))
    }
}
