import Darwin
import FSKit
import Foundation
import ObjectiveC
import RotorFSCore

// What the extension hands FSKit that FSKit alone defines: a failed
// listing's error, which the kernel side must be able to return
// (Extension/RotorFSFSKitCompatibility.swift). Then the synthetic volume, the
// no-network control mount (rotorfs://synthetic,
// Extension/RotorFSSyntheticVolume.swift): its Rust core through the C
// boundary, and the volume over it through FSKit's handlers, with a packer
// that records what it is given and real read buffers.

// The synthetic volume answers synchronously, on the caller's thread.
extension FSItem: @retroactive @unchecked Sendable {}
extension FSFileName: @retroactive @unchecked Sendable {}
extension FSVolume: @retroactive @unchecked Sendable {}
extension FSMutableFileDataBuffer: @retroactive @unchecked Sendable {}

/// An object standing in for an FSKit argument the volume never reads.
private final class Unread: NSObject {}

/// A value a reply hands back to its caller.
private final class Box<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}

private func fail(_ message: String, line: UInt = #line) -> Never {
    fputs("FAIL: \(message) (RotorFSFSKitCompatibilityTests.swift:\(line))\n", stderr)
    abort()
}

private func check(_ value: Bool, _ message: @autoclosure () -> String, line: UInt = #line) {
    if !value { fail(message(), line: line) }
}

private func enumerationErrorTests() {
    // A failed listing leaves the module as an error the kernel side can
    // return. Anything it cannot read is an empty directory to the caller,
    // which is a lie about a volume whose transport has gone.
    let readerFailure = NSError(
        domain: "com.dev7a.RotorFS.remote", code: Int(EIO),
        userInfo: [NSLocalizedDescriptionKey: "the fixed share transport ended"])
    let mapped = rotorFSEnumerationError(readerFailure) as NSError
    check(
        mapped.domain == NSPOSIXErrorDomain && mapped.code == Int(EIO),
        "a reader failure is reported as its POSIX errno")
    check(
        mapped.localizedDescription == "the fixed share transport ended",
        "the mapped failure keeps the reader's own sentence")
    let missing = rotorFSEnumerationError(nil) as NSError
    check(
        missing.domain == NSPOSIXErrorDomain && missing.code == Int(EIO),
        "a listing that failed without an error still fails")
    let nameless =
        rotorFSEnumerationError(NSError(domain: "com.dev7a.RotorFS.remote", code: 0)) as NSError
    check(
        nameless.domain == NSPOSIXErrorDomain && nameless.code == Int(EIO),
        "a failure whose code is no errno is reported as EIO")
    let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
    check(
        rotorFSEnumerationError(posix) as NSError === posix, "a POSIX failure is reported unchanged"
    )
    let stale =
        rotorFSEnumerationError(NSError(domain: NSPOSIXErrorDomain, code: Int(ESTALE))) as NSError
    check(
        stale.domain == FSKitErrorDomain
            && stale.code == FSError.Code.invalidDirectoryCookie.rawValue,
        "a generation that moved on invalidates the cookie")
    // A share server's listing answers a wire status the reader puts straight
    // into the POSIX domain, so a number outside the errno range must not
    // pass through as one.
    let bogus = rotorFSEnumerationError(NSError(domain: NSPOSIXErrorDomain, code: 5000)) as NSError
    check(
        bogus.domain == NSPOSIXErrorDomain && bogus.code == Int(EIO),
        "a status outside the errno range is reported as EIO")
    let cookie = NSError(
        domain: FSKitErrorDomain, code: FSError.Code.invalidDirectoryCookie.rawValue)
    check(
        rotorFSEnumerationError(cookie) as NSError === cookie,
        "an FSKit failure is reported unchanged")
}

// MARK: - The synthetic volume

/// SIZE_MAX, as Swift passes a size_t.
private let sizeMax = Int(bitPattern: UInt.max)

/// Byte N of the generated file holds (N / 1 MiB) modulo 256.
private let chunkBytes = 1024 * 1024

