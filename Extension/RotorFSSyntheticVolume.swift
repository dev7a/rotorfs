import FSKit
import Foundation
import RotorFSCore

/// rotorfs://synthetic is a no-network test volume: it mounts with no peer
/// or broker and serves one read-only pattern file, so FSKit's own read path
/// can be exercised and measured with none of RotorFS's transport in it. Its
/// reads fill FSKit's buffer synchronously in the read callback, with no
/// lanes or executor in between. FSKit calls it through the V3 handlers
/// (FSVolumeHandler, FSVolumeReadWriteHandler and FSVolumeDataCacheHandler).
/// Its Rust core (CoreRust/src/synthetic.rs) owns the namespace, the
/// metadata, the cookies, the read bounds and the cache policy; FSKit's
/// objects stay here. Every handler answers on the caller's thread.
final class RotorFSSyntheticVolume: FSVolume, FSVolume.Handler, FSVolume.ReadWriteHandler,
    FSVolume.DataCacheHandler, @unchecked Sendable
{
    /// An item of a synthetic volume: its identifier and type, which any
    /// synthetic volume answers attributes for.
    final class Item: FSItem, @unchecked Sendable {
        let identifier: UInt64
        let type: FSItem.ItemType

        init(_ identifier: UInt64, type: FSItem.ItemType) {
            self.identifier = identifier
            self.type = type
            super.init()
        }
    }

    /// The immutable core, at an address its calls borrow.
    private let core: UnsafeMutablePointer<RotorFSSyntheticCore>
    let rootItem: Item
    private let fileItem: Item
    private let capabilities = FSVolume.SupportedCapabilities()

    /// A volume whose pattern file is `fileSize` bytes.
    init(identifier: FSVolume.Identifier, name: FSFileName, fileSize: UInt64) {
        let core = RotorFSSyntheticCreate(fileSize, FSItem.Identifier.rootDirectory.rawValue)
        let storage = UnsafeMutablePointer<RotorFSSyntheticCore>.allocate(capacity: 1)
        storage.initialize(to: core)
        self.core = storage
        rootItem = Item(core.rootID, type: .directory)
        fileItem = Item(core.fileID, type: .file)
        super.init(volumeID: identifier, volumeName: name)
        capabilities.supportsPersistentObjectIDs = core.persistentIDs
        capabilities.supportsSymbolicLinks = core.symbolicLinks
        capabilities.supportsHardLinks = core.hardLinks
        capabilities.supportsSparseFiles = core.sparseFiles
        capabilities.supportsFastStatFS = core.fastStatFS
        capabilities.supports2TBFiles = core.largeFiles
        capabilities.supports64BitObjectIDs = core.wideIDs
        capabilities.doesNotSupportImmutableFiles = core.immutableUnsupported
        capabilities.doesNotSupportSettingFilePermissions = core.permissionsUnsupported
        capabilities.caseFormat = core.caseSensitive ? .sensitive : .insensitive
    }

    deinit { core.deallocate() }

    // MARK: - Path configuration and capabilities

    var maximumLinkCount: Int { Int(core.pointee.maximumLinks) }
    var maximumNameLength: Int { Int(core.pointee.maximumName) }
    var restrictsOwnershipChanges: Bool { core.pointee.restrictOwnership }
    var truncatesLongNames: Bool { core.pointee.truncateNames }
    var maximumFileSize: UInt64 { core.pointee.fileSize }
    var requestedMountOptions: FSVolume.MountOptions { core.pointee.readOnly ? .readOnly : [] }
    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities { capabilities }
    var isDataCacheInhibited: Bool { core.pointee.inhibitDataCache }

    var volumeStatistics: FSStatFSResult {
        let statistics = FSStatFSResult(fileSystemTypeName: "rotorfs-synthetic")
        statistics.blockSize = Int(core.pointee.blockSize)
        statistics.ioSize = Int(core.pointee.ioSize)
        statistics.totalBytes = core.pointee.fileSize
        statistics.usedBytes = core.pointee.fileSize
        return statistics
    }

    // MARK: - Lifecycle

    func activateVolume(
        options: FSTaskOptions,
        replyHandler reply: @escaping @Sendable (FSActivateResult?, (any Error)?) -> Void
    ) {
        reply(FSActivateResult(rootItem: rootItem), nil)
    }

    func deactivateVolume(
        options: FSDeactivateOptions, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void
    ) {
        reply(nil)
    }

    func mount(options: FSTaskOptions, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        RotorFSTelemetry.shared.recordEvent("mount", detail: "fixture=generated_synthetic")
        reply(nil)
    }

    func unmount(replyHandler reply: @escaping @Sendable () -> Void) { reply() }

    func synchronize(flags: FSSyncFlags, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        reply(nil)
    }

    func reclaimItem(_ item: FSItem, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        _ = item.tryReclaim {}
        reply(nil)
    }

    // MARK: - Names and attributes

    func lookupItem(
        named name: FSFileName, in directory: FSItem, context: FSContext,
        replyHandler reply: @escaping @Sendable (FSLookupItemResult?, (any Error)?) -> Void
    ) {
        var found = RotorFSSyntheticItem()
        let bytes = name.string.map { Array($0.utf8) } ?? []
        let error = RotorFSSyntheticLookup(core, directory === rootItem, bytes, bytes.count, &found)
        guard error == 0 else { return reply(nil, Self.error(error)) }
        let item = found.kind == 1 ? rootItem : fileItem
        reply(
            FSLookupItemResult(foundItem: item, itemName: name, itemAttributes: attributes(of: item)),
            nil)
    }

    func getAttributes(
        _ desiredAttributes: FSItem.GetAttributesRequest, of item: FSItem, context: FSContext,
        replyHandler reply: @escaping @Sendable (FSGetAttributesResult?, (any Error)?) -> Void
    ) {
        let item = item as? Item
        var metadata = RotorFSSyntheticItem()
        let error = RotorFSSyntheticAttributes(
            core, item != nil, item?.identifier ?? 0, Self.kind(item?.type), &metadata)
        guard let item, error == 0 else { return reply(nil, Self.error(error)) }
        reply(FSGetAttributesResult(attributes: Self.attributes(metadata, item.type)), nil)
    }

    func setAttributes(
        _ newAttributes: FSItem.SetAttributesRequest, on item: FSItem, context: FSContext,
        replyHandler reply: @escaping @Sendable (FSSetAttributesResult?, (any Error)?) -> Void
    ) {
        reply(nil, Self.error(core.pointee.mutationError))
    }

    func enumerateDirectory(
        _ directory: FSItem, startingAt cookie: FSDirectoryCookie, verifier: FSDirectoryVerifier,
        attributes: FSItem.GetAttributesRequest?, packer: FSDirectoryEntryPacker,
        context: FSContext,
        replyHandler reply: @escaping @Sendable (FSEnumerateDirectoryResult?, (any Error)?) -> Void
    ) {
        let error = withExtendedLifetime(packer) {
            RotorFSSyntheticEnumerate(
                core, directory === rootItem, cookie == .initial, cookie.rawValue, attributes != nil,
                Unmanaged.passUnretained(packer).toOpaque(), Self.pack)
        }
        guard error == 0 else {
            // A cookie past the listing names no entry: the caller restarts.
            return reply(
                nil,
                error == ESTALE
                    ? NSError(domain: FSKitErrorDomain, code: FSError.Code.invalidDirectoryCookie.rawValue)
                    : Self.error(error))
        }
        reply(FSEnumerateDirectoryResult(verifier: core.pointee.verifier), nil)
    }

    func readSymbolicLink(
        _ item: FSItem, context: FSContext,
        replyHandler reply: @escaping @Sendable (FSReadSymlinkResult?, (any Error)?) -> Void
    ) {
        reply(nil, Self.error(core.pointee.readlinkError))
    }

    func createItem(
        named name: FSFileName, type: FSItem.ItemType, in directory: FSItem,
        attributes newAttributes: FSItem.SetAttributesRequest, context: FSContext,
        replyHandler reply: @escaping @Sendable (FSCreateItemResult?, (any Error)?) -> Void
    ) {
        reply(nil, Self.error(core.pointee.mutationError))
    }

    func createSymbolicLink(
        named name: FSFileName, in directory: FSItem,
        attributes newAttributes: FSItem.SetAttributesRequest, linkContents contents: FSFileName,
        context: FSContext,
        replyHandler reply: @escaping @Sendable (FSCreateSymlinkResult?, (any Error)?) -> Void
    ) {
        reply(nil, Self.error(core.pointee.mutationError))
    }

    func createLink(
        to item: FSItem, named name: FSFileName, in directory: FSItem, context: FSContext,
        replyHandler reply: @escaping @Sendable (FSCreateLinkResult?, (any Error)?) -> Void
    ) {
        reply(nil, Self.error(core.pointee.mutationError))
    }

    func removeItem(
        _ item: FSItem, named name: FSFileName, from directory: FSItem, context: FSContext,
        replyHandler reply: @escaping @Sendable (FSRemoveItemResult?, (any Error)?) -> Void
    ) {
        reply(nil, Self.error(core.pointee.mutationError))
    }

    func renameItem(
        _ item: FSItem, inDirectory sourceDirectory: FSItem, named sourceName: FSFileName,
        to destinationName: FSFileName, inDirectory destinationDirectory: FSItem,
        overItem: FSItem?, context: FSContext,
        replyHandler reply: @escaping @Sendable (FSRenameItemResult?, (any Error)?) -> Void
    ) {
        reply(nil, Self.error(core.pointee.mutationError))
    }

    // MARK: - Reads, writes and the kernel's cache

    /// Answers before it returns, so its reply does not escape: FSKit's
    /// reply block is called where FSKit passed it, never copied.
    func read(
        from item: FSItem, at offset: off_t, length: Int, into buffer: FSMutableFileDataBuffer,
        replyHandler reply: @Sendable (FSReadFileResult?, (any Error)?) -> Void
    ) {
        let result = RotorFSSyntheticReadFile(
            core, item === fileItem, offset, length, Unmanaged.passUnretained(buffer).toOpaque(),
            buffer.length)
        guard result.error == 0 else { return reply(nil, Self.error(result.error)) }
        reply(
            FSReadFileResult(
                bytesRead: result.length, itemAttributes: Self.attributes(result.item, .file)),
            nil)
    }

    func write(
        contents: Data, to item: FSItem, at offset: off_t,
        replyHandler reply: @escaping @Sendable (FSWriteFileResult?, (any Error)?) -> Void
    ) {
        reply(nil, Self.error(core.pointee.mutationError))
    }

    func open(
        _ item: FSItem, modes: FSVolume.OpenModes, cacheMode mode: FSVolume.DataCacheMode,
        context: FSContext,
        replyHandler reply: @escaping @Sendable (FSOpenItemResult?, (any Error)?) -> Void
    ) {
        var readCache = false
        let error = RotorFSSyntheticOpen(core, modes.contains(.write), mode != .none, &readCache)
        guard error == 0 else { return reply(nil, Self.error(error)) }
        reply(FSOpenItemResult(grantedCoherency: readCache ? .readCache : .noCache), nil)
    }

    func upgrade(
        _ item: FSItem, cacheMode mode: FSVolume.DataCacheMode, context: FSContext,
        replyHandler reply: @escaping @Sendable (FSUpgradeItemResult?, (any Error)?) -> Void
    ) {
        var readCache = false
        let error = RotorFSSyntheticOpen(core, false, mode != .none, &readCache)
        guard error == 0 else { return reply(nil, Self.error(error)) }
        reply(FSUpgradeItemResult(grantedCoherency: readCache ? .readCache : .noCache), nil)
    }

    func close(_ item: FSItem, context: FSContext, replyHandler reply: @escaping @Sendable () -> Void) {
        reply()
    }

    // MARK: - FSKit's objects

    /// The attributes of one of this volume's own items.
    private func attributes(of item: Item) -> FSItem.Attributes {
        var metadata = RotorFSSyntheticItem()
        _ = RotorFSSyntheticAttributes(core, true, item.identifier, Self.kind(item.type), &metadata)
        return Self.attributes(metadata, item.type)
    }

    /// The core's kind of an item: 1 for a directory, 2 for a file, 0 for
    /// anything else.
    private static func kind(_ type: FSItem.ItemType?) -> UInt32 {
        type == .directory ? 1 : type == .file ? 2 : 0
    }

    private static func error(_ code: Int32) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    /// The attributes FSKit is handed for the core's metadata. Every time
    /// is the core's fixed epoch.
    private static func attributes(_ item: RotorFSSyntheticItem, _ type: FSItem.ItemType)
        -> FSItem.Attributes
    {
        let attributes = FSItem.Attributes()
        let fixed = timespec(tv_sec: Int(item.epoch), tv_nsec: 0)
        attributes.type = type
        attributes.mode = item.mode
        attributes.linkCount = item.links
        attributes.uid = getuid()
        attributes.gid = getgid()
        attributes.size = item.size
        attributes.allocSize = item.size
        attributes.fileID = FSItem.Identifier(rawValue: item.itemID)!
        attributes.parentID = FSItem.Identifier(rawValue: item.parentID)!
        attributes.accessTime = fixed
        attributes.modifyTime = fixed
        attributes.changeTime = fixed
        attributes.birthTime = fixed
        attributes.addedTime = fixed
        attributes.inhibitKernelOffloadedIO = item.inhibitOffloadedIO
        return attributes
    }

    /// Packs one entry into FSKit's packer, which `packer` borrows.
    private static let pack: RotorFSSyntheticPack = { packer, name, item, cookie, wanted in
        let item = item!.pointee
        let type: FSItem.ItemType = item.kind == 1 ? .directory : .file
        return Unmanaged<FSDirectoryEntryPacker>.fromOpaque(packer!)._withUnsafeGuaranteedRef {
            $0.packEntry(
                name: FSFileName(string: String(cString: name!)), itemType: type,
                itemID: FSItem.Identifier(rawValue: item.itemID)!,
                nextCookie: FSDirectoryCookie(rawValue: cookie),
                attributes: wanted ? attributes(item, type) : nil)
        }
    }
}
