import FSKit
import Foundation
import RotorFSCore

// The share volume's file objects, which its Rust namespace
// (CoreRust/src/namespace.rs) makes through RotorFSNamespaceIO and holds as
// object leases. An item holds its file and a file its identity; object state
// is independent of names and of the kernel's retention. The volume's
// condition protects every record, the namespace and the write buffer
// together.

/// The local identifier and type the volume gave a remote item. Its files
/// hold it and the identity map only weakly, so a remote item keeps its
/// identifier for as long as any file of it lives.
final class RotorFSItemIdentity: NSObject, @unchecked Sendable {
    let identifier: UInt64
    let type: UInt32

    init(_ value: RotorFSFileIdentity) {
        identifier = value.identifier
        type = value.type
    }
}

/// A file as the volume's namespace holds it: the owner of its Rust record
/// (CoreRust/src/file_record.rs), which the volume's core reads and writes
/// under its condition and which goes exactly once, with the file.
final class RotorFSFile: NSObject, @unchecked Sendable {
    let identity: RotorFSItemIdentity
    /// The Rust record, which this file destroys when it goes.
    let record: OpaquePointer

    var identifier: UInt64 { identity.identifier }

    init(identity: RotorFSItemIdentity, facts: RotorFSFileFacts) {
        let record: OpaquePointer = RotorFSFileRecordCreate()
        RotorFSFileRecordSetFacts(record, facts)
        self.identity = identity
        self.record = record
    }

    deinit { RotorFSFileRecordDestroy(record) }
}

/// The FSKit item of a file, which it holds.
final class RotorFSFileItem: FSItem, @unchecked Sendable {
    let file: RotorFSFile

    init(file: RotorFSFile) {
        self.file = file
        super.init()
    }
}

/// The volume's native side of its namespace: the identity map, which holds
/// each remote item's identity weakly, and the constructors of identities,
/// files and items. The namespace calls them under the volume's condition,
/// which guards the map.
final class RotorFSFileObjects: @unchecked Sendable {
    private let identities = NSMapTable<NSNumber, RotorFSItemIdentity>.strongToWeakObjects()

    /// The namespace's table. Every constructor returns its object at +1.
    static let io = RotorFSNamespaceIO(
        release: { object in Unmanaged<AnyObject>.fromOpaque(object!).release() },
        lookupIdentity: { context, remote, value in
            objects(context) { objects in
                guard let identity = objects.identities.object(forKey: NSNumber(value: remote)) else {
                    return nil
                }
                value!.pointee = RotorFSFileIdentity(
                    identifier: identity.identifier, type: identity.type)
                return Unmanaged.passRetained(identity).toOpaque()
            }
        },
        createIdentity: { context, remote, value in
            objects(context) { objects in
                let identity = RotorFSItemIdentity(value)
                objects.identities.setObject(identity, forKey: NSNumber(value: remote))
                return Unmanaged.passRetained(identity).toOpaque()
            }
        },
        forgetIdentity: { context, remote in
            objects(context) { $0.identities.removeObject(forKey: NSNumber(value: remote)) }
        },
        createFile: { identity, facts in
            let identity = Unmanaged<RotorFSItemIdentity>.fromOpaque(identity!).takeUnretainedValue()
            return Unmanaged.passRetained(RotorFSFile(identity: identity, facts: facts!.pointee))
                .toOpaque()
        },
        createItem: { file in
            let file = Unmanaged<RotorFSFile>.fromOpaque(file!).takeUnretainedValue()
            return Unmanaged.passRetained(RotorFSFileItem(file: file)).toOpaque()
        },
        record: { file in
            Unmanaged<RotorFSFile>.fromOpaque(file!)._withUnsafeGuaranteedRef { $0.record }
        })

    /// The objects `context` names, borrowed for `body`.
    private static func objects<Result>(
        _ context: UnsafeMutableRawPointer?, _ body: (RotorFSFileObjects) -> Result
    ) -> Result {
        Unmanaged<RotorFSFileObjects>.fromOpaque(context!)._withUnsafeGuaranteedRef(body)
    }
}
