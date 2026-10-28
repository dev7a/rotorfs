import ExtensionFoundation
import FSKit

@main
struct RotorFSFileSystemExtension: UnaryFileSystemExtension {
    var fileSystem: RotorFSUnaryFileSystem {
        RotorFSUnaryFileSystem()
    }
}
