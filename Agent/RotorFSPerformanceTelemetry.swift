import Foundation
import RotorFSCore

enum RotorFSPerformanceCounterReader {
    struct Counter: Equatable {
        let sessionID: UUID
        let readBytes: UInt64
        let writtenBytes: UInt64
    }

    final class Source {
        private var reader = RotorFSTelemetryReader(
            descriptor: -1, page: nil)

        init(path: String) throws {
            guard path.hasPrefix("/"), !path.contains("\0") else {
                throw POSIXError(.EINVAL)
            }
            let result = path.withCString {
                RotorFSTelemetryReaderOpen($0, &reader)
            }
            guard result == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO)
            }
        }

        deinit {
            RotorFSTelemetryReaderClose(&reader)
        }

        func read() throws -> Counter {
            var sessionBytes = [UInt8](repeating: 0, count: 16)
            var readBytes: UInt64 = 0
            var writtenBytes: UInt64 = 0
            let result = sessionBytes.withUnsafeMutableBufferPointer { buffer in
                RotorFSTelemetryReaderRead(
                    &reader, buffer.baseAddress!,
                    &readBytes, &writtenBytes)
            }
            guard result == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO)
            }
            guard let sessionID = uuid(sessionBytes[...]) else {
                throw POSIXError(.EPROTO)
            }
            return Counter(
                sessionID: sessionID,
                readBytes: readBytes,
                writtenBytes: writtenBytes)
        }
    }

    private static func uuid(_ bytes: ArraySlice<UInt8>) -> UUID? {
        let hexadecimal = bytes.map { String(format: "%02x", $0) }.joined()
        let sections = [
            String(hexadecimal.prefix(8)),
            String(hexadecimal.dropFirst(8).prefix(4)),
            String(hexadecimal.dropFirst(12).prefix(4)),
            String(hexadecimal.dropFirst(16).prefix(4)),
            String(hexadecimal.dropFirst(20)),
        ]
        return UUID(uuidString: sections.joined(separator: "-"))
    }
}
