import AppKit
import Foundation

/// The Agent's open panel for a folder to share. A sandboxed process reads
/// only folders it was granted itself, so the panel that grants the folder
/// is the Agent's, not the App's: the App asks over XPC, the panel opens
/// as a window of the Agent, and the reply carries the Agent's own grant
/// for the chosen folder.
///
/// One panel at a time: a second request while one is open is refused. A
/// client that goes away cancels its panel.
final class RotorFSShareFolderChooser: @unchecked Sendable {
    /// How a panel ended.
    enum PanelOutcome: Sendable {
        case chose(URL)
        case cancelled
        /// The panel could not be shown (`NSModalResponse.abort`).
        case unavailable
    }

    /// Shows the panel at `start` and calls back once with its outcome;
    /// returns a closure that cancels the panel (calling back with
    /// `.cancelled`).
    typealias Presenter = @Sendable (
        _ start: URL,
        _ completion: @escaping @Sendable (PanelOutcome) -> Void
    ) -> @Sendable () -> Void

    /// One open panel; `cancel` closes it, once.
    final class Session: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelPanel: (@Sendable () -> Void)?

        fileprivate init() {}

        fileprivate func attach(_ cancel: @escaping @Sendable () -> Void) {
            lock.withLock { cancelPanel = cancel }
        }

