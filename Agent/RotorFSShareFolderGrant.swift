import Foundation

/// The Agent's own access to a shared folder. The user chooses the folder
/// in the Agent's open panel or sends it through Finder's Service. The
/// Agent mints its own app-scoped bookmark from either temporary grant
/// and gives it to the App as an opaque value for the share confirmation.
/// Once the share is saved, the Agent holds access from that bookmark for
/// as long as it hosts the share.
///
/// Every resolution here runs under a runtime lease or a verb deadline, so
/// none may mount a volume or show a dialog: a folder on a volume that is
/// not mounted resolves as missing.
enum RotorFSShareFolderGrant {
    /// The largest bookmark the configuration accepts.
    static let maximumBookmarkBytes = TLProductStore.maximumShareBookmarkBytes

    private static let quietResolution: URL.BookmarkResolutionOptions =
        [.withoutUI, .withoutMounting]

    /// Security-scoped access the hosted share holds until its server has
    /// exited.
    final class Access: @unchecked Sendable {
        let url: URL
        private let scoped: Bool
        private let lock = NSLock()
        private var ended = false

        fileprivate init(url: URL, scoped: Bool) {
            self.url = url
            self.scoped = scoped
        }

        func end() {
            lock.lock()
            defer { lock.unlock() }
            guard !ended else { return }
            ended = true
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
    }

    /// Agent's open panel: mints the Agent's app-scoped bookmark for the
    /// folder the user chose, while the panel's grant is held.
    static func grant(for folder: URL) throws -> Data {
        var isDirectory: ObjCBool = false
        guard folder.isFileURL,
              FileManager.default.fileExists(
                atPath: folder.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw TLProductError.invalidPath(
                "The chosen item is not a folder.")
        }
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let bookmark: Data
        do {
            bookmark = try folder.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            throw TLProductError.invalidPath(
                "RotorFS could not keep access to the chosen folder: \(error.localizedDescription)")
        }
        guard bookmark.count <= maximumBookmarkBytes else {
            throw TLProductError.invalidPath(
                "RotorFS could not keep access to the chosen folder: its grant is too large.")
        }
        return bookmark
    }

    /// Finder grants the App temporary access, carried here in a bookmark
    /// created with no options. Resolving that implicit bookmark starts
    /// access automatically, so the one unconditional stop balances its
    /// lifetime even when validation or persistent bookmark creation fails.
    /// Only the Agent's new app-scoped bookmark leaves this method. The
    /// temporary bookmark is never saved, and no share is created here.
    static func adoptSelectedFolder(_ bookmark: Data) throws -> RotorFSChosenShareFolder {
        guard !bookmark.isEmpty, bookmark.count <= maximumBookmarkBytes else {
            throw TLProductError.invalidPath(
                "The selected folder grant is empty or too large.")
        }
        var stale = false
        let folder: URL
        do {
            folder = try URL(
                resolvingBookmarkData: bookmark, options: quietResolution,
                relativeTo: nil, bookmarkDataIsStale: &stale)
        } catch {
            throw TLProductError.invalidPath(
                "RotorFS could not access the selected folder: \(error.localizedDescription)")
        }
        defer { folder.stopAccessingSecurityScopedResource() }
        guard folder.isFileURL else {
            throw TLProductError.invalidPath("The selected item is not a folder.")
        }
        let values: URLResourceValues
        do {
            values = try folder.resourceValues(forKeys: [
                .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isAliasFileKey,
            ])
        } catch {
            throw TLProductError.invalidPath(
                "RotorFS could not inspect the selected folder: \(error.localizedDescription)")
        }
        guard values.isDirectory == true, values.isPackage == false,
              values.isSymbolicLink == false, values.isAliasFile == false,
              FileManager.default.isReadableFile(atPath: folder.path) else {
            throw TLProductError.invalidPath(
                "Choose a readable folder, not a file, package, alias, or symbolic link.")
        }
        return RotorFSChosenShareFolder(
            path: folder.path, name: folder.lastPathComponent,
            grant: try grant(for: folder))
    }

    /// App to Agent: resolves the grant the Agent minted for the folder
    /// and runs `body` with the path and the bookmark the share keeps,
    /// refreshed when stale, while security-scoped access is held.
    ///
    /// The scope covers `body` because saving the share is not the end of
    /// touching the folder: the store validates the path it is given, and
    /// under the sandbox that validation can only see a folder outside the
    /// container while the grant is held. Releasing first would make Add
    /// Share reject a folder the user had just chosen in the panel.
    static func withAdoptedGrant<Value>(
        _ grant: Data, _ body: (String, Data?) throws -> Value
    ) throws -> Value {
        guard !grant.isEmpty, grant.count <= maximumBookmarkBytes else {
            throw TLProductError.invalidPath(
                "The shared folder grant is empty or too large.")
        }
        var stale = false
        let url: URL
        do {
            url = try URL(
                resolvingBookmarkData: grant,
                options: quietResolution.union([.withSecurityScope]),
                relativeTo: nil, bookmarkDataIsStale: &stale)
        } catch {
            throw TLProductError.invalidPath(
                "The shared folder grant could not be resolved: \(error.localizedDescription)")
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var isDirectory: ObjCBool = false
        guard url.isFileURL,
              FileManager.default.fileExists(
                atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw TLProductError.invalidPath(
                "The shared folder grant does not name a folder.")
        }
        guard stale else { return try body(url.path, grant) }
        let refreshed = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil, relativeTo: nil)
        return try body(url.path, refreshed.flatMap {
            $0.count <= maximumBookmarkBytes ? $0 : nil
        } ?? grant)
    }

    /// Agent at launch: resolves its own bookmark and starts access to the
    /// folder. A stale bookmark still resolves; the refreshed one is
    /// returned so the caller can save it.
    static func beginAccess(_ bookmark: Data) throws -> (access: Access, refreshed: Data?) {
        var stale = false
        let url: URL
        do {
            url = try URL(
                resolvingBookmarkData: bookmark,
                options: quietResolution.union([.withSecurityScope]),
                relativeTo: nil, bookmarkDataIsStale: &stale)
        } catch {
            throw TLProductError.invalidPath(
                "RotorFS no longer has access to the shared folder: \(error.localizedDescription) Remove the share and add the folder again.")
        }
        let scoped = url.startAccessingSecurityScopedResource()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue
        else {
            if scoped { url.stopAccessingSecurityScopedResource() }
            throw TLProductError.invalidPath(
                "The shared folder is missing. Remove the share and add the folder again.")
        }
        let refreshed: Data? = stale
            ? try? url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil, relativeTo: nil)
            : nil
        return (Access(url: url, scoped: scoped), refreshed)
    }

    /// Runs work against the folder the Agent's bookmark resolves to,
    /// holding security-scoped access for its duration, and answers nil
    /// when the bookmark no longer names a folder.
    ///
    /// Resolving a bookmark is not the same as being allowed to look at
    /// what it names. A sandboxed Agent reaches a folder outside its
    /// container only while it holds the scope, so every check — the
    /// directory test here, the readability and writability tests the
    /// callers make, and any store mutation that repeats them — has to
    /// happen inside it. Probing without the scope reports a perfectly
    /// good share as inaccessible.
    ///
    /// Do the work in the closure. Returning the path and using it after
    /// this returns puts the work back outside the scope, which is the
    /// same bug in a shape that looks like the fix.
    static func withResolvedFolder<Value>(
        _ bookmark: Data, _ probe: (URL) throws -> Value
    ) rethrows -> Value? {
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: quietResolution.union([.withSecurityScope]),
            relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue
        else { return nil }
        return try probe(url)
    }
}