private func patternMatches(_ bytes: UnsafeRawBufferPointer, _ count: Int, offset: Int) -> Bool {
    (0..<count).allSatisfy { bytes[$0] == UInt8(truncatingIfNeeded: (offset + $0) / chunkBytes) }
}

/// The entries an enumeration packs, standing in for FSKit's packer: the
/// volume calls -packEntryWithName:… on it as it would on FSKit's.
private final class Packer: NSObject {
    struct Entry {
        var name: String
        var type: FSItem.ItemType
        var identifier: UInt64
        var attributes: FSItem.Attributes?
    }

    let limit: Int
    var cookie: UInt64 = 0
    var entries: [Entry] = []

    init(limit: Int) { self.limit = limit }

    @objc(packEntryWithName:itemType:itemID:nextCookie:attributes:)
    func packEntry(
        name: FSFileName, itemType: FSItem.ItemType, itemID: FSItem.Identifier,
        nextCookie: FSDirectoryCookie, attributes: FSItem.Attributes?
    ) -> Bool {
        if entries.count >= limit { return false }
        cookie = nextCookie.rawValue
        entries.append(
            Entry(
                name: name.string ?? "", type: itemType, identifier: itemID.rawValue,
                attributes: attributes))
        return true
    }

    var packer: FSDirectoryEntryPacker { unsafeBitCast(self, to: FSDirectoryEntryPacker.self) }
}

/// The caller's context, which the volume never reads.
private func context() -> FSContext { unsafeBitCast(Unread(), to: FSContext.self) }

/// The item `name` names in `directory`, which the reply hands back with the
/// caller's own name object and the item's attributes, or no item with
/// `expected`.
@discardableResult
private func lookup(
    _ volume: RotorFSSyntheticVolume, _ directory: FSItem, _ name: String, _ expected: Int32 = 0
) -> FSItem? {
    let found = Box<FSItem?>(nil)
    let called = Box(false)
    let fileName = FSFileName(string: name)
    volume.lookupItem(named: fileName, in: directory, context: context()) { result, error in
        check(
            !called.value && (error as NSError?)?.code ?? 0 == Int(expected),
            "lookup \(name): \(String(describing: error))")
        check(
            expected != 0
                ? result == nil
                : result?.foundItem != nil && result?.itemName === fileName
                    && result?.itemAttributes?.fileID.rawValue
                        == (result?.foundItem as? RotorFSSyntheticVolume.Item)?.identifier,
            "a lookup hands back the caller's name object and the item's attributes")
        found.value = result?.foundItem
        called.value = true
    }
    check(called.value, "the lookup completes synchronously")
    return found.value
}

private func list(
    _ volume: RotorFSSyntheticVolume, _ directory: FSItem, cookie: UInt64, attributes: Bool,
    limit: Int, _ expected: Int
) -> Packer {
    let packer = Packer(limit: limit)
    let called = Box(false)
    volume.enumerateDirectory(
        directory, startingAt: FSDirectoryCookie(rawValue: cookie),
        verifier: FSDirectoryVerifier(rawValue: 999),
        attributes: attributes ? FSItem.GetAttributesRequest() : nil, packer: packer.packer,
        context: context()
    ) { result, error in
        let code = (error as NSError?)?.code ?? 0
        check(!called.value && code == expected, "the enumeration's error: \(code)")
        check(
            expected != 0 ? result == nil : result?.currentVerifier.rawValue == 1,
            "the enumeration's verifier")
        if expected == FSError.Code.invalidDirectoryCookie.rawValue {
            check(
                (error as NSError?)?.domain == FSKitErrorDomain,
                "an invalid cookie is FSKit's error")
        }
        called.value = true
    }
    check(called.value, "the enumeration completes synchronously")
    return packer
}

