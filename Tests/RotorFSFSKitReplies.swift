import FSKit
import Foundation

// The FSKit suites' view of FSKit past its SDK: the getters of the reply
// objects the volumes build, and a real read buffer from the class's own
// factory. FSKit's reply objects keep what they were made from in properties
// that the macOS 27 runtime declares and the SDK headers do not, so Swift can
// read a reply a volume built without replacing the initializer that built
// it. Each getter here sends its selector to the object through an
// Objective-C protocol that declares it, which the object answers without
// conforming to; each suite checks at launch, through
// missingFSKitReplyGetters(), that every one of them is there.

@objc private protocol ActivateReply {
    var rootItem: FSItem { get }
}
@objc private protocol LookupReply {
    var foundItem: FSItem { get }
    var itemName: FSFileName { get }
    var itemAttributes: FSItem.Attributes? { get }
}
@objc private protocol CreateReply {
    var createdItem: FSItem { get }
    var createdItemName: FSFileName { get }
    var createdItemAttributes: FSItem.Attributes { get }
    var directoryAttributes: FSItem.Attributes { get }
}
@objc private protocol RemoveReply {
    var itemAttributes: FSItem.Attributes { get }
    var directoryAttributes: FSItem.Attributes { get }
}
@objc private protocol RenameReply {
    var updatedName: FSFileName { get }
    var renamedItemAttributes: FSItem.Attributes { get }
    var sourceDirectoryAttributes: FSItem.Attributes { get }
    var destinationDirectoryAttributes: FSItem.Attributes { get }
    var overItemAttributes: FSItem.Attributes? { get }
}
@objc private protocol SymlinkReply {
    var contents: FSFileName { get }
    var attributes: FSItem.Attributes { get }
}
@objc private protocol AttributesReply {
    var attributes: FSItem.Attributes { get }
}
@objc private protocol EnumerateReply {
    var currentVerifier: FSDirectoryVerifier { get }
}
@objc private protocol CoherencyReply {
    var grantedCoherency: FSVolume.KernelCacheCoherencyType { get }
}
@objc private protocol ReadReply {
    var actuallyRead: Int { get }
    var attributes: FSItem.Attributes? { get }
}
@objc private protocol WriteReply {
    var actuallyWritten: Int { get }
    var attributes: FSItem.Attributes? { get }
}
@objc private protocol BufferFactory {
    @objc(dataWithLength:) func buffer(length: UInt) -> FSMutableFileDataBuffer?
}

/// `object` as the protocol that declares the getters it answers. An
/// Objective-C protocol's value is the object pointer itself.
private func reply<Reply>(_ object: AnyObject, as _: Reply.Type) -> Reply {
    unsafeBitCast(object, to: Reply.self)
}

