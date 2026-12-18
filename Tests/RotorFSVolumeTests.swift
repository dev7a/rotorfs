import CoreServices
import Darwin
import Dispatch
import FSKit
import Foundation
import OSLog
import ObjectiveC
import RotorFSCore
import Synchronization

// The share volume through FSKit's handlers, as FSKit calls it, over the
// production reader and the production Rust share server
// (RotorFSVolumePeer.swift): namespace identity and aliases, mutation of
// open and stale items, rename over an alias, directory snapshots and
// packing, write admission, coalescing and the server's write outcomes,
// sparse writes, close synchronization, a close while the session is down,
// space, cache revocation and its completion ahead of a stop, the purges of
// directories whose names may have changed on the share, their retries, a
// resume that polls the share again, the user's switch that turns them off
// and a purge's completion ahead of a stop, reclaim, resume and the
// credential a stopping volume drops, name boundaries, the interface
// contract, cache grants, every handler's reply and the attributes it hands
// back, unmount and deactivation, a namespace that cannot make its objects,
// case spelling, normalized mutation, TCP read-ahead retirement and the
// failed session's root.
//
// Two effects of the kernel's own are replaced for the whole run, through
// the Objective-C runtime, since no test can make the kernel take them:
// -[FSVolume setCacheStateForItem:…] (a revocation, which a test's
// CacheProbe answers and holds, or a directory's invalidation, which a
// test's PurgeProbe records, holds or fails, and which succeeds without one)
// and -[FSItem tryReclaimWithBlock:] (which runs the block unless a test
// refused the item). -[NSBundle objectForInfoDictionaryKey:] names a suite
// of the run's own as the main bundle's App Group, where the extension reads
// the folder-updates switch. The admission deadline's case makes a volume
// whose deadline has passed, and watches another one's condition waits
// (RotorFSVolumeStateHooks.swift); one case gives the extension's file class
// an +allocWithZone: of its own to count its files.

private let invalidDirectoryCookie = FSError.Code.invalidDirectoryCookie.rawValue

// MARK: - The kernel's cache revocation and reclaim

/// What a revocation the volume asks the kernel for meets: it counts the
/// call, reenters the volume as FSKit can, signals `entered` and holds until
/// the test opens `releaseGate`, then answers `failure`.
final class CacheProbe: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let releaseGate = DispatchSemaphore(value: 0)
    @Guarded var calls = 0
    @Guarded var failure: (any Error)? = nil
}

/// What a directory invalidation the volume asks the kernel for meets: it
/// runs `observer`, holds until the test opens `releaseGate` while `holding`
/// (signalling `entered`), records the item, signals `purged` and answers
/// `failure`.
final class PurgeProbe: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let releaseGate = DispatchSemaphore(value: 0)
    let purged = DispatchSemaphore(value: 0)
    @Guarded var holding = false
    @Guarded var observer: (@Sendable (FSItem) -> Void)? = nil
    @Guarded var items: [FSItem] = []
    @Guarded var failure: (any Error)? = nil
}

nonisolated(unsafe) private var cacheProbeKey: UInt8 = 0
nonisolated(unsafe) private var purgeProbeKey: UInt8 = 0
nonisolated(unsafe) private var refuseReclaimKey: UInt8 = 0

