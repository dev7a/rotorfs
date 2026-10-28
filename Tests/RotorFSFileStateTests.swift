import Darwin
import FSKit
import Foundation
import ObjectiveC
import RotorFSCore
import Synchronization

// The extension's file objects across the boundary they share with the Rust
// namespace (Extension/RotorFSFileState.swift): the namespace's factories
// hand out owned objects, an identity is weak in the namespace and lives as
// long as a file holds it, a file as long as an item does, and a file's Rust
// record goes exactly once, with its file. A record's failure is a Rust
// value (CoreRust/src/file_record_tests.rs), and the namespace releases each
// file it holds exactly once (CoreRust/src/namespace_tests.rs).

private func fail(_ message: String, line: UInt = #line) -> Never {
    fputs("FAIL: \(message) (RotorFSFileStateTests.swift:\(line))\n", stderr)
    abort()
}

private func check(_ value: Bool, _ message: @autoclosure () -> String, line: UInt = #line) {
    if !value { fail(message(), line: line) }
}

private typealias FreeFunction = @convention(c) (UnsafeMutableRawPointer?) -> Void
// RTLD_NEXT: the next image after this executable, the system library.
private let systemFree = unsafeBitCast(
    dlsym(UnsafeMutableRawPointer(bitPattern: -1), "free"), to: FreeFunction.self)
/// The allocation a case watches, and how many times it was freed.
private let watchedAllocation = Atomic<UInt>(0)
private let watchedFrees = Atomic<Int>(0)

/// free(3) for this executable and the Rust core linked into it; every other
/// image keeps the system's. A free of the watched allocation is counted, and
/// only its first is made.
@_cdecl("free")
func rotorFSFileStateTestFree(_ pointer: UnsafeMutableRawPointer?) {
    let watched = watchedAllocation.load(ordering: .sequentiallyConsistent)
    if let pointer, UInt(bitPattern: pointer) == watched,
        watchedFrees.add(1, ordering: .sequentiallyConsistent).newValue > 1
    {
        return
    }
    systemFree(pointer)
}

/// Watches the allocation at `pointer` from now on.
private func watchAllocation(_ pointer: OpaquePointer) {
    watchedFrees.store(0, ordering: .sequentiallyConsistent)
    watchedAllocation.store(
        UInt(bitPattern: UnsafeRawPointer(pointer)), ordering: .sequentiallyConsistent)
}

/// An object a factory handed out at +1.
private func owned<Object: AnyObject>(_ pointer: UnsafeMutableRawPointer?, as type: Object.Type)
    -> Object?
{
    pointer.map { Unmanaged<AnyObject>.fromOpaque($0).takeRetainedValue() as! Object }
}

private func unretained(_ object: AnyObject) -> UnsafeMutableRawPointer {
    Unmanaged.passUnretained(object).toOpaque()
}

private func nativeFileObjectLifetimeTests() {
    let objects = RotorFSFileObjects()
    let io = RotorFSFileObjects.io
    weak var weakIdentity: AnyObject?
    weak var weakFile: RotorFSFile?
    var item: RotorFSFileItem?
    autoreleasepool {
        let fileType = UInt32(TLShareItemTypeFile)
        guard
            let identity = owned(
                io.createIdentity(
                    unretained(objects), 100, RotorFSFileIdentity(identifier: 42, type: fileType)),
                as: AnyObject.self)
        else { fail("the namespace makes an identity") }
        weakIdentity = identity
        var facts = RotorFSFileFacts(
            identity: 100, parentIdentity: 1, size: 123, allocated: 456, type: fileType,
            mode: 0o640,
            uid: 501, gid: 20, links: 2, modifiedSeconds: -1_234_567,
            modifiedNanoseconds: 987_654_321)
        guard let file = owned(io.createFile(unretained(identity), &facts), as: RotorFSFile.self)
        else {
            fail("the namespace makes a file")
        }
        weakFile = file
        watchAllocation(file.record)
        item = owned(io.createItem(unretained(file)), as: RotorFSFileItem.self)
        check(
            item?.file === file && file.identifier == 42 && file.identity === identity
                && io.record(unretained(file)) == file.record,
            "the item holds the file, which holds its identity and its Rust record")
        let read = RotorFSFileRecordRead(file.record).facts
        check(
            read.identity == 100 && read.parentIdentity == 1 && read.size == 123
                && read.allocated == 456
                && read.type == fileType && read.mode == 0o640 && read.uid == 501 && read.gid == 20
                && read.links == 2 && read.modifiedSeconds == -1_234_567
                && read.modifiedNanoseconds == 987_654_321, "the record's facts")
        var value = RotorFSFileIdentity()
        let found = owned(io.lookupIdentity(unretained(objects), 100, &value), as: AnyObject.self)
        check(
            found === identity && value.identifier == 42 && value.type == fileType,
            "a lookup finds the identity")
        io.forgetIdentity(unretained(objects), 100)
        check(
            io.lookupIdentity(unretained(objects), 100, &value) == nil,
            "a forgotten identity is not found")
    }
    autoreleasepool {
        check(
            weakIdentity != nil && weakFile != nil && item?.file.identifier == 42,
            "the item holds its file and identity")
    }
    check(watchedFrees.load(ordering: .sequentiallyConsistent) == 0, "a live file keeps its record")
    item = nil
    autoreleasepool {
        check(weakIdentity == nil && weakFile == nil, "the file and identity go with the item")
    }
    check(
        watchedFrees.load(ordering: .sequentiallyConsistent) == 1,
        "the file's Rust record goes exactly once, with the file")
    watchedAllocation.store(0, ordering: .sequentiallyConsistent)
    autoreleasepool {
        let identity = owned(
            io.createIdentity(
                unretained(objects), 101,
                RotorFSFileIdentity(identifier: 43, type: UInt32(TLShareItemTypeDirectory))),
            as: AnyObject.self)
        weakIdentity = identity
    }
    autoreleasepool { check(weakIdentity == nil, "an identity no file holds goes") }
    var ignored = RotorFSFileIdentity()
    check(
        io.lookupIdentity(unretained(objects), 101, &ignored) == nil, "a gone identity is not found"
    )
}

@main
private enum RotorFSFileStateTests {
    static func main() {
        autoreleasepool {
            nativeFileObjectLifetimeTests()
        }
        print(
            "RotorFSFileStateTests passed: native factories, weak identities, file and item "
                + "lifetimes, a record's free"
        )
    }
}