extension FSActivateResult {
    var rootItem: FSItem { reply(self, as: ActivateReply.self).rootItem }
}
extension FSLookupItemResult {
    var foundItem: FSItem { reply(self, as: LookupReply.self).foundItem }
    var itemName: FSFileName { reply(self, as: LookupReply.self).itemName }
    var itemAttributes: FSItem.Attributes? { reply(self, as: LookupReply.self).itemAttributes }
}
extension FSCreateItemResult {
    var createdItem: FSItem { reply(self, as: CreateReply.self).createdItem }
    var createdItemName: FSFileName { reply(self, as: CreateReply.self).createdItemName }
    var createdItemAttributes: FSItem.Attributes {
        reply(self, as: CreateReply.self).createdItemAttributes
    }
    var directoryAttributes: FSItem.Attributes {
        reply(self, as: CreateReply.self).directoryAttributes
    }
}
extension FSRemoveItemResult {
    var itemAttributes: FSItem.Attributes { reply(self, as: RemoveReply.self).itemAttributes }
    var directoryAttributes: FSItem.Attributes {
        reply(self, as: RemoveReply.self).directoryAttributes
    }
}
extension FSRenameItemResult {
    var updatedName: FSFileName { reply(self, as: RenameReply.self).updatedName }
    var renamedItemAttributes: FSItem.Attributes {
        reply(self, as: RenameReply.self).renamedItemAttributes
    }
    var sourceDirectoryAttributes: FSItem.Attributes {
        reply(self, as: RenameReply.self).sourceDirectoryAttributes
    }
    var destinationDirectoryAttributes: FSItem.Attributes {
        reply(self, as: RenameReply.self).destinationDirectoryAttributes
    }
    var overItemAttributes: FSItem.Attributes? {
        reply(self, as: RenameReply.self).overItemAttributes
    }
}
extension FSReadSymlinkResult {
    var contents: FSFileName { reply(self, as: SymlinkReply.self).contents }
    var attributes: FSItem.Attributes { reply(self, as: SymlinkReply.self).attributes }
}
extension FSGetAttributesResult {
    var attributes: FSItem.Attributes { reply(self, as: AttributesReply.self).attributes }
}
extension FSEnumerateDirectoryResult {
    var currentVerifier: FSDirectoryVerifier {
        reply(self, as: EnumerateReply.self).currentVerifier
    }
}
extension FSOpenItemResult {
    var grantedCoherency: FSVolume.KernelCacheCoherencyType {
        reply(self, as: CoherencyReply.self).grantedCoherency
    }
}
extension FSUpgradeItemResult {
    var grantedCoherency: FSVolume.KernelCacheCoherencyType {
        reply(self, as: CoherencyReply.self).grantedCoherency
    }
}
extension FSReadFileResult {
    var actuallyRead: Int { reply(self, as: ReadReply.self).actuallyRead }
    var attributes: FSItem.Attributes? { reply(self, as: ReadReply.self).attributes }
}
extension FSWriteFileResult {
    var actuallyWritten: Int { reply(self, as: WriteReply.self).actuallyWritten }
    var attributes: FSItem.Attributes? { reply(self, as: WriteReply.self).attributes }
}

extension FSMutableFileDataBuffer {
    /// A real read buffer, from the class's own factory, so a read fills it
    /// through whichever accessor the volume uses: -mutableBytes, or
    /// -withMutableBytes: behind Swift's withUnsafeMutableBytes.
    static func testBuffer(length: UInt) -> FSMutableFileDataBuffer? {
        reply(FSMutableFileDataBuffer.self, as: BufferFactory.self).buffer(length: length)
    }
}

/// Whether every getter above, and the buffer factory, is on this macOS's
/// classes: the selector each sends, by class, for each one that is not.
func missingFSKitReplyGetters() -> [String] {
    let getters: [(AnyClass, [String])] = [
        (FSActivateResult.self, ["rootItem"]),
        (FSLookupItemResult.self, ["foundItem", "itemName", "itemAttributes"]),
        (
            FSCreateItemResult.self,
            ["createdItem", "createdItemName", "createdItemAttributes", "directoryAttributes"]
        ),
        (FSRemoveItemResult.self, ["itemAttributes", "directoryAttributes"]),
        (
            FSRenameItemResult.self,
            [
                "updatedName", "renamedItemAttributes", "sourceDirectoryAttributes",
                "destinationDirectoryAttributes", "overItemAttributes",
            ]
        ),
        (FSReadSymlinkResult.self, ["contents", "attributes"]),
        (FSGetAttributesResult.self, ["attributes"]),
        (FSEnumerateDirectoryResult.self, ["currentVerifier"]),
        (FSOpenItemResult.self, ["grantedCoherency"]),
        (FSUpgradeItemResult.self, ["grantedCoherency"]),
        (FSReadFileResult.self, ["actuallyRead", "attributes"]),
        (FSWriteFileResult.self, ["actuallyWritten", "attributes"]),
    ]
    var missing: [String] = []
    for (owner, names): (AnyClass, [String]) in getters {
        for name in names
        where class_getInstanceMethod(owner, NSSelectorFromString(name)) == nil {
            missing.append("-[\(NSStringFromClass(owner)) \(name)]")
        }
    }
    if class_getClassMethod(FSMutableFileDataBuffer.self, NSSelectorFromString("dataWithLength:"))
        == nil
    {
        missing.append("+[FSMutableFileDataBuffer dataWithLength:]")
    }
    return missing
}