/// A probe for the revocations `volume` asks for.
private func probe(_ volume: FSVolume) -> CacheProbe {
    let probe = CacheProbe()
    objc_setAssociatedObject(volume, &cacheProbeKey, probe, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    return probe
}

/// A probe for the directory invalidations `volume` asks for.
private func purgeProbe(_ volume: FSVolume) -> PurgeProbe {
    let probe = PurgeProbe()
    objc_setAssociatedObject(volume, &purgeProbeKey, probe, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    return probe
}

private func refuseReclaim(_ item: FSItem, _ refuse: Bool) {
    objc_setAssociatedObject(item, &refuseReclaimKey, refuse, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
}

nonisolated(unsafe) private let setCacheState: @convention(block) (
    FSVolume, FSItem, FSVolume.DataCacheMode, FSVolume.KernelCacheCoherencyType,
    FSVolume.KernelCacheCoherencyAction
) -> NSError? = { volume, item, mode, coherency, action in
    check(mode == .none && coherency == .noCache, "kernel cache request without caching")
    if action == .invalidate { return invalidate(volume, item) }
    guard let probe = objc_getAssociatedObject(volume, &cacheProbeKey) as? CacheProbe else {
        fail("only expected revocations")
    }
    check(action == .revoke, "kernel revoke request")
    check((item as? RotorFSFileItem)?.file.revocation == .pending, "admission closed before revoke")
    probe.calls += 1
    // Synchronous FSKit reentry must find an available executor.
    execute(volume) {}
    probe.entered.signal()
    awaitSignal(probe.releaseGate, "the test releases the revocation")
    return probe.failure as NSError?
}

/// A directory invalidation: never of the root, which FSKit refuses
/// (FB25077250), nor of anything but a directory.
private func invalidate(_ volume: FSVolume, _ item: FSItem) -> NSError? {
    guard let directory = item as? RotorFSFileItem,
        directory.file.facts.type == UInt32(TLShareItemTypeDirectory)
    else { fail("only directories are invalidated") }
    check(
        directory.file.identifier != FSItem.Identifier.rootDirectory.rawValue,
        "the root is never invalidated")
    guard let probe = objc_getAssociatedObject(volume, &purgeProbeKey) as? PurgeProbe else {
        return nil
    }
    probe.observer?(item)
    if probe.holding {
        probe.entered.signal()
        awaitSignal(probe.releaseGate, "the test releases the purge")
    }
    probe.items.append(item)
    let failure = probe.failure
    probe.purged.signal()
    return failure as NSError?
}

nonisolated(unsafe) private let reclaim: @convention(block) (FSItem, @convention(block) () -> Void) -> Bool = {
    item, block in
    if (objc_getAssociatedObject(item, &refuseReclaimKey) as? Bool) == true { return false }
    block()
    return true
}

// MARK: - Counting a class's allocations for one step

private typealias AllocateFunction =
    @convention(c) (AnyObject, Selector, OpaquePointer?) -> UnsafeMutableRawPointer?

/// Runs `body` with every allocation of `type`'s instances counted in
/// countedConstructions. Swift allocates an Objective-C class's instance
/// with objc_allocWithZone, which sends +allocWithZone: once the class
/// answers it itself; the replacement counts, then allocates as the original
/// does. It is restored under the volume's condition, where the namespace
/// constructs its files.
private func countingAllocations(
    of type: AnyClass, while body: () -> Void, restoreUnder condition: VolumeCondition
) {
    let selector = NSSelectorFromString("allocWithZone:")
    guard let metaclass = object_getClass(type),
        let method = class_getClassMethod(type, selector)
    else { fail("\(type) answers +allocWithZone:") }
    let original = method_getImplementation(method)
    let encoding = method_getTypeEncoding(method)
    let allocate = unsafeBitCast(original, to: AllocateFunction.self)
    let block: @convention(block) (AnyObject, OpaquePointer?) -> UnsafeMutableRawPointer? = {
        type, zone in
        countedConstructions.add(1, ordering: .sequentiallyConsistent)
        return allocate(type, selector, zone)
    }
    let imp = imp_implementationWithBlock(block)
    class_replaceMethod(metaclass, selector, imp, encoding)
    body()
    condition.withLock { _ = class_replaceMethod(metaclass, selector, original, encoding) }
    imp_removeBlock(imp)
}

private let countedConstructions = Atomic<Int>(0)

// MARK: - Helpers of these cases

/// Opens `item` for reading and returns a signal for the reply, which must
/// carry `expected`.
private func openAsync(_ volume: FSVolume, _ item: FSItem, _ expected: Int32) -> DispatchSemaphore {
    let done = DispatchSemaphore(value: 0)
    handler(volume).open(item, modes: .read, cacheMode: .none, context: testContext()) { _, error in
        check(code(error) == Int(expected), "asynchronous open status \(code(error))")
        done.signal()
    }
    return done
}

/// Writes `data`, an object the caller may change once the volume replies,
/// through the selector FSKit sends.
private func writeObject(_ volume: FSVolume, _ item: FSItem, _ offset: Int64, _ data: NSData)
    -> NSError?
{
    typealias Reply = @convention(block) (FSWriteFileResult?, NSError?) -> Void
    typealias Write = @convention(c) (AnyObject, Selector, NSData, FSItem, Int64, @escaping Reply)
        -> Void
    let selector = NSSelectorFromString("writeContents:toFile:atOffset:replyHandler:")
    let write = unsafeBitCast(volume.method(for: selector), to: Write.self)
    let failure = Box<NSError?>(nil)
    let done = DispatchSemaphore(value: 0)
    let count = data.length
    write(volume, selector, data, item, offset) { result, error in
        failure.value = error
        check(result != nil || error != nil, "write result")
        check(
            error != nil || result?.actuallyWritten == count,
            "an admitted write reports its \(count) bytes")
        done.signal()
    }
    awaitSignal(done, "local write admission completes")
    return failure.value
}

/// Starts a read and returns at once; `reply` runs in its reply handler.
private func startRead(
    _ volume: FSVolume, _ item: FSItem, _ offset: Int64, _ length: Int,
    into buffer: FSMutableFileDataBuffer,
    _ reply: @escaping @Sendable (FSReadFileResult?, NSError?) -> Void
) {
    handler(volume).read(from: item, at: offset, length: length, into: buffer) { result, error in
        reply(result, error as NSError?)
    }
}

/// Whether two names are the same text unit for unit, as NSString's
/// -isEqualToString: compares them; Swift's == compares canonical
/// equivalence, which would take a decomposed spelling for a precomposed one.
private func literal(_ name: String?, _ other: String?) -> Bool {
    name != nil && name.map { Array($0.utf8) } == other.map { Array($0.utf8) }
}

private func fileBytes(_ reader: LocalReader, _ name: String, count: Int) -> [UInt8]? {
    let descriptor = openat(reader.rootFD, name, O_RDONLY)
    guard descriptor >= 0 else { return nil }
    defer { _ = Darwin.close(descriptor) }
    var bytes = [UInt8](repeating: 0, count: count)
    let read = bytes.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, count, 0) }
    return read == count ? bytes : nil
}

private func fileSize(_ reader: LocalReader, _ name: String) -> Int64? {
    var status = stat()
    return fstatat(reader.rootFD, name, &status, 0) == 0 ? status.st_size : nil
}

// MARK: - Cases

private func namespaceTests() {
    let reader = LocalReader()
    reader.hostFile("a", "original")
    check(linkat(reader.rootFD, "a", reader.rootFD, "b", 0) == 0, "host alias")
    let v = reader.volume()
    let top = root(v)
    let a = lookup(v, top, "a")!, b = lookup(v, top, "b")!
    check(a === b, "aliases share object")
    let done = DispatchSemaphore(value: 0)
    handler(v).removeItem(a, named: fileName("a"), from: top, context: testContext()) {
        result, error in
        check(result != nil && error == nil, "remove first alias after second lookup")
        done.signal()
    }
    awaitSignal(done)
    reader.hostFile("c", "original")
    check(linkat(reader.rootFD, "c", reader.rootFD, "d", 0) == 0, "second host alias")
    let c = lookup(v, top, "c")!
    check(lookup(v, top, "d") === c, "second alias identity")
    check(unlinkat(reader.rootFD, "c", 0) == 0, "host removes first alias")
    expireObservations(v, c)
    check(attributes(v, c) == nil, "unopened metadata tries remaining aliases")
    check(open(v, c) == nil, "open tries remaining aliases")
    check(open(v, b) == nil, "remaining alias opens")
    check(renameat(reader.rootFD, "b", reader.rootFD, "old") == 0, "host rename")
    reader.hostFile("b", "original")
    expireObservations(v, b)
    check(attributes(v, b) == nil, "open metadata survives path replacement")
    check(reader.handleStats == 1, "open metadata uses handle stat")
    check(mkdirat(reader.rootFD, "dir", 0o700) == 0, "directory")
    let dir = lookup(v, top, "dir")!
    check(renameat(reader.rootFD, "dir", reader.rootFD, "old-dir") == 0, "move original parent")
    check(mkdirat(reader.rootFD, "dir", 0o700) == 0, "replacement directory")
    reader.hostFile("dir/child", "original")
    let cache = probe(v)
    cache.releaseGate.signal()
    lookup(v, dir, "child", ENOENT)
    check(cache.calls == 1, "a lookup in a replaced parent revokes the parent")
    stop(v)
}

private func symlinkAliasTests() {
    for scenario in 0..<3 {
        let reader = LocalReader()
        check(symlinkat("original-target", reader.rootFD, "a") == 0, "create original symlink")
        check(linkat(reader.rootFD, "a", reader.rootFD, "b", 0) == 0, "hard link the symlink")
        let v = reader.volume()
        let a = lookup(v, root(v), "a")!
        check(lookup(v, root(v), "b") === a, "symlink aliases share object")
        let identity = a.file.facts.identity
        check(unlinkat(reader.rootFD, "a", 0) == 0, "host removes first symlink alias")
        if scenario == 0 {
            check(symlinkat("replacement", reader.rootFD, "a") == 0, "replace with symlink")
        }
        if scenario == 1 { reader.hostFile("a") }
        let done = DispatchSemaphore(value: 0)
        handler(v).readSymbolicLink(a, context: testContext()) { result, error in
            check(result != nil && error == nil, "symlink read tries surviving alias")
            check(
                result?.contents.string == "original-target",
                "the surviving alias's contents are the link's")
            done.signal()
        }
        awaitSignal(done)
        check(
            a.file.facts.identity == identity && lookup(v, root(v), "b") === a,
            "stale alias does not retire live symlink")
        stop(v)
    }
}

private func mutationTests() {
    let reader = LocalReader()
    reader.hostFile("name", "original data")
    let v = reader.volume()
    let file = lookup(v, root(v), "name")!
    check(open(v, file, write: true) == nil, "open before replacement")
    check(renameat(reader.rootFD, "name", reader.rootFD, "old") == 0, "rename opened file")
    reader.hostFile("name", "original data")
    let request = FSItem.SetAttributesRequest()
    request.size = 2
    let done = DispatchSemaphore(value: 0)
    handler(v).setAttributes(request, on: file, context: testContext()) { result, error in
        check(result != nil && error == nil, "truncate open object")
        done.signal()
    }
    awaitSignal(done)
    check(fileSize(reader, "old") == 2, "truncate addresses retained handle")
    check(fileSize(reader, "name") == 13, "replacement name remains untouched")
    let replacement = lookup(v, root(v), "name")!
    check(replacement !== file, "replacement acquired its own retained item")
    handler(v).removeItem(file, named: fileName("name"), from: root(v), context: testContext()) {
        result, error in
        check(result == nil && code(error) == Int(ESTALE), "open handle cannot authorize old name removal")
        done.signal()
    }
    awaitSignal(done)
    check(fileSize(reader, "name") != nil, "replacement remains after stale remove")
    check(open(v, replacement) == nil, "stale remove preserves replacement binding")
    handler(v).renameItem(
        file, inDirectory: root(v), named: fileName("name"), to: fileName("moved"),
        inDirectory: root(v), overItem: nil, context: testContext()
    ) { result, error in
        check(result == nil && code(error) == Int(ESTALE), "stale rename rejected")
        done.signal()
    }
    awaitSignal(done)
    check(
        lookup(v, root(v), "name") === replacement,
        "stale rename preserves replacement binding and item identity")
    stop(v)
}

private func renameOverAliasTests() {
    let reader = LocalReader()
    reader.hostFile("source")
    reader.hostFile("target")
    check(linkat(reader.rootFD, "target", reader.rootFD, "alias", 0) == 0, "target alias")
    let v = reader.volume()
    let top = root(v)
    let source = lookup(v, top, "source")!, target = lookup(v, top, "target")!
    check(lookup(v, top, "alias") === target && target.file.facts.links == 2, "two target names")
    let done = DispatchSemaphore(value: 0)
    handler(v).renameItem(
        target, inDirectory: top, named: fileName("target"), to: fileName("alias"),
        inDirectory: top, overItem: target, context: testContext()
    ) { result, error in
        check(result != nil && error == nil, "rename over the same object succeeds")
        done.signal()
    }
    awaitSignal(done)
    check(
        target.file.facts.links == 2 && lookup(v, top, "target") === target
            && lookup(v, top, "alias") === target,
        "same-object rename preserves both links")
    handler(v).renameItem(
        source, inDirectory: top, named: fileName("source"), to: fileName("target"),
        inDirectory: top, overItem: target, context: testContext()
    ) { result, error in
        check(result != nil && error == nil, "overwrite one target alias")
        done.signal()
    }
    awaitSignal(done)
    check(target.file.facts.links == 1, "rename records the overwritten link removal")
    check(unlinkat(reader.rootFD, "alias", 0) == 0, "host removes final target alias")
    check(list(v, top) == nil, "refresh namespace after final unlink")
    var checked: UnsafeMutableRawPointer?
    let checkedError = RotorFSVolumeChecked(
        volumeCore(v), Unmanaged.passUnretained(target).toOpaque(), &checked
    ).error
    let retained = checked.map { Unmanaged<RotorFSFile>.fromOpaque($0).takeRetainedValue() }
    check(checkedError == nil && retained === target.file, "retained old item remains its own object")
    let cache = probe(v)
    cache.releaseGate.signal()
    check(
        open(v, target)?.code == Int(ENOENT) && cache.calls == 1,
        "final alias loss retires the old locating paths, and the open revokes the lost item")
    stop(v)
}

private func snapshotTests() {
    let reader = LocalReader()
    reader.hostFile("a")
    let v = reader.volume()
    let top = root(v)
    let initial = Packer()
    check(list(v, top, into: initial) == nil, "initial list")
    let token = initial.verifier
    check(token != 0, "FSKit receives a continuation verifier")
    check(
        list(v, top, verifier: token, cookie: 2)?.code == invalidDirectoryCookie,
        "out-of-range cookie is rejected after a successful view lookup")
    reader.hostFile("b")
    let continuation = Packer()
    check(list(v, top, verifier: token, into: continuation) == nil, "retained continuation")
    check(!continuation.names.contains("b"), "snapshot remains immutable")
    for index in 0..<16 {
        check(mkdirat(reader.rootFD, "d\(index)", 0o700) == 0, "eviction directory")
        let directory = lookup(v, top, "d\(index)")!
        check(list(v, directory) == nil, "fill view cache")
    }
    let lists = reader.lists
    check(
        list(v, top, verifier: token, cookie: 1)?.code == invalidDirectoryCookie,
        "eviction rejects continuation")
    check(reader.lists == lists, "evicted token never refetches")
    let fresh = Packer()
    check(list(v, top, into: fresh) == nil && fresh.names.contains("b"), "fresh listing sees host edit")
    let empty = lookup(v, top, "d0")!
    check(renameat(reader.rootFD, "d0", reader.rootFD, "old-empty") == 0, "replace empty directory")
    check(mkdirat(reader.rootFD, "d0", 0o700) == 0, "new empty directory")
    let cache = probe(v)
    cache.releaseGate.signal()
    check(
        list(v, empty)?.code == Int(ENOENT) && cache.calls == 1,
        "listing identity rejects empty replacement, and the listing revokes the lost directory")
    reader.sessionFailed = true
    for cookie in 0..<UInt64(3) {
        check(
            list(v, top, verifier: fresh.verifier, cookie: cookie)?.code == Int(EIO),
            "interruption remains I/O failure at every continuation position")
    }
    stop(v)
}

private func namespacePublicationTests() {
    for fault in 1...3 {
        let reader = LocalReader()
        reader.hostFile("a")
        reader.hostFile("b")
        let v = reader.volume()
        let top = root(v), old = lookup(v, top, "a")!
        check(unlinkat(reader.rootFD, "a", 0) == 0, "remove backing name before malformed listing")
        reader.listFault = fault
        let packer = Packer()
        let expected = fault <= 2 ? Int(EPROTO) : invalidDirectoryCookie
        check(
            list(v, top, into: packer)?.code == expected && packer.names.isEmpty
                && packer.verifier == 0,
            "complete malformed listing rejected before packing")
        if fault == 2 {
            check(reader.sessionFailed, "malformed wire name terminates the production reader")
            reader.sessionFailed = false
        }
        reader.openError = EACCES
        check(
            open(v, old)?.code == Int(EACCES),
            "malformed listing preserves the locating path for a subsequent open")
        reader.openError = 0
        reader.listFault = 0
        check(list(v, top) == nil, "valid listing recovers after malformed response")
        let cache = probe(v)
        cache.releaseGate.signal()
        check(
            open(v, old)?.code == Int(ENOENT) && cache.calls == 1,
            "valid listing removes the old locating path, and the open revokes the lost item")
        stop(v)
    }
    let reader = LocalReader()
    let v = reader.volume()
    let top = root(v)
    let longName = String(repeating: "é", count: 200)
    for name in ["../x", "..", "", longName] {
        let done = DispatchSemaphore(value: 0)
        handler(v).createItem(
            named: fileName(name), type: .file, in: top,
            attributes: FSItem.SetAttributesRequest(), context: testContext()
        ) { result, error in
            check(result == nil && code(error) == Int(EINVAL), "production create rejects invalid component bytes")
            done.signal()
        }
        awaitSignal(done)
    }
    // FSFileName truncates embedded NUL at construction. Exercise the actual
    // Rust entry point with its unmodified UTF-8 input instead of asserting
    // that the platform forwards bytes it has already removed.
    execute(v) {
        var value = RotorFSVolumeNameResult()
        let error = withName(Array("a\u{0}b".utf8)) { name in
            RotorFSVolumeCreateItem(
                volumeCore(v), Unmanaged.passUnretained(top).toOpaque(), name,
                UInt32(TLShareItemTypeFile), false, 0, RotorFSVolumeText(), &value
            ).error
        }
        check(
            error?.code == Int(EINVAL) && value.item == nil && value.name.bytes == nil
                && value.file.identifier == 0 && value.parent.identifier == 0,
            "Rust create rejects embedded NUL before publication")
    }
    countedConstructions.store(0, ordering: .sequentiallyConsistent)
    reader.canonicalOverride = "../invalid"
    countingAllocations(of: RotorFSFile.self, while: {
        let done = DispatchSemaphore(value: 0)
        handler(v).createItem(
            named: fileName("created"), type: .file, in: top,
            attributes: FSItem.SetAttributesRequest(), context: testContext()
        ) { result, error in
            check(result == nil && code(error) == Int(EPROTO), "malformed canonical reply cannot publish a binding")
            done.signal()
        }
        awaitSignal(done)
        check(
            faccessat(reader.rootFD, "created", F_OK, 0) == 0,
            "remote creation may commit before invalid reply is rejected")
    }, restoreUnder: VolumeCondition.of(v))
    check(
        countedConstructions.load(ordering: .sequentiallyConsistent) == 0,
        "malformed canonical reply constructs no namespace record")
    reader.canonicalOverride = nil
    check(reader.sessionFailed, "invalid canonical wire name ends the session")
    reader.sessionFailed = false
    countedConstructions.store(0, ordering: .sequentiallyConsistent)
    countingAllocations(of: RotorFSFile.self, while: {
        check(
            lookup(v, top, "created") != nil, "fresh authoritative lookup recovers committed creation")
    }, restoreUnder: VolumeCondition.of(v))
    check(
        countedConstructions.load(ordering: .sequentiallyConsistent) == 1,
        "the recovering lookup constructs the created file's one record")
    stop(v)
}

private func directoryPackingTests() {
    let reader = LocalReader()
    reader.hostFile("a")
    let v = reader.volume()
    let top = root(v)
    let first = Packer()
    first.limit = 1
    first.onPack = {
        // The volume packs without its lock, so a packer may read metadata.
        _ = v.attributes(forFile: top.file, parent: nil)
    }
    check(list(v, top, into: first, attributes: nil) == nil, "limited packer still receives a valid continuation")
    first.onPack = nil
    check(
        first.names == ["."] && first.nextCookie == 1 && first.verifier != 0,
        "prefix cookie follows only accepted entry")
    let lists = reader.lists
    reader.hostFile("later")
    let rest = Packer()
    check(
        list(v, top, verifier: first.verifier, cookie: first.nextCookie, into: rest, attributes: nil)
            == nil,
        "prefix continuation succeeds")
    check(
        rest.names == ["..", "a"] && rest.nextCookie == 3 && reader.lists == lists,
        "snapshot resumes dot prefix and retains exact original directory contents")
    stop(v)
}

private func refusedWriteAdmissionTests() {
    let reader = LocalReader()
    reader.hostFile("a")
    let v = reader.volume()
    let a = lookup(v, root(v), "a")!
    let replied = Box(false)
    handler(v).write(contents: Data("x".utf8), to: a, at: Int64.max) { result, error in
        let error = error as NSError?
        check(
            result == nil && error?.domain == NSPOSIXErrorDomain && error?.code == Int(EINVAL),
            "refused write is not acknowledged")
        replied.value = true
    }
    check(replied.value && reader.writes == 0, "refused write leaves no queued request")
    check(
        write(v, a, 0, "y") == nil && synchronize(v) == nil,
        "ordinary admission remains usable after refusal")
    stop(v)
}

private func emptyWriteAdmissionTests() {
    let reader = LocalReader()
    reader.hostFile("a")
    let v = reader.volume()
    let a = lookup(v, root(v), "a")!
    let condition = VolumeCondition.of(v)
    let nonemptyDone = DispatchSemaphore(value: 0)
    execute(v) {
        // Keep the executor occupied so its scheduled flush cannot drain the fixture.
        check(write(v, a, 0, "x") == nil, "schedule buffered-write flush")
        for index in 1..<4096 {
            check(write(v, a, Int64(index), "x") == nil, "fill request queue through production admission")
        }
        check(
            v.attributes(forFile: a.file, parent: nil).size == 4096,
            "all admitted bytes are visible while the executor is occupied")
        let empty = condition.call {
            check(write(v, a, 0, Data()) == nil, "empty write succeeds without queue capacity")
        }
        empty.awaitReturn("empty write does not wait for request capacity", withoutWaiting: true)
        check(
            v.attributes(forFile: a.file, parent: nil).size == 4096,
            "empty write does not change pending file size")
        let nonempty = condition.call {
            check(write(v, a, 4096, "x") == nil, "nonempty write admits after capacity is released")
            nonemptyDone.signal()
        }
        nonempty.awaitWait("nonempty write still waits at request capacity")
    }
    awaitSignal(nonemptyDone)
    check(synchronize(v) == nil, "full queue drains after executor release")
    guard let contents = fileBytes(reader, "a", count: 4097) else {
        fail("all capacity-limited writes reach the temporary file")
    }
    check(contents.allSatisfy { $0 == UInt8(ascii: "x") }, "full queue preserves every admitted byte")
    stop(v)
}

/// Fills `v`'s admission with 128 global operations on `item`, the first of
/// which holds the executor until the case signals the returned gate; each
/// operation's completion signals `completed`.
private func fillAdmission(_ v: FSVolume, _ item: FSItem) -> (
    gate: DispatchSemaphore, completed: DispatchSemaphore
) {
    let entered = DispatchSemaphore(value: 0)
    let gate = DispatchSemaphore(value: 0)
    let completed = DispatchSemaphore(value: 0)
    for index in 0..<128 {
        v.submit(
            {
                if index == 0 {
                    entered.signal()
                    awaitSignal(gate, "the test opens the gate")
                }
                return { completed.signal() }
            }, items: [item, item], global: true,
            rejected: { _ in fail("first 128 operations admitted") })
    }
    awaitSignal(entered)
    return (gate, completed)
}

// A full volume whose admission deadline has passed refuses at once; one
// whose deadline has not is called on threads whose waits on its condition
// the case sees (RotorFSVolumeStateHooks.swift), which a stop then wakes.
private func coordinatorAdmissionTests() {
    do {
        let reader = LocalReader()
        reader.hostFile("a")
        let v = reader.volume(admission: .zero)
        let a = lookup(v, root(v), "a")!
        let (gate, completed) = fillAdmission(v, a)
        var rejections = 0
        v.submit(
            {
                fail("full queue rejects operation")
            }, items: [], global: false,
            rejected: { error in
                check(code(error) == Int(EAGAIN), "admission deadline reports EAGAIN")
                rejections += 1
                v.submit(
                    { fail("reentrant full queue rejects") }, items: [], global: false,
                    rejected: { nested in
                        check(code(nested) == Int(EAGAIN), "rejection callback can reenter admission")
                        rejections += 1
                    })
            })
        check(rejections == 2, "both timeout callbacks complete synchronously")
        gate.signal()
        for _ in 0..<128 { awaitSignal(completed) }
        stop(v)
    }

    let reader = LocalReader()
    reader.hostFile("a")
    let v = reader.volume()
    let a = lookup(v, root(v), "a")!
    let condition = VolumeCondition.of(v)
    let (gate, completed) = fillAdmission(v, a)
    let operation = condition.call {
        v.submit(
            { fail("stop rejects waiting operation") }, items: [], global: false,
            rejected: { error in check(code(error) == Int(ENXIO), "stop wakes operation admission") })
    }
    let emptyWrite = condition.call {
        check(write(v, a, 0, Data())?.code == Int(ENXIO), "stop wakes fenced empty writer")
    }
    operation.awaitWait("the operation waits for admission")
    emptyWrite.awaitWait("the empty write waits behind the fences")
    let stopped = DispatchSemaphore(value: 0)
    handler(v).deactivateVolume(options: []) { error in
        check(error == nil, "saturated volume stops after draining accepted work")
        stopped.signal()
    }
    operation.awaitReturn("the stop wakes the operation's admission")
    emptyWrite.awaitReturn("the stop wakes the empty write")
    check(!signalled(stopped, within: 0), "stop waits for already admitted operations")
    gate.signal()
    for _ in 0..<128 { awaitSignal(completed) }
    awaitSignal(stopped)

    let next = LocalReader().volume()
    let top = root(next)
    let reentered = DispatchSemaphore(value: 0)
    next.submit(
        {
            {
                // Directory and type checks happen before admission waits, so
                // use a nested operation as well as a real file write on
                // another fixture below.
                next.submit(
                    { { reentered.signal() } }, items: [top, top], global: true,
                    rejected: { _ in fail("completion reentry accepted") })
            }
        }, items: [top, top], global: true, rejected: { _ in fail("accepted") })
    awaitSignal(reentered)
    stop(next)
}

private func coordinatorCompletionTests() {
    let reader = LocalReader()
    reader.hostFile("a")
    let v = reader.volume()
    let a = lookup(v, root(v), "a")!
    let done = DispatchSemaphore(value: 0)
    v.submit(
        {
            {
                check(write(v, a, 0, "x") == nil, "duplicate item and global fences retire before completion")
                done.signal()
            }
        }, items: [a, a], global: true, rejected: { _ in fail("accepted") })
    awaitSignal(done)
    check(synchronize(v) == nil, "reentrant write synchronizes")
    stop(v)
}

private func coordinatorLifetimeTests() {
    weak var weakVolume: FSVolume?
    var queue: DispatchQueue?
    let entered = DispatchSemaphore(value: 0)
    let gate = DispatchSemaphore(value: 0)
    let completed = DispatchSemaphore(value: 0)
    autoreleasepool {
        let v = LocalReader().volume()
        weakVolume = v
        queue = executor(v)
        check(
            queue?.qos.qosClass == .userInitiated,
            "executor admits reads at the read lanes' class, not the caller's")
        v.submit(
            {
                entered.signal()
                awaitSignal(gate, "the test opens the gate")
                return { completed.signal() }
            }, items: [], global: false, rejected: { _ in fail("accepted") })
        awaitSignal(entered)
    }
    check(weakVolume != nil, "executor retains owner after final public release")
    gate.signal()
    awaitSignal(completed)
    queue?.sync {}
    check(weakVolume == nil, "executor releases owner after Rust job returns")
}

private func readAdmissionTests() {
    let reader = LocalReader()
    reader.hostFile("a", "old")
    reader.hostFile("b")
    let v = reader.volume()
    let a = lookup(v, root(v), "a")!
    let b = lookup(v, root(v), "b")!
    let condition = VolumeCondition.of(v)
    let entered = DispatchSemaphore(value: 0)
    let releaseGate = DispatchSemaphore(value: 0)
    reader.readEntered = entered
    reader.readRelease = releaseGate
    let buffer = readBuffer(3)
    let readDone = DispatchSemaphore(value: 0)
    let writeDone = DispatchSemaphore(value: 0)
    startRead(v, a, 0, 3, into: buffer) { result, error in
        check(
            result?.actuallyRead == 3 && error == nil && contents(buffer) == Array("old".utf8),
            "read captures ordered bytes")
        // Completion must release its fence before a synchronous callback write.
        check(write(v, a, 3, "!") == nil, "read callback reentry admits write")
        readDone.signal()
    }
    awaitSignal(entered)
    check(write(v, b, 0, "b") == nil, "read does not fence unrelated object")
    let sameObject = condition.call {
        check(write(v, a, 0, "new") == nil, "same-object write eventually admits")
        writeDone.signal()
    }
    sameObject.awaitWait("read holds same-object write admission through remote I/O")
    releaseGate.signal()
    awaitSignal(readDone)
    awaitSignal(writeDone)
    check(synchronize(v) == nil, "writes after read synchronize")
    check(fileBytes(reader, "a", count: 4) == Array("new!".utf8), "post-read writes preserve their bytes")
    stop(v)
}

/// A read in flight holds back only the writes to its file that overlap it
/// or make the file longer: one beside it is admitted at once and stays
/// buffered. The held read answers the bytes from before every write, and a
/// later read over the buffered write sees its bytes.
private func readRangeAdmissionTests() {
    let reader = LocalReader()
    reader.hostFile("a", Data(repeating: 46, count: 16384))
    let v = reader.volume()
    let a = lookup(v, root(v), "a")!
    let condition = VolumeCondition.of(v)
    let entered = DispatchSemaphore(value: 0)
    let releaseGate = DispatchSemaphore(value: 0)
    reader.readEntered = entered
    reader.readRelease = releaseGate
    let buffer = readBuffer(4096)
    let readDone = DispatchSemaphore(value: 0)
    startRead(v, a, 0, 4096, into: buffer) { result, error in
        check(
            result?.actuallyRead == 4096 && error == nil && contents(buffer).allSatisfy { $0 == 46 },
            "the held read answers the bytes from before every write")
        readDone.signal()
    }
    awaitSignal(entered)
    check(write(v, a, 8192, "ww") == nil, "a write beside the read is admitted while it is held")
    let overlapDone = DispatchSemaphore(value: 0)
    let growDone = DispatchSemaphore(value: 0)
    let overlap = condition.call {
        check(write(v, a, 4095, "oo") == nil, "the overlapping write is admitted after the read")
        overlapDone.signal()
    }
    let grow = condition.call {
        check(write(v, a, 16384, "gg") == nil, "the growing write is admitted after the read")
        growDone.signal()
    }
    overlap.awaitWait("the read holds back a write over it")
    grow.awaitWait("the read holds back a write that grows its file")
    releaseGate.signal()
    awaitSignal(readDone)
    awaitSignal(overlapDone)
    awaitSignal(growDone)
    let later = readBuffer(4)
    read(v, a, 8190, 4, into: later, reporting: 4) { _, error in
        check(error == nil && contents(later) == [46, 46] + Array("ww".utf8), "a later read sees the buffered write")
    }
    check(synchronize(v) == nil, "the writes synchronize")
    guard let bytes = fileBytes(reader, "a", count: 16386) else { fail("the written file") }
    check(Array(bytes[4095..<4097]) == Array("oo".utf8), "the overlapping write landed")
    check(Array(bytes[16384...]) == Array("gg".utf8), "the growing write landed")
    stop(v)
}

/// Waits until the work queued on a watched queue so far satisfies `done`.
private func awaitQueued(_ queued: QueuedWork, _ what: String, _ done: ([UInt]) -> Bool) {
    while !done(queued.functions) { awaitSignal(queued.queued, what) }
}

/// Reads that reach a busy executor wait in its intake for drains: a read
/// queues one only when it begins a batch, so eight reads queue no job of
/// their own, and one drain when they all arrive within the batch's
/// millisecond, which the case holds them to by pinning the time the
/// intake reads. A stop requested next queues behind that drain, which
/// starts every read admitted before the stop, so each answers with its
/// bytes from the live session.
private func readIntakeTests() {
    let reader = LocalReader()
    reader.hostFile("a", "abcdefgh")
    let v = reader.volume()
    let a = lookup(v, root(v), "a")!
    RotorFSVolumePinIntakeClock(volumeCore(v))
    // A job of the test's own holds the executor, so each job queued from
    // here waits behind it in the order it was queued.
    let queued = watchQueuedWork(executor(v))
    let holding = DispatchSemaphore(value: 0), held = DispatchSemaphore(value: 0)
    v.submit(
        {
            holding.signal()
            awaitSignal(held, "the test releases the executor")
            return nil
        }, items: [], global: false, rejected: { _ in fail("held job accepted") })
    awaitSignal(queued.queued, "the held job is queued")
    awaitSignal(holding, "the executor runs the held job")
    let bytes = Array("abcdefgh".utf8)
    let answered = DispatchSemaphore(value: 0)
    let results = bytes.indices.map { _ in Guarded<(code: Int, bytes: [UInt8])?>(wrappedValue: nil) }
    for index in bytes.indices {
        let buffer = readBuffer(1)
        startRead(v, a, Int64(index), 1, into: buffer) { result, error in
            results[index].wrappedValue = (
                error?.code ?? 0, result?.actuallyRead == 1 ? contents(buffer) : []
            )
            answered.signal()
        }
    }
    let job = queued.functions[0]
    awaitQueued(queued, "the first read queues a drain") { $0.count >= 2 }
    let drains = Array(queued.functions.dropFirst())
    check(
        drains.count == 1 && drains[0] != job,
        "eight reads behind a busy executor queue one drain, no job of their own: \(drains.count)")
    let stopped = DispatchSemaphore(value: 0)
    let stopFailure = Box<NSError?>(nil)
    handler(v).deactivateVolume(options: []) { error in
        stopFailure.value = error as NSError?
        stopped.signal()
    }
    awaitQueued(queued, "the stop is queued") { $0.count > drains.count + 1 }
    check(
        queued.functions == [job] + drains + [job],
        "the stop queues behind the drains")
    unwatchQueuedWork()
    held.signal()
    for _ in bytes.indices { awaitSignal(answered, "every read admitted before the stop answers") }
    awaitSignal(stopped, "the stop answers")
    check(stopFailure.value == nil, "stop status")
    for (index, byte) in bytes.enumerated() {
        let result = results[index].wrappedValue
        check(
            result?.code == 0 && result?.bytes == [byte],
            "read \(index), admitted before the stop, answers with its byte, not \(String(describing: result))")
    }
}

/// A volume job queued between reads closes their batch: the reads queued
/// before it start, and answer, before it runs, and the reads queued after it
/// start behind it, from a drain of their own: one each side, with the time
/// the intake reads pinned, so no batch grows too old for a read.
private func readIntakeOrderTests() {
    let reader = LocalReader()
    reader.hostFile("a", "abcdefgh")
    let v = reader.volume()
    let a = lookup(v, root(v), "a")!
    RotorFSVolumePinIntakeClock(volumeCore(v))
    let queued = watchQueuedWork(executor(v))
    let holding = DispatchSemaphore(value: 0), held = DispatchSemaphore(value: 0)
    v.submit(
        {
            holding.signal()
            awaitSignal(held, "the test releases the executor")
            return nil
        }, items: [], global: false, rejected: { _ in fail("held job accepted") })
    awaitSignal(queued.queued, "the held job is queued")
    awaitSignal(holding, "the executor runs the held job")
    let job = queued.functions[0]
    let bytes = Array("abcdefgh".utf8)
    let early = DispatchSemaphore(value: 0), late = DispatchSemaphore(value: 0)
    func read(_ index: Int, _ answered: DispatchSemaphore) {
        let buffer = readBuffer(1)
        startRead(v, a, Int64(index), 1, into: buffer) { result, error in
            check(
                error == nil && result?.actuallyRead == 1 && contents(buffer) == [bytes[index]],
                "read \(index) answers with its byte")
            answered.signal()
        }
    }
    // A drain counts each read it starts, on the executor, so the job sees
    // every start of the drains that ran before it.
    let started = RotorFSReadProfileReadSnapshot().queuedReads
    for index in 0..<4 { read(index, early) }
    awaitQueued(queued, "the first read queues a drain") { $0.count >= 2 }
    let before = queued.functions.count
    let ran = DispatchSemaphore(value: 0)
    v.submit(
        {
            for _ in 0..<4 { awaitSignal(early, "the reads queued before the job answer before it runs") }
            check(
                RotorFSReadProfileReadSnapshot().queuedReads == started + 4,
                "the drains before the job start only the reads queued before it")
            check(!signalled(late, within: 0), "no read queued after the job starts before it")
            ran.signal()
            return nil
        }, items: [], global: false, rejected: { _ in fail("the job is accepted") })
    awaitQueued(queued, "the job is queued") { $0.count > before }
    for index in 4..<8 { read(index, late) }
    awaitQueued(queued, "the first read after the job queues a drain of its own") {
        $0.count > before + 1
    }
    let functions = queued.functions
    check(
        functions.count == 4 && functions[1] != job && functions == [job, functions[1], job, functions[1]],
        "the held job, a drain, the job, then a drain behind it: \(functions.count - 2) drains")
    unwatchQueuedWork()
    held.signal()
    awaitSignal(ran, "the job runs")
    for _ in 4..<8 { awaitSignal(late, "the reads queued after the job answer") }
}

/// The volume reads the small-reads switch from the run's App Group suite,
/// under the key Core/RotorFSCore.h names: on unless the suite holds false.
/// Off, a drain never spins for the next read (volume_reads.rs tests that).
private func smallReadsSwitchTests() {
    let suite = UserDefaults(suiteName: folderUpdatesSuite)!
    suite.removeObject(forKey: RotorFSVolumeSmallReadsKey)
    check(RotorFSRemoteVolume.smallReadsEnabled(), "small reads use the extra core unless the user turned it off")
    for enabled in [false, true] {
        suite.set(enabled, forKey: RotorFSVolumeSmallReadsKey)
        check(RotorFSRemoteVolume.smallReadsEnabled() == enabled, "the volume reads the switch the App wrote")
    }
    suite.removeObject(forKey: RotorFSVolumeSmallReadsKey)
}

private func sparseWriteTests() {
    let reader = LocalReader()
    reader.hostFile("sparse")
    let descriptor = openat(reader.rootFD, "sparse", O_RDWR)
    check(descriptor >= 0 && ftruncate(descriptor, 64 << 20) == 0, "create sparse extent")
    defer { _ = Darwin.close(descriptor) }
    reader.freeBytes = 0  // Advisory stale sample, not a physically full test disk.
    let v = reader.volume()
    let file = lookup(v, root(v), "sparse")!
    let allocation = file.file.facts.allocated
    check(allocation < file.file.facts.size, "fixture has holes")
    execute(v) {
        check(write(v, file, 8 << 20, Data(repeating: 31, count: 4096)) == nil, "sparse write admits with zero free estimate")
        check(write(v, file, 8 << 20, Data(repeating: 47, count: 4096)) == nil, "overlap does not reserve same hole twice")
        check(file.file.facts.allocated == allocation, "admission does not invent allocation")
    }
    check(synchronize(v) == nil, "server decides sparse allocation")
    var byte: UInt8 = 0
    check(pread(descriptor, &byte, 1, 8 << 20) == 1 && byte == 47, "overlapping writes preserve order")
    check(file.file.facts.allocated < file.file.facts.size, "confirmed allocation remains sparse")
    stop(v)
}

private func writeTests() {
    let reader = LocalReader()
    reader.hostFile("a")
    reader.hostFile("b")
    reader.freeBytes = 0
    let v = reader.volume()
    let top = root(v)
    let a = lookup(v, top, "a")!, b = lookup(v, top, "b")!
    execute(v) {
        guard let bytes = NSMutableData(length: 1024 * 1024) else { fail("write buffer") }
        bytes.mutableBytes.storeBytes(of: 23, as: UInt8.self)
        check(writeObject(v, a, 0, bytes) == nil, "allocation estimate does not reject valid write")
        check(writeObject(v, b, 0, bytes) == nil, "interleaved file")
        check(writeObject(v, a, Int64(bytes.length), bytes) == nil, "contiguous second write")
        bytes.mutableBytes.storeBytes(of: 42, as: UInt8.self)
    }
    check(synchronize(v) == nil, "writes synchronize")
    // Rust Buffer tests assert payload retention through settlement and final batch drop.
    let lengths = reader.writeLengths
    check(lengths.count == 2 && lengths[0] == 2 * 1024 * 1024, "coalescing crosses unrelated writes")
    check(fileBytes(reader, "a", count: 1)?.first == 23, "admission copied data")
    reader.writeError = ENOSPC
    reader.partialBytes = 3
    check(write(v, a, 2 * 1024 * 1024, "123456") == nil, "buffer acknowledges before server outcome")
    close(v, a)
    check(a.file.failureCode == Int(ENOSPC), "close retains server allocation failure")
    check(synchronize(v)?.code == Int(ENOSPC), "synchronize reports retained failure")
    check(a.file.facts.size == 2 * 1024 * 1024 + 3, "confirmed partial prefix")
    stop(v)
}

/// One flush sends a file's scattered writes together: a TCP session sends
/// each range of the batch as its own write, in admission order, a write that
/// starts where the one before it ends joining its range, and a write over
/// one already in the batch waits for the next batch.
private func scatteredWriteTests() {
    let reader = LocalReader()
    reader.hostFile("a", Data(repeating: 46, count: 8192))
    let v = reader.volume()
    let a = lookup(v, root(v), "a")!
    execute(v) {
        // The executor is busy: every write waits for the same flush.
        check(write(v, a, 65536, "cc") == nil, "a write past the end")
        check(write(v, a, 0, "aa") == nil, "a write at the start")
        check(write(v, a, 2, "bb") == nil, "a write that joins it")
        check(write(v, a, 4096, "dd") == nil, "a write between them")
        check(write(v, a, 1, "xy") == nil, "a write over one in the batch")
    }
    check(synchronize(v) == nil, "the batches reach the server")
    check(reader.writeLengths == [2, 4, 2, 2], "one write per range, then the overlap")
    guard let contents = fileBytes(reader, "a", count: 65538) else { fail("the written file") }
    check(Array(contents[0..<4]) == Array("axyb".utf8), "the later write wins")
    check(Array(contents[4096..<4098]) == Array("dd".utf8), "the middle range")
    check(contents[4098] == 46 && contents[8192] == 0, "bytes between ranges stay")
    check(Array(contents[65536..<65538]) == Array("cc".utf8), "the range past the end")
    check(a.file.facts.size == 65538, "the file reaches the furthest range")
    stop(v)
}

private func backendOutcomeTests() {
    for scenario in 0..<4 {
        let reader = LocalReader()
        reader.hostFile("a")
        let v = reader.volume()
        let a = lookup(v, root(v), "a")!
        if scenario < 2 { reader.reportedWriteBytes = scenario == 1 ? 7 : 5 }
        if scenario == 2 { reader.staleWriteAttributes = true }
        if scenario == 3 {
            reader.writeError = ENOSPC
            reader.partialBytes = 3
            reader.omitWriteAttributes = true
        }
        check(write(v, a, 10, "123456") == nil, "backend-fault write is admitted")
        let expected = scenario < 2 ? EPROTO : scenario == 2 ? ESTALE : ENOSPC
        check(
            synchronize(v)?.code == Int(expected),
            "backend result validates count, identity and partial failure")
        check(a.file.failureCode == 0, "synchronize consumes error and settles failed batch")
        if scenario == 3 {
            check(
                a.file.facts.size == 13 && a.file.observedAt == 0,
                "metadata-free partial write publishes only confirmed prefix and expires observation")
        }
        if scenario < 2 {
            check(
                reader.sessionFailed && synchronize(v)?.code == Int(EIO),
                "invalid commit count closes the real session")
            reader.sessionFailed = false
        }
        check(synchronize(v) == nil && reader.writes == 1, "failed write is not replayed or reported twice")
        stop(v)
    }
    let reader = LocalReader()
    reader.hostFile("a", "abcdef")
    let v = reader.volume()
    let a = lookup(v, root(v), "a")!
    for scenario in 0..<3 {
        reader.silentReadFailure = scenario == 0
        let buffer = readBuffer(3)
        // The read is clamped to the buffer's three bytes, and one at the
        // end of the file reads none.
        read(v, a, scenario == 2 ? 6 : 0, 100, into: buffer, reporting: scenario == 2 ? 0 : 3) {
            result, error in
            if scenario == 0 {
                check(result == nil && error?.code == Int(EIO), "peer read refusal propagates EIO without ending session")
            } else {
                check(result != nil && error == nil, "bounded read and EOF succeed")
                if scenario == 1 {
                    check(contents(buffer) == Array("abc".utf8), "read honors actual buffer capacity")
                }
            }
        }
    }
    check(reader.handleStats == 1, "only EOF requires a forced metadata probe")
    check(open(v, a, write: true) == nil && reader.closes == 1, "upgrade closes the read handle")
    check(write(v, a, 6, "g") == nil, "a write through the upgraded handle")
    reader.syncError = ENOSPC
    reader.closeError = EIO
    close(v, a)
    check(
        a.file.handle == 0 && reader.closes == 2 && a.file.failureCode == Int(ENOSPC),
        "close clears handle and preserves first sync failure over later close failure")
    reader.syncError = 0
    reader.closeError = 0
    check(synchronize(v)?.code == Int(ENOSPC) && synchronize(v) == nil, "close failure consumed exactly once")
    stop(v)
}

private func closeSynchronizationTests() {
    for readOnly in [false, true] {
        let reader = LocalReader()
        reader.hostFile("r", "read")
        reader.hostFile("w")
        let v = reader.volume(readOnly: readOnly)
        let top = root(v), r = lookup(v, top, "r")!, w = lookup(v, top, "w")!
        let buffer = readBuffer(4)
        read(v, r, 0, 4, into: buffer, reporting: 4) { result, error in
            check(result != nil && error == nil && contents(buffer) == Array("read".utf8), "read-only handle reads")
        }
        check(r.file.handle != 0 && !r.file.writableHandle, "read opens a read-only handle")
        close(v, r)
        check(
            r.file.handle == 0 && reader.closes == 1 && reader.handleSyncs == (readOnly ? 0 : 1)
                && r.file.failureCode == 0,
            "only a read-only mount closes without Synchronize")
        if readOnly {
            check(
                open(v, w, write: true)?.code == Int(EROFS) && reader.handleSyncs == 0,
                "read-only mount never holds a writable handle")
            // Nor does it keep a failure of a Close the server refuses: the
            // next read of the file takes no failure from it.
            read(v, r, 0, 4, into: buffer, reporting: 4) { result, error in
                check(result != nil && error == nil, "the file reads again")
            }
            reader.closeError = EIO
            close(v, r)
            reader.closeError = 0
            check(
                r.file.handle == 0 && reader.closes == 2 && r.file.failureCode == 0,
                "a read-only mount keeps no failure of a refused Close")
            let again = readBuffer(4)
            read(v, r, 0, 4, into: again, reporting: 4) { result, error in
                check(
                    result != nil && error == nil && contents(again) == Array("read".utf8),
                    "the read after a refused Close succeeds")
            }
            stop(v)
            continue
        }
        check(write(v, w, 0, "w") == nil, "buffered write")
        close(v, w)
        check(
            w.file.handle == 0 && reader.closes == 2 && reader.handleSyncs == 2 && w.file.failureCode == 0,
            "written file still synchronizes on close")
        check(
            open(v, r) == nil && open(v, r, write: true) == nil && r.file.writableHandle
                && reader.closes == 3 && reader.handleSyncs == 2,
            "upgrade retires the read handle with Close alone")
        // The upgraded handle wrote nothing, so a refused Synchronize or
        // Close of it can hold back no data of the file.
        reader.syncError = EIO
        reader.closeError = EIO
        close(v, r)
        reader.syncError = 0
        reader.closeError = 0
        check(
            reader.closes == 4 && reader.handleSyncs == 3 && r.file.failureCode == 0,
            "upgraded handle still synchronizes on close, and keeps no failure with nothing written")
        // A written file whose Synchronize succeeded has its data on the
        // server's disk, so a Close the server refuses leaves no failure.
        check(write(v, w, 1, "x") == nil, "another buffered write")
        reader.closeError = EIO
        close(v, w)
        reader.closeError = 0
        check(
            w.file.handle == 0 && reader.closes == 5 && reader.handleSyncs == 4 && w.file.failureCode == 0,
            "a synchronized file keeps no failure of a refused Close")
        stop(v)
    }
}

/// An app's open(2) with O_CREAT is a creation, then an open of the new
/// file. The creation hands the new file's record the writable handle the
/// share opened the file with, so the open asks the share for nothing and no
/// mode the file is created with refuses its creator: the app writes and
/// closes the file, which keeps the mode asked for, less the umask, and a
/// later open for writing is refused, as on a local disk. A creation opened only for
/// reading, one reclaimed with no open and one closed with no open each let
/// the handle go with one Close.
private func creatingOpenTests() {
    let reader = LocalReader()
    // The permission bits the umask leaves, read from a probe rather than
    // umask(2), which would change it under any work running beside this.
    let probe = openat(reader.rootFD, ".umask-probe", O_CREAT | O_EXCL | O_WRONLY, 0o777)
    var probed = stat()
    check(probe >= 0 && fstat(probe, &probed) == 0, "the umask probe is created")
    _ = Darwin.close(probe)
    check(unlinkat(reader.rootFD, ".umask-probe", 0) == 0, "the umask probe is removed")
    let allowed = UInt32(probed.st_mode) & 0o777
    let v = reader.volume()
    let top = root(v)
    /// The file `name`, created with `mode` through FSKit's handler.
    func create(_ name: String, _ mode: UInt32) -> RotorFSFileItem {
        let request = Box(FSItem.SetAttributesRequest())
        request.value.mode = mode
        check(request.value.isValid(.mode), "the creation of \(name) names its mode")
        let made = Box<RotorFSFileItem?>(nil)
        let done = DispatchSemaphore(value: 0)
        handler(v).createItem(
            named: fileName(name), type: .file, in: top, attributes: request.value,
            context: testContext()
        ) { result, error in
            check(error == nil, "the creation of \(name) succeeds, not \(code(error))")
            made.value = result?.createdItem as? RotorFSFileItem
            done.signal()
        }
        awaitSignal(done)
        guard let item = made.value else { fail("the created item \(name)") }
        check(
            item.file.handle != 0 && item.file.writableHandle,
            "the creation of \(name) leaves its record a writable handle")
        return item
    }
    for (name, mode) in [("readonly", UInt32(0o444)), ("owner-read", 0o400), ("write-only", 0o200), ("none", 0)] {
        let item = create(name, mode)
        let opens = reader.opens, closes = reader.closes, syncs = reader.handleSyncs
        check(
            open(v, item, write: true) == nil && reader.opens == opens,
            "the creating open of \(name) succeeds and opens nothing by name")
        check(write(v, item, 0, "payload") == nil, "the write to \(name) is admitted")
        close(v, item)
        check(
            reader.handleSyncs == syncs + 1 && reader.closes == closes + 1 && item.file.handle == 0
                && item.file.failureCode == 0,
            "the close of \(name) synchronizes and closes its creation's handle")
        var status = stat()
        check(
            fstatat(reader.rootFD, name, &status, AT_SYMLINK_NOFOLLOW) == 0
                && UInt32(status.st_mode) & 0o7777 == mode & allowed && status.st_size == 7,
            "the share keeps the mode \(name) was created with, and its bytes")
        check(
            open(v, item, write: true)?.code == Int(EACCES) && reader.opens == opens + 1,
            "a later open of \(name) for writing is refused")
        check(
            fchmodat(reader.rootFD, name, 0o600, 0) == 0
                && fileBytes(reader, name, count: 7) == Array("payload".utf8),
            "\(name) holds the bytes written through its creation's handle")
    }

    let reading = create("reading", 0o444)
    var opens = reader.opens, closes = reader.closes, syncs = reader.handleSyncs
    check(
        open(v, reading) == nil && reader.opens == opens && reading.file.writableHandle,
        "a creation opened for reading keeps its writable handle and opens nothing by name")
    close(v, reading)
    check(
        reader.handleSyncs == syncs + 1 && reader.closes == closes + 1 && reading.file.handle == 0,
        "the close of a creation opened for reading closes its handle")

    let reclaimed = create("reclaimed", 0o444)
    closes = reader.closes
    let done = DispatchSemaphore(value: 0)
    handler(v).reclaimItem(reclaimed) { error in
        check(error == nil, "the reclaim of a creation never opened succeeds")
        done.signal()
    }
    awaitSignal(done)
    check(
        reader.closes == closes + 1 && reclaimed.file.handle == 0,
        "the reclaim of a creation never opened closes its handle once")

    let unopened = create("unopened", 0o444)
    opens = reader.opens
    closes = reader.closes
    syncs = reader.handleSyncs
    close(v, unopened)
    check(
        reader.handleSyncs == syncs + 1 && reader.closes == closes + 1 && reader.opens == opens
            && unopened.file.handle == 0,
        "the close of a creation never opened synchronizes and closes its handle")
    stop(v)
}

/// How a file was used before an app closed it while its session was down.
private enum OutageUse {
    /// Only read, on a read-only volume.
    case readOnly
    /// Only read, on a writable volume.
    case read
    /// Written: its bytes went to the server through its handle, and no
    /// Synchronize of the file has succeeded since.
    case written
    /// Truncated through its handle, and not synchronized since.
    case truncated
    /// Written, then closed, which synchronized it, then opened again and
    /// only read.
    case synchronized
}

/// A file closed while its session is down, as an app closes a file whose
/// read failed at a cable pull, then opened and read again after the resume.
/// Only a file written or truncated since its last successful Synchronize
/// keeps the close's EIO, since only then may its data not be on the server's
/// disk. Every other file, on a read-only or a writable volume, keeps no
/// failure, and its first read after the resume succeeds. The first read
/// after the resume of a file that keeps the EIO reports it, once and before
/// any I/O: the volume logs the file's identifier and the errno at the error
/// level, and the read timeline records the read's rejection after its
/// submission.
private func closeDuringOutage(_ use: OutageUse) {
    _ = drainTimeline()
    let reader = LocalReader()
    reader.hostFile("a", "abc")
    let v = reader.volume(readOnly: use == .readOnly)
    let a = lookup(v, root(v), "a")!
    let wrote = use == .written || use == .synchronized
    let keeps = use == .written || use == .truncated
    let expected = Array((wrote ? "xyz" : "abc").utf8)
    if wrote {
        check(write(v, a, 0, "xyz") == nil, "the write is admitted")
    }
    if use == .truncated {
        let request = FSItem.SetAttributesRequest()
        request.size = 4
        let done = DispatchSemaphore(value: 0)
        handler(v).setAttributes(request, on: a, context: testContext()) { result, error in
            check(result != nil && error == nil, "the truncation through the file's handle succeeds")
            done.signal()
        }
        awaitSignal(done)
        check(fileSize(reader, "a") == 4, "the truncation reached the server")
    }
    if use == .synchronized {
        close(v, a)
        check(
            a.file.handle == 0 && reader.handleSyncs == 1 && a.file.failureCode == 0,
            "the written file's close synchronizes it")
    }
    let buffer = readBuffer(3)
    // A read first sends a write still buffered for the file through its
    // handle, and reads it back.
    read(v, a, 0, 3, into: buffer, reporting: 3) { result, error in
        check(result != nil && error == nil && contents(buffer) == expected, "the first session reads")
    }
    check(
        reader.writes == (wrote ? 1 : 0),
        "a written file's bytes reached the server, not \(reader.writes) writes")
    check(a.file.handle != 0, "the file holds a handle")
    reader.sessionFailed = true
    close(v, a)
    let kept = a.file.failureCode
    check(a.file.handle == 0, "the close drops the failed session's handle")
    if keeps {
        check(kept == Int(EIO), "a \(use) file's close while the session is down keeps EIO, not \(kept)")
    } else {
        check(kept == 0, "a \(use) file's close while the session is down keeps no failure, not \(kept)")
    }
    reader.sessionFailed = false
    check(open(v, a) == nil && a.file.handle != 0, "the file opens after the resume")
    let log = CaseLog()
    let first = readBuffer(3)
    read(v, a, 0, 3, into: first, reporting: 3) { result, error in
        if keeps {
            check(
                result == nil && code(error) == Int(EIO),
                "a \(use) file's first read after the resume reports the close's EIO, not \(code(error))")
        } else {
            check(
                result != nil && error == nil && contents(first) == expected,
                "a \(use) file's first read after the resume succeeds, not \(code(error))")
        }
    }
    if keeps {
        // The read is answered before any I/O: its submission and its
        // rejection with EIO are all the timeline holds of it.
        let events = drainTimeline()
        let rejections = events.filter { $0.kind == readTraceReject }
        check(
            rejections.count == 1 && rejections[0].value == UInt64(EIO),
            "the timeline records one rejection, with EIO: \(rejections)")
        let id = rejections[0].id
        let kinds = events.filter { $0.id == id }.map(\.kind)
        check(
            kinds == [readTraceSubmit, readTraceReject]
                && events.first(where: { $0.id == id })?.value == 3,
            "the rejection follows the read's submission of 3 bytes: \(kinds)")
        let second = readBuffer(3)
        read(v, a, 0, 3, into: second, reporting: 3) { result, error in
            check(
                result != nil && error == nil && contents(second) == expected,
                "the next read succeeds: the failure is reported once")
        }
        check(synchronize(v) == nil, "the volume's synchronize finds no failure left")
    }
    let taken = log.details("read_stored_failure", level: .error)
    check(
        taken == (keeps ? ["file=\(a.file.identifier) errno=\(EIO)"] : []),
        "only the read that takes a failure logs it, at the error level: \(taken)")
    stop(v)
}

private func closeDuringOutageTests() {
    closeDuringOutage(.readOnly)
    closeDuringOutage(.read)
}

private func writtenCloseDuringOutageTests() {
    closeDuringOutage(.written)
    closeDuringOutage(.truncated)
}

private func synchronizedCloseDuringOutageTests() {
    closeDuringOutage(.synchronized)
}

/// A write admitted just before the session fails never reaches the server,
/// and its file keeps EIO for it. The volume's delayed flush, due 4 ms after
/// the write, normally meets the failed session before the resume runs and
/// records the EIO itself; the resume records it when it runs first. This
/// case holds either way, so it does not show which one did. The file was
/// only read through its handle, which the resume dropped, and its close
/// after the resume keeps the write's EIO, which the file's next read
/// reports once.
private func unsentWriteCloseDuringOutageTests() {
    let reader = LocalReader()
    reader.hostFile("a", "abc")
    let v = reader.volume()
    let a = lookup(v, root(v), "a")!
    let buffer = readBuffer(3)
    read(v, a, 0, 3, into: buffer, reporting: 3) { result, error in
        check(result != nil && error == nil && contents(buffer) == Array("abc".utf8), "the first session reads")
    }
    // The volume's executor runs nothing between the write's admission and
    // the session's failure, so no flush sends the write first.
    execute(v) {
        check(write(v, a, 0, "xyz") == nil, "the write is admitted")
        reader.sessionFailed = true
    }
    reader.sessionFailed = false
    check(reader.writes == 0 && a.file.handle == 0, "the resume dropped the handle, and the write never went out")
    close(v, a)
    check(a.file.failureCode == Int(EIO), "the file keeps the lost write's EIO, not \(a.file.failureCode)")
    let first = readBuffer(3)
    read(v, a, 0, 3, into: first, reporting: 3) { result, error in
        check(
            result == nil && code(error) == Int(EIO),
            "the first read after the resume reports the lost write's EIO, not \(code(error))")
    }
    let second = readBuffer(3)
    read(v, a, 0, 3, into: second, reporting: 3) { result, error in
        check(
            result != nil && error == nil && contents(second) == Array("abc".utf8),
            "the next read succeeds and finds the server's bytes: the failure is reported once")
    }
    stop(v)
}

/// A handover lets its session go only once what the volume admitted
/// before the notice has run on it and its buffered writes went out: the
/// write an outage loses (unsentWriteCloseDuringOutageTests) reaches the
/// server here. A read asked for meanwhile waits at admission, neither
/// failing nor meeting the failed session, and is answered from the session
/// that took the volume over once the resume has taken it. That session's
/// volume asks to hear of a handover again; one whose session has already
/// failed refuses it.
private func handoverTests() {
    let reader = LocalReader()
    reader.hostFile("a", "abc")
    let v = reader.volume()
    let a = lookup(v, root(v), "a")!
    let condition = VolumeCondition.of(v)
    let first = readBuffer(3)
    read(v, a, 0, 3, into: first, reporting: 3) { result, error in
        check(result != nil && error == nil && contents(first) == Array("abc".utf8), "the first session reads")
    }
    guard let notice = takeHandoverNotice() else {
        fail("the volume asks to hear of a handover")
    }
    check(write(v, a, 0, "xyz") == nil, "the write is admitted")
    check(
        handOver(notice) == UInt32(TLConnectionBrokerHandoverDrained),
        "the volume answers the notice once it drained")
    check(reader.writes == 1, "the buffered write went out before the volume let its session go")
    check(reader.sessionFailed, "the volume let its session go")
    let held = readBuffer(3)
    let answered = DispatchSemaphore(value: 0)
    let outcome = Mutex<(read: Int, error: Int)?>(nil)
    let holding = condition.call {
        handler(v).read(from: a, at: 0, length: 3, into: held) { result, error in
            outcome.withLock { $0 = (result?.actuallyRead ?? -1, code(error)) }
            answered.signal()
        }
    }
    holding.awaitWait("a read during the handover waits at admission")
    check(!signalled(answered, within: 0), "a read during the handover waits rather than failing")
    reader.resumeThroughBroker()
    awaitSignal(answered, "the held read is answered once the resume took the volume")
    check(
        outcome.withLock { $0?.read == 3 && $0?.error == 0 } && contents(held) == Array("xyz".utf8),
        "the held read is answered from the session that took the volume over")
    guard let again = takeHandoverNotice() else {
        fail("the resumed volume asks to hear of a handover again")
    }
    // An Agent that stops waiting closes the notice: the volume keeps its
    // session, and asks to hear of the next handover. The executor runs the
    // handover behind the operation that sends the notice and closes it.
    execute(v) {
        var word = wire32(TLConnectionBrokerHandoverNotice)
        check(sendAll(again, &word, MemoryLayout<UInt32>.size), "the notice is sent")
        _ = Darwin.close(again)
    }
    guard let next = takeHandoverNotice() else {
        fail("a volume that kept its session asks to hear of a handover again")
    }
    check(!reader.sessionFailed, "a volume whose Agent stopped waiting keeps its session")
    let kept = readBuffer(3)
    read(v, a, 0, 3, into: kept, reporting: 3) { result, error in
        check(
            result != nil && error == nil && contents(kept) == Array("xyz".utf8),
            "the kept session still reads")
    }
    reader.sessionFailed = true
    check(
        handOver(next) == UInt32(TLConnectionBrokerHandoverRefused),
        "a volume whose session failed refuses the handover")
    reader.sessionFailed = false
    stop(v)
}

/// A handover lets its session go only while every file open on its handle
/// can be opened again, in the mode it is open in, by one of its paths: the
/// resume drops every handle. A file deleted on this Mac while it is open,
/// or one the serving Mac replaced, moved away or made read-only, goes on
/// only through its handle, so the volume refuses, keeps its session and
/// asks to hear of the next handover; once the file is closed, the volume
/// hands over.
private func deletedOpenFileHandoverTests() {
    let reader = LocalReader()
    reader.hostFile("a", "abc")
    reader.hostFile("b", "def")
    reader.hostFile("c", "ghi")
    reader.hostFile("d", "jkl")
    let v = reader.volume()
    let top = root(v)
    let a = lookup(v, top, "a")!
    let b = lookup(v, top, "b")!
    let c = lookup(v, top, "c")!
    let d = lookup(v, top, "d")!
    guard let notice = takeHandoverNotice() else {
        fail("the volume asks to hear of a handover")
    }
    check(open(v, a, write: true) == nil, "the file opens for writing")
    let done = DispatchSemaphore(value: 0)
    handler(v).removeItem(a, named: fileName("a"), from: top, context: testContext()) { result, error in
        check(result != nil && error == nil, "the open file is deleted through the volume")
        done.signal()
    }
    awaitSignal(done)
    check(
        handOver(notice) == UInt32(TLConnectionBrokerHandoverRefused),
        "the volume refuses while a file deleted on this Mac is open")
    check(!reader.sessionFailed, "the volume keeps its session")
    check(
        write(v, a, 0, "xyz") == nil && synchronize(v) == nil,
        "the deleted file still writes through its handle")
    let kept = readBuffer(3)
    read(v, a, 0, 3, into: kept, reporting: 3) { result, error in
        check(
            result != nil && error == nil && contents(kept) == Array("xyz".utf8),
            "the deleted file still reads through its handle")
    }
    close(v, a)
    check(a.file.handle == 0, "closing the deleted file ends its handle")
    guard let replaced = takeHandoverNotice() else {
        fail("a volume that kept its session asks to hear of a handover again")
    }
    check(open(v, b) == nil, "the second file opens")
    check(unlinkat(reader.rootFD, "b", 0) == 0, "the serving Mac deletes the open file")
    reader.hostFile("b", "new")
    check(
        handOver(replaced) == UInt32(TLConnectionBrokerHandoverRefused),
        "the volume refuses while a file the serving Mac replaced is open")
    check(!reader.sessionFailed, "the volume keeps its session again")
    let old = readBuffer(3)
    read(v, b, 0, 3, into: old, reporting: 3) { result, error in
        check(
            result != nil && error == nil && contents(old) == Array("def".utf8),
            "the replaced file still reads its own bytes through its handle")
    }
    close(v, b)
    guard let moved = takeHandoverNotice() else {
        fail("the volume asks to hear of a handover after the second refusal")
    }
    check(open(v, c) == nil, "the third file opens")
    check(
        renameat(reader.rootFD, "c", reader.rootFD, "elsewhere") == 0,
        "the serving Mac moves the open file away")
    check(
        handOver(moved) == UInt32(TLConnectionBrokerHandoverRefused),
        "the volume refuses while a file the serving Mac moved away is open")
    check(!reader.sessionFailed, "the volume keeps its session a third time")
    close(v, c)
    guard let locked = takeHandoverNotice() else {
        fail("the volume asks to hear of a handover after the third refusal")
    }
    check(open(v, d, write: true) == nil, "the fourth file opens for writing")
    check(fchmodat(reader.rootFD, "d", 0o444, 0) == 0, "the serving Mac makes the open file read-only")
    check(
        handOver(locked) == UInt32(TLConnectionBrokerHandoverRefused),
        "the volume refuses while a file open for writing can't be opened for writing again")
    check(
        write(v, d, 0, "xyz") == nil && synchronize(v) == nil,
        "the read-only file still writes through its handle")
    close(v, d)
    guard let next = takeHandoverNotice() else {
        fail("the volume asks to hear of a handover once more")
    }
    check(
        handOver(next) == UInt32(TLConnectionBrokerHandoverDrained),
        "with no such file open, the volume hands over")
    check(reader.sessionFailed, "the volume let its session go")
    reader.resumeThroughBroker()
    stop(v)
}

/// How a file is closed after a resume dropped the handle it wrote through.
private enum ResumedClose {
    /// Opened again after the resume; the close's Synchronize is refused.
    case reopened
    /// Closed with no handle; the Synchronize is refused.
    case refused
    /// Closed with no handle; the Synchronize succeeds.
    case synchronized
    /// Closed with no handle while the session is down again.
    case down
}

/// A file whose bytes reached the server through its handle, which a resume
/// then dropped without a Synchronize, may not have those bytes on the
/// server's disk, so its next close synchronizes it and keeps a failure it
/// meets. The close goes through a handle the file opened after the resume,
/// or opens one itself; when it cannot open one, as while the session is
/// down again, the file keeps that EIO. The file's next read after the
/// resume reports a kept failure once.
private func resumedWrittenCloseTests() {
    for use in [ResumedClose.reopened, .refused, .synchronized, .down] {
        let reader = LocalReader()
        reader.hostFile("a", "abc")
        let v = reader.volume()
        let a = lookup(v, root(v), "a")!
        check(write(v, a, 0, "xyz") == nil, "the write is admitted")
        // A read first sends the write buffered for the file through its
        // handle, and reads it back.
        let buffer = readBuffer(3)
        read(v, a, 0, 3, into: buffer, reporting: 3) { result, error in
            check(
                result != nil && error == nil && contents(buffer) == Array("xyz".utf8),
                "the first session reads the write back")
        }
        check(reader.writes == 1 && reader.handleSyncs == 0, "the write reached the server, unsynchronized")
        reader.sessionFailed = true
        reader.sessionFailed = false
        check(
            a.file.handle == 0 && a.file.failureCode == 0,
            "the resume dropped the handle and kept no failure, not \(a.file.failureCode)")
        if use == .reopened {
            check(open(v, a) == nil && a.file.handle != 0, "the file opens again after the resume")
        }
        if use == .down {
            reader.sessionFailed = true
        }
        let syncs = reader.handleSyncs
        let closes = reader.closes
        reader.syncError = use == .synchronized ? 0 : EIO
        close(v, a)
        reader.syncError = 0
        let sent = use == .down ? 0 : 1
        check(
            a.file.handle == 0 && reader.handleSyncs == syncs + sent && reader.closes == closes + sent,
            "a \(use) close sends \(sent) Synchronize and Close: \(reader.handleSyncs - syncs), \(reader.closes - closes)")
        let keeps = use != .synchronized
        check(
            a.file.failureCode == (keeps ? Int(EIO) : 0),
            "a \(use) close keeps \(keeps ? "EIO" : "no failure"), not \(a.file.failureCode)")
        if use == .down {
            reader.sessionFailed = false
        }
        check(open(v, a) == nil && a.file.handle != 0, "the file opens after its close")
        let first = readBuffer(3)
        read(v, a, 0, 3, into: first, reporting: 3) { result, error in
            if keeps {
                check(
                    result == nil && code(error) == Int(EIO),
                    "a \(use) close's EIO reaches the file's next read, not \(code(error))")
            } else {
                check(
                    result != nil && error == nil && contents(first) == Array("xyz".utf8),
                    "a \(use) close leaves the file's next read to succeed, not \(code(error))")
            }
        }
        let second = readBuffer(3)
        read(v, a, 0, 3, into: second, reporting: 3) { result, error in
            check(
                result != nil && error == nil && contents(second) == Array("xyz".utf8),
                "the read after it succeeds: a kept failure is reported once")
        }
        stop(v)
    }
}

/// The read timeline's callback kinds the volume suite looks for
/// (CoreRust/src/read_trace.rs): a callback's submission, and its rejection
/// before any lane took it.
private let readTraceSubmit: UInt64 = 1
private let readTraceReject: UInt64 = 13

/// The read timeline's events since the last drain, oldest first.
private func drainTimeline() -> [(kind: UInt64, value: UInt64, id: UInt64)] {
    var events: [(kind: UInt64, value: UInt64, id: UInt64)] = []
    var words = [UInt64](repeating: 0, count: 3 * 256)
    var dropped: UInt64 = 0
    while true {
        let count = words.withUnsafeMutableBufferPointer {
            RotorFSReadTraceDrain($0.baseAddress, $0.count, &dropped)
        }
        if count == 0 { return events }
        for at in 0..<count {
            let word = words[3 * at + 1]
            events.append((word >> 56, word & 0xffff_ffff_ffff, words[3 * at + 2]))
        }
    }
}

private func backendSpaceTests() {
    let reader = LocalReader()
    reader.freeBytes = 100
    reader.blockBytes = UInt64.max
    let v = reader.volume()
    execute(v) {
        let initial = statistics(v)
        check(
            initial.freeBytes == 100 && initial.blockSize == 4096,
            "invalid block size uses native-compatible fallback")
        // Counter overflow/reset arithmetic is exercised in Rust against Space::adjusted.
        reader.freeBytes = 0
        reader.sessionFailed = true
        v.remote.sampleSpace()
        check(statistics(v).freeBytes == 100, "failed sample preserves last known capacity")
    }
    // The resume runs on the volume's queue, which the block above held.
    reader.blockBytes = 512
    reader.freeBytes = UInt64.max
    reader.sessionFailed = false
    execute(v) {
        v.remote.sampleSpace()
        let fresh = statistics(v)
        check(
            fresh.blockSize == 512 && fresh.freeBytes == fresh.totalBytes,
            "successful sample keeps supported unit and clamps oversized free count")
    }
    stop(v)
}

private func revocationTests() {
    for scenario in 0..<3 {
        let reader = LocalReader()
        reader.hostFile("a")
        let v = reader.volume()
        let a = lookup(v, root(v), "a")!
        check(unlinkat(reader.rootFD, "a", 0) == 0, "host deletes closed file")
        var cache = probe(v)
        if scenario == 1 { cache.failure = NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
        var first = openAsync(v, a, ENOENT)
        awaitSignal(cache.entered)
        check(write(v, a, 0, "x")?.code == Int(ESTALE), "revocation rejects writes")
        let second = openAsync(v, a, ENOENT)
        execute(v) {}
        check(cache.calls == 1, "concurrent opens share revocation")
        check(
            !signalled(first, within: 0) && !signalled(second, within: 0), "opens await kernel result")
        let stopped = DispatchSemaphore(value: 0)
        if scenario == 2 {
            handler(v).deactivateVolume(options: []) { error in
                check(error == nil, "stop status")
                stopped.signal()
            }
            check(!signalled(stopped, within: 0), "stop retains accepted revoke completions")
        }
        cache.releaseGate.signal()
        awaitSignal(first)
        awaitSignal(second)
        if scenario == 2 {
            awaitSignal(stopped)
            continue
        }
        if scenario == 1 {
            check(a.file.revocation == .pending, "failed revoke remains retryable")
            reader.hostFile("a")
            let replacement = lookup(v, root(v), "a")!
            check(replacement !== a, "new name has independent item")
            cache = probe(v)
            first = openAsync(v, a, ENOENT)
            awaitSignal(cache.entered)
            cache.releaseGate.signal()
            awaitSignal(first)
            check(open(v, replacement) == nil, "retry does not retire replacement")
        }
        check(a.file.revocation == .complete, "successful revoke completes")
        check(open(v, a)?.code == Int(ENOENT), "late open remains deleted")
        stop(v)
    }
}

/// A revocation's completion queued on the executor ahead of an operation
/// and a stop, both admitted after it: the stop is closed to admission by
/// the time the completion runs, yet the operation still runs on the live
/// session, and the stop answers after it.
private func revocationAheadOfStopTests() {
    let reader = LocalReader()
    reader.hostFile("a")
    let v = reader.volume()
    let top = root(v)
    let a = lookup(v, top, "a")!
    check(unlinkat(reader.rootFD, "a", 0) == 0, "host deletes closed file")
    let cache = probe(v)
    let opened = openAsync(v, a, ENOENT)
    awaitSignal(cache.entered, "the kernel's revoke holds the revocation")
    // A job of the test's own holds the executor, so each job queued from
    // here waits behind it in the order it was queued.
    let queued = watchQueuedWork(executor(v))
    let holding = DispatchSemaphore(value: 0), held = DispatchSemaphore(value: 0)
    v.submit(
        {
            holding.signal()
            awaitSignal(held, "the test releases the executor")
            return nil
        }, items: [], global: false, rejected: { _ in fail("held job accepted") })
    awaitSignal(queued.queued, "the held job is queued")
    awaitSignal(holding, "the executor runs the held job")
    let job = queued.functions[0]
    cache.releaseGate.signal()
    awaitSignal(queued.queued, "the revocation's completion is queued")
    check(queued.functions.count == 2 && queued.functions[1] != job, "the completion is not a scheduled job")
    // Both replies run on the executor, one job after the other.
    let order = Guarded(wrappedValue: [String]())
    let created = DispatchSemaphore(value: 0), stopped = DispatchSemaphore(value: 0)
    let createFailure = Box<NSError?>(nil), stopFailure = Box<NSError?>(nil)
    handler(v).createItem(
        named: fileName("created"), type: .file, in: top,
        attributes: FSItem.SetAttributesRequest(), context: testContext()
    ) { result, error in
        createFailure.value = error as NSError?
        check(result != nil || error != nil, "create result")
        order.wrappedValue.append("create")
        created.signal()
    }
    handler(v).deactivateVolume(options: []) { error in
        stopFailure.value = error as NSError?
        order.wrappedValue.append("stop")
        stopped.signal()
    }
    check(
        queued.functions == [job, queued.functions[1], job, job],
        "the create and the stop queue behind the revocation's completion")
    unwatchQueuedWork()
    held.signal()
    awaitSignal(opened, "the open answers once the revocation completes")
    awaitSignal(created, "the create answers")
    awaitSignal(stopped, "the stop answers")
    check(
        createFailure.value == nil,
        "a create admitted before the stop runs on the live session, not \(code(createFailure.value))")
    check(faccessat(reader.rootFD, "created", F_OK, 0) == 0, "the admitted create reaches the share")
    check(stopFailure.value == nil, "stop status")
    check(order.wrappedValue == ["create", "stop"], "the stop answers after the create")
    check(a.file.revocation == .complete, "the revocation completes")
}

/// A write's reply runs on its copy worker after the copy filled the
/// write, so a flush can already send it; the stop admitted behind the write
/// answers only once that reply returned.
private func writeReplyAheadOfStopTests() {
    let reader = LocalReader()
    reader.hostFile("a")
    let v = reader.volume()
    let a = lookup(v, root(v), "a")!
    let condition = VolumeCondition.of(v)
    condition.watch()
    defer { condition.unwatch() }
    let order = Guarded(wrappedValue: [String]())
    let replying = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    let written = DispatchSemaphore(value: 0), stopped = DispatchSemaphore(value: 0)
    handler(v).write(contents: Data("x".utf8), to: a, at: 0) { result, error in
        check(result?.actuallyWritten == 1 && error == nil, "the write is admitted")
        replying.signal()
        awaitSignal(release, "the test releases the write's reply")
        order.wrappedValue.append("write")
        written.signal()
    }
    awaitSignal(replying, "the write's reply runs after its copy")
    let stopFailure = Box<NSError?>(nil)
    condition.drainEntered()
    handler(v).deactivateVolume(options: []) { error in
        stopFailure.value = error as NSError?
        order.wrappedValue.append("stop")
        stopped.signal()
    }
    // The write's copy is done, so the executor's first wait from here is
    // the stop's, for the write's reply.
    awaitSignal(condition.executorEntered, "the stop waits for the write's reply")
    check(!signalled(stopped, within: 0), "the stop waits for the write's reply")
    release.signal()
    awaitSignal(written, "the write answers")
    awaitSignal(stopped, "the stop answers")
    check(stopFailure.value == nil, "stop status \(code(stopFailure.value))")
    check(order.wrappedValue == ["write", "stop"], "the stop answers after the write")
    check(fileBytes(reader, "a", count: 1)?.first == UInt8(ascii: "x"), "the stop sent the write")
}

// MARK: - Folder changes

/// FSEvents.h's event flags for a file that appeared.
private let createdFile = UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile)
/// FSEvents.h's event flags for a file renamed into place.
private let renamedFile = UInt32(kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemIsFile)
/// FSEvents.h's event flags for a directory that went away.
private let removedDirectory = UInt32(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsDir)
/// FSEvents.h's event flags for a file that went away.
private let removedFile = UInt32(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsFile)

/// The folder-change times the cases move a test clock by, in nanoseconds
/// (CoreRust/src/volume_changes.rs): ticks come a second apart while a miss
/// is recent, and a share that keeps no journal has a directory purged ten
/// seconds after its latest miss.
private let changesSecond: UInt64 = 1_000_000_000
private let changesQuiet = 10 * changesSecond

/// One volume's folder changes on a clock the case moves. The volume reads
/// the time the case holds (RotorFSVolumeHoldChangesClock), and each tick it
/// schedules is kept from its executor until the case runs it at its time.
/// The clock starts on a whole second no earlier than now, and ticks come
/// whole seconds apart, so a tick a second after the last read of a switch
/// reads it again, as one does at the volume's real pace.
private final class ChangesClock {
    private let volume: FSVolume
    private let ticks: DelayedWork
    /// The time the volume reads.
    private(set) var now: UInt64

    init(_ volume: FSVolume) {
        self.volume = volume
        now = (clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / changesSecond + 1) * changesSecond
        RotorFSVolumeHoldChangesClock(volumeCore(volume), now)
        ticks = watchDelayedWork(executor(volume), holding: true)
    }

    /// Moves the clock on by `nanoseconds`.
    func advance(by nanoseconds: UInt64) {
        now += nanoseconds
        RotorFSVolumeHoldChangesClock(volumeCore(volume), now)
    }

    /// When the scheduled tick is due, read on the executor once each job
    /// queued on it so far has run, as an operation's last step that starts
    /// the ticks does after its reply: nil while no tick is scheduled.
    var due: UInt64? {
        let due = executor(volume).sync { RotorFSVolumeChangesTickDue(volumeCore(volume)) }
        return due == 0 ? nil : due
    }

    /// The work kept from the executor: the ticks scheduled and not run.
    var kept: Int { ticks.held }

    /// Runs the scheduled tick at its time: moves the clock to it, queues the
    /// work kept from the executor, and waits for each to finish. A tick of
    /// an earlier schedule does nothing.
    func fire(_ what: String, file: StaticString = #fileID, line: UInt = #line) {
        guard let due else { fail("\(what): no tick is scheduled", file: file, line: line) }
        if due > now { advance(by: due - now) }
        let released = ticks.release()
        check(released > 0, "\(what): the scheduled tick waits for its time", file: file, line: line)
        for _ in 0..<released { awaitSignal(ticks.finished, what, file: file, line: line) }
    }

    /// Waits until the folder changes have nothing under way until the next
    /// tick: each purge a tick started has been made, one at a time, and
    /// each check of a name it queued has run. It reads that on the
    /// executor, between its jobs: inside a job, the pump takes the last
    /// purge or check off its queue and asks the share about it before it
    /// marks a purge under way or queues its next turn. Only a purge's call
    /// into the kernel runs off the executor, and the purge stays marked
    /// under way until its completion's job.
    func settle(_ what: String, file: StaticString = #fileID, line: UInt = #line) {
        let deadline = DispatchTime.now() + .seconds(hangGuardSeconds)
        while !executor(volume).sync(execute: { RotorFSVolumeChangesSettled(volumeCore(volume)) }) {
            check(
                DispatchTime.now() < deadline, "\(what) (not settled in \(hangGuardSeconds) seconds)",
                file: file, line: line)
            usleep(1_000)
        }
    }

    /// Runs the scheduled tick at its time, and waits for what it started.
    func tick(_ what: String, file: StaticString = #fileID, line: UInt = #line) {
        fire(what, file: file, line: line)
        settle(what, file: file, line: line)
    }

    /// Ends the watch once the volume stopped: the work still kept runs, and
    /// finds the volume stopping or gone.
    func end() { unwatchDelayedWork() }
}

/// This process's fskit lines from a point in a case on, read back from its
/// own unified log store. The case logs a marker of its own there and reads
/// only the lines after it, once a second marker, logged as it reads, is in
/// the store. It counts on the store taking this process's lines in the
/// order they were logged, from any thread, so the second marker in the
/// store means every line logged before it is there too.
private struct CaseLog {
    let store: OSLogStore
    private let position: OSLogPosition
    private let begin: String

    init() {
        do {
            store = try OSLogStore(scope: .currentProcessIdentifier)
        } catch {
            fail("this process's log store opens: \(error)")
        }
        position = store.position(date: Date(timeIntervalSinceNow: -1))
        let marker = "begin-\(UUID().uuidString)"
        begin = "event=case_log detail=\(marker)"
        RotorFSTelemetry.shared.recordEvent("case_log", detail: marker)
    }

    /// The fskit lines logged since the case's marker, in order.
    func entries(file: StaticString = #fileID, line: UInt = #line) -> [OSLogEntryLog] {
        let marker = "end-\(UUID().uuidString)"
        RotorFSTelemetry.shared.recordEvent("case_log", detail: marker)
        let end = "event=case_log detail=\(marker)"
        let deadline = DispatchTime.now() + .seconds(hangGuardSeconds)
        while true {
            let entries: [OSLogEntryLog]
            do {
                entries = try store.getEntries(
                    at: position,
                    matching: NSPredicate(
                        format: "subsystem == %@ AND category == %@", RotorFSLog.subsystem, "fskit")
                ).compactMap { $0 as? OSLogEntryLog }
            } catch {
                fail("this process's log entries read: \(error)", file: file, line: line)
            }
            if let first = entries.firstIndex(where: { $0.composedMessage == begin }),
                let last = entries.firstIndex(where: { $0.composedMessage == end })
            {
                check(first < last, "the case's markers are logged in order", file: file, line: line)
                return Array(entries[(first + 1)..<last])
            }
            check(
                DispatchTime.now() < deadline,
                "the case's markers reach the log store (not in \(hangGuardSeconds) seconds)",
                file: file, line: line)
            usleep(10_000)
        }
    }

    /// The details of the `event` lines logged since the case's marker, at
    /// `level` when one is named, in order.
    func details(
        _ event: String, level: OSLogEntryLog.Level? = nil, file: StaticString = #fileID, line: UInt = #line
    ) -> [String] {
        let prefix = "event=\(event) detail="
        return entries(file: file, line: line)
            .filter { $0.composedMessage.hasPrefix(prefix) && (level == nil || $0.level == level) }
            .map { String($0.composedMessage.dropFirst(prefix.count)) }
    }
}

/// A lookup that misses in a directory arms it, and the volume polls the
/// share's change journal. The first poll has no journal and answers a
/// reset, which purges every armed directory. The journal naming them while
/// the names that missed are still not on the share purges neither. Once a
/// name appears in one, the journal names it, and that directory alone is
/// purged, once, which disarms it: the journal's next reset purges only the
/// other. The root is
/// never armed or purged, and each purge is logged with its cause.
private func folderChangeTests() {
    let log = CaseLog()
    let reader = LocalReader()
    reader.peer.noteChanges()
    for directory in ["a", "a/sub", "a/other"] {
        check(mkdirat(reader.rootFD, directory, 0o700) == 0, "host creates \(directory)")
    }
    let v = reader.volume()
    let clock = ChangesClock(v)
    let purges = purgeProbe(v)
    let top = root(v)
    let a = lookup(v, top, "a")!
    let sub = lookup(v, a, "sub")!
    let other = lookup(v, a, "other")!
    lookup(v, top, "missing", ENOENT)
    lookup(v, sub, "later", ENOENT)
    lookup(v, other, "never", ENOENT)
    clock.tick("the first tick polls and purges")
    check(
        reader.changesPolls == 1
            && Set(purges.items.map(ObjectIdentifier.init)) == [ObjectIdentifier(sub), ObjectIdentifier(other)],
        "a reset purges every armed directory, and neither the root nor an unarmed one: "
            + "\(reader.changesPolls) polls, \(purges.items.count) purges")
    // Both miss again, and later a name appears in sub. The poll after the
    // misses finds nothing, and the polls that name the directories come
    // after it, well after the misses, so one purge is enough.
    lookup(v, sub, "later", ENOENT)
    lookup(v, other, "never", ENOENT)
    clock.tick("the tick after the misses polls")
    // The journal names both for names that never missed there, as the
    // share's stream does for this Mac's own writes. The names that missed
    // are still not on the share, so neither is purged: the tick whose poll
    // answered the changes looks them up, in its pump and the turns it
    // submits, which the tick settling waits for.
    reader.hostFile("a/sub/unrelated")
    reader.hostFile("a/other/unrelated")
    reader.peer.noteChanges([("a/sub/unrelated", createdFile), ("a/other/unrelated", createdFile)])
    clock.tick("the tick that polls the changes checks the names")
    check(
        purges.items.count == 2,
        "no purge while the names that missed are not there: \(purges.items.count) purges")
    reader.hostFile("a/sub/later")
    reader.peer.noteChanges([("a/sub/later", createdFile)])
    clock.tick("the journal names sub")
    check(
        purges.items.count == 3 && purges.items[2] === sub,
        "only the directory the journal names is purged: \(purges.items.count) purges")
    check(lookup(v, sub, "later") != nil, "the name that appeared resolves")
    // That purge disarmed sub. The stream restarts, so the journal resets,
    // and the reset purges every directory still armed, one at a time by
    // item identifier: a sub still armed would come before other.
    check(sub.file.identifier < other.file.identifier, "sub's purge would come first")
    reader.peer.noteChanges()
    clock.tick("the journal's reset purges the other directory")
    check(
        purges.items.count == 4 && purges.items[3] === other,
        "a purge disarms its directory: \(purges.items.count) purges")
    stop(v)
    clock.end()
    check(
        log.details("directory_invalidate")
            == ["cause=reset code=0", "cause=reset code=0", "cause=changed code=0", "cause=reset code=0"],
        "each purge is logged with its cause")
}

/// A directory that goes away on the share journals its parent and its name
/// as a subtree, and its parent plainly. The volume purges the armed
/// directories at or below what it held at that name, that directory
/// itself included, and the parent, which held the name, each logged as a
/// subtree's. The armed directories beside it and elsewhere stay armed. A
/// directory the volume never held comes and goes in an armed parent, which
/// is purged alone as a subtree's, since its entry for the name may be
/// stale all the same; the armed directory below it stays armed. The
/// journal's next reset purges what stayed armed. A name in another case
/// matches what the volume holds on a share that reports names insensitive
/// to case, and does not on one that reports them sensitive.
private func folderChangeSubtreeTests() {
    let log = CaseLog()
    let reader = LocalReader()
    reader.peer.noteChanges()
    for directory in ["a", "a/sub", "a/sub/gone", "a/sub/gone/deep", "a/other", "b"] {
        check(mkdirat(reader.rootFD, directory, 0o700) == 0, "host creates \(directory)")
    }
    let v = reader.volume()
    let clock = ChangesClock(v)
    let purges = purgeProbe(v)
    let top = root(v)
    let a = lookup(v, top, "a")!
    let sub = lookup(v, a, "sub")!
    let gone = lookup(v, sub, "gone")!
    let deep = lookup(v, gone, "deep")!
    let other = lookup(v, a, "other")!
    let b = lookup(v, top, "b")!
    let armed = [a, sub, gone, deep, other, b]
    func miss() {
        for directory in armed { lookup(v, directory, "missing", ENOENT) }
    }
    func identities(_ items: some Sequence<FSItem>) -> Set<ObjectIdentifier> {
        Set(items.map(ObjectIdentifier.init))
    }
    miss()
    clock.tick("the first poll's reset purges each armed directory")
    check(
        identities(purges.items) == identities(armed) && purges.items.count == armed.count,
        "the first poll's reset purges each armed directory once: \(purges.items.count) purges")
    // Each misses again, and gone goes away on the share, well after the
    // misses, as in folderChangeTests.
    miss()
    clock.tick("the tick after the misses polls")
    for directory in ["a/sub/gone/deep", "a/sub/gone"] {
        check(unlinkat(reader.rootFD, directory, AT_REMOVEDIR) == 0, "host removes \(directory)")
    }
    reader.peer.noteChanges([("a/sub/gone", removedDirectory)])
    clock.tick("the subtree purges sub, gone and deep")
    check(
        purges.items.count == 9 && identities(purges.items.dropFirst(6)) == identities([sub, gone, deep]),
        "a subtree purges the directory held at its name, the one below it and its parent, and "
            + "nothing else: \(purges.items.count) purges")
    // A directory the volume never held comes and goes in a: a is purged,
    // and other, below it, stays armed.
    check(
        mkdirat(reader.rootFD, "a/never", 0o700) == 0 && unlinkat(reader.rootFD, "a/never", AT_REMOVEDIR) == 0,
        "a directory comes and goes in a")
    reader.peer.noteChanges([("a/never", removedDirectory)])
    clock.tick("a subtree in a purges a")
    check(
        purges.items.count == 10 && purges.items.last === a,
        "a directory never held purges its parent alone: \(purges.items.count) purges")
    reader.peer.noteChanges()
    clock.tick("the journal's reset purges the directories that stayed armed")
    check(
        purges.items.count == 12 && identities(purges.items.dropFirst(10)) == identities([other, b]),
        "the directories outside the subtrees stayed armed: \(purges.items.count) purges")
    stop(v)
    clock.end()
    let causes: [String] = Array(repeating: "reset", count: 6) + Array(repeating: "subtree", count: 4)
        + Array(repeating: "reset", count: 2)
    check(
        log.details("directory_invalidate") == causes.map { "cause=\($0) code=0" },
        "each purge is logged with its cause")
    // The name matches by the case rule the share reports.
    for format in [TLShareCaseInsensitivePreserving, TLShareCaseSensitive] {
        let insensitive = format == TLShareCaseInsensitivePreserving
        let reader = LocalReader()
        reader.peer.reportedCaseFormat = UInt32(format)
        reader.peer.noteChanges()
        for directory in ["a", "a/gone"] {
            check(mkdirat(reader.rootFD, directory, 0o700) == 0, "host creates \(directory)")
        }
        let v = reader.volume()
        let clock = ChangesClock(v)
        let purges = purgeProbe(v)
        let gone = lookup(v, lookup(v, root(v), "a")!, "gone")!
        lookup(v, gone, "missing", ENOENT)
        clock.tick("the first poll's reset purges gone")
        check(purges.items.count == 1, "the first poll's reset purges gone: \(purges.items.count) purges")
        lookup(v, gone, "missing", ENOENT)
        clock.tick("the tick after the miss polls")
        reader.peer.noteChanges([("a/GONE", removedDirectory)])
        clock.tick("the tick that polls the subtree in another case")
        check(
            purges.items.count == (insensitive ? 2 : 1) && purges.items.last === gone,
            "a subtree in another case \(insensitive ? "matches" : "does not match") gone: "
                + "\(purges.items.count) purges")
        stop(v)
        clock.end()
    }
}

/// A name the volume itself makes where a lookup missed needs no purge.
/// Lookups in sub miss two names, which the volume then makes there, one by
/// a create and the other by a rename onto it, so sub is disarmed and the
/// journal naming it, as the share's stream does for the volume's own
/// writes, purges nothing there. A create the share refuses with EEXIST
/// leaves its name armed, and the same poll purges that directory.
private func folderChangeOwnCreateTests() {
    let reader = LocalReader()
    reader.peer.noteChanges()
    for directory in ["a", "a/sub", "a/taken"] {
        check(mkdirat(reader.rootFD, directory, 0o700) == 0, "host creates \(directory)")
    }
    reader.hostFile("a/source")
    let v = reader.volume()
    let clock = ChangesClock(v)
    let purges = purgeProbe(v)
    let a = lookup(v, root(v), "a")!
    let sub = lookup(v, a, "sub")!
    let taken = lookup(v, a, "taken")!
    let source = lookup(v, a, "source")!
    // A tick's purges run by item identifier: a sub still armed would come
    // first.
    check(sub.file.identifier < taken.file.identifier, "sub's purge would come first")
    lookup(v, taken, "claimed", ENOENT)
    clock.tick("the first poll's reset purges taken")
    check(purges.items.count == 1, "the first poll's reset purges taken: \(purges.items.count) purges")
    // taken misses again and stays armed, since the share gains the name
    // before the volume's create of it, which fails. sub misses two names,
    // and the volume makes both.
    lookup(v, taken, "claimed", ENOENT)
    lookup(v, sub, "made", ENOENT)
    lookup(v, sub, "moved", ENOENT)
    reader.hostFile("a/taken/claimed")
    let done = DispatchSemaphore(value: 0)
    for (directory, name, expected) in [(taken, "claimed", EEXIST), (sub, "made", 0)] {
        handler(v).createItem(
            named: fileName(name), type: .file, in: directory,
            attributes: FSItem.SetAttributesRequest(), context: testContext()
        ) { result, error in
            check(
                code(error) == Int(expected) && (result != nil) == (expected == 0),
                "the create of \(name) answers \(code(error))")
            done.signal()
        }
        awaitSignal(done)
    }
    handler(v).renameItem(
        source, inDirectory: a, named: fileName("source"), to: fileName("moved"), inDirectory: sub,
        overItem: nil, context: testContext()
    ) { result, error in
        check(result != nil && error == nil, "the rename onto a name that missed")
        done.signal()
    }
    awaitSignal(done)
    // The poll after the misses finds nothing, and the poll that names both
    // directories comes a tick after it, well after the misses, as in
    // folderChangeTests.
    clock.tick("the tick after the misses polls")
    reader.peer.noteChanges([
        ("a/sub/made", createdFile), ("a/sub/moved", renamedFile), ("a/taken/claimed", createdFile),
    ])
    clock.tick("the journal names taken and sub")
    check(
        purges.items.count == 2 && purges.items[1] === taken,
        "the journal purges taken and not sub, whose missed names the volume made: "
            + "\(purges.items.count) purges")
    check(
        lookup(v, sub, "made") != nil && lookup(v, sub, "moved") != nil,
        "the names the volume made resolve")
    stop(v)
    clock.end()
    check(purges.items.count == 2, "nothing else is purged: \(purges.items.count) purges")
}

/// A share whose stream failed to start answers the first poll with
/// ENOTSUP. The volume polls no more while anything stays armed, and purges
/// each armed directory ten seconds after its latest miss, a purge it logs
/// as due, not as a reset's.
private func folderChangeUnsupportedTests() {
    let log = CaseLog()
    let reader = LocalReader()
    reader.peer.noteStreamFailed()
    for directory in ["a", "a/sub"] {
        check(mkdirat(reader.rootFD, directory, 0o700) == 0, "host creates \(directory)")
    }
    let v = reader.volume()
    let clock = ChangesClock(v)
    let purges = purgeProbe(v)
    let a = lookup(v, root(v), "a")!
    let sub = lookup(v, a, "sub")!
    let missed = clock.now
    lookup(v, sub, "missing", ENOENT)
    clock.tick("the first tick polls")
    check(
        reader.changesPolls == 1 && purges.items.isEmpty,
        "the first tick polls once and purges nothing: \(purges.items.count) purges")
    while purges.items.isEmpty {
        check(clock.now - missed < changesQuiet, "the purge comes by ten seconds after the miss")
        clock.tick("a tick before the purge by time")
    }
    check(
        clock.now - missed == changesQuiet && reader.changesPolls == 1 && purges.items.count == 1
            && purges.items[0] === sub,
        "one poll, then the armed directory's purge ten seconds after the miss: "
            + "\(reader.changesPolls) polls, \(purges.items.count) purges")
    stop(v)
    clock.end()
    check(
        log.details("directory_invalidate") == ["cause=due code=0"],
        "the purge is due after the refusal, not a reset's")
}

/// A directory directly under the root is purged only while its name
/// resolves on the share: a purge drops that name, which the kernel then
/// looks up at the root, and a miss there would stay (FB25077250). While the
/// name is gone the purge waits, and each tick looks the name up again.
private func folderChangeTopLevelTests() {
    let reader = LocalReader()
    reader.peer.noteChanges()
    check(mkdirat(reader.rootFD, "top", 0o700) == 0, "host creates top")
    let v = reader.volume()
    let clock = ChangesClock(v)
    let purges = purgeProbe(v)
    let descriptor = reader.rootFD
    purges.observer = { _ in
        check(
            faccessat(descriptor, "top", F_OK, 0) == 0,
            "a top-level directory is purged only while its name resolves")
    }
    let top = lookup(v, root(v), "top")!
    lookup(v, top, "missing", ENOENT)
    check(renameat(descriptor, "top", descriptor, "moved") == 0, "host moves top away")
    // The first poll's reset, then two more ticks that find the name gone.
    for _ in 0..<3 { clock.tick("a tick while the name is gone") }
    check(
        reader.changesPolls == 3 && purges.items.isEmpty,
        "no purge while the name is gone: \(reader.changesPolls) polls, \(purges.items.count) purges")
    check(renameat(descriptor, "moved", descriptor, "top") == 0, "host moves top back")
    clock.tick("the tick once the name resolves")
    check(purges.items.count == 1 && purges.items[0] === top, "the top-level directory is purged")
    stop(v)
    clock.end()
}

/// kIOReturnBadArgument, with which FSKit refuses an item it never
/// invalidates, as it refuses the root (FB25077250).
private let badArgument = Int(Int32(bitPattern: 0xe000_02c2))

/// A purge FSKit refuses is made again at the next tick, a refusal whose
/// error carries no code included, and a refusal with kIOReturnBadArgument
/// disarms its directory at once: the journal's next reset purges only the
/// directory still armed.
private func folderChangeFailureTests() {
    let reader = LocalReader()
    reader.peer.noteChanges()
    for directory in ["a", "a/sub", "a/other"] {
        check(mkdirat(reader.rootFD, directory, 0o700) == 0, "host creates \(directory)")
    }
    let v = reader.volume()
    let clock = ChangesClock(v)
    let purges = purgeProbe(v)
    purges.holding = true
    let a = lookup(v, root(v), "a")!
    let sub = lookup(v, a, "sub")!
    let other = lookup(v, a, "other")!
    lookup(v, sub, "missing", ENOENT)
    // Each refusal is set while the kernel holds its purge, and the next
    // tick runs once the refused purge's completion did.
    for failure in [
        NSError(domain: NSCocoaErrorDomain, code: 0), NSError(domain: NSMachErrorDomain, code: badArgument),
    ] {
        clock.fire("the tick that purges sub")
        awaitSignal(purges.entered, "the kernel holds sub's purge")
        purges.failure = failure
        purges.releaseGate.signal()
        awaitSignal(purges.purged)
        clock.settle("the refused purge completes")
    }
    purges.holding = false
    purges.failure = nil
    // The reset purges by item identifier: a sub still armed would come first.
    check(sub.file.identifier < other.file.identifier, "sub's purge would come first")
    lookup(v, other, "missing", ENOENT)
    reader.peer.noteChanges()
    clock.tick("the journal's reset purges the other directory")
    check(
        purges.items.count == 3 && purges.items[0] === sub && purges.items[1] === sub
            && purges.items[2] === other,
        "a refused purge is made again, and one refused outright disarms: \(purges.items.count) purges")
    stop(v)
    clock.end()
}

/// A resume ends an episode in which the share kept no journal. The share,
/// whose stream failed to start, answered the first poll with ENOTSUP and
/// started its stream while the session was down, and the resumed volume
/// polls it at its next tick. That poll answers a reset, which purges the
/// armed directory before its purge by time, ten seconds after the miss,
/// would come.
private func folderChangeResumeTests() {
    let reader = LocalReader()
    reader.peer.noteStreamFailed()
    for directory in ["a", "a/sub"] {
        check(mkdirat(reader.rootFD, directory, 0o700) == 0, "host creates \(directory)")
    }
    let v = reader.volume()
    let clock = ChangesClock(v)
    let purges = purgeProbe(v)
    let peer = reader.peer
    let polls = Guarded(wrappedValue: [Int]())
    purges.observer = { _ in polls.wrappedValue.append(peer.changesPolls) }
    let a = lookup(v, root(v), "a")!
    let sub = lookup(v, a, "sub")!
    lookup(v, sub, "missing", ENOENT)
    clock.tick("the first tick polls")
    check(reader.changesPolls == 1 && purges.items.isEmpty, "the first poll purges nothing")
    reader.sessionFailed = true
    reader.peer.noteChanges()
    reader.sessionFailed = false
    clock.tick("the resumed volume's next tick polls")
    check(
        purges.items.count == 1 && purges.items[0] === sub && polls.wrappedValue == [2],
        "the purge follows the resumed volume's poll, not the miss: \(polls.wrappedValue) polls")
    stop(v)
    clock.end()
}

/// Sets the run's folder-updates switch as the App writes it.
private func setFolderUpdates(_ enabled: Bool) {
    UserDefaults(suiteName: folderUpdatesSuite)!.set(enabled, forKey: RotorFSVolumeFolderUpdatesKey)
}

/// Sets the run's removals switch as the App writes it.
private func setRemovals(_ enabled: Bool) {
    UserDefaults(suiteName: folderUpdatesSuite)!.set(enabled, forKey: RotorFSVolumeRemovalsKey)
}

/// The user's folder-updates switch, which the volume reads at most once a
/// second, at a miss and at each tick. Turned off while a directory is armed
/// and the volume polls, the first tick that reads it drops the directory
/// with no purge and schedules no other, so the volume polls no more; a miss
/// while it is off arms nothing and brings no tick.
/// Whether this Mac's directory invalidation drops a missed name, which is
/// when the volume follows the share's changes at all: macOS 27.2 or later.
/// Below it (macOS 27.0 or 27.1) the folder-change cases cannot run, and
/// the case below checks instead that the feature stays off.
private let hostFollowsFolderChanges = ProcessInfo.processInfo.isOperatingSystemAtLeast(
    OperatingSystemVersion(
        majorVersion: Int(RotorFSVolumeFolderUpdatesMinimumMajor),
        minorVersion: Int(RotorFSVolumeFolderUpdatesMinimumMinor), patchVersion: 0))

/// Below macOS 27.2 the volume follows no changes whatever the switch says:
/// a miss arms nothing, so it schedules no tick, sends no poll and purges
/// nothing.
private func folderChangesOffBeforeMacOS272Tests() {
    let reader = LocalReader()
    reader.peer.noteChanges()
    check(mkdirat(reader.rootFD, "a", 0o700) == 0, "host creates a")
    setFolderUpdates(true)
    let v = reader.volume()
    let purges = purgeProbe(v)
    let a = lookup(v, root(v), "a")!
    let ticks = watchDelayedWork(executor(v))
    lookup(v, a, "missing", ENOENT)
    lookup(v, a, "absent", ENOENT)
    check(
        ticks.count == 0 && ticks.pending == 0 && reader.changesPolls == 0,
        "below macOS 27.2 a miss arms nothing and brings no tick or poll")
    unwatchDelayedWork()
    stop(v)
    check(purges.items.isEmpty, "below macOS 27.2 nothing is purged")
}

private func folderUpdatesSwitchTests() {
    let reader = LocalReader()
    reader.peer.noteChanges()
    for directory in ["a", "a/sub"] {
        check(mkdirat(reader.rootFD, directory, 0o700) == 0, "host creates \(directory)")
    }
    let v = reader.volume()
    let clock = ChangesClock(v)
    let purges = purgeProbe(v)
    let a = lookup(v, root(v), "a")!
    let sub = lookup(v, a, "sub")!
    lookup(v, sub, "missing", ENOENT)
    clock.tick("the first poll's reset purges sub")
    check(purges.items.count == 1, "the first poll's reset purges sub: \(purges.items.count) purges")
    // sub misses again, and the poll after that finds nothing, so it stays
    // armed and the volume keeps polling.
    lookup(v, sub, "missing", ENOENT)
    clock.tick("the tick after the miss polls")
    check(clock.due != nil, "sub stays armed, and the next tick is scheduled")
    // The next tick comes a second after this one's read of the switch, so
    // it reads the switch again, and finds it off.
    setFolderUpdates(false)
    clock.tick("the tick that reads the switch off")
    check(
        clock.due == nil && clock.kept == 0,
        "the first tick that reads the switch off schedules no other")
    let polls = reader.changesPolls
    lookup(v, sub, "missing", ENOENT)
    check(
        clock.due == nil && clock.kept == 0 && reader.changesPolls == polls,
        "a miss with the switch off arms nothing and brings no tick")
    setFolderUpdates(true)
    // The stop answers once no purge is being made.
    stop(v)
    clock.end()
    check(purges.items.count == 1, "the switch drops sub with no purge: \(purges.items.count) purges")
}

/// With the removals switch on, the volume polls the share's change journal
/// for as long as it runs, from its first operation, and each item it holds
/// at a name where the journal says something went away is looked up on the
/// share again; once the share lost it, the volume revokes it with no reply
/// waiting: a file the host removed, one it replaced by a rename onto the
/// name, and a folder it removed, a subtree's. The names then find what the
/// share holds there. A name the journal reports that still holds its item
/// keeps it, and so does a file open on this Mac, whose handle still reaches
/// it. Off, the first tick that reads it schedules no other, so the volume
/// polls no more; on again, the volume's next operation starts the ticks.
private func removalsTests() {
    setRemovals(true)
    let reader = LocalReader()
    reader.peer.noteChanges()
    for name in ["gone", "replaced", "source", "kept", "open"] { reader.hostFile(name, name) }
    check(mkdirat(reader.rootFD, "folder", 0o700) == 0, "host creates folder")
    let v = reader.volume()
    let clock = ChangesClock(v)
    check(clock.due == nil, "no tick before the volume's first operation")
    let cache = probe(v)
    let top = root(v)
    let gone = lookup(v, top, "gone")!
    let replaced = lookup(v, top, "replaced")!
    let kept = lookup(v, top, "kept")!
    let held = lookup(v, top, "open")!
    let folder = lookup(v, top, "folder")!
    check(open(v, held) == nil, "this Mac opens a file")
    // The first poll, a second after the first operation, finds the journal
    // reset; the host's changes come after it.
    clock.tick("the first operation starts the ticks")
    check(reader.changesPolls == 1, "the first tick polls: \(reader.changesPolls) polls")
    check(
        unlinkat(reader.rootFD, "gone", 0) == 0
            && renameat(reader.rootFD, "source", reader.rootFD, "replaced") == 0
            && unlinkat(reader.rootFD, "open", 0) == 0
            && unlinkat(reader.rootFD, "folder", AT_REMOVEDIR) == 0,
        "the host takes the items away")
    reader.peer.noteChanges([
        ("gone", removedFile), ("source", renamedFile), ("replaced", renamedFile),
        ("kept", removedFile), ("open", removedFile), ("folder", removedDirectory),
    ])
    for _ in 0..<3 { cache.releaseGate.signal() }
    clock.tick("the next poll checks the names the host changed")
    for _ in 0..<3 { awaitSignal(cache.entered, "the poll revokes an item the share lost") }
    // An attribute read of a revoked item, or one whose revocation is still
    // being made, answers ENOENT and revokes nothing more.
    for item in [gone, replaced, folder] {
        check(attributes(v, item)?.code == Int(ENOENT), "an item the poll revoked answers ENOENT")
    }
    check(
        cache.calls == 3 && [gone, replaced, folder].allSatisfy { $0.file.revocation == .complete },
        "the items the share lost are revoked, each once: \(cache.calls) revocations")
    check(
        attributes(v, kept) == nil && kept.file.revocation == .none
            && attributes(v, held) == nil && held.file.revocation == .none,
        "an item still at its name, and one open on this Mac, stay")
    lookup(v, top, "gone", ENOENT)
    lookup(v, top, "folder", ENOENT)
    check(lookup(v, top, "replaced") !== replaced, "the replaced name finds the item renamed onto it")
    close(v, held)
    // Off, the volume polls no more: the next tick comes seconds after the
    // last read of the switch, reads it again, and schedules no other.
    setRemovals(false)
    clock.tick("the tick that reads the switch off")
    check(
        clock.due == nil && clock.kept == 0,
        "the first tick that reads the switch off schedules no other")
    // On again, the next operation once the volume's read of the switch is
    // a second old starts the ticks.
    setRemovals(true)
    clock.advance(by: changesSecond)
    let polls = reader.changesPolls
    check(lookup(v, top, "kept") === kept, "an operation")
    clock.tick("the operation starts the ticks again")
    check(reader.changesPolls == polls + 1, "the ticks poll again: \(reader.changesPolls) polls")
    stop(v)
    clock.end()
    setRemovals(false)
}

/// A revocation's completion counts itself as it is queued, as every
/// immediate volume job does (CoreRust's every_immediate_executor_job test
/// holds the purge and pump paths to the same rule): a read that arrives
/// after it begins a batch of its own, whose drain queues behind it, even
/// while an earlier batch's drain still waits on the executor.
private func readsBehindRevocationTests() {
    let reader = LocalReader()
    reader.hostFile("a")
    reader.hostFile("b", "abcdefgh")
    let v = reader.volume()
    let top = root(v)
    let a = lookup(v, top, "a")!
    let b = lookup(v, top, "b")!
    check(unlinkat(reader.rootFD, "a", 0) == 0, "host deletes closed file")
    let cache = probe(v)
    let opened = openAsync(v, a, ENOENT)
    awaitSignal(cache.entered, "the kernel's revoke holds the revocation")
    let queued = watchQueuedWork(executor(v))
    let holding = DispatchSemaphore(value: 0), held = DispatchSemaphore(value: 0)
    v.submit(
        {
            holding.signal()
            awaitSignal(held, "the test releases the executor")
            return nil
        }, items: [], global: false, rejected: { _ in fail("held job accepted") })
    awaitQueued(queued, "the held job is queued") { $0.count == 1 }
    awaitSignal(holding, "the executor runs the held job")
    let job = queued.functions[0]
    let bytes = Array("abcdefgh".utf8)
    let answered = DispatchSemaphore(value: 0)
    func read(_ index: Int) {
        let buffer = readBuffer(1)
        startRead(v, b, Int64(index), 1, into: buffer) { result, error in
            check(
                error == nil && result?.actuallyRead == 1 && contents(buffer) == [bytes[index]],
                "read \(index) answers with its byte")
            answered.signal()
        }
    }
    read(0)
    awaitQueued(queued, "the first read queues a drain") { $0.count == 2 }
    cache.releaseGate.signal()
    awaitQueued(queued, "the revocation's completion is queued") { $0.count == 3 }
    read(1)
    awaitQueued(queued, "the read after the completion queues a drain behind it") { $0.count == 4 }
    let functions = queued.functions
    check(
        functions[1] != job && functions[2] != job && functions[2] != functions[1]
            && functions[3] == functions[1],
        "the held job, a drain, the revocation's completion, then a drain behind it")
    unwatchQueuedWork()
    held.signal()
    awaitSignal(opened, "the open answers once the revocation completes")
    for _ in 0..<2 { awaitSignal(answered, "both reads answer") }
    check(a.file.revocation == .complete, "the revocation completes")
}

/// A purge the kernel holds keeps a stop from answering, and its directory
/// may be reclaimed meanwhile. A purge's completion queued on the executor
/// ahead of an operation and a stop, both admitted after it, leaves the
/// session live for the operation, and the stop answers after it.
private func purgeAheadOfStopTests() {
    for holdsTheExecutor in [false, true] {
        let reader = LocalReader()
        reader.peer.noteChanges()
        for directory in ["a", "a/sub"] {
            check(mkdirat(reader.rootFD, directory, 0o700) == 0, "host creates \(directory)")
        }
        let v = reader.volume()
        let clock = ChangesClock(v)
        let top = root(v)
        let purges = purgeProbe(v)
        purges.holding = true
        let a = lookup(v, top, "a")!
        let sub = lookup(v, a, "sub")!
        lookup(v, sub, "missing", ENOENT)
        clock.fire("the tick that polls and purges")
        awaitSignal(purges.entered, "the kernel holds the reset's purge")
        let stopped = DispatchSemaphore(value: 0)
        guard holdsTheExecutor else {
            let reclaimed = DispatchSemaphore(value: 0)
            handler(v).reclaimItem(sub) { error in
                check(error == nil, "a reclaim while the purge is held")
                reclaimed.signal()
            }
            awaitSignal(reclaimed)
            handler(v).deactivateVolume(options: []) { error in
                check(error == nil, "stop status")
                stopped.signal()
            }
            // Once the executor ran the Stop job, only the purge holds the
            // reply back.
            executor(v).sync {}
            check(!signalled(stopped, within: 0), "the stop waits for the purge the kernel holds")
            purges.releaseGate.signal()
            awaitSignal(stopped, "the stop answers once the purge returned")
            clock.end()
            continue
        }
        // A job of the test's own holds the executor, so each job queued from
        // here waits behind it in the order it was queued.
        let queued = watchQueuedWork(executor(v))
        let holding = DispatchSemaphore(value: 0), held = DispatchSemaphore(value: 0)
        v.submit(
            {
                holding.signal()
                awaitSignal(held, "the test releases the executor")
                return nil
            }, items: [], global: false, rejected: { _ in fail("held job accepted") })
        awaitSignal(queued.queued, "the held job is queued")
        awaitSignal(holding, "the executor runs the held job")
        let job = queued.functions[0]
        purges.releaseGate.signal()
        awaitSignal(queued.queued, "the purge's completion is queued")
        check(queued.functions.count == 2 && queued.functions[1] != job, "the completion is not a scheduled job")
        let order = Guarded(wrappedValue: [String]())
        let created = DispatchSemaphore(value: 0)
        let createFailure = Box<NSError?>(nil), stopFailure = Box<NSError?>(nil)
        handler(v).createItem(
            named: fileName("created"), type: .file, in: top,
            attributes: FSItem.SetAttributesRequest(), context: testContext()
        ) { result, error in
            createFailure.value = error as NSError?
            check(result != nil || error != nil, "create result")
            order.wrappedValue.append("create")
            created.signal()
        }
        handler(v).deactivateVolume(options: []) { error in
            stopFailure.value = error as NSError?
            order.wrappedValue.append("stop")
            stopped.signal()
        }
        check(
            queued.functions == [job, queued.functions[1], job, job],
            "the create and the stop queue behind the purge's completion")
        unwatchQueuedWork()
        held.signal()
        awaitSignal(created, "the create answers")
        awaitSignal(stopped, "the stop answers")
        check(
            createFailure.value == nil,
            "a create admitted before the stop runs on the live session, not \(code(createFailure.value))")
        check(faccessat(reader.rootFD, "created", F_OK, 0) == 0, "the admitted create reaches the share")
        check(stopFailure.value == nil, "stop status")
        check(order.wrappedValue == ["create", "stop"], "the stop answers after the create")
        check(purges.items.count == 1 && purges.items[0] === sub, "the held purge completed")
        clock.end()
    }
}

private func failureAndReclaimTests() {
    var reader = LocalReader()
    reader.hostFile("a", "original")
    var v = reader.volume()
    var a = lookup(v, root(v), "a")!
    for error in [EACCES, EIO, EAGAIN] {
        reader.openError = error
        let failure = open(v, a)
        check(failure?.code == Int(error), "non-deletion open failure")
        // The server's own errno reaches FSKit worded as the reader words it.
        check(
            failure?.localizedDescription == "share operation failed: \(String(cString: strerror(error)))",
            "a refused open keeps the reader's words")
        check(a.file.revocation == .none, "non-deletion never revokes")
    }
    reader.openError = 0
    check(open(v, a, write: true) == nil, "writable open")
    let handle = a.file.handle
    refuseReclaim(a, true)
    let done = DispatchSemaphore(value: 0)
    handler(v).reclaimItem(a) { error in
        check(error == nil, "refused reclaim succeeds without cleanup")
        done.signal()
    }
    awaitSignal(done)
    check(a.file.handle == handle && reader.closes == 0, "refused reclaim preserves handle")
    check(unlinkat(reader.rootFD, "a", 0) == 0, "host unlinks open object")
    check(
        write(v, a, 0, "edited") == nil && synchronize(v) == nil,
        "open-unlinked write remains on original handle")
    refuseReclaim(a, false)
    handler(v).reclaimItem(a) { error in
        check(error == nil, "reclaim")
        done.signal()
    }
    awaitSignal(done)
    check(reader.closes == 1 && a.file.handle == 0, "accepted reclaim closes once")
    stop(v)

    reader = LocalReader()
    reader.hostFile("a")
    v = reader.volume()
    a = lookup(v, root(v), "a")!
    reader.writeError = ENOSPC
    check(write(v, a, 0, "x") == nil, "admitted write")
    close(v, a)
    check(a.file.failureCode == Int(ENOSPC), "failure survives close")
    check(unlinkat(reader.rootFD, "a", 0) == 0, "delete after close failure")
    check(
        open(v, a)?.code == Int(ENOENT) && a.file.revocation == .none,
        "unreported failure prevents revoke")
    check(write(v, a, 0, "x")?.code == Int(ENOSPC), "writer receives original failure")
    let cache = probe(v)
    let opened = openAsync(v, a, ENOENT)
    awaitSignal(cache.entered)
    cache.releaseGate.signal()
    awaitSignal(opened)
    stop(v)
}

/// An item this volume looked up and the serving Mac then moved out of the
/// folder, as `mv` to the Trash does, or replaced: the kernel keeps its
/// name for the old item, so a create there would open the old item
/// instead of making a new one. An attribute lookup that finds the item
/// lost, whether its name fails to resolve or a listing already dropped
/// it, revokes it from the kernel's cache before it answers ENOENT, and the
/// namespace stops naming it, so the kernel looks the name up again and
/// a create, a new folder or a symbolic link makes the name anew. A rename
/// over the lost item, which the kernel hands the volume while it still
/// holds the name, replaces nothing on the share and hands the item back
/// with its link gone. A lost folder goes with the item below it, an
/// attribute lookup joins the revocation an open started, and nothing is
/// revoked for an item open on this Mac or for the share's own ESTALE.
private func lostItemTests() {
    let outside = makeTemporaryDirectory("rotorfs-volume-trash")
    let trash = Darwin.open(outside, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    check(trash >= 0, "the folder outside the share")
    for scenario in ["file", "directory", "symlink", "listed", "replaced", "rename"] {
        let reader = LocalReader()
        reader.hostFile("gone", "old")
        reader.hostFile("source", "renamed")
        let v = reader.volume()
        let top = root(v)
        let stale = lookup(v, top, "gone")!
        check(renameat(reader.rootFD, "gone", trash, scenario) == 0, "the host moves the item away")
        if scenario == "replaced" { reader.hostFile("gone", "new") }
        expireObservations(v, stale)
        let done = DispatchSemaphore(value: 0)
        if scenario == "rename" {
            let source = lookup(v, top, "source")!
            handler(v).renameItem(
                source, inDirectory: top, named: fileName("source"), to: fileName("gone"),
                inDirectory: top, overItem: stale, context: testContext()
            ) { result, error in
                check(error == nil, "a rename over the item the share lost succeeds, not \(code(error))")
                check(
                    result?.overItemAttributes?.fileID.rawValue == stale.file.identifier
                        && result?.overItemAttributes?.linkCount == 0,
                    "the rename hands back the lost item with its link gone")
                done.signal()
            }
            awaitSignal(done)
            check(
                fileBytes(reader, "gone", count: 7) == Array("renamed".utf8)
                    && faccessat(reader.rootFD, "source", F_OK, AT_SYMLINK_NOFOLLOW) != 0,
                "the rename puts the source at the name")
            check(lookup(v, top, "gone") === source, "the name holds the renamed item")
            stop(v)
            continue
        }
        if scenario == "listed" {
            check(list(v, top) == nil, "a listing without the name")
        }
        let cache = probe(v)
        cache.releaseGate.signal()
        check(
            attributes(v, stale)?.code == Int(ENOENT),
            "an attribute lookup of the item the share lost answers ENOENT")
        check(
            cache.calls == 1 && stale.file.revocation == .complete,
            "it revokes the item from the kernel's cache before it answers")
        check(
            attributes(v, stale)?.code == Int(ENOENT) && open(v, stale)?.code == Int(ENOENT)
                && cache.calls == 1,
            "a revoked item stays gone")
        if scenario == "replaced" {
            check(lookup(v, top, "gone") !== stale, "the name finds the replacement")
            check(open(v, lookup(v, top, "gone")) == nil, "the replacement opens")
            stop(v)
            continue
        }
        let made = Box<FSItem?>(nil)
        let created: @Sendable (FSItem?, (any Error)?) -> Void = { item, error in
            check(error == nil, "a \(scenario) at the name the share lost is made, not \(code(error))")
            made.value = item
            done.signal()
        }
        if scenario == "symlink" {
            handler(v).createSymbolicLink(
                named: fileName("gone"), in: top, attributes: FSItem.SetAttributesRequest(),
                linkContents: fileName("target"), context: testContext()
            ) { created($0?.createdItem, $1) }
        } else {
            handler(v).createItem(
                named: fileName("gone"), type: scenario == "directory" ? .directory : .file, in: top,
                attributes: FSItem.SetAttributesRequest(), context: testContext()
            ) { created($0?.createdItem, $1) }
        }
        awaitSignal(done)
        check(made.value != nil && made.value !== stale, "the name holds a new item")
        check(lookup(v, top, "gone") === made.value, "a lookup finds the new item")
        var status = stat()
        check(fstatat(reader.rootFD, "gone", &status, AT_SYMLINK_NOFOLLOW) == 0, "the share holds the name")
        let format =
            switch scenario {
            case "directory": S_IFDIR
            case "symlink": S_IFLNK
            default: S_IFREG
            }
        check(
            status.st_mode & S_IFMT == format && (format != S_IFREG || status.st_size == 0),
            "the share holds the new item")
        stop(v)
    }

    // A folder the host moved away goes with the item below it that this
    // volume looked up, each revoked by its own attribute lookup.
    var reader = LocalReader()
    check(mkdirat(reader.rootFD, "folder", 0o700) == 0, "the host's folder")
    reader.hostFile("folder/child", "old")
    var v = reader.volume()
    let folder = lookup(v, root(v), "folder")!
    let child = lookup(v, folder, "child")!
    check(renameat(reader.rootFD, "folder", trash, "folder") == 0, "the host moves the folder away")
    expireObservations(v, folder, child)
    var cache = probe(v)
    cache.releaseGate.signal()
    cache.releaseGate.signal()
    check(
        attributes(v, folder)?.code == Int(ENOENT) && attributes(v, child)?.code == Int(ENOENT)
            && cache.calls == 2 && folder.file.revocation == .complete
            && child.file.revocation == .complete,
        "a lost folder and the item below it are each revoked")
    stop(v)

    // A folder at the top level that the host moved away, or replaced, and
    // that the kernel lists through the item it still holds (FB25243414):
    // the listing revokes it before it answers ENOENT, a revoked folder
    // stays gone, and its name then leads to the replacement, which lists.
    for replaced in [false, true] {
        let reader = LocalReader()
        check(mkdirat(reader.rootFD, "folder", 0o700) == 0, "the host's folder")
        reader.hostFile("folder/old", "old")
        let v = reader.volume()
        let folder = lookup(v, root(v), "folder")!
        check(
            renameat(reader.rootFD, "folder", trash, replaced ? "replaced-folder" : "moved-folder") == 0,
            "the host moves the folder away")
        if replaced {
            check(mkdirat(reader.rootFD, "folder", 0o700) == 0, "the host's new folder")
            reader.hostFile("folder/new", "new")
        }
        let cache = probe(v)
        cache.releaseGate.signal()
        check(
            list(v, folder)?.code == Int(ENOENT),
            "a listing of the folder the share lost answers ENOENT")
        check(
            cache.calls == 1 && folder.file.revocation == .complete,
            "it revokes the folder from the kernel's cache before it answers")
        check(
            list(v, folder)?.code == Int(ENOENT) && attributes(v, folder)?.code == Int(ENOENT)
                && cache.calls == 1,
            "a revoked folder stays gone")
        if replaced {
            let fresh = lookup(v, root(v), "folder")!
            let listed = Packer()
            check(
                fresh !== folder && list(v, fresh, into: listed) == nil && listed.names.contains("new")
                    && !listed.names.contains("old"),
                "the name leads to the new folder, which lists")
        } else {
            _ = lookup(v, root(v), "folder", ENOENT)
        }
        stop(v)
    }

    // A lookup in a folder the host replaced finds the name in another
    // folder: it revokes the folder it was asked about before it answers
    // ENOENT, so the kernel looks the folder's own name up again. A name
    // that only misses on the share, as in a folder the host moved away,
    // says nothing about the folder, which is not revoked.
    for replaced in [false, true] {
        let reader = LocalReader()
        check(mkdirat(reader.rootFD, "folder", 0o700) == 0, "the host's folder")
        reader.hostFile("folder/child", "old")
        let v = reader.volume()
        let folder = lookup(v, root(v), "folder")!
        check(
            renameat(reader.rootFD, "folder", trash, replaced ? "replaced-parent" : "moved-parent") == 0,
            "the host moves the folder away")
        guard replaced else {
            _ = lookup(v, folder, "child", ENOENT)
            check(folder.file.revocation == .none, "a name that misses on the share revokes nothing")
            stop(v)
            continue
        }
        check(mkdirat(reader.rootFD, "folder", 0o700) == 0, "the host's new folder")
        reader.hostFile("folder/child", "new")
        let cache = probe(v)
        cache.releaseGate.signal()
        _ = lookup(v, folder, "child", ENOENT)
        check(
            cache.calls == 1 && folder.file.revocation == .complete,
            "a lookup in the folder the share replaced revokes the folder before it answers")
        _ = lookup(v, folder, "child", ENOENT)
        check(cache.calls == 1, "a lookup in a revoked folder answers ENOENT")
        let fresh = lookup(v, root(v), "folder")!
        check(
            fresh !== folder && lookup(v, fresh, "child") != nil,
            "the name leads to the new folder and its child")
        stop(v)
    }

    // A listing joins the revocation an attribute lookup started.
    reader = LocalReader()
    check(mkdirat(reader.rootFD, "away", 0o700) == 0, "the host's folder")
    v = reader.volume()
    let away = lookup(v, root(v), "away")!
    check(unlinkat(reader.rootFD, "away", AT_REMOVEDIR) == 0, "the host deletes the folder")
    expireObservations(v, away)
    cache = probe(v)
    let read = DispatchSemaphore(value: 0)
    handler(v).getAttributes(FSItem.GetAttributesRequest(), of: away, context: testContext()) {
        result, error in
        check(result == nil && code(error) == Int(ENOENT), "the attribute lookup answers ENOENT")
        read.signal()
    }
    awaitSignal(cache.entered, "the kernel's revoke holds the revocation")
    let listing = DispatchSemaphore(value: 0)
    handler(v).enumerateDirectory(
        away, startingAt: FSDirectoryCookie(rawValue: 0), verifier: FSDirectoryVerifier(rawValue: 0),
        attributes: nil, packer: Packer().packer, context: testContext()
    ) { result, error in
        check(result == nil && code(error) == Int(ENOENT), "the joined listing answers ENOENT")
        listing.signal()
    }
    execute(v) {}
    check(!signalled(listing, within: 0), "the listing waits for the attribute lookup's revocation")
    cache.releaseGate.signal()
    awaitSignal(read)
    awaitSignal(listing)
    check(cache.calls == 1, "the listing joins the attribute lookup's revocation")
    stop(v)

    // An attribute lookup joins the revocation an open started.
    reader = LocalReader()
    reader.hostFile("joined")
    v = reader.volume()
    let joined = lookup(v, root(v), "joined")!
    check(unlinkat(reader.rootFD, "joined", 0) == 0, "the host deletes the file")
    expireObservations(v, joined)
    cache = probe(v)
    let opened = openAsync(v, joined, ENOENT)
    awaitSignal(cache.entered, "the kernel's revoke holds the revocation")
    let looked = DispatchSemaphore(value: 0)
    handler(v).getAttributes(FSItem.GetAttributesRequest(), of: joined, context: testContext()) {
        result, error in
        check(result == nil && code(error) == Int(ENOENT), "the joined lookup answers ENOENT")
        looked.signal()
    }
    execute(v) {}
    check(!signalled(looked, within: 0), "the attribute lookup waits for the open's revocation")
    cache.releaseGate.signal()
    awaitSignal(opened)
    awaitSignal(looked)
    check(cache.calls == 1, "the lookup joins the open's revocation")
    stop(v)

    // Nothing is revoked while the item is open on this Mac, whose handle
    // still reaches it, or when the share's ESTALE leaves its names: here
    // the host's open of a name that is still the file's fails.
    reader = LocalReader()
    reader.hostFile("kept", "kept")
    check(linkat(reader.rootFD, "kept", reader.rootFD, "alias", 0) == 0, "the host's second name")
    v = reader.volume()
    let kept = lookup(v, root(v), "kept")!
    check(lookup(v, root(v), "alias") === kept, "both names lead to one item")
    reader.openError = ESTALE
    check(
        open(v, kept)?.code == Int(ESTALE) && kept.file.revocation == .none,
        "the share's own ESTALE revokes nothing")
    reader.openError = 0
    check(open(v, kept) == nil, "the open")
    check(
        unlinkat(reader.rootFD, "kept", 0) == 0 && unlinkat(reader.rootFD, "alias", 0) == 0,
        "the host deletes both names")
    expireObservations(v, kept)
    check(
        attributes(v, kept) == nil && kept.file.revocation == .none,
        "an item open on this Mac answers through its handle")
    stop(v)
    Darwin.close(trash)
}

private func resumeTests() {
    var reader = LocalReader()
    reader.hostFile("a")
    var v = reader.volume()
    let top = root(v)
    var a = lookup(v, top, "a")!
    check(open(v, a, write: true) == nil, "old session handle")
    let initial = Packer()
    check(list(v, top, into: initial) == nil, "old snapshot")
    let token = initial.verifier
    check(token != 0, "FSKit receives the old session verifier")
    let closes = reader.closes
    execute(v) {
        check(write(v, a, 0, "pending") == nil, "old admitted write")
        reader.sessionFailed = true
    }
    // The server restarts while the session is down; the failed session's
    // poll then takes a credential, and the volume runs the resume. By the
    // time the new session's hello reaches its server, the volume has
    // dropped the old session's handles and its pending bytes.
    reader.peer.resetBackend()
    let greeted = Box(false), retired = Box(false)
    let observed = (volume: v, item: a, reader: reader)
    let condition = VolumeCondition.of(v)
    reader.helloObserver = {
        condition.withLock {
            retired.value = observed.item.file.handle == 0 && observed.reader.writes == 0
                && observed.reader.closes == closes
            greeted.value = true
        }
    }
    reader.resumeThroughBroker()
    reader.helloObserver = nil
    check(greeted.value && retired.value, "old handles and pending bytes retire before the new session's hello")
    check(a.file.handle == 0, "old handles retired by the resume")
    check(
        v.attributes(forFile: a.file, parent: nil).size == 0 && reader.writes == 0,
        "pending bytes retire without replay to the old session")
    check(reader.closes == closes, "never send close for dead session handle")
    check(synchronize(v)?.code == Int(EIO), "resume preserves pending-write error")
    check(
        list(v, top, verifier: token)?.code == invalidDirectoryCookie,
        "resume invalidates snapshot token")
    check(open(v, a, write: true) == nil, "retained object reopens after identity check")
    stop(v)

    reader = LocalReader()
    reader.hostFile("a")
    v = reader.volume()
    a = lookup(v, root(v), "a")!
    reader.uncertain = true
    check(write(v, a, 0, Data(count: 2 * 1024 * 1024)) == nil, "ambiguous batch initially admitted")
    check(synchronize(v)?.code == Int(EPROTO) && reader.sessionFailed, "missing final commit reply ends session")
    check(
        a.file.facts.size == 0 && v.attributes(forFile: a.file, parent: nil).size == 0,
        "uncertain disjoint write is not a confirmed prefix")
    check(write(v, a, 0, "x")?.code == Int(EIO), "failed group rejects further writes")
    check(reader.writes == 1, "uncertain transfer is never replayed")
    stop(v)
}

// A credential the resume poll is granted is the volume's to run or to drop.
// A volume that stops drops it unanswered, whether it was already stopping
// when the credential arrived or stopped while the attempt waited on its
// queue, and an attempt on a reader invalidated meanwhile answers one
// transport failure. Either way the reader lets the credential's channel go.
private func resumeCredentialCustodyTests() {
    for scenario in 0..<3 {
        let reader = LocalReader()
        let v = reader.volume()
        reader.sessionFailed = true
        let held = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0), stopped = DispatchSemaphore(value: 0)
        // An operation holds the volume's queue, so the attempt waits behind it.
        v.submit(
            {
                held.signal()
                awaitSignal(release, "the test releases the queue")
                return { finished.signal() }
            }, items: [], global: false, rejected: { _ in fail("the holding operation is admitted") })
        awaitSignal(held)
        let stopVolume = {
            handler(v).deactivateVolume(options: []) { _ in stopped.signal() }
        }
        if scenario == 0 { stopVolume() }
        reader.grantResume()
        if scenario == 1 { stopVolume() }
        if scenario == 2 { reader.client.invalidate() }
        release.signal()
        awaitSignal(finished)
        if scenario == 2 {
            // The attempt runs before an operation queued after it.
            execute(v) {}
            stopVolume()
        }
        awaitSignal(stopped)
        // The stop ended the session, so a poll that starts from here asks
        // the broker nothing; one already asking finishes before the next
        // scenario's spy is installed.
        awaitStartedResumePolls("the polls in flight at the stop finish")
        check(reader.peerStops(), "the reader lets the granted credential's channel go")
        let failures = scenario == 2 ? 1 : 0
        check(
            totalResumeReports() == failures
                && resumeReports(Int(TLConnectionBrokerResumeOutcomeTransportFailure)) == failures,
            "a dropped credential is unanswered, and an invalidated attempt answers one failure")
        check(reader.sessionFailed, "nothing resumed the session")
        installBrokerSpy(nil)
    }
}

private func nameBoundaryTests() {
    let reader = LocalReader()
    let volume = reader.volume()
    let top = root(volume)
    check(mkdirat(reader.rootFD, "before", 0o700) == 0, "create parent")
    let parent = lookup(volume, top, "before")!
    lookup(volume, parent, "dynamic", ENOENT)
    let done = DispatchSemaphore(value: 0)
    handler(volume).renameItem(
        parent, inDirectory: top, named: fileName("before"), to: fileName("after"),
        inDirectory: top, overItem: nil, context: testContext()
    ) { result, error in
        check(result != nil && error == nil, "rename retained parent")
        done.signal()
    }
    awaitSignal(done)
    check(mkdirat(reader.rootFD, "before", 0o700) == 0, "recreate old parent name")
    lookup(volume, top, "before")
    check(
        unlinkat(reader.rootFD, "after", AT_REMOVEDIR) == 0 && mkdirat(reader.rootFD, "after", 0o700) == 0,
        "replace parent directory on the server")
    check(list(volume, top) == nil, "enumeration observes parent replacement")
    let replacement = lookup(volume, top, "after")!
    check(
        replacement !== parent && replacement.file.identifier != parent.file.identifier,
        "replacement parent has an independent identity")
    handler(volume).reclaimItem(parent) { error in
        check(error == nil, "reclaim old parent")
        done.signal()
    }
    awaitSignal(done)
    for value in ["café", "cafe\u{301}", "\u{212B}", "Å", "A\u{30A}", "a", "A", "🦀"] {
        lookup(volume, top, value, ENOENT)
    }
    // The production operation takes the bytes FSKit hands over, including
    // an encoded surrogate, which is not UTF-8, and no text at all.
    let invalid: [[UInt8]?] = [
        Array("a/b".utf8), Array("/\u{301}".utf8), Array(repeating: UInt8(ascii: "a"), count: 256),
        Array("a\u{0}b".utf8), [0xed, 0xa0, 0x80], nil,
    ]
    execute(volume) {
        let core = volumeCore(volume)
        for value in invalid {
            var result = RotorFSVolumeNameResult()
            var lost: UnsafeMutableRawPointer?
            let error = withName(value) { name in
                RotorFSVolumeLookup(
                    core, Unmanaged.passUnretained(top).toOpaque(), name, &lost, &result
                ).error
            }
            check(
                error?.code == Int(EINVAL) && result.item == nil && result.name.bytes == nil
                    && result.file.identifier == 0 && lost == nil,
                "invalid native names are rejected without returning objects")
        }
    }
    stop(volume)
}

private func mountCallbackTests() {
    let volume = LocalReader().volume()
    let done = DispatchSemaphore(value: 0)
    handler(volume).mount(options: testTaskOptions()) { error in
        check(error == nil, "mount callback completes")
        done.signal()
    }
    awaitSignal(done)
    handler(volume).mount(options: testTaskOptions()) { error in
        check(error == nil, "repeated mount callback completes")
        done.signal()
    }
    awaitSignal(done)
    stop(volume)
    handler(volume).mount(options: testTaskOptions()) { error in
        check(error == nil, "late mount callback completes")
        done.signal()
    }
    awaitSignal(done)
}

private func interfaceContractTests() {
    var reader = LocalReader()
    reader.hostFile("growing")
    check(symlinkat("growing", reader.rootFD, "link") == 0, "contract symlink")
    var v = reader.volume()
    let top = root(v)
    var file = lookup(v, top, "growing")!
    let link = lookup(v, top, "link")!
    check(open(v, file) == nil, "open empty object without caching")
    let descriptor = openat(reader.rootFD, "growing", O_WRONLY)
    check(descriptor >= 0, "host writer")
    // A callback beyond the known EOF probes for growth. Ordinary reads do
    // not stat the handle or reset the reader's prefetched stream.
    check(pwrite(descriptor, "abc", 3, 0) == 3, "host grows open file")
    let before = reader.handleStats
    let buffer = readBuffer(3)
    for _ in 0..<1024 {
        read(v, file, 0, 3, into: buffer, reporting: 3) { result, error in
            check(
                result != nil && error == nil && contents(buffer) == Array("abc".utf8),
                "read observes growth and reuses known bounds")
        }
    }
    check(reader.handleStats == before + 1, "1024 reads require only the initial EOF metadata probe")
    print("FSKit read-path check: 1024 callbacks, \(reader.handleStats - before) handle stat (growth probe)")
    // Probe a request straddling the previous EOF, not only one starting at it.
    check(pwrite(descriptor, "def", 3, 3) == 3, "host appends beyond known size")
    read(v, file, 2, 3, into: buffer, reporting: 3) { result, error in
        check(
            result != nil && error == nil && contents(buffer) == Array("cde".utf8),
            "read across old EOF includes appended bytes")
    }
    check(reader.handleStats == before + 2, "crossing EOF probes once")
    // A fresh remote open samples current metadata. This direct callback test
    // does not establish that macOS invalidates previously cached file data.
    close(v, file)
    check(
        ftruncate(descriptor, 1) == 0 && pwrite(descriptor, "q", 1, 0) == 1, "host shrinks closed file")
    check(open(v, file) == nil && file.file.facts.size == 1, "reopen samples current size")
    _ = Darwin.close(descriptor)
    for nonFile in [top, link] {
        let request = Box(FSItem.SetAttributesRequest())
        request.value.size = UInt64.max
        let done = DispatchSemaphore(value: 0)
        handler(v).setAttributes(request.value, on: nonFile, context: testContext()) { result, error in
            check(
                result != nil && error == nil && !request.value.consumedAttributes.contains(.size),
                "directory and symlink size requests are ignored, even out of range")
            done.signal()
        }
        awaitSignal(done)
    }
    execute(v) {
        let a = v.attributes(forFile: file.file, parent: top.file)
        check(
            a.isValid(.modifyTime) && a.isValid(.birthTime) && a.isValid(.accessTime)
                && !a.isValid(.changeTime) && !a.isValid(.addedTime),
            "Finder catalog queries require creation and access timestamps")
        for item in [top, file, link] {
            let attributes = v.attributes(forFile: item.file, parent: top.file)
            check(
                attributes.isValid(.birthTime) && attributes.isValid(.accessTime)
                    && attributes.birthTime.tv_sec == attributes.modifyTime.tv_sec
                    && attributes.birthTime.tv_nsec == attributes.modifyTime.tv_nsec
                    && attributes.accessTime.tv_sec == attributes.modifyTime.tv_sec
                    && attributes.accessTime.tv_nsec == attributes.modifyTime.tv_nsec,
                "files, directories and symlinks use mtime for unavailable Finder timestamps")
        }
    }
    stop(v)

    reader = LocalReader()
    reader.hostFile("growing")
    v = reader.volume(name: "read-only", readOnly: true)
    check(
        (handler(v).requestedMountOptions ?? []).contains(.readOnly),
        "explicit mount intent is retained on a writable share")
    file = lookup(v, root(v), "growing")!
    check(
        open(v, file, write: true)?.code == Int(EROFS) && write(v, file, 0, "!")?.code == Int(EROFS),
        "read-only mount refuses writable open and write admission")
    stop(v)
}

private func cacheGrantTests() {
    let reader = LocalReader()
    reader.hostFile("cache")
    let v = reader.volume()
    let file = lookup(v, root(v), "cache")!
    for upgrade in [false, true] {
        for mode in [FSVolume.DataCacheMode.none, .readWithCache, .readWriteWithCache] {
            let expected: FSVolume.KernelCacheCoherencyType =
                mode == .readWithCache ? .readCache : mode == .readWriteWithCache ? .writeBack : .noCache
            let granted = Box<FSVolume.KernelCacheCoherencyType?>(nil)
            let done = DispatchSemaphore(value: 0)
            if upgrade {
                handler(v).upgrade(file, cacheMode: mode, context: testContext()) { result, error in
                    check(result != nil && error == nil, "cache upgrade succeeds")
                    granted.value = result?.grantedCoherency
                    done.signal()
                }
            } else {
                handler(v).open(file, modes: .read, cacheMode: mode, context: testContext()) {
                    result, error in
                    check(result != nil && error == nil, "open cache negotiation succeeds")
                    granted.value = result?.grantedCoherency
                    done.signal()
                }
            }
            awaitSignal(done)
            check(granted.value == expected, "cache negotiation preserves requested read and write caching")
        }
    }
    // A read-only open requesting `.readWriteWithCache` must open the server
    // file read-only (`O_RDONLY`), never failing with EACCES on a 0444 file on
    // a writable volume or with EROFS on a read-only volume.
    reader.hostFile("readonly", "payload")
    check(
        fchmodat(reader.rootFD, "readonly", 0o444, 0) == 0,
        "host readonly file is mode 0444")
    defer { _ = fchmodat(reader.rootFD, "readonly", 0o600, 0) }
    let roPerm = lookup(v, root(v), "readonly")!
    let roPermGranted = Box<FSVolume.KernelCacheCoherencyType?>(nil)
    let roPermDone = DispatchSemaphore(value: 0)
    handler(v).open(
        roPerm, modes: .read, cacheMode: .readWriteWithCache, context: testContext()
    ) { result, error in
        check(
            result != nil && error == nil,
            "read open with readWriteWithCache succeeds on a 0444 file, not \(code(error))")
        roPermGranted.value = result?.grantedCoherency
        roPermDone.signal()
    }
    awaitSignal(roPermDone)
    check(
        roPermGranted.value == .writeBack && !roPerm.file.writableHandle,
        "read open with readWriteWithCache on a 0444 file keeps a read-only server handle")
    check(
        open(v, roPerm, write: true)?.code == Int(EACCES),
        "explicit write open of the 0444 file still fails with EACCES")
    close(v, roPerm)
    stop(v)

    let roReader = LocalReader()
    roReader.hostFile("cache")
    let roVolume = roReader.volume(name: "read-only-cache", readOnly: true)
    let roFile = lookup(roVolume, root(roVolume), "cache")!
    let roGranted = Box<FSVolume.KernelCacheCoherencyType?>(nil)
    let roDone = DispatchSemaphore(value: 0)
    handler(roVolume).open(
        roFile, modes: .read, cacheMode: .readWriteWithCache, context: testContext()
    ) { result, error in
        check(
            result != nil && error == nil,
            "read open with readWriteWithCache succeeds on a read-only volume, not \(code(error))")
        roGranted.value = result?.grantedCoherency
        roDone.signal()
    }
    awaitSignal(roDone)
    check(
        roGranted.value == .readCache && !roFile.file.writableHandle,
        "read open with readWriteWithCache on a read-only volume grants readCache")
    close(roVolume, roFile)
    stop(roVolume)
}

// The production reader straight on the Rust share server, as the extension
// mounts one.
private func productionReaderMountTests() {
    let directory = makeTemporaryDirectory("rotorfs-native-volume")
    let rootFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    check(rootFD >= 0, "open root")
    let server = ShareServer(root: rootFD)
    let setup = RotorFSShareReader.Setup(
        trust: server.trust, share: server.share, connection: UUID(), brokerSocket: "",
        brokerPID: 0, brokerRoot: nil, telemetryPath: "", device: nil, clientGID: nil,
        serverGID: nil, write: true, tcp: true, lanes: 1)
    do {
        let reader = try RotorFSShareReader.connect(setup, control: server.acceptChannel())
        let volume = makeVolume(reader, root: try reader.rootFacts(), readOnly: true)
        check(reader.fileSystemCaseFormat != 0, "volume initialization samples real reader case behavior")
        stop(volume)
        reader.invalidate()
    } catch {
        fail("production reader resolves root and mounts: \(error)")
    }
    server.destroy()
    _ = Darwin.close(rootFD)
    removeTemporaryPath(directory)
}

// FSKit reads and writes through the volume of a TCP session count on the
// production reader's performance page: each whole completed read and
// committed write once, as the Agent reads them. The RDMA lanes' reads are
// the concurrent read suite's.
private func performancePageTests() {
    let page = "/private/tmp/rotorfs-volume-page-\(UUID().uuidString)"
    removeAtExit(page)
    let reader = LocalReader(telemetryPath: page)
    reader.hostFile("counted", Data(count: 5000))
    let v = reader.volume()
    let file = lookup(v, root(v), "counted")!
    check(open(v, file) == nil, "open the counted file")
    for offset in stride(from: 0, to: 5000, by: 4096) {
        let length = min(4096, 5000 - offset)
        read(v, file, Int64(offset), length, into: readBuffer(length), reporting: length) {
            result, error in
            check(result != nil && error == nil, "counted volume read")
        }
    }
    var counters = RotorFSTelemetryReader(descriptor: -1, page: nil)
    var session = [UInt8](repeating: 0, count: 16)
    var readBytes: UInt64 = 0, writtenBytes: UInt64 = 0
    check(
        RotorFSTelemetryReaderOpen(page, &counters) == 0
            && RotorFSTelemetryReaderRead(&counters, &session, &readBytes, &writtenBytes) == 0,
        "the Agent reads the reader's page")
    check(readBytes == 5000 && writtenBytes == 0, "volume reads count once each")
    execute(v) {
        check(write(v, file, 0, Data(count: 100)) == nil, "counted volume write")
    }
    check(synchronize(v) == nil, "the counted write commits")
    check(
        RotorFSTelemetryReaderRead(&counters, &session, &readBytes, &writtenBytes) == 0
            && readBytes == 5000 && writtenBytes == 100,
        "the committed write counts once")
    RotorFSTelemetryReaderClose(&counters)
    stop(v)
    check(unlink(page) == 0, "the page outlives its volume")
    removeTemporaryPath(page)
}

// MARK: - The extension's telemetry

/// The keys of a read report, in order, that a script parsing the log
/// relies on.
private let reportKeys = [
    "label", "callbacks", "callbacks_per_s", "bytes", "GB_per_s", "request_min", "request_max",
    "request_latest", "max_concurrency", "extension_cpu_percent", "total_callbacks",
    "total_bytes",
]

/// The keys of the read profile, in order.
private let profileKeys = [
    "label", "cumulative", "queued", "queue_wait_ns", "reads", "execution_ns", "read_bytes",
    "failed", "cache_hits", "cache_misses", "cache_wait_ns", "handle_switches",
    "handle_drain_ns", "demand_ranges", "demand_bytes", "prefetch_ranges", "prefetch_bytes",
    "control_requests", "control_setup_ns", "dma_wait_ns", "batch_cohorts", "batch_entries",
    "batch_failures", "batch_requests", "batch_miss_entries", "batch_join_ns", "batch_engine_ns",
    "batch_post_ns", "batch_verify_ns", "batch_ack_ns", "batch_hit_copy_ns", "batch_miss_copy_ns",
    "batch_control_ns", "batch_receive_ns", "batch_early_polls", "batch_early_retired_groups",
    "batch_early_ns", "gap_lt10us", "gap_lt50us", "gap_lt100us", "gap_lt250us", "gap_lt1ms",
    "gap_ge1ms", "lane_groups_1", "lane_groups_2", "lane_groups_3_4", "lane_groups_5_8",
    "lane_groups_9_11", "lane_groups_12", "lane_group_jobs", "verified_replies",
    "verified_reply_lead_ns", "event_waits", "event_sleeps", "event_sleep_ns",
]

/// The keys of the write profile, in order.
private let writeProfileKeys = [
    "label", "cumulative", "writes", "write_bytes", "waits", "wait_ns", "wait_line_max_ns",
    "waits_full", "waits_reads", "waits_fenced", "flushes", "flush_ns", "batches", "batch_bytes",
    "batch_failures", "batch_copy_wait_ns", "batch_read_wait_ns", "batch_send_ns", "drains",
    "drain_ns",
]

/// One telemetry line as this process's log store keeps it: its kind, its
/// fields in order, and where and how it was logged.
private struct LoggedLine {
    let kind: String
    let fields: [(key: String, value: String)]
    let entry: OSLogEntryLog

    init?(_ entry: OSLogEntryLog) {
        let words = entry.composedMessage.split(separator: " ").map(String.init)
        guard let kind = words.first else { return nil }
        self.kind = kind
        fields = words.dropFirst().map { word in
            let pair = word.split(separator: "=", maxSplits: 1).map(String.init)
            return (pair[0], pair.count == 2 ? pair[1] : "")
        }
        self.entry = entry
    }

    var keys: [String] { fields.map(\.key) }
    subscript(key: String) -> String? { fields.first { $0.key == key }?.value }
    func number(_ key: String) -> UInt64? { self[key].flatMap { UInt64($0) } }
}

/// Whether `text` is a decimal with `digits` digits after its point.
private func isFixed(_ text: String?, digits: Int) -> Bool {
    guard let text else { return false }
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    return parts.count == 2 && !parts[0].isEmpty && parts[1].count == digits
        && parts.allSatisfy { $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }
}

/// The extension's telemetry as the unified log keeps it, read back from
/// this process's own log store: a forced report counts the reads the
/// volume answered since the last report, then the process's read profile
/// and the read timeline follow, the process's write profile counts a write
/// and its flush, and an event is logged as it is named.
/// Every line is at the info level under the fskit category, every field
/// public, with the fixed keys and formats a script parsing the log relies
/// on (Extension/RotorFSTelemetry.swift).
private func telemetryTests() {
    let log = CaseLog()
    let reader = LocalReader()
    reader.hostFile("logged", Data(count: 9000))
    reader.hostFile("written")
    let v = reader.volume()
    let file = lookup(v, root(v), "logged")!
    let written = lookup(v, root(v), "written")!
    check(open(v, file) == nil, "open the logged file")
    let before = "before-\(UUID().uuidString)"
    let after = "after-\(UUID().uuidString)"
    RotorFSTelemetry.shared.flush(label: before)
    let reads: [(offset: Int, length: Int)] = [(0, 100), (100, 8192), (8292, 512)]
    for (offset, length) in reads {
        read(v, file, Int64(offset), length, into: readBuffer(length), reporting: length) {
            result, error in
            check(result != nil && error == nil, "the logged file reads")
        }
    }
    // The process's write counters before this case's one write, which are
    // zero when no case wrote before it, and one write of 300 bytes that a
    // flush sends as one batch.
    var base = RotorFSWriteProfileSnapshot()
    _ = RotorFSWriteProfileTake(true, &base)
    check(
        write(v, written, 0, Data(count: 300)) == nil && synchronize(v) == nil,
        "the written file takes a write and its flush")
    RotorFSTelemetry.shared.flush(label: after)
    // A profile whose every counter has twenty digits, which a long mount's
    // nanosecond totals approach, distinct so that each sits under its own
    // key.
    let digits = "digits-\(UUID().uuidString)"
    var counters = RotorFSReadProfileSnapshot()
    let counts = MemoryLayout<RotorFSReadProfileSnapshot>.size / MemoryLayout<UInt64>.size
    check(counts == profileKeys.count - 2, "a profile counter for each key after the label")
    withUnsafeMutableBytes(of: &counters) { bytes in
        for index in 0..<counts {
            bytes.storeBytes(
                of: UInt64.max - UInt64(index), toByteOffset: index * MemoryLayout<UInt64>.size,
                as: UInt64.self)
        }
    }
    RotorFSTelemetry.shared.profile(label: digits, counters)
    var writeCounters = RotorFSWriteProfileSnapshot()
    let writeCounts = MemoryLayout<RotorFSWriteProfileSnapshot>.size / MemoryLayout<UInt64>.size
    check(
        writeCounts == writeProfileKeys.count - 2,
        "a write profile counter for each key after the label")
    withUnsafeMutableBytes(of: &writeCounters) { bytes in
        for index in 0..<writeCounts {
            bytes.storeBytes(
                of: UInt64.max - UInt64(index), toByteOffset: index * MemoryLayout<UInt64>.size,
                as: UInt64.self)
        }
    }
    RotorFSTelemetry.shared.writeProfile(label: digits, writeCounters)
    RotorFSTelemetry.shared.recordEvent("telemetry_case", detail: after)
    close(v, file)
    stop(v)

    // The lines this case logged, in the order the store keeps them.
    let lines = log.entries().compactMap(LoggedLine.init)
    let reports = lines.filter { $0.kind == "read_report" }
    guard let first = reports.firstIndex(where: { $0["label"] == before }),
        let last = reports.firstIndex(where: { $0["label"] == after }), first < last
    else { fail("the case's two reports are logged in order") }
    let window = reports[(first + 1)...last]
    let logged = lines.filter {
        $0["label"] == after || $0["label"] == digits || $0.kind == "event=telemetry_case"
    }
    for line in [reports[first]] + window + logged {
        check(
            line.entry.level == .info && !line.entry.composedMessage.contains("<private>"),
            "\(line.kind) is logged at the info level with every field public")
    }
    let report = reports[last]
    check(report.keys == reportKeys, "a report's keys: \(report.keys)")
    let rates = ["callbacks_per_s", "GB_per_s", "extension_cpu_percent"]
    for key in reportKeys.dropFirst() where !rates.contains(key) {
        check(report.number(key) != nil, "a report's \(key) is a count: \(report[key] ?? "")")
    }
    check(
        isFixed(report["callbacks_per_s"], digits: 1) && isFixed(report["GB_per_s"], digits: 3)
            && isFixed(report["extension_cpu_percent"], digits: 1),
        "a report's rates have one, three and one decimal")
    // A report another read made due may fall between the two, so the
    // window's reads are counted across every report after the first.
    let bytes = UInt64(reads.map(\.length).reduce(0, +))
    check(
        window.map { $0.number("callbacks") ?? 0 }.reduce(0, +) == UInt64(reads.count)
            && window.map { $0.number("bytes") ?? 0 }.reduce(0, +) == bytes,
        "the reports count each read and its bytes once")
    let earlier = reports[first]
    check(
        earlier.number("total_callbacks").map { $0 + UInt64(reads.count) }
            == report.number("total_callbacks")
            && earlier.number("total_bytes").map { $0 + bytes } == report.number("total_bytes")
            && report.number("request_latest") == 512,
        "the totals grow by the window's reads, and the latest request is the last read's")
    if window.count == 1 {
        check(
            report.number("request_min") == 100 && report.number("request_max") == 8192
                && report.number("max_concurrency") == 1,
            "the window's smallest, largest and concurrent requests")
    }
    // The profile and the timeline follow their report.
    guard
        let at = lines.firstIndex(where: { $0.kind == "read_report" && $0["label"] == after }),
        let profile = lines[at...].first(where: { $0.kind == "read_profile" }),
        profile["label"] == after
    else { fail("the read profile follows its report") }
    check(profile.keys == profileKeys, "the profile's keys: \(profile.keys)")
    check(
        profile["cumulative"] == "1"
            && profile.fields.dropFirst().allSatisfy { UInt64($0.value) != nil },
        "the profile's fields are counts")
    // The whole line is logged, up to the last counter's last digit.
    let whole =
        (["read_profile label=\(digits) cumulative=1"]
        + profileKeys.dropFirst(2).enumerated().map { "\($1)=\(UInt64.max - UInt64($0))" })
        .joined(separator: " ")
    guard let long = lines.first(where: { $0.kind == "read_profile" && $0["label"] == digits }) else {
        fail("the twenty-digit profile is logged")
    }
    check(
        long.entry.composedMessage == whole,
        "a profile of twenty-digit counters is logged whole: \(long.entry.composedMessage.count) of \(whole.count) characters"
    )
    // The write profile a forced report logs counts the case's write, its
    // bytes, its one batch and that batch's flush, on top of what the
    // process had written before.
    guard let wrote = lines.last(where: { $0.kind == "write_profile" && $0["label"] == after })
    else { fail("the forced report logs the write profile") }
    check(wrote.keys == writeProfileKeys, "the write profile's keys: \(wrote.keys)")
    check(
        wrote["cumulative"] == "1"
            && wrote.fields.dropFirst().allSatisfy { UInt64($0.value) != nil },
        "the write profile's fields are counts")
    check(
        wrote.number("writes") == base.writes + 1
            && wrote.number("write_bytes") == base.writeBytes + 300
            && wrote.number("batches") == base.batches + 1
            && wrote.number("batch_bytes") == base.batchBytes + 300
            && wrote.number("flushes") == base.flushes + 1
            && wrote.number("batch_failures") == base.batchFailures
            && wrote.number("waits") == base.waits,
        "the write profile counts the write, its batch and its flush once: \(wrote.entry.composedMessage)"
    )
    check(
        (wrote.number("flush_ns") ?? 0) > base.flushNS
            && (wrote.number("batch_send_ns") ?? 0) > base.batchSendNS,
        "the flush and its batch took time")
    let wholeWrite =
        (["write_profile label=\(digits) cumulative=1"]
        + writeProfileKeys.dropFirst(2).enumerated().map { "\($1)=\(UInt64.max - UInt64($0))" })
        .joined(separator: " ")
    guard
        let longWrite = lines.first(where: { $0.kind == "write_profile" && $0["label"] == digits })
    else { fail("the twenty-digit write profile is logged") }
    check(
        longWrite.entry.composedMessage == wholeWrite,
        "a write profile of twenty-digit counters is logged whole: \(longWrite.entry.composedMessage.count) of \(wholeWrite.count) characters"
    )
    for trace in lines where trace.kind == "read_trace" && trace["label"] == after {
        if let events = trace.number("events") {
            check(
                trace.keys == ["label", "events", "data"] && (1...16).contains(events)
                    && trace["data"]?.count == Int(events) * 48
                    && trace["data"]?.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) == true,
                "a timeline line holds its events' words in hexadecimal")
        } else {
            check(
                trace.keys == ["label", "unlogged", "dropped"]
                    && trace.number("unlogged") != nil && trace.number("dropped") != nil,
                "a timeline summary counts what went unlogged")
        }
    }
    guard let event = lines.first(where: { $0.kind == "event=telemetry_case" }) else {
        fail("the event is logged")
    }
    check(event.keys == ["detail"] && event["detail"] == after, "an event names its detail")
}

