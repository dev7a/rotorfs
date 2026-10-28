import Darwin
import Foundation

@main
private enum RotorFSPerformanceCounterReaderTests {
    static func main() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("rotorfs-counter-reader-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionID = UUID(uuidString: "00112233-4455-6677-8899-aabbccddeeff")!
        let valid = root.appendingPathComponent("valid")
        try page(sessionID: sessionID, read: 123, written: 456).write(to: valid)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: valid.path)
        let counter = try RotorFSPerformanceCounterReader.Source(
            path: valid.path).read()
        check(
            counter == RotorFSPerformanceCounterReader.Counter(
                sessionID: sessionID, readBytes: 123, writtenBytes: 456),
            "reader preserves the fixed counter page")

        let unsafe = root.appendingPathComponent("unsafe")
        try page(sessionID: sessionID, read: 1, written: 2).write(to: unsafe)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: unsafe.path)
        checkThrows(
            {
                _ = try RotorFSPerformanceCounterReader.Source(
                    path: unsafe.path).read()
            },
            "reader rejects group/world-readable counters")

        let wrongOwnerMode = root.appendingPathComponent("wrong-owner-mode")
        try page(sessionID: sessionID, read: 1, written: 2).write(to: wrongOwnerMode)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o400], ofItemAtPath: wrongOwnerMode.path)
        checkThrows(
            {
                _ = try RotorFSPerformanceCounterReader.Source(
                    path: wrongOwnerMode.path).read()
            },
            "reader requires the exact mode-0600 counter contract")

        let truncated = root.appendingPathComponent("truncated")
        try Data(repeating: 0, count: 8).write(to: truncated)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: truncated.path)
        checkThrows(
            {
                _ = try RotorFSPerformanceCounterReader.Source(
                    path: truncated.path).read()
            },
            "reader rejects a truncated page")

        print("RotorFSPerformanceCounterReaderTests passed")
    }

    private static func page(
        sessionID: UUID, read: UInt64, written: UInt64
    ) -> Data {
        var bytes = [UInt8](repeating: 0, count: 64)
        store(UInt64(0x5250_4654), width: 4, in: &bytes, at: 0)
        store(1, width: 4, in: &bytes, at: 4)
        store(64, width: 4, in: &bytes, at: 8)
        withUnsafeBytes(of: sessionID.uuid) { source in
            bytes.replaceSubrange(16..<32, with: source)
        }
        store(read, width: 8, in: &bytes, at: 32)
        store(written, width: 8, in: &bytes, at: 40)
        return Data(bytes)
    }

    private static func store(
        _ value: UInt64, width: Int, in bytes: inout [UInt8], at offset: Int
    ) {
        for index in 0..<width {
            bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (index * 8))
        }
    }

    private static func checkThrows(
        _ body: () throws -> Void, _ message: String
    ) {
        do {
            try body()
            fatalError("Failed: \(message)")
        } catch { }
    }

    private static func check(
        _ condition: @autoclosure () -> Bool, _ message: String
    ) {
        guard condition() else { fatalError("Failed: \(message)") }
    }
}
