import FSKit
import Foundation
import RotorFSCore

/// A share's FSKit volume. FSKit calls it through the V3 handlers
/// (FSVolumeHandler, FSVolumeReadWriteHandler and FSVolumeDataCacheHandler);
/// every handler runs in the volume's Rust core (CoreRust/src/volume*.rs),
/// which owns the volume's condition, its serial executor and its foreground
/// read workers. Swift hands the core FSKit's objects and names, and builds
/// each reply from the values the core hands back: results from its
/// projections and errors from its failures, when it replies.
///
/// An operation other than a read or a write runs on the core's serial
/// executor as a `Work`, whose completion runs once the core retired the
/// operation's fences. A read moves its reply into the core, which answers
/// it from a read worker; a write is admitted on the caller's thread and
/// copied and answered on a global-queue worker. Replies may run on any of
/// those threads, and no Swift lock is held across one.
final class RotorFSRemoteVolume: FSVolume, FSVolume.Handler, FSVolume.ReadWriteHandler,
    FSVolume.DataCacheHandler, @unchecked Sendable
{
    typealias ReadReply = @Sendable (FSReadFileResult?, (any Error)?) -> Void

    /// A read's reply as it lies in the core's reply slot. The struct keeps
    /// the closure at its own representation, which the slot holds as is; a
    /// bare closure stored as a generic value would be wrapped in a second
    /// context.
    struct ReplySlot {
        let reply: ReadReply
    }

    /// The Rust core, which this volume destroys when it goes. It holds the
    /// reader it runs every operation through until then.
    private(set) var core: OpaquePointer!
    private let fileObjects = RotorFSFileObjects()
    private let capabilities = FSVolume.SupportedCapabilities()

    /// The volume over the share the Rust reader `reader` serves, whose root
    /// `root` describes. Admission and a buffered write wait up to
    /// `admission` for room before they give up.
    init?(
        identifier: FSVolume.Identifier, name: FSFileName, reader: OpaquePointer,
        root: RotorFSFileFacts, readOnly: Bool,
        admission: Duration = .seconds(RotorFSVolumeAdmissionSeconds)
    ) {
        precondition(
            MemoryLayout<ReplySlot>.size == MemoryLayout<RotorFSVolumeReply>.size
                && MemoryLayout<ReplySlot>.alignment <= MemoryLayout<RotorFSVolumeReply>.alignment,
            "a read's reply fits the core's reply slot")
        super.init(volumeID: identifier, volumeName: name)
        var facts = root
        let (seconds, attoseconds) = admission.components
        let nanoseconds = UInt64(seconds) * 1_000_000_000 + UInt64(attoseconds / 1_000_000_000)
        core = withUnsafePointer(to: Self.io) { io in
            withUnsafePointer(to: RotorFSFileObjects.io) { namespace in
                RotorFSVolumeCreate(
                    reader, Unmanaged.passUnretained(self).toOpaque(), io, readOnly,
                    RotorFSReaderWritable(reader), nanoseconds,
                    Unmanaged.passUnretained(fileObjects).toOpaque(), namespace, &facts,
                    FSItem.Identifier.rootDirectory.rawValue)
            }
        }
        guard core != nil else { return nil }
        capabilities.supportsSymbolicLinks = true
        capabilities.supportsSparseFiles = true
        capabilities.supportsFastStatFS = true
        capabilities.supports2TBFiles = true
        capabilities.supportsHiddenFiles = true
        capabilities.supports64BitObjectIDs = true
        capabilities.doesNotSupportImmutableFiles = true
        capabilities.doesNotSupportSettingFilePermissions = true
        // The first sample's StatFS reports the share's case behavior.
        sampleSpace()
        let caseFormat = RotorFSReaderCaseFormat(reader)
        guard caseFormat != 0 else { return nil }
        capabilities.caseFormat =
            caseFormat == UInt32(TLShareCaseSensitive) ? .sensitive : .insensitiveCasePreserving
        _ = Self.smallReadsCache.read()
    }

    deinit { RotorFSVolumeDestroy(core) }

    // MARK: - Path configuration and capabilities

    var maximumLinkCount: Int { Int(Int32.max) }
    var maximumNameLength: Int { Int(NAME_MAX) }
    var maximumFileSize: UInt64 { UInt64(Int64.max) }
    var restrictsOwnershipChanges: Bool { true }
    var truncatesLongNames: Bool { false }
    var isDataCacheInhibited: Bool { false }
    var requestedMountOptions: FSVolume.MountOptions {
        RotorFSVolumeReadOnly(core) ? .readOnly : []
    }
    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities { capabilities }

    var volumeStatistics: FSStatFSResult {
        let space = RotorFSVolumeStatistics(core)
        let result = FSStatFSResult(fileSystemTypeName: "rotorfs")
        result.blockSize = Int(truncatingIfNeeded: space.unit)
        result.ioSize = 16 * Int(TLSharePayloadBytes)
        result.totalBytes = space.total
        result.freeBytes = space.free
        result.availableBytes = space.free
        result.usedBytes = space.total &- space.free
        return result
    }

    /// Samples the share's space and case behavior, on the caller's thread.
    func sampleSpace() { RotorFSVolumeSampleSpace(core) }

    /// Orders the free space replies hand FSKit; see freeSpace().
    private let freeSpaceLock = NSLock()

    /// The free space a reply hands FSKit: the bytes volumeStatistics reports
    /// now. Without it FSKit asks volumeStatistics itself, on a queue of its
    /// own, before it answers the kernel: one more thread hop on the reply of
    /// every write, which an app writing uncached, one write at a time, waits
    /// for each time. FSKit keeps the value whose sequence number, assigned
    /// as it is populated, is highest, so the sample and its population run
    /// under one lock and a later sample always carries a later number.
    func freeSpace() -> FSFreeSpace {
        let space = FSFreeSpace()
        freeSpaceLock.withLock { space.populate(bytes: RotorFSVolumeStatistics(core).free) }
        return space
    }

    // MARK: - Admission

    /// Admits `operation`, which runs on the serial executor once the files
    /// `items` name and the reads `readBarrier` names have retired, and
    /// whose completion, if it leaves one, runs once its own fences retired.
    /// A global operation fences every write. An operation the volume
    /// refuses gets `rejected` instead, on the caller's thread.
    func submit(
        items: [FSItem] = [], global: Bool = false,
        readBarrier: UInt32 = UInt32(RotorFSVolumeReadBarrierAll),
        rejected: @escaping (RotorFSVolumeFailure) -> Void,
        _ operation: @escaping () -> (() -> Void)?
    ) {
        let work = Work(items: items, operation: operation, rejected: rejected)
        withExtendedLifetime((self, work)) {
            RotorFSVolumeSubmit(core, Unmanaged.passUnretained(work).toOpaque(), global, readBarrier)
        }
    }

    /// An admitted operation as the core holds it.
    private final class Work: @unchecked Sendable {
        let items: [FSItem]
        let operation: () -> (() -> Void)?
        let rejected: (RotorFSVolumeFailure) -> Void
        /// What `operation` left to run once its fences retired.
        var completion: (() -> Void)?

        init(
            items: [FSItem], operation: @escaping () -> (() -> Void)?,
            rejected: @escaping (RotorFSVolumeFailure) -> Void
        ) {
            self.items = items
            self.operation = operation
            self.rejected = rejected
        }
    }

    /// A stop's or a revocation's reply as the core holds it.
    private final class FailureReply: @unchecked Sendable {
        let reply: (RotorFSVolumeFailure) -> Void
        init(_ reply: @escaping (RotorFSVolumeFailure) -> Void) { self.reply = reply }
    }

    // MARK: - Lifecycle

    func activateVolume(
        options: FSTaskOptions,
        replyHandler reply: @escaping @Sendable (FSActivateResult?, (any Error)?) -> Void
    ) {
        let root = Unmanaged<FSItem>.fromOpaque(RotorFSVolumeRoot(core)).takeUnretainedValue()
        reply(FSActivateResult(rootItem: root), nil)
    }

    func mount(options: FSTaskOptions, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        reply(nil)
    }

    func deactivateVolume(
        options: FSDeactivateOptions, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void
    ) {
        stop { reply($0.error) }
    }

    func unmount(replyHandler reply: @escaping @Sendable () -> Void) {
        stop { failure in
            if let error = failure.error {
                RotorFSTelemetry.shared.recordEvent(
                    "unmount_write_failure", detail: "errno=\(error.code)",
                    text: error.localizedDescription)
            }
            reply()
        }
    }

    /// Stops the volume: `reply` runs once every operation admitted before it
    /// finished and the volume synchronized.
    private func stop(_ reply: @escaping (RotorFSVolumeFailure) -> Void) {
        let waiter = FailureReply(reply)
        withExtendedLifetime(waiter) {
            RotorFSVolumeStop(core, Unmanaged.passUnretained(waiter).toOpaque())
        }
    }

    func synchronize(flags: FSSyncFlags, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        submit(global: true, rejected: { reply($0.error) }) { [self] in
            let failure = RotorFSVolumeSynchronize(core)
            return { reply(failure.error) }
        }
    }

    func reclaimItem(_ item: FSItem, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        submit(
            items: [item], readBarrier: UInt32(RotorFSVolumeReadBarrierFiles),
            rejected: { reply($0.error) }
        ) { [self] in
            var file: UnsafeMutableRawPointer?
            let failure = RotorFSVolumeChecked(core, Self.pointer(item), &file)
            if let file {
                let record = Unmanaged<AnyObject>.fromOpaque(file).takeRetainedValue()
                _ = item.tryReclaim { [self] in
                    withExtendedLifetime(record) {
                        RotorFSVolumeReclaimAccepted(core, Self.pointer(item), file)
                    }
                }
            }
            return { reply(failure.error) }
        }
    }

    // MARK: - Names and attributes

    func lookupItem(
        named name: FSFileName, in directory: FSItem, context: FSContext,
        replyHandler reply: @escaping @Sendable (FSLookupItemResult?, (any Error)?) -> Void
    ) {
        submit(readBarrier: UInt32(RotorFSVolumeReadBarrierNone), rejected: { reply(nil, $0.error) }) {
            [self] in
            var value = RotorFSVolumeNameResult()
            var lost: UnsafeMutableRawPointer?
            let failure = Self.lend(name.string) {
                RotorFSVolumeLookup(core, Self.pointer(directory), $0, &lost, &value)
            }
            defer { RotorFSVolumeNameResultRelease(&value) }
            if let lost {
                revoke(directory, lost) { reply(nil, $0.error) }
                return nil
            }
            let result =
                failure.code != 0
                ? nil
                : FSLookupItemResult(
                    foundItem: Self.item(value.item), itemName: Self.fileName(value.name),
                    itemAttributes: Self.attributes(value.file))
            return { reply(result, failure.error) }
        }
    }

    func getAttributes(
        _ desiredAttributes: FSItem.GetAttributesRequest, of item: FSItem, context: FSContext,
        replyHandler reply: @escaping @Sendable (FSGetAttributesResult?, (any Error)?) -> Void
    ) {
        submit(
            items: [item], readBarrier: UInt32(RotorFSVolumeReadBarrierFiles),
            rejected: { reply(nil, $0.error) }
        ) { [self] in
            var value = RotorFSVolumeNameResult()
            var lost: UnsafeMutableRawPointer?
            let failure = RotorFSVolumeGetAttributes(core, Self.pointer(item), &lost, &value)
            defer { RotorFSVolumeNameResultRelease(&value) }
            if let lost {
                revoke(item, lost) { reply(nil, $0.error) }
                return nil
            }
            let result =
                failure.code != 0
                ? nil : FSGetAttributesResult(attributes: Self.attributes(value.file))
            return { reply(result, failure.error) }
        }
    }

    func setAttributes(
        _ newAttributes: FSItem.SetAttributesRequest, on item: FSItem, context: FSContext,
        replyHandler reply: @escaping @Sendable (FSSetAttributesResult?, (any Error)?) -> Void
    ) {
        submit(items: [item], rejected: { reply(nil, $0.error) }) { [self] in
            var value = RotorFSVolumeNameResult()
            let hasSize = newAttributes.isValid(.size)
            let failure = RotorFSVolumeSetAttributes(
                core, Self.pointer(item), hasSize, hasSize ? newAttributes.size : 0, &value)
            defer { RotorFSVolumeNameResultRelease(&value) }
            if value.consumed { newAttributes.consumedAttributes.formUnion(.size) }
            let result =
                failure.code != 0
                ? nil
                : FSSetAttributesResult(
                    attributes: Self.attributes(value.file), freeSpace: freeSpace())
            return { reply(result, failure.error) }
        }
    }

    func createItem(
        named name: FSFileName, type: FSItem.ItemType, in directory: FSItem,
        attributes newAttributes: FSItem.SetAttributesRequest, context: FSContext,
        replyHandler reply: @escaping @Sendable (FSCreateItemResult?, (any Error)?) -> Void
    ) {
        submit(rejected: { reply(nil, $0.error) }) { [self] in
            var value = RotorFSVolumeNameResult()
            let kind =
                type == .file
                ? UInt32(TLShareItemTypeFile)
                : type == .directory ? UInt32(TLShareItemTypeDirectory) : 0
            let hasMode = newAttributes.isValid(.mode)
            let failure = Self.lend(name.string) { name in
                RotorFSVolumeCreateItem(
                    core, Self.pointer(directory), name, kind, hasMode,
                    hasMode ? newAttributes.mode : 0, RotorFSVolumeText(), &value)
            }
            defer { RotorFSVolumeNameResultRelease(&value) }
            if value.consumed { newAttributes.consumedAttributes.formUnion(.mode) }
            let result =
                failure.code != 0
                ? nil
                : FSCreateItemResult(
                    newItem: Self.item(value.item), newItemName: Self.fileName(value.name),
                    newItemAttributes: Self.attributes(value.file),
                    directoryAttributes: Self.attributes(value.parent), freeSpace: freeSpace())
            return { reply(result, failure.error) }
        }
    }

    func createSymbolicLink(
        named name: FSFileName, in directory: FSItem,
        attributes newAttributes: FSItem.SetAttributesRequest, linkContents contents: FSFileName,
        context: FSContext,
        replyHandler reply: @escaping @Sendable (FSCreateSymlinkResult?, (any Error)?) -> Void
    ) {
        submit(rejected: { reply(nil, $0.error) }) { [self] in
            var value = RotorFSVolumeNameResult()
            let failure = Self.lend(name.string) { name in
                Self.lend(contents.string) { target in
                    RotorFSVolumeCreateItem(
                        core, Self.pointer(directory), name, UInt32(TLShareItemTypeSymlink), false,
                        0, target, &value)
                }
            }
            defer { RotorFSVolumeNameResultRelease(&value) }
            let result =
                failure.code != 0
                ? nil
                : FSCreateSymlinkResult(
                    newItem: Self.item(value.item), newItemName: Self.fileName(value.name),
                    newItemAttributes: Self.attributes(value.file),
                    directoryAttributes: Self.attributes(value.parent), freeSpace: freeSpace())
            return { reply(result, failure.error) }
        }
    }

    func createLink(
        to item: FSItem, named name: FSFileName, in directory: FSItem, context: FSContext,
        replyHandler reply: @escaping @Sendable (FSCreateLinkResult?, (any Error)?) -> Void
    ) {
        reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTSUP)))
    }

    func readSymbolicLink(
        _ item: FSItem, context: FSContext,
        replyHandler reply: @escaping @Sendable (FSReadSymlinkResult?, (any Error)?) -> Void
    ) {
        submit(readBarrier: UInt32(RotorFSVolumeReadBarrierNone), rejected: { reply(nil, $0.error) }) {
            [self] in
            var value = RotorFSVolumeNameResult()
            let failure = RotorFSVolumeReadLink(core, Self.pointer(item), &value)
            defer { RotorFSVolumeNameResultRelease(&value) }
            let result =
                failure.code != 0
                ? nil
                : FSReadSymlinkResult(
                    contents: Self.fileName(value.contents),
                    symlinkAttributes: Self.attributes(value.file))
            return { reply(result, failure.error) }
        }
    }

    func removeItem(
        _ item: FSItem, named name: FSFileName, from directory: FSItem, context: FSContext,
        replyHandler reply: @escaping @Sendable (FSRemoveItemResult?, (any Error)?) -> Void
    ) {
        submit(items: [item], rejected: { reply(nil, $0.error) }) { [self] in
            var value = RotorFSVolumeNameResult()
            let failure = Self.lend(name.string) { name in
                RotorFSVolumeRemoveItem(
                    core, Self.pointer(item), Self.pointer(directory), name, &value)
            }
            defer { RotorFSVolumeNameResultRelease(&value) }
            let result =
                failure.code != 0
                ? nil
                : FSRemoveItemResult(
                    itemAttributes: Self.attributes(value.file),
                    directoryAttributes: Self.attributes(value.parent), freeSpace: freeSpace())
            return { reply(result, failure.error) }
        }
    }

    func renameItem(
        _ item: FSItem, inDirectory sourceDirectory: FSItem, named sourceName: FSFileName,
        to destinationName: FSFileName, inDirectory destinationDirectory: FSItem,
        overItem: FSItem?, context: FSContext,
        replyHandler reply: @escaping @Sendable (FSRenameItemResult?, (any Error)?) -> Void
    ) {
        submit(items: overItem.map { [item, $0] } ?? [item], rejected: { reply(nil, $0.error) }) {
            [self] in
            var value = RotorFSVolumeNameResult()
            let failure = Self.lend(sourceName.string) { name in
                Self.lend(destinationName.string) { newName in
                    RotorFSVolumeRenameItem(
                        core, Self.pointer(item), Self.pointer(sourceDirectory), name,
                        Self.pointer(destinationDirectory), newName,
                        overItem.map { Self.pointer($0) }, &value)
                }
            }
            defer { RotorFSVolumeNameResultRelease(&value) }
            let result =
                failure.code != 0
                ? nil
                : FSRenameItemResult(
                    newName: Self.fileName(value.name),
                    renamedItemAttributes: Self.attributes(value.file),
                    sourceDirectoryAttributes: Self.attributes(value.parent),
                    destinationDirectoryAttributes: Self.attributes(value.destination),
                    overItemAttributes: value.hasReplaced ? Self.attributes(value.replaced) : nil,
                    freeSpace: freeSpace())
            return { reply(result, failure.error) }
        }
    }

    func enumerateDirectory(
        _ directory: FSItem, startingAt cookie: FSDirectoryCookie, verifier: FSDirectoryVerifier,
        attributes: FSItem.GetAttributesRequest?, packer: FSDirectoryEntryPacker,
        context: FSContext,
        replyHandler reply: @escaping @Sendable (FSEnumerateDirectoryResult?, (any Error)?) -> Void
    ) {
        submit(
            readBarrier: UInt32(RotorFSVolumeReadBarrierNone),
            rejected: { reply(nil, rotorFSEnumerationError($0.error)) }
        ) { [self] in
            var token: UInt64 = 0
            var lost: UnsafeMutableRawPointer?
            let failure = withExtendedLifetime(packer) {
                RotorFSVolumeEnumerate(
                    core, Self.pointer(directory), cookie.rawValue, verifier.rawValue,
                    attributes != nil, Unmanaged.passUnretained(packer).toOpaque(), &lost, &token)
            }
            if let lost {
                revoke(directory, lost) { reply(nil, rotorFSEnumerationError($0.error)) }
                return nil
            }
            let result = failure.code != 0 ? nil : FSEnumerateDirectoryResult(verifier: token)
            let error = result != nil ? nil : rotorFSEnumerationError(failure.error)
            return { reply(result, error) }
        }
    }

    // MARK: - Reads and writes

    func read(
        from item: FSItem, at offset: off_t, length: Int, into buffer: FSMutableFileDataBuffer,
        replyHandler reply: @escaping ReadReply
    ) {
        // The reply moves into the core, which answers it exactly once.
        withUnsafeTemporaryAllocation(
            byteCount: MemoryLayout<RotorFSVolumeReply>.size,
            alignment: MemoryLayout<RotorFSVolumeReply>.alignment
        ) { slot in
            let reply = slot.baseAddress!.initializeMemory(
                as: ReplySlot.self, repeating: ReplySlot(reply: reply), count: 1)
            RotorFSVolumeReadAsync(
                core, Self.pointer(item), offset, length, Self.pointer(buffer), buffer.length,
                UnsafeMutablePointer(OpaquePointer(reply)))
        }
    }

    /// A write the core admitted, which a copy worker fills and answers.
    private struct PendingWrite: @unchecked Sendable {
        let pointer: OpaquePointer
    }

    /// A copied write's answer, which the core's reply callback borrows.
    private struct WriteAnswer {
        let volume: RotorFSRemoteVolume
        let count: Int
        let reply: @Sendable (FSWriteFileResult?, (any Error)?) -> Void
    }

    func write(
        contents: Data, to item: FSItem, at offset: off_t,
        replyHandler reply: @escaping @Sendable (FSWriteFileResult?, (any Error)?) -> Void
    ) {
        // FSKit sends every write on one serial queue. Admission waits there
        // for room, which keeps FSKit's order; the copy into the buffer runs
        // on a worker, so writes admitted one after another copy at once, and
        // the core replies once the copy is done. The write counts as
        // admitted until the reply returns, so a stop never answers ahead of
        // it. contents keeps FSKit's buffer mapped until it goes, and FSKit
        // keeps its bytes until the reply.
        var attributes = RotorFSVolumeAttributes()
        var pending: OpaquePointer?
        let failure = RotorFSVolumeWrite(
            core, Self.pointer(item), offset, contents.count, &pending, &attributes)
        guard let pending = pending.map(PendingWrite.init) else {
            reply(
                failure.code != 0
                    ? nil
                    : FSWriteFileResult(
                        bytesWritten: contents.count, itemAttributes: Self.attributes(attributes),
                        freeSpace: freeSpace()),
                failure.error)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var answer = WriteAnswer(volume: self, count: contents.count, reply: reply)
            withUnsafeMutablePointer(to: &answer) { answer in
                contents.withUnsafeBytes { bytes in
                    RotorFSVolumeWriteCopy(
                        pending.pointer, bytes.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        { answer, attributes in
                            let answer = answer!.assumingMemoryBound(to: WriteAnswer.self).pointee
                            answer.reply(
                                FSWriteFileResult(
                                    bytesWritten: answer.count,
                                    itemAttributes: RotorFSRemoteVolume.attributes(attributes!.pointee),
                                    freeSpace: answer.volume.freeSpace()),
                                nil)
                        }, answer)
                }
            }
        }
    }

    // MARK: - Opening and the kernel's cache

    func open(
        _ item: FSItem, modes: FSVolume.OpenModes, cacheMode mode: FSVolume.DataCacheMode,
        context: FSContext,
        replyHandler reply: @escaping @Sendable (FSOpenItemResult?, (any Error)?) -> Void
    ) {
        submit(
            items: [item], readBarrier: UInt32(RotorFSVolumeReadBarrierFiles),
            rejected: { reply(nil, $0.error) }
        ) { [self] in
            prepare(item, write: modes.contains(.write), writeCache: mode == .readWriteWithCache) {
                file, failure in
                reply(
                    failure.code != 0
                        ? nil : FSOpenItemResult(grantedCoherency: self.coherency(file, mode)),
                    failure.error)
            }
        }
    }

    func upgrade(
        _ item: FSItem, cacheMode mode: FSVolume.DataCacheMode, context: FSContext,
        replyHandler reply: @escaping @Sendable (FSUpgradeItemResult?, (any Error)?) -> Void
    ) {
        submit(
            items: [item], readBarrier: UInt32(RotorFSVolumeReadBarrierFiles),
            rejected: { reply(nil, $0.error) }
        ) { [self] in
            prepare(
                item, write: mode == .readWriteWithCache, writeCache: mode == .readWriteWithCache
            ) { file, failure in
                reply(
                    failure.code != 0
                        ? nil : FSUpgradeItemResult(grantedCoherency: self.coherency(file, mode)),
                    failure.error)
            }
        }
    }

    func close(_ item: FSItem, context: FSContext, replyHandler reply: @escaping @Sendable () -> Void) {
        submit(
            items: [item], readBarrier: UInt32(RotorFSVolumeReadBarrierFiles),
            rejected: { _ in reply() }
        ) { [self] in
            var file: UnsafeMutableRawPointer?
            _ = RotorFSVolumeChecked(core, Self.pointer(item), &file)
            if let file {
                let record = Unmanaged<AnyObject>.fromOpaque(file).takeRetainedValue()
                withExtendedLifetime(record) { RotorFSVolumeClose(core, file) }
            }
            return reply
        }
    }

    /// Opens `item`'s file for an open or an upgrade. A file the share lost
    /// is revoked from the kernel's cache first, and `completion` gets the
    /// revocation's failure; otherwise it runs once the operation's fences
    /// retired, with the file (when there is one) and the open's failure.
    private func prepare(
        _ item: FSItem, write: Bool, writeCache: Bool,
        _ completion: @escaping (UnsafeMutableRawPointer?, RotorFSVolumeFailure) -> Void
    ) -> (() -> Void)? {
        var file: UnsafeMutableRawPointer?
        var failure = RotorFSVolumeFailure()
        if RotorFSVolumePrepare(core, Self.pointer(item), write, writeCache, &file, &failure) {
            revoke(item, file!) { completion(file, $0) }
            return nil
        }
        let record = file.map { Unmanaged<AnyObject>.fromOpaque($0).takeRetainedValue() }
        return { withExtendedLifetime(record) { completion(file, failure) } }
    }

    /// Starts or joins the revocation of `item`, whose file the share lost,
    /// from the kernel's cache; `reply` gets its failure, ENOENT, once the
    /// kernel's revoke returned, while `file`, whose +1 this takes, is live.
    private func revoke(
        _ item: FSItem, _ file: UnsafeMutableRawPointer,
        _ reply: @escaping (RotorFSVolumeFailure) -> Void
    ) {
        let record = Unmanaged<AnyObject>.fromOpaque(file).takeRetainedValue()
        let waiter = FailureReply { failure in withExtendedLifetime(record) { reply(failure) } }
        withExtendedLifetime(waiter) {
            RotorFSVolumeRevoke(
                core, Self.pointer(item), file, Unmanaged.passUnretained(waiter).toOpaque())
        }
    }

    /// The kernel cache coherency `file` is granted for `mode`.
    private func coherency(_ file: UnsafeMutableRawPointer?, _ mode: FSVolume.DataCacheMode)
        -> FSVolume.KernelCacheCoherencyType
    {
        let requested =
            switch mode {
            case .readWithCache: RotorFSVolumeCacheRead
            case .readWriteWithCache: RotorFSVolumeCacheWrite
            default: RotorFSVolumeCacheNone
            }
        switch Int(RotorFSVolumeCoherency(core, file, UInt32(requested))) {
        case RotorFSVolumeCacheRead: return .readCache
        case RotorFSVolumeCacheWrite: return .writeBack
        default: return .noCache
        }
    }

    // MARK: - FSKit's objects for the core

    /// An FSKit object as the core borrows it.
    private static func pointer(_ object: AnyObject) -> UnsafeMutableRawPointer {
        Unmanaged.passUnretained(object).toOpaque()
    }

    /// The item a result hands back; the result's release lets the core's
    /// lease go.
    private static func item(_ pointer: UnsafeMutableRawPointer?) -> FSItem {
        Unmanaged<FSItem>.fromOpaque(pointer!).takeUnretainedValue()
    }

    /// Lends `name`'s UTF-8 to `body`; no text lends null bytes.
    private static func lend<Result>(_ name: String?, _ body: (RotorFSVolumeText) -> Result)
        -> Result
    {
        guard var name else { return body(RotorFSVolumeText()) }
        return name.withUTF8 { bytes in
            // An empty name still lends bytes, for a name with no text.
            withUnsafePointer(to: 0 as UInt8) { empty in
                body(RotorFSVolumeText(bytes: bytes.baseAddress ?? empty, length: bytes.count))
            }
        }
    }

    /// The name FSKit is handed for `text`: Foundation's decoding of the
    /// bytes, which drops one leading byte-order mark, as the core keys it.
    private static func fileName(_ text: RotorFSVolumeText) -> FSFileName {
        fileName(text.bytes, text.length)
    }

    private static func fileName(_ bytes: UnsafePointer<UInt8>?, _ length: Int) -> FSFileName {
        let string = bytes.flatMap {
            NSString(bytes: $0, length: length, encoding: String.Encoding.utf8.rawValue)
        }
        return FSFileName(string: (string ?? "") as String)
    }

    private static func itemType(_ type: UInt32) -> FSItem.ItemType {
        type == UInt32(TLShareItemTypeDirectory)
            ? .directory : type == UInt32(TLShareItemTypeSymlink) ? .symlink : .file
    }

    /// The attributes FSKit is handed for a file's projection. The wire
    /// carries only mtime. Finder's catalog queries fail with errFSBadFSRef
    /// when FSKit leaves birth/access time invalid, hiding even the mounted
    /// volume, so mtime stands in for both at this boundary; these values are
    /// not the source's actual creation and last-access times.
    static func attributes(_ value: RotorFSVolumeAttributes) -> FSItem.Attributes {
        let facts = value.facts
        let attributes = FSItem.Attributes()
        attributes.type = itemType(facts.type)
        attributes.fileID = FSItem.Identifier(rawValue: value.identifier)!
        attributes.parentID = FSItem.Identifier(rawValue: value.parent)!
        attributes.size = facts.size
        attributes.allocSize = facts.allocated
        attributes.mode = facts.mode
        attributes.uid = facts.uid
        attributes.gid = facts.gid
        attributes.linkCount = facts.links
        attributes.flags = 0
        let time = timespec(
            tv_sec: Int(facts.modifiedSeconds), tv_nsec: Int(facts.modifiedNanoseconds))
        attributes.modifyTime = time
        attributes.birthTime = time
        attributes.accessTime = time
        attributes.supportsLimitedXAttrs = false
        attributes.inhibitKernelOffloadedIO = true
        return attributes
    }

    /// The effects the core asks of FSKit. Each borrows its objects: the core
    /// holds its own leases, and a callback during the volume's deinit never
    /// retains the volume.
    private static let io = RotorFSVolumeIO(
        itemFile: { item in
            Unmanaged<NSObject>.fromOpaque(item!)._withUnsafeGuaranteedRef { object in
                guard object.isKind(of: RotorFSFileItem.self) else { return RotorFSFileRef() }
                let file = unsafeDowncast(object, to: RotorFSFileItem.self).file
                return RotorFSFileRef(
                    object: Unmanaged.passUnretained(file).toOpaque(), identifier: file.identifier)
            }
        },
        run: { work in
            Unmanaged<Work>.fromOpaque(work!)._withUnsafeGuaranteedRef { work in
                work.completion = work.operation()
            }
        },
        complete: { work in
            let completion = Unmanaged<Work>.fromOpaque(work!)._withUnsafeGuaranteedRef { work in
                defer { work.completion = nil }
                return work.completion
            }
            completion?()
        },
        reject: { work, failure in
            Unmanaged<Work>.fromOpaque(work!).takeUnretainedValue().rejected(failure)
        },
        visitItems: { work, context, emit in
            Unmanaged<Work>.fromOpaque(work!)._withUnsafeGuaranteedRef { work in
                for item in work.items { emit?(context, pointer(item)) }
            }
        },
        reply: { waiter, failure in
            Unmanaged<FailureReply>.fromOpaque(waiter!).takeUnretainedValue().reply(failure)
        },
        record: { file in
            Unmanaged<RotorFSFile>.fromOpaque(file!)._withUnsafeGuaranteedRef { $0.record }
        },
        cacheState: { volume, item, action in
            // A file the share lost is revoked; a directory whose names may
            // have changed on the share is invalidated, so the kernel asks
            // for each name again, its own name in its parent included.
            let revoke = action == UInt32(RotorFSVolumeMissingItemRevoke)
            let error = Unmanaged<RotorFSRemoteVolume>.fromOpaque(volume!)._withUnsafeGuaranteedRef {
                volume in
                Unmanaged<FSItem>.fromOpaque(item!)._withUnsafeGuaranteedRef { item in
                    volume.setCacheState(
                        for: item, cacheMode: .none, coherencyType: .noCache,
                        action: revoke ? .revoke : .invalidate)
                }
            }
            let code = (error as NSError?).map { $0.code != 0 ? $0.code : -1 } ?? 0
            if revoke {
                RotorFSTelemetry.shared.recordEvent("missing_item_revoke", detail: "code=\(code)")
            } else {
                let cause =
                    switch Int(action) {
                    case RotorFSVolumeDirectoryChanged: "changed"
                    case RotorFSVolumeDirectorySubtree: "subtree"
                    case RotorFSVolumeDirectoryReset: "reset"
                    case RotorFSVolumeDirectoryDue: "due"
                    case RotorFSVolumeDirectoryExpired: "expired"
                    default: "toplevel"
                    }
                RotorFSTelemetry.shared.recordEvent(
                    "directory_invalidate", detail: "cause=\(cause) code=\(code)")
            }
            return code
        },
        readResult: { projection, amount in
            FSReadFileResult(bytesRead: amount, itemAttributes: attributes(projection!.pointee))
                .map { Unmanaged.passRetained($0).toOpaque() }
        },
        readReply: { slot, result, failure in
            let reply = UnsafeMutableRawPointer(slot!).bindMemory(to: ReplySlot.self, capacity: 1)
                .move().reply
            let result = result.map {
                Unmanaged<FSReadFileResult>.fromOpaque($0).takeRetainedValue()
            }
            reply(result, failure.error)
        },
        report: { RotorFSTelemetry.shared.report(label: "interval", force: false) },
        reference: { file in
            guard let file else { return RotorFSFileRef() }
            return RotorFSFileRef(
                object: file,
                identifier: Unmanaged<RotorFSFile>.fromOpaque(file)._withUnsafeGuaranteedRef {
                    $0.identifier
                })
        },
        pack: { packer, name, length, projection, cookie, wanted in
            let value = projection!.pointee
            return Unmanaged<FSDirectoryEntryPacker>.fromOpaque(packer!)._withUnsafeGuaranteedRef {
                $0.packEntry(
                    name: fileName(name, length), itemType: itemType(value.facts.type),
                    itemID: FSItem.Identifier(rawValue: value.identifier)!,
                    nextCookie: FSDirectoryCookie(rawValue: cookie),
                    attributes: wanted ? attributes(value) : nil)
            }
        },
        followChanges: { _ in followsChanges() },
        storedFailure: { file, code in
            // A read answered, before it read anything, with the failure an
            // earlier write or close left on its file. The line names the
            // file by its identifier, never by its path.
            RotorFSLog.fskit.error("event=read_stored_failure detail=file=\(file) errno=\(code)")
        },
        smallReads: { _ in smallReadsCache.read() },
        followRemovals: { _ in followsRemovals() })

    /// Caches the user's small-reads preference off the serial volume executor
    /// so the core's 1 Hz check never stalls read admission on `cfprefsd` IPC.
    private final class SmallReadsSwitch: @unchecked Sendable {
        private let lock = NSLock()
        private let queue = DispatchQueue(
            label: "com.dev7a.RotorFS.small-reads-preference", qos: .utility)
        private var cached = true
        private var refreshing = false

        /// Returns the cached switch immediately and schedules one background
        /// refresh if none is already in flight.
        func read() -> Bool {
            let (value, schedule): (Bool, Bool) = lock.withLock {
                let schedule = !refreshing
                if schedule { refreshing = true }
                return (cached, schedule)
            }
            if schedule {
                queue.async { [self] in
                    let fresh = RotorFSRemoteVolume.smallReadsEnabled()
                    lock.withLock {
                        cached = fresh
                        refreshing = false
                    }
                }
            }
            return value
        }

        func store(_ value: Bool) {
            lock.withLock { cached = value }
        }
    }

    private static let smallReadsCache = SmallReadsSwitch()

    /// The user's "Use an extra processor core for small reads" switch
    /// (RotorFSSmallReadsPreference in the App): on unless the suite of the
    /// App Group the bundle's Info.plist names holds false under
    /// RotorFSVolumeSmallReadsKey, and on for a bundle that names none. It
    /// synchronizes the suite first, so it sees the App's latest write; the
    /// core asks at most once a second via `smallReadsCache` off-executor.
    static func smallReadsEnabled() -> Bool {
        let enabled = switchEnabled(RotorFSVolumeSmallReadsKey)
        smallReadsCache.store(enabled)
        return enabled
    }

    /// The user's removals switch, "Watch for items removed on other computers"
    /// (RotorFSRemovalsPreference in the App): on unless the suite of the App
    /// Group the bundle's Info.plist names holds false under
    /// RotorFSVolumeRemovalsKey, and on for a bundle that names none. It
    /// synchronizes the suite first, so it sees the App's latest write; the
    /// core asks at most once a second.
    private static func followsRemovals() -> Bool {
        switchEnabled(RotorFSVolumeRemovalsKey)
    }

    /// A switch the App writes under `key` in the suite of the App Group the
    /// bundle's Info.plist names: on unless the suite holds false there, and
    /// on for a bundle that names none. It synchronizes the suite first, so
    /// it sees the App's latest write.
    private static func switchEnabled(_ key: String) -> Bool {
        guard
            let group = Bundle.main.object(forInfoDictionaryKey: "RotorFSIPCApplicationGroup")
                as? String,
            !group.isEmpty
        else { return true }
        let suite = group as CFString
        CFPreferencesAppSynchronize(suite)
        guard let value = CFPreferencesCopyAppValue(key as CFString, suite),
            CFGetTypeID(value) == CFBooleanGetTypeID()
        else { return true }
        return CFBooleanGetValue(unsafeBitCast(value, to: CFBoolean.self))
    }

    /// The user's folder-updates switch, "Recheck missing items from other
    /// computers" (RotorFSFolderUpdatesPreference in the App). Off below the macOS
    /// RotorFSVolumeFolderUpdatesMinimum* names, whose invalidation keeps a
    /// missed name. Otherwise on unless the suite of the App Group the
    /// bundle's Info.plist names holds false under
    /// RotorFSVolumeFolderUpdatesKey, and on for a bundle that names none. It synchronizes the suite first, so it sees the App's latest
    /// write; the core asks at most once a second.
    private static func followsChanges() -> Bool {
        guard ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(
            majorVersion: Int(RotorFSVolumeFolderUpdatesMinimumMajor),
            minorVersion: Int(RotorFSVolumeFolderUpdatesMinimumMinor), patchVersion: 0))
        else { return false }
        return switchEnabled(RotorFSVolumeFolderUpdatesKey)
    }
}

extension RotorFSVolumeFailure {
    /// The NSError FSKit is answered with, in the POSIX domain, or nil for
    /// none: a bare errno, the reader's static text, or for the server's own
    /// errno the words for the share's operation failing.
    var error: NSError? {
        guard code != 0 else { return nil }
        let description: String? =
            switch Int(words) {
            case RotorFSVolumeWordsText: String(cString: text)
            case RotorFSVolumeWordsOperation:
                "share \(String(cString: text)) failed: \(String(cString: strerror(code)))"
            default: nil
            }
        let userInfo: [String: Any]? = description.map { [NSLocalizedDescriptionKey: $0] }
        return NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: userInfo)
    }
}