private func caseSpellingTests() {
    let reader = LocalReader()
    reader.hostFile("Mixed")
    check(linkat(reader.rootFD, "Mixed", reader.rootFD, "Alias", 0) == 0, "case fixture hard link")
    reader.hostFile("Résumé")
    let v = reader.volume()
    let sensitive = reader.fileSystemCaseFormat == UInt32(TLShareCaseSensitive)
    check(
        handler(v).supportedVolumeCapabilities.caseFormat
            == (sensitive ? .sensitive : .insensitiveCasePreserving),
        "advertised case behavior matches the backing volume")
    let top = root(v)
    let file = lookup(v, top, "Mixed")!
    check(lookup(v, top, "Alias") === file, "canonical lookup preserves distinct hard links")
    let unicode = lookup(v, top, "Résumé")!
    if !sensitive {
        let spelling = reader.peer.storedItem("RÉSUMÉ")
        check(
            spelling?.facts.identity == unicode.file.facts.identity
                && literal(spelling?.name.precomposedStringWithCanonicalMapping, "Résumé"),
            "server preserves Unicode name spelling")
        let done = DispatchSemaphore(value: 0)
        handler(v).lookupItem(named: fileName("ALIAS"), in: top, context: testContext()) { result, error in
            check(result != nil && error == nil, "alternate case lookup succeeds")
            check(
                result?.foundItem === file && literal(result?.itemName.string, "Alias"),
                "alternate case publishes the existing item with its canonical spelling")
            done.signal()
        }
        awaitSignal(done)
        handler(v).renameItem(
            file, inDirectory: top, named: fileName("mixed"), to: fileName("MIXED"), inDirectory: top,
            overItem: file, context: testContext()
        ) { result, error in
            check(result != nil && error == nil, "case-only rename succeeds")
            check(literal(result?.updatedName.string, "MIXED"), "case-only rename publishes its exact stored name")
            done.signal()
        }
        awaitSignal(done)
        handler(v).removeItem(file, named: fileName("alias"), from: top, context: testContext()) {
            result, error in
            check(result != nil && error == nil, "alternate case removal validates canonical binding")
            done.signal()
        }
        awaitSignal(done)
        check(lookup(v, top, "MIXED") === file, "removing alias keeps other hard link")
    }
    stop(v)
}