/// The attributes the volume answers for `item`, or the error's code.
private func attributes(_ volume: RotorFSSyntheticVolume, of item: FSItem)
    -> (FSItem.Attributes?, Int)
{
    let answer = Box<(FSItem.Attributes?, Int)>((nil, -1))
    volume.getAttributes(FSItem.GetAttributesRequest(), of: item, context: context()) {
        result, error in
        check(answer.value.1 == -1, "an attribute request completes once")
        answer.value = (result?.attributes, (error as NSError?)?.code ?? 0)
    }
    check(answer.value.1 != -1, "an attribute request completes synchronously")
    return answer.value
}

/// A real read buffer of `capacity` bytes, each 0xac.
private func readBuffer(_ capacity: Int) -> FSMutableFileDataBuffer {
    guard let buffer = FSMutableFileDataBuffer.testBuffer(length: UInt(capacity)) else {
        fail("FSMutableFileDataBuffer builds a \(capacity)-byte buffer")
    }
    buffer.withUnsafeMutableBytes { _ = $0.initializeMemory(as: UInt8.self, repeating: 0xac) }
    return buffer
}

/// Whether `error` is `code` in the POSIX domain.
private func posix(_ error: (any Error)?, _ code: Int32) -> Bool {
    (error as NSError?)?.domain == NSPOSIXErrorDomain && (error as NSError?)?.code == Int(code)
}

private func readCheck(
    _ volume: RotorFSSyntheticVolume, _ file: FSItem, offset: Int64, requested: Int,
    capacity: Int, expected: Int,
    error expectedError: Int32, line: UInt = #line
) {
    let buffer = readBuffer(capacity)
    let called = Box(false)
    volume.read(from: file, at: off_t(offset), length: requested, into: buffer) {
        result, error in
        check(
            !called.value && (result?.actuallyRead ?? 0) == expected
                && (error as NSError?)?.code ?? 0 == Int(expectedError),
            "the read's length and error", line: line)
        check(
            expectedError != 0
                ? result == nil : result?.attributes?.fileID.rawValue == 3,
            "the read's attributes", line: line)
        called.value = true
    }
    check(called.value, "the read completes synchronously", line: line)
    buffer.withUnsafeMutableBytes { bytes in
        check(
            patternMatches(UnsafeRawBufferPointer(bytes), expected, offset: Int(offset)),
            "the read's bytes", line: line)
        check(
            bytes[expected...].allSatisfy { $0 == 0xac }, "the read leaves the rest alone",
            line: line)
    }
}