        func cancel() {
            let cancel: (@Sendable () -> Void)? = lock.withLock {
                defer { cancelPanel = nil }
                return cancelPanel
            }
            cancel?()
        }
    }

    private let presenter: Presenter
    /// Where the folder the user last chose is recorded. The Agent's own
    /// domain: the record is this process's memory of the dialog, not
    /// configuration the App reads.
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var active: Session?

    init(
        presenter: @escaping Presenter = RotorFSShareFolderChooser.openPanel,
        defaults: UserDefaults = .standard
    ) {
        self.presenter = presenter
        self.defaults = defaults
    }

    /// Whether a panel is open.
    var isPresenting: Bool {
        lock.withLock { active != nil }
    }

    /// Opens the panel and replies once: the chosen folder with the
    /// Agent's grant, no folder when the user cancelled, or the command
    /// error when a panel is already open, could not be shown, or the
    /// grant could not be minted. The returned session cancels this panel.
    @discardableResult
    func choose(
        completion: @escaping @Sendable (
            RotorFSServiceValueReply<RotorFSShareFolderChoice>
        ) -> Void
    ) -> Session? {
        let session = Session()
        let admitted: Bool = lock.withLock {
            guard active == nil else { return false }
            active = session
            return true
        }
        guard admitted else {
            completion(RotorFSServiceValueReply(error: RotorFSCommandError(
                code: "folder_chooser_busy", step: "share_creation",
                message: "RotorFS is already asking for a folder to share.",
                recovery: "Finish or cancel the open folder dialog, then retry.")))
            return nil
        }
        // Where the panel opens is decided here, off the main thread: the
        // recorded folder is stat'ed, and one on a volume that has gone
        // would hold the main thread for the mount timeout before the
        // dialog appeared.
        let start = Self.startDirectory(remembered: lastChosenFolder())
        let cancel = presenter(start) { [weak self] outcome in
            self?.lock.withLock {
                if self?.active === session { self?.active = nil }
            }
            let chooser = self
            // Minting the grant touches the folder's volume; the live
            // panel calls back on the main thread, which must not wait
            // on that.
            DispatchQueue.global(qos: .userInitiated).async {
                let reply = Self.reply(for: outcome)
                // Where the next panel opens. AppKit remembers a folder of
                // its own, but never reports it before `begin`, so RotorFS
                // keeps its own record — of a folder it could actually
                // grant, so a refused choice does not move it.
                if case .chose(let url) = outcome, reply.error == nil {
                    chooser?.recordChosenFolder(url)
                }
                completion(reply)
            }
        }
        session.attach(cancel)
        return session
    }

    private static func reply(
        for outcome: PanelOutcome
    ) -> RotorFSServiceValueReply<RotorFSShareFolderChoice> {
        switch outcome {
        case .cancelled:
            return RotorFSServiceValueReply(
                value: RotorFSShareFolderChoice(folder: nil))
        case .unavailable:
            return RotorFSServiceValueReply(error: RotorFSCommandError(
                code: "folder_chooser_unavailable", step: "share_creation",
                message: "RotorFS could not show the folder dialog.",
                recovery: "Try choosing the folder again. If it keeps failing, log out and back in."))
        case .chose(let url):
            do {
                let grant = try RotorFSShareFolderGrant.grant(for: url)
                return RotorFSServiceValueReply(value: RotorFSShareFolderChoice(
                    folder: RotorFSChosenShareFolder(
                        path: url.path, name: url.lastPathComponent,
                        grant: grant)))
            } catch {
                return RotorFSServiceValueReply(
                    error: RotorFSCommandErrorMapping.commandError(
                        error, step: "share_creation"))
            }
        }
    }

    /// The user's home folder as the password database names it.
    /// `NSHomeDirectory()` in this process is the Agent's sandbox
    /// container, which holds nothing the user would share; the open
    /// panel runs out of process and browses the real home regardless of
    /// the sandbox.
    static var homeDirectory: URL {
        if let entry = getpwuid(getuid()) {
            let path = String(cString: entry.pointee.pw_dir)
            if !path.isEmpty {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// The defaults key holding the folder the user last chose.
    static let lastChosenFolderKey = "RotorFSLastChosenShareFolder"

    /// The folder the user last chose, as RotorFS recorded it when the
    /// choice was made. AppKit remembers one of its own, but
    /// `NSOpenPanel.directoryURL` answers its constant default before
    /// `begin` and never that memory, so the panel cannot be asked where
    /// it would open and RotorFS keeps the record itself.
    func lastChosenFolder() -> URL? {
        guard let path = defaults.string(forKey: Self.lastChosenFolderKey),
              !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    func recordChosenFolder(_ url: URL) {
        defaults.set(url.path, forKey: Self.lastChosenFolderKey)
    }

    /// Where a new panel opens: the folder the user last chose, or the
    /// login account's home when there is none — the first time it is
    /// asked — or when that folder no longer resolves to a directory,
    /// having been deleted or left on a volume that is gone.
    static func startDirectory(
        remembered: URL?,
        isReachableDirectory: (URL) -> Bool =
            RotorFSShareFolderChooser.isReachableDirectory,
        home: URL = RotorFSShareFolderChooser.homeDirectory
    ) -> URL {
        guard let remembered, isReachableDirectory(remembered) else {
            return home
        }
        return remembered
    }

    static func isReachableDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(
            atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    /// The live panel: a window of the Agent, brought to the front. The
    /// App yields activation to the Agent before it asks.
    static let openPanel: Presenter = { start, completion in
        let panel = RotorFSMainThreadPanel()
        DispatchQueue.main.async {
            panel.present(start: start, completion: completion)
        }
        return { DispatchQueue.main.async { panel.cancel() } }
    }
}

/// An `NSOpenPanel` owned on the main thread, completing exactly once.
private final class RotorFSMainThreadPanel: @unchecked Sendable {
    private var panel: NSOpenPanel?
    private var completion: (@Sendable (RotorFSShareFolderChooser.PanelOutcome) -> Void)?

    func present(
        start: URL,
        completion: @escaping @Sendable (RotorFSShareFolderChooser.PanelOutcome) -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        self.completion = completion
        MainActor.assumeIsolated {
            let panel = NSOpenPanel()
            panel.title = "Choose a Folder to Share"
            panel.message = "RotorFS shares the folder you choose with paired computers."
            panel.prompt = "Choose Folder"
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.canCreateDirectories = true
            panel.directoryURL = start
            panel.level = .modalPanel
            self.panel = panel
            NSApplication.shared.activate()
            panel.begin { [self] response in
                self.panel = nil
                switch response {
                case .OK:
                    if let url = panel.url {
                        complete(with: .chose(url))
                    } else {
                        complete(with: .cancelled)
                    }
                case .abort:
                    complete(with: .unavailable)
                default:
                    complete(with: .cancelled)
                }
            }
            panel.makeKeyAndOrderFront(nil)
        }
    }

    /// Closes the panel and completes the choice as cancelled at once;
    /// the panel's own completion handler, whenever it runs, then finds
    /// nothing left to complete.
    func cancel() {
        dispatchPrecondition(condition: .onQueue(.main))
        if let panel {
            self.panel = nil
            MainActor.assumeIsolated {
                panel.cancel(nil)
                panel.close()
            }
        }
        complete(with: .cancelled)
    }

    private func complete(with outcome: RotorFSShareFolderChooser.PanelOutcome) {
        guard let completion else { return }
        self.completion = nil
        completion(outcome)
    }
}