private func normalizedMutationTests() {
    let reader = LocalReader()
    reader.normalizesNames = true  // Model a backend that stores decomposed names.
    let volume = reader.volume()
    let top = root(volume)
    let done = DispatchSemaphore(value: 0)
    for kind in [FSItem.ItemType.file, .directory, .symlink] {
        let name = "Résumé-\(kind.rawValue)"
        let created = Box<(item: FSItem?, name: FSFileName?)>((nil, nil))
        if kind == .symlink {
            handler(volume).createSymbolicLink(
                named: fileName(name), in: top, attributes: FSItem.SetAttributesRequest(),
                linkContents: fileName("target"), context: testContext()
            ) { result, error in
                check(result != nil && error == nil, "create normalized symlink")
                created.value = (result?.createdItem, result?.createdItemName)
                done.signal()
            }
        } else {
            handler(volume).createItem(
                named: fileName(name), type: kind, in: top, attributes: FSItem.SetAttributesRequest(),
                context: testContext()
            ) { result, error in
                check(result != nil && error == nil, "create normalized file or directory")
                created.value = (result?.createdItem, result?.createdItemName)
                done.signal()
            }
        }
        awaitSignal(done)
        var stored = reader.peer.storedItem(name)
        check(literal(stored?.name, name.decomposedStringWithCanonicalMapping), "fixture stores decomposed spelling")
        // Inspect immediately, before another lookup could repair the binding.
        guard let item = created.value.item else { fail("create publishes the item") }
        check(
            stored != nil && literal(created.value.name?.string, stored?.name),
            "create publishes the item and canonical spelling before another lookup")
        if kind == .symlink, let stored {
            // The share made the link with the target the caller named, and
            // the link reads it back.
            var target = [UInt8](repeating: 0, count: Int(PATH_MAX))
            let length = target.withUnsafeMutableBytes {
                readlinkat(reader.rootFD, stored.name, $0.baseAddress, $0.count)
            }
            check(
                length >= 0 && Array(target.prefix(length)) == Array("target".utf8),
                "the share's link holds the target the caller named")
            handler(volume).readSymbolicLink(item, context: testContext()) { result, error in
                check(
                    error == nil && result?.contents.string == "target",
                    "the created link reads back its target")
                done.signal()
            }
            awaitSignal(done)
        }
        let renamed = name + "-é"
        let renamedName = Box<FSFileName?>(nil)
        handler(volume).renameItem(
            item, inDirectory: top, named: fileName(name), to: fileName(renamed), inDirectory: top,
            overItem: nil, context: testContext()
        ) { result, error in
            check(result != nil && error == nil, "rename normalized entry")
            renamedName.value = result?.updatedName
            done.signal()
        }
        awaitSignal(done)
        stored = reader.peer.storedItem(renamed)
        check(
            stored != nil && literal(renamedName.value?.string, stored?.name),
            "rename installs canonical spelling immediately")
        handler(volume).removeItem(item, named: fileName(renamed), from: top, context: testContext()) {
            result, error in
            check(result != nil && error == nil, "remove normalized mutation without intervening lookup")
            done.signal()
        }
        awaitSignal(done)
    }
    stop(volume)
}