private func syntheticVolumeTests() {
    let size = UInt64(chunkBytes + 5)
    let v = RotorFSSyntheticVolume(
        identifier: FSVolume.Identifier(uuid: UUID()), name: FSFileName(string: "Synthetic"),
        fileSize: size)
    let root = v.rootItem
    check(
        lookup(v, root, ".") === root && lookup(v, root, "..") === root,
        "dot entries keep the root's identity")
    guard let file = lookup(v, root, "pattern-32g.bin") else { fail("the pattern file is found") }
    lookup(v, root, "Pattern-32g.bin", ENOENT)
    lookup(v, file, "pattern-32g.bin", ENOTDIR)
    // FSFileName projects its NUL-terminated file system name before the
    // core sees it.
    check(
        lookup(v, root, "pattern-32g.bin\u{0}suffix") === file,
        "the name's projection stops at its NUL")
    for item in [root, file] {
        let directory = item === root
        guard case (let a?, 0) = attributes(v, of: item) else {
            fail("the attributes of \(directory ? "the root" : "the file")")
        }
        check(
            a.size == (directory ? 0 : size) && a.allocSize == a.size
                && a.mode == (directory ? 0o555 : 0o444)
                && a.linkCount == (directory ? 2 : 1) && a.parentID == .rootDirectory
                && a.uid == getuid() && a.gid == getgid()
                && a.modifyTime.tv_sec == 1_700_000_000
                && a.birthTime.tv_nsec == 0 && a.inhibitKernelOffloadedIO,
            "the synthetic metadata")
    }
    let foreign = attributes(v, of: FSItem())
    check(foreign.0 == nil && foreign.1 == Int(ENOENT), "a foreign item's attributes are refused")
    let other = RotorFSSyntheticVolume(
        identifier: FSVolume.Identifier(uuid: UUID()), name: FSFileName(string: "Other"),
        fileSize: 999)
    guard let otherFile = lookup(other, other.rootItem, "pattern-32g.bin") else {
        fail("the other volume's file is found")
    }
    let admitted = attributes(v, of: otherFile)
    check(
        admitted.1 == 0 && admitted.0?.size == size, "another synthetic volume's item is admitted")
    let calls = Box(0)
    var packer = list(
        v, root, cookie: FSDirectoryCookie.initial.rawValue, attributes: false, limit: 1, 0)
    check(
        packer.entries.count == 1 && packer.entries[0].name == "." && packer.cookie == 1,
        "a full packer leaves the next entry unconsumed")
    packer = list(v, root, cookie: packer.cookie, attributes: false, limit: 3, 0)
    check(
        packer.entries.count == 2 && packer.entries[0].name == ".."
            && packer.entries[1].name == "pattern-32g.bin"
            && packer.cookie == 3 && packer.entries[1].attributes == nil,
        "a plain enumeration resumes and leaves attributes out")
    check(
        list(v, root, cookie: 3, attributes: false, limit: 3, 0).entries.isEmpty,
        "the end cookie succeeds")
    let invalid = FSError.Code.invalidDirectoryCookie.rawValue
    _ = list(v, root, cookie: 4, attributes: false, limit: 3, invalid)
    _ = list(v, root, cookie: UInt64.max, attributes: true, limit: 3, invalid)
    _ = list(
        v, file, cookie: FSDirectoryCookie.initial.rawValue, attributes: true, limit: 3,
        Int(ENOTDIR))
    check(
        list(v, root, cookie: FSDirectoryCookie.initial.rawValue, attributes: true, limit: 0, 0)
            .entries.isEmpty,
        "a full packer consumes no entry")
    packer = list(
        v, root, cookie: FSDirectoryCookie.initial.rawValue, attributes: true, limit: 3, 0)
    check(
        packer.entries.count == 1 && packer.cookie == 1
            && packer.entries[0].name == "pattern-32g.bin"
            && packer.entries[0].attributes?.size == size,
        "an enumeration with attributes leaves the dots out")
    let start = Int64(chunkBytes - 3)
    readCheck(v, file, offset: start, requested: sizeMax, capacity: 12, expected: 8, error: 0)
    readCheck(v, file, offset: start, requested: 4, capacity: 12, expected: 4, error: 0)
    readCheck(v, file, offset: 0, requested: sizeMax, capacity: 4, expected: 4, error: 0)
    readCheck(v, file, offset: Int64(size), requested: sizeMax, capacity: 4, expected: 0, error: 0)
    readCheck(v, file, offset: Int64.max, requested: sizeMax, capacity: 4, expected: 0, error: 0)
    readCheck(v, file, offset: -1, requested: 4, capacity: 4, expected: 0, error: EINVAL)
    readCheck(v, root, offset: 0, requested: 4, capacity: 4, expected: 0, error: EINVAL)
    readCheck(v, otherFile, offset: 0, requested: 4, capacity: 4, expected: 0, error: EINVAL)
    readCheck(v, file, offset: 0, requested: 0, capacity: 4, expected: 0, error: 0)

    var core = RotorFSSyntheticCreate(UInt64.max, 42)
    check(
        RotorFSSyntheticReadFile(&core, true, 0, 1, nil, 1).error == EINVAL,
        "a positive read into no storage is refused")
    check(
        RotorFSSyntheticReadFile(
            &core, true, 0, sizeMax, UnsafeMutableRawPointer(bitPattern: 1), sizeMax
        ).error
            == EINVAL, "an extent that cannot be represented is refused before the storage")
    check(
        RotorFSSyntheticReadFile(&core, true, 0, 0, nil, sizeMax).error == 0,
        "an empty read into no storage succeeds")
    var metadata = RotorFSSyntheticItem()
    metadata.itemID = 99
    let embedded = Array("pattern-32g.bin\u{0}suffix".utf8)
    check(
        RotorFSSyntheticLookup(&core, true, embedded, embedded.count, &metadata) == ENOENT
            && metadata.itemID == 99,
        "the core compares the whole extent it is given")
    check(
        RotorFSSyntheticAttributes(&core, false, 0, 0, &metadata) == ENOENT
            && metadata.itemID == 99,
        "failed attributes leave the output alone")
    check(
        RotorFSSyntheticLookup(&core, true, nil, 0, &metadata) == ENOENT && metadata.itemID == 99,
        "an empty lookup leaves the output alone")
    check(
        RotorFSSyntheticAttributes(&core, true, 71, 0, &metadata) == 0 && metadata.itemID == 71
            && metadata.parentID == 42 && metadata.mode == 0o444 && metadata.size == 0
            && metadata.links == 1,
        "an item that is neither directory nor file keeps the original metadata")
    var cache = true
    check(
        RotorFSSyntheticOpen(&core, true, false, &cache) == EROFS && cache,
        "a write open is refused, the output alone")
    check(RotorFSSyntheticOpen(&core, false, false, &cache) == 0 && !cache, "an uncached grant")
    check(RotorFSSyntheticOpen(&core, false, true, &cache) == 0 && cache, "a read-cache grant")
    check(
        !core.inhibitDataCache && core.readOnly && core.mutationError == EROFS
            && core.readlinkError == EINVAL
            && core.blockSize == 4096 && core.ioSize == UInt32(chunkBytes),
        "the read-only policy and the cache and space defaults")
    let statistics = v.volumeStatistics
    let capabilities = v.supportedVolumeCapabilities
    check(
        statistics.totalBytes == size && statistics.usedBytes == size
            && statistics.ioSize == chunkBytes
            && v.requestedMountOptions == .readOnly && capabilities.supportsFastStatFS
            && !capabilities.supportsHardLinks, "the mount and its capabilities")

    // FSKit's handlers, as FSKit calls them through the protocols.
    let handler: any FSVolume.Handler & FSVolume.ReadWriteHandler & FSVolume.DataCacheHandler = v
    let context = unsafeBitCast(Unread(), to: FSContext.self)
    handler.lookupItem(named: FSFileName(string: "pattern-32g.bin"), in: root, context: context) {
        result, error in
        check(result != nil && error == nil, "the handler's lookup")
        calls.value += 1
    }
    // FSKit makes no empty buffer; an empty read leaves a small one alone.
    let empty = readBuffer(4)
    handler.read(from: file, at: 0, length: 0, into: empty) { result, error in
        check(result?.actuallyRead == 0 && error == nil, "the handler's empty read reads nothing")
        check(
            empty.withUnsafeMutableBytes { $0.allSatisfy { $0 == 0xac } },
            "an empty read writes nothing")
        calls.value += 1
    }
    // A read across the end of the file reports the bytes up to it.
    let tail = readBuffer(12)
    handler.read(from: file, at: start, length: 12, into: tail) { result, error in
        check(
            result?.actuallyRead == 8 && error == nil,
            "the handler's read reports the bytes up to the end of the file")
        calls.value += 1
    }
    handler.open(file, modes: .write, cacheMode: .none, context: context) { result, error in
        check(
            result == nil && (error as NSError?)?.code == Int(EROFS),
            "the handler refuses a write open")
        calls.value += 1
    }
    // A read open and an upgrade grant the read cache exactly when asked
    // for any caching, and no cache otherwise.
    for mode in [FSVolume.DataCacheMode.none, .readWithCache, .readWriteWithCache] {
        let expected: FSVolume.KernelCacheCoherencyType = mode == .none ? .noCache : .readCache
        handler.open(file, modes: .read, cacheMode: mode, context: context) { result, error in
            check(
                error == nil && result?.grantedCoherency == expected,
                "the handler's read open grants \(expected.rawValue) for \(mode.rawValue)")
            calls.value += 1
        }
        handler.upgrade(file, cacheMode: mode, context: context) { result, error in
            check(
                error == nil && result?.grantedCoherency == expected,
                "the handler's upgrade grants \(expected.rawValue) for \(mode.rawValue)")
            calls.value += 1
        }
    }
    handler.write(contents: Data(), to: file, at: 0) { result, error in
        check(
            result == nil && (error as NSError?)?.code == Int(EROFS), "the handler refuses a write")
        calls.value += 1
    }
    // The rest of the handlers: activation hands back the root, the
    // lifecycle and synchronization succeed, a link's read is EINVAL, and
    // every change is refused as a read-only file system's is.
    handler.activateVolume(options: unsafeBitCast(Unread(), to: FSTaskOptions.self)) {
        result, error in
        check(error == nil && result?.rootItem === root, "the handler's activation hands back the root")
        calls.value += 1
    }
    handler.mount(options: unsafeBitCast(Unread(), to: FSTaskOptions.self)) { error in
        check(error == nil, "the handler mounts")
        calls.value += 1
    }
    handler.synchronize(flags: .wait) { error in
        check(error == nil, "the handler synchronizes")
        calls.value += 1
    }
    handler.reclaimItem(file) { error in
        check(error == nil, "the handler reclaims an item")
        calls.value += 1
    }
    handler.close(file, context: context) { calls.value += 1 }
    handler.readSymbolicLink(file, context: context) { result, error in
        check(result == nil && posix(error, EINVAL), "the handler's link read is EINVAL")
        calls.value += 1
    }
    let request = FSItem.SetAttributesRequest()
    let name = FSFileName(string: "new")
    let existing = FSFileName(string: "pattern-32g.bin")
    handler.setAttributes(request, on: file, context: context) { result, error in
        check(result == nil && posix(error, EROFS), "the handler refuses new attributes")
        calls.value += 1
    }
    handler.createItem(
        named: name, type: .file, in: root, attributes: request, context: context
    ) { result, error in
        check(result == nil && posix(error, EROFS), "the handler refuses a creation")
        calls.value += 1
    }
    handler.createSymbolicLink(
        named: name, in: root, attributes: request, linkContents: existing, context: context
    ) { result, error in
        check(result == nil && posix(error, EROFS), "the handler refuses a link's creation")
        calls.value += 1
    }
    handler.createLink(to: file, named: name, in: root, context: context) { result, error in
        check(result == nil && posix(error, EROFS), "the handler refuses a hard link")
        calls.value += 1
    }
    handler.removeItem(file, named: existing, from: root, context: context) { result, error in
        check(result == nil && posix(error, EROFS), "the handler refuses a removal")
        calls.value += 1
    }
    handler.renameItem(
        file, inDirectory: root, named: existing, to: name, inDirectory: root, overItem: nil,
        context: context
    ) { result, error in
        check(result == nil && posix(error, EROFS), "the handler refuses a rename")
        calls.value += 1
    }
    check(
        handler.maximumLinkCount == 1 && handler.maximumNameLength == Int(NAME_MAX)
            && handler.restrictsOwnershipChanges && !handler.truncatesLongNames
            && handler.maximumFileSize == size && handler.isDataCacheInhibited == false
            && handler.supportedVolumeCapabilities.caseFormat == .sensitive,
        "the path configuration, the data cache and the case format FSKit reads")
    handler.unmount { calls.value += 1 }
    handler.deactivateVolume(options: []) { error in
        check(error == nil, "the handler deactivates")
        calls.value += 1
    }
    check(calls.value == 25, "every handler callback completed")
}

@main
private enum RotorFSFSKitCompatibilityTests {
    static func main() {
        let missing = missingFSKitReplyGetters()
        check(missing.isEmpty, "FSKit still answers \(missing.joined(separator: ", "))")
        autoreleasepool {
            syntheticVolumeTests()
            enumerationErrorTests()
        }
        print(
            "RotorFSFSKitCompatibilityTests passed: enumeration errors and the synthetic volume"
        )
    }
}