private func tcpReadAheadRetirementTests() {
    let payload = UInt64(TLSharePayloadBytes)
    for action in 0..<3 {
        autoreleasepool {
            let reader = LocalReader()
            reader.fixedWireHandle = 123  // Reuse across sessions despite random backend handles.
            reader.hostFile("cached")
            let descriptor = openat(reader.rootFD, "cached", O_RDWR | O_CLOEXEC)
            let tail = 64 * payload
            check(
                descriptor >= 0 && ftruncate(descriptor, off_t(96 * payload)) == 0
                    && pwrite(descriptor, "a", 1, off_t(tail)) == 1,
                "create sparse TCP cache fixture")
            let volume = reader.volume()
            let file = lookup(volume, root(volume), "cached")!
            check(open(volume, file) == nil, "open TCP cache fixture")
            let handle = file.file.handle
            func readRange(_ offset: UInt64, _ length: Int, _ first: UInt8) {
                autoreleasepool {
                    let expected = [first] + [UInt8](repeating: 0, count: length - 1)
                    let buffer = readBuffer(length, fill: 0x5a)
                    read(volume, file, Int64(offset), length, into: buffer, reporting: length) {
                        result, error in
                        check(
                            result != nil && error == nil && contents(buffer) == expected,
                            "TCP volume read returns the current backing bytes")
                    }
                }
            }
            for offset in stride(from: 0, to: tail, by: Int(payload)) {
                readRange(offset, Int(payload), 0)
            }
            check(reader.readBytes > tail, "dense volume reads populated a speculative TCP tail")
            let requests = reader.readRequests
            readRange(tail, 1, UInt8(ascii: "a"))
            check(reader.readRequests == requests, "tail is served from the populated TCP cache")

            if action == 1 {
                // A refused wire Close does not run reader_forget. Retirement
                // before that request must still discard this cached handle.
                // The file wrote nothing, so the refusal leaves no failure.
                reader.closeError = EIO
                close(volume, file)
                check(
                    file.file.handle == 0 && file.file.failureCode == 0,
                    "volume close drops the handle and keeps no failure of a read handle's refused Close")
                var byte: UInt8 = 0x5a
                let result = RotorFSReaderReadHandle(reader.client.rustOwner(), handle, tail, &byte, 1)
                check(
                    !result.success && result.failure.code == EBADF && byte == 0x5a,
                    "retired TCP range cannot answer after a refused close")
            } else {
                check(pwrite(descriptor, "b", 1, off_t(tail)) == 1, "change the cached backing byte")
                if action == 0 {
                    check(
                        ftruncate(descriptor, off_t(96 * payload + 1)) == 0,
                        "metadata refresh has an unambiguous size change")
                    expireObservations(volume, file)
                    check(attributes(volume, file) == nil, "volume refresh retires changed TCP content")
                } else {
                    reader.sessionFailed = true
                    reader.peer.resetBackend()
                    let retired = Box(false)
                    let condition = VolumeCondition.of(volume)
                    reader.helloObserver = {
                        condition.withLock { retired.value = file.file.handle == 0 }
                    }
                    reader.resumeThroughBroker()
                    reader.helloObserver = nil
                    check(retired.value, "the resume retires old volume handles before the new session's hello")
                    check(file.file.handle == 0, "resume retires old volume handles")
                    check(
                        open(volume, file) == nil && file.file.handle == handle,
                        "new session reuses the old handle number for the cache oracle")
                }
                readRange(tail, 1, UInt8(ascii: "b"))
            }
            check(
                reader.readRequests == requests + 1,
                "refresh, close and resume each retire a populated TCP cache range")
            _ = Darwin.close(descriptor)
            stop(volume)
        }
    }
}

// A volume whose session failed leaves only by the user's eject in Finder,
// and Finder lists, and so ejects, only a volume whose root answers. The
// root keeps the attributes it last had; everything else answers EIO.
private func failedSessionRootTests() {
    let reader = LocalReader()
    reader.hostFile("a", "a")
    let v = reader.volume()
    let top = root(v)
    let a = lookup(v, top, "a")!
    reader.sessionFailed = true
    expireObservations(v, top, a)
    check(attributes(v, top) == nil, "a failed session's root keeps answering its attributes")
    check(attributes(v, top) == nil, "the root answers again, from the same attributes")
    check(attributes(v, a)?.code == Int(EIO), "a failed session's file answers EIO")
    check(list(v, top)?.code == Int(EIO), "a failed session's root lists nothing")
    check(open(v, a)?.code == Int(EIO), "a failed session's file does not open")
    stop(v)

    // The root request that finds the session failing answers the same way.
    let dropped = LocalReader()
    let w = dropped.volume()
    let rootItem = root(w)
    expireObservations(w, rootItem)
    check(!dropped.sessionFailed, "the session is healthy before the root asks")
    let failed = dropped.failsSession {
        dropped.dropNextRequest = true
        check(
            attributes(w, rootItem) == nil,
            "the root request that finds the session failing keeps the root's attributes")
    }
    check(failed && !dropped.dropNextRequest, "the dropped request failed the session")
    stop(w)
}

/// The replies the other cases do not look into, through FSKit's handlers:
/// activation's root, the path configuration and the data cache FSKit reads,
/// a hard link's refusal, the attributes a creation, a link's creation and
/// read, a removal and a rename hand back for the item and its directories,
/// the mode a creation consumes, the space, and a reclaim of an item the
/// volume does not hold.
private func handlerReplyTests() {
    let reader = LocalReader()
    check(
        mkdirat(reader.rootFD, "source", 0o755) == 0
            && mkdirat(reader.rootFD, "destination", 0o755) == 0,
        "the case's two directories")
    reader.hostFile("source/moved")
    reader.hostFile("source/gone")
    reader.hostFile("destination/over")
    let free: UInt64 = 3 << 20
    reader.freeBytes = free
    let v = reader.volume()
    let h = handler(v)
    let top = root(v)
    let done = DispatchSemaphore(value: 0)

    h.activateVolume(options: testTaskOptions()) { result, error in
        check(error == nil && result?.rootItem === top, "activation hands FSKit the core's root")
        done.signal()
    }
    awaitSignal(done)
    check(
        h.maximumLinkCount == Int(Int32.max) && h.maximumNameLength == Int(NAME_MAX)
            && h.maximumFileSize == UInt64(Int64.max) && h.restrictsOwnershipChanges
            && !h.truncatesLongNames && h.isDataCacheInhibited == false,
        "the path configuration and the data cache FSKit reads")
    let space = h.volumeStatistics
    check(
        space.totalBytes == 2 << 30 && space.freeBytes == free && space.availableBytes == free
            && space.usedBytes == (2 << 30) - free && space.ioSize == 16 * Int(TLSharePayloadBytes),
        "the space FSKit reads: total, free, available, used and the I/O size")

    let source = lookup(v, top, "source")!, destination = lookup(v, top, "destination")!
    let moved = lookup(v, source, "moved")!
    h.createLink(to: moved, named: fileName("hard"), in: destination, context: testContext()) {
        result, error in
        let error = error as NSError?
        check(
            result == nil && error?.domain == NSPOSIXErrorDomain && error?.code == Int(ENOTSUP),
            "a hard link is refused as unsupported")
        done.signal()
    }
    awaitSignal(done)

    // A creation consumes the mode it was asked for, and hands back the new
    // item's attributes and its directory's.
    let request = Box(FSItem.SetAttributesRequest())
    request.value.mode = 0o640
    h.createItem(
        named: fileName("made"), type: .file, in: source, attributes: request.value,
        context: testContext()
    ) { result, error in
        check(error == nil, "the creation succeeds")
        check(
            request.value.consumedAttributes.contains(.mode),
            "a creation consumes the mode it was asked for")
        let item = result?.createdItem as? RotorFSFileItem
        let made = result?.createdItemAttributes
        check(
            made?.fileID.rawValue == item?.file.identifier && made?.type == .file
                && made?.parentID.rawValue == source.file.identifier
                && made?.inhibitKernelOffloadedIO == true,
            "a creation hands back the new item's attributes, offloaded I/O inhibited")
        check(
            result?.directoryAttributes.fileID.rawValue == source.file.identifier
                && result?.directoryAttributes.type == .directory,
            "a creation hands back its directory's attributes")
        done.signal()
    }
    awaitSignal(done)
    let link = Box<FSItem?>(nil)
    h.createSymbolicLink(
        named: fileName("link"), in: source, attributes: FSItem.SetAttributesRequest(),
        linkContents: fileName("moved"), context: testContext()
    ) { result, error in
        check(error == nil, "the link's creation succeeds")
        link.value = result?.createdItem
        let made = result?.createdItemAttributes
        check(
            made?.type == .symlink
                && made?.fileID.rawValue == (result?.createdItem as? RotorFSFileItem)?.file.identifier,
            "a link's creation hands back the link's attributes")
        check(
            result?.directoryAttributes.fileID.rawValue == source.file.identifier
                && result?.directoryAttributes.type == .directory,
            "a link's creation hands back its directory's attributes")
        done.signal()
    }
    awaitSignal(done)
    guard let link = link.value as? RotorFSFileItem else { fail("the link's item") }
    h.readSymbolicLink(link, context: testContext()) { result, error in
        check(
            error == nil && result?.contents.string == "moved"
                && result?.attributes.fileID.rawValue == link.file.identifier
                && result?.attributes.type == .symlink,
            "a link's read hands back its contents and the link's own attributes")
        done.signal()
    }
    awaitSignal(done)

    let gone = lookup(v, source, "gone")!
    h.removeItem(gone, named: fileName("gone"), from: source, context: testContext()) {
        result, error in
        check(error == nil, "the removal succeeds")
        check(
            result?.itemAttributes.fileID.rawValue == gone.file.identifier
                && result?.itemAttributes.type == .file && result?.itemAttributes.linkCount == 0,
            "a removal hands back the removed item's attributes, with its link gone")
        check(
            result?.directoryAttributes.fileID.rawValue == source.file.identifier
                && result?.directoryAttributes.type == .directory,
            "a removal hands back its directory's attributes")
        done.signal()
    }
    awaitSignal(done)

    let over = lookup(v, destination, "over")!
    h.renameItem(
        moved, inDirectory: source, named: fileName("moved"), to: fileName("over"),
        inDirectory: destination, overItem: over, context: testContext()
    ) { result, error in
        check(error == nil, "the rename succeeds")
        check(
            result?.renamedItemAttributes.fileID.rawValue == moved.file.identifier
                && result?.renamedItemAttributes.parentID.rawValue == destination.file.identifier,
            "a rename hands back the item's attributes under its new directory")
        check(
            result?.sourceDirectoryAttributes.fileID.rawValue == source.file.identifier
                && result?.destinationDirectoryAttributes.fileID.rawValue
                    == destination.file.identifier,
            "a rename hands back the source and destination directories' attributes, each its own")
        check(
            result?.overItemAttributes?.fileID.rawValue == over.file.identifier,
            "a rename over an item hands back the replaced item's attributes")
        done.signal()
    }
    awaitSignal(done)

    h.reclaimItem(FSItem()) { error in
        check(code(error) == Int(ESTALE), "a reclaim of an item the volume does not hold is ESTALE")
        done.signal()
    }
    awaitSignal(done)
    stop(v)
}

/// An unmount replies once the volume stopped: a buffered write reached the
/// share before, and a write failure the stop found is logged under the
/// fskit category instead of replied, since FSKit's unmount takes no error.
/// A deactivation stops the volume the same way and replies the failure.
private func unmountTests() {
    do {
        let reader = LocalReader()
        reader.hostFile("d")
        let v = reader.volume()
        let d = lookup(v, root(v), "d")!
        reader.writeError = ENOSPC
        check(write(v, d, 0, "drained") == nil, "the write is admitted and buffered")
        let done = DispatchSemaphore(value: 0)
        handler(v).deactivateVolume(options: []) { error in
            check(
                reader.writes == 1 && code(error) == Int(ENOSPC),
                "a deactivation drains the buffered write and replies its failure")
            done.signal()
        }
        awaitSignal(done)
        lookup(v, root(v), "d", ENXIO)
    }
    let log = CaseLog()
    let marker = "unmount-\(UUID().uuidString)"
    // A private value this Mac's log store reads back as `<private>`,
    // unless a profile installed on it enables private data.
    RotorFSLog.fskit.info(
        "unmount_sentinel marker=\(marker, privacy: .public) value=\(marker, privacy: .private)")
    for failing in [false, true] {
        let reader = LocalReader()
        reader.hostFile("u")
        let v = reader.volume()
        let u = lookup(v, root(v), "u")!
        if failing { reader.writeError = ENOSPC }
        check(write(v, u, 0, "drained") == nil, "the write is admitted and buffered")
        let done = DispatchSemaphore(value: 0)
        handler(v).unmount { done.signal() }
        awaitSignal(done)
        check(reader.writes == 1, "unmount replies once the buffered write reached the share")
        if !failing {
            check(
                fileBytes(reader, "u", count: 7) == Array("drained".utf8),
                "the share holds the drained write")
        }
        lookup(v, root(v), "u", ENXIO)
        RotorFSTelemetry.shared.recordEvent(
            "unmount_case", detail: "\(marker)-\(failing ? "failing" : "clean")")
    }
    // The case's lines, in the order the store keeps them.
    let messages = log.entries().map(\.composedMessage)
    let last = "event=unmount_case detail=\(marker)-failing"
    guard let clean = messages.firstIndex(of: "event=unmount_case detail=\(marker)-clean"),
        let failed = messages.firstIndex(of: last), clean < failed
    else { fail("the case's markers are logged in order") }
    let sentinel = "unmount_sentinel marker=\(marker) value="
    guard let value = messages.first(where: { $0.hasPrefix(sentinel) })?.dropFirst(sentinel.count),
        value == "<private>" || value == marker
    else { fail("the sentinel is logged, its value redacted or shown: \(messages.filter { $0.hasPrefix(sentinel) })") }
    let failures = messages.indices.filter {
        messages[$0].hasPrefix("event=unmount_write_failure detail=")
    }
    // The failure's text is private: the detail is its errno alone, and
    // the text reads back as the sentinel's value did, redacted or the
    // error's words.
    let failure = "event=unmount_write_failure detail=errno=\(ENOSPC) text="
    let text = failures.count == 1 ? messages[failures[0]].dropFirst(failure.count) : ""
    check(
        failures.count == 1 && failures[0] > clean && failures[0] < failed
            && messages[failures[0]].hasPrefix(failure)
            && (value == "<private>"
                ? text == "<private>" : text.contains(String(cString: strerror(ENOSPC)))),
        "only the failing unmount logs its write failure: \(failures.map { messages[$0] })")
}

// MARK: - A namespace that cannot make its objects

/// Whether the namespace's constructors below refuse, as a constructor that
/// cannot make its object would.
nonisolated(unsafe) private var refusingConstruction = false

/// The volume's namespace constructors (RotorFSFileObjects.io), of which an
/// identity's and a file's refuse while `refusingConstruction` is set.
private let refusingNamespace: RotorFSNamespaceIO = {
    var io = RotorFSFileObjects.io
    io.createIdentity = { context, remote, value in
        refusingConstruction ? nil : RotorFSFileObjects.io.createIdentity!(context, remote, value)
    }
    io.createFile = { identity, facts in
        refusingConstruction ? nil : RotorFSFileObjects.io.createFile!(identity, facts)
    }
    return io
}()

/// An operation the case runs on its own core's executor.
private final class CoreWork: @unchecked Sendable {
    let body: () -> Void
    let done = DispatchSemaphore(value: 0)
    init(_ body: @escaping () -> Void) { self.body = body }
}

/// FSKit's effects for a core the case makes itself, over the volume's own
/// file objects: an item's file, a file's record and identity, the case's
/// operations and the core's stop, and a packer that keeps the names it is
/// handed. Nothing else is asked of it.
private let caseVolumeIO = RotorFSVolumeIO(
    itemFile: { item in
        Unmanaged<NSObject>.fromOpaque(item!)._withUnsafeGuaranteedRef { object in
            guard let item = object as? RotorFSFileItem else { return RotorFSFileRef() }
            return RotorFSFileRef(
                object: Unmanaged.passUnretained(item.file).toOpaque(), identifier: item.file.identifier)
        }
    },
    run: { work in Unmanaged<CoreWork>.fromOpaque(work!)._withUnsafeGuaranteedRef { $0.body() } },
    complete: { work in
        Unmanaged<CoreWork>.fromOpaque(work!)._withUnsafeGuaranteedRef { _ = $0.done.signal() }
    },
    reject: { _, _ in fail("the case's operations are admitted") },
    visitItems: { _, _, _ in },
    reply: { stopped, _ in
        Unmanaged<DispatchSemaphore>.fromOpaque(stopped!).takeUnretainedValue().signal()
    },
    record: { file in
        Unmanaged<RotorFSFile>.fromOpaque(file!)._withUnsafeGuaranteedRef { $0.record }
    },
    cacheState: { _, _, _ in fail("the case revokes nothing") },
    readResult: { _, _ in fail("the case reads nothing") },
    readReply: { _, _, _ in fail("the case reads nothing") },
    report: {},
    reference: { file in
        guard let file else { return RotorFSFileRef() }
        return RotorFSFileRef(
            object: file,
            identifier: Unmanaged<RotorFSFile>.fromOpaque(file)._withUnsafeGuaranteedRef {
                $0.identifier
            })
    },
    pack: { packer, name, length, _, _, _ in
        Unmanaged<Box<[String]>>.fromOpaque(packer!)._withUnsafeGuaranteedRef {
            $0.value.append(String(decoding: UnsafeBufferPointer(start: name, count: length), as: UTF8.self))
        }
        return true
    },
    followChanges: { _ in fail("the case misses no name") },
    storedFailure: { _, _ in fail("the case reads nothing") },
    smallReads: { _ in fail("the case reads nothing") },
    followRemovals: { _ in false })

/// Runs `body` as an operation `core` admitted, on its executor, and waits
/// for its completion.
private func perform(_ core: OpaquePointer, _ body: @escaping () -> Void) {
    let work = CoreWork(body)
    withExtendedLifetime(work) {
        RotorFSVolumeSubmit(
            core, Unmanaged.passUnretained(work).toOpaque(), false,
            UInt32(RotorFSVolumeReadBarrierNone))
    }
    awaitSignal(work.done)
}

/// A creation whose file the namespace cannot make is EIO and publishes
/// nothing, and a listing whose entry's identity it cannot make is
/// EOVERFLOW, packs nothing and keeps no verifier; each name is found once
/// the namespace can make its objects again. The volume's own constructors
/// never refuse, so the case makes a core over a namespace table whose
/// constructors do, over the extension's reader and file objects.
private func refusedConstructionTests() {
    let reader = LocalReader()
    reader.hostFile("listed")
    let objects = RotorFSFileObjects()
    let native = NSObject()
    var facts: RotorFSFileFacts
    do { facts = try reader.rootFacts() } catch { fail("the reader stats its root: \(error)") }
    let owner = reader.rustOwner()
    let made = withUnsafePointer(to: caseVolumeIO) { io in
        withUnsafePointer(to: refusingNamespace) { namespace in
            RotorFSVolumeCreate(
                owner, Unmanaged.passUnretained(native).toOpaque(), io, false,
                RotorFSReaderWritable(owner), UInt64(RotorFSVolumeAdmissionSeconds) * 1_000_000_000,
                Unmanaged.passUnretained(objects).toOpaque(), namespace, &facts,
                FSItem.Identifier.rootDirectory.rawValue)
        }
    }
    guard let core = made else { fail("the case's core") }
    guard let top = RotorFSVolumeRoot(core) else { fail("the case's core has a root") }

    refusingConstruction = true
    let closes = reader.closes
    perform(core) {
        var value = RotorFSVolumeNameResult()
        let failure = withName(Array("made".utf8)) {
            RotorFSVolumeCreateItem(
                core, top, $0, UInt32(TLShareItemTypeFile), false, 0, RotorFSVolumeText(), &value)
        }
        check(
            failure.code == EIO && value.item == nil,
            "a creation whose file cannot be made is EIO and hands back no item")
        check(reader.closes == closes + 1, "a creation whose file cannot be made closes its handle")
        RotorFSVolumeNameResultRelease(&value)
        let packed = Box<[String]>([])
        var token: UInt64 = 0
        var lost: UnsafeMutableRawPointer?
        let listed = RotorFSVolumeEnumerate(
            core, top, 0, 0, true, Unmanaged.passUnretained(packed).toOpaque(), &lost, &token)
        check(
            listed.code == EOVERFLOW && packed.value.isEmpty && token == 0 && lost == nil,
            "a listing whose identities cannot be made is EOVERFLOW, packs nothing and keeps no verifier")
    }
    refusingConstruction = false
    check(fileSize(reader, "made") == 0, "the share made the file the refused creation asked for")
    perform(core) {
        let packed = Box<[String]>([])
        var token: UInt64 = 0
        var lost: UnsafeMutableRawPointer?
        let listed = RotorFSVolumeEnumerate(
            core, top, 0, 0, true, Unmanaged.passUnretained(packed).toOpaque(), &lost, &token)
        check(
            listed.code == 0 && token != 0 && lost == nil
                && Set(packed.value).isSuperset(of: ["listed", "made"]),
            "the listing after the refusals packs every name: \(packed.value)")
        var value = RotorFSVolumeNameResult()
        let failure = withName(Array("made".utf8)) { RotorFSVolumeLookup(core, top, $0, &lost, &value) }
        check(
            failure.code == 0 && value.item != nil && lost == nil,
            "the refused creation's name is found after it")
        RotorFSVolumeNameResultRelease(&value)
    }
    let stopped = DispatchSemaphore(value: 0)
    withExtendedLifetime(stopped) {
        RotorFSVolumeStop(core, Unmanaged.passUnretained(stopped).toOpaque())
        awaitSignal(stopped)
    }
    withExtendedLifetime(native) { RotorFSVolumeDestroy(core) }
}

@main
private enum RotorFSVolumeTests {
    static func main() {
        checkReplyGetters()
        keepReadWarmthOff()
        startBroker()
        guard
            let revokeMethod = class_getInstanceMethod(
                FSVolume.self,
                NSSelectorFromString("setCacheStateForItem:cacheMode:coherencyType:coherencyAction:")),
            let reclaimMethod = class_getInstanceMethod(
                FSItem.self, NSSelectorFromString("tryReclaimWithBlock:"))
        else { fail("FSKit's revoke and reclaim are there to replace") }
        let revokeIMP = imp_implementationWithBlock(setCacheState)
        let reclaimIMP = imp_implementationWithBlock(reclaim)
        let systemRevoke = method_setImplementation(revokeMethod, revokeIMP)
        let systemReclaim = method_setImplementation(reclaimMethod, reclaimIMP)
        nameRunAppGroup()
        // The removals switch reads off but in removalsTests: its ticks
        // would poll beside the polls the folder-change cases count.
        setRemovals(false)
        // The cases run in this order; naming some on the command line runs
        // those alone, as a mutation run of one behavior does.
        let cases: [(String, () -> Void)] = [
            ("productionReaderMountTests", productionReaderMountTests),
            ("performancePageTests", performancePageTests),
            ("telemetryTests", telemetryTests),
            ("interfaceContractTests", interfaceContractTests),
            ("cacheGrantTests", cacheGrantTests),
            ("handlerReplyTests", handlerReplyTests),
            ("unmountTests", unmountTests),
            ("refusedConstructionTests", refusedConstructionTests),
            ("caseSpellingTests", caseSpellingTests),
            ("normalizedMutationTests", normalizedMutationTests),
            ("nameBoundaryTests", nameBoundaryTests),
            ("mountCallbackTests", mountCallbackTests),
            ("symlinkAliasTests", symlinkAliasTests),
            ("namespaceTests", namespaceTests),
            ("mutationTests", mutationTests),
            ("renameOverAliasTests", renameOverAliasTests),
            ("snapshotTests", snapshotTests),
            ("namespacePublicationTests", namespacePublicationTests),
            ("directoryPackingTests", directoryPackingTests),
            ("writeTests", writeTests),
            ("scatteredWriteTests", scatteredWriteTests),
            ("backendOutcomeTests", backendOutcomeTests),
            ("closeSynchronizationTests", closeSynchronizationTests),
            ("creatingOpenTests", creatingOpenTests),
            ("closeDuringOutageTests", closeDuringOutageTests),
            ("writtenCloseDuringOutageTests", writtenCloseDuringOutageTests),
            ("synchronizedCloseDuringOutageTests", synchronizedCloseDuringOutageTests),
            ("unsentWriteCloseDuringOutageTests", unsentWriteCloseDuringOutageTests),
            ("resumedWrittenCloseTests", resumedWrittenCloseTests),
            ("backendSpaceTests", backendSpaceTests),
            ("sparseWriteTests", sparseWriteTests),
            ("readAdmissionTests", readAdmissionTests),
            ("readRangeAdmissionTests", readRangeAdmissionTests),
            ("readIntakeTests", readIntakeTests),
            ("readIntakeOrderTests", readIntakeOrderTests),
            ("smallReadsSwitchTests", smallReadsSwitchTests),
            ("refusedWriteAdmissionTests", refusedWriteAdmissionTests),
            ("emptyWriteAdmissionTests", emptyWriteAdmissionTests),
            ("coordinatorAdmissionTests", coordinatorAdmissionTests),
            ("coordinatorCompletionTests", coordinatorCompletionTests),
            ("coordinatorLifetimeTests", coordinatorLifetimeTests),
            ("revocationTests", revocationTests),
            ("revocationAheadOfStopTests", revocationAheadOfStopTests),
            ("writeReplyAheadOfStopTests", writeReplyAheadOfStopTests),
            ("readsBehindRevocationTests", readsBehindRevocationTests),
            ("failureAndReclaimTests", failureAndReclaimTests),
            ("lostItemTests", lostItemTests),
            ("removalsTests", removalsTests),
            ("failedSessionRootTests", failedSessionRootTests),
            ("resumeTests", resumeTests),
            ("handoverTests", handoverTests),
            ("deletedOpenFileHandoverTests", deletedOpenFileHandoverTests),
            ("resumeCredentialCustodyTests", resumeCredentialCustodyTests),
            ("tcpReadAheadRetirementTests", tcpReadAheadRetirementTests),
        ] + (hostFollowsFolderChanges ? [
            ("folderChangeTests", folderChangeTests),
            ("folderChangeSubtreeTests", folderChangeSubtreeTests),
            ("folderChangeOwnCreateTests", folderChangeOwnCreateTests),
            ("folderChangeUnsupportedTests", folderChangeUnsupportedTests),
            ("folderChangeTopLevelTests", folderChangeTopLevelTests),
            ("folderChangeFailureTests", folderChangeFailureTests),
            ("folderChangeResumeTests", folderChangeResumeTests),
            ("folderUpdatesSwitchTests", folderUpdatesSwitchTests),
            ("purgeAheadOfStopTests", purgeAheadOfStopTests),
        ] : [
            ("folderChangesOffBeforeMacOS272Tests", folderChangesOffBeforeMacOS272Tests),
        ])
        let selected = Set(CommandLine.arguments.dropFirst())
        let unknown = selected.subtracting(cases.map(\.0))
        check(unknown.isEmpty, "no case is named \(unknown.sorted())")
        for (name, run) in cases where selected.isEmpty || selected.contains(name) {
            autoreleasepool { run() }
        }
        method_setImplementation(revokeMethod, systemRevoke)
        method_setImplementation(reclaimMethod, systemReclaim)
        forgetRunAppGroup()
        checkReadWarmthStayedOff()
        removeTemporaryPaths()
        if selected.isEmpty {
            print(
                "RotorFSVolumeTests passed: production backend, aliases, stale parents, open "
                    + "metadata, snapshot eviction, write batching and failures")
        } else {
            print("RotorFSVolumeTests passed: \(selected.sorted().joined(separator: ", "))")
        }
    }
}
