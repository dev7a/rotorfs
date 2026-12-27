import Foundation

/// What one run of the `rotorfs` command asks for, as its command line
/// spells it.
enum RotorFSCommandRequest: Equatable {
    case list(refresh: Bool, json: Bool)
    case connect(folder: String, from: String?, timeoutSeconds: UInt64)
    case eject(target: String, from: String?, force: Bool, timeoutSeconds: UInt64)
    case status(json: Bool)
    case help
    case version
}

/// The exit statuses the command's documentation lists.
enum RotorFSCommandExit: Int32 {
    case success = 0
    case failure = 1
    case usage = 2
    case serviceUnavailable = 3
    case busy = 4
    case notPermitted = 5
    case timedOut = 6
    case noMatch = 7
}

/// A command line the command does not accept, with the sentence that
/// says why.
struct RotorFSCommandUsageError: Error, Equatable {
    let message: String
}

enum RotorFSCommandArguments {
    static let connectTimeoutSeconds: UInt64 = 60
    static let ejectTimeoutSeconds: UInt64 = 30
    /// A day: a longer wait is a mistyped number, not a plan.
    static let longestTimeoutSeconds: UInt64 = 86_400

    static let synopsis = """
        Usage:
          rotorfs list [--refresh] [--json]
          rotorfs connect <folder> [--from <mac>] [--timeout <seconds>]
          rotorfs eject <folder> [--from <mac>] [--force] [--timeout <seconds>]
          rotorfs status [--json]
          rotorfs help
          rotorfs --version
        """

    static let usage = synopsis + """


        Commands:
          list      Show each paired Mac, the folders it shares, and which of
                    them are connected and where their volumes are.
                    --refresh asks each paired Mac for its current folders first.
          connect   Connect a folder and wait until its volume is mounted, then
                    print the volume's path. --from names the Mac when more than
                    one shares a folder with that name. --timeout sets how long
                    to wait, in seconds (60 unless set).
          eject     Eject a connected folder's volume. <folder> can also be the
                    volume's path. It names the processes that have files open
                    on the volume and stops, unless --force. --timeout sets how
                    long to wait for macOS, in seconds (30 unless set).
          status    Show the build of the background service and each saved
                    connection, with its state and where its volume is.
          --json    Print one JSON object on standard output.

        Exit status:
          0 success, 1 failure, 2 invalid command line, 3 background service
          not running or from a different build, 4 volume busy, 5 eject
          refused by macOS, 6 timed out, 7 no folder or more than one matches.
        """

    static func parse(_ arguments: [String]) throws -> RotorFSCommandRequest {
        guard let command = arguments.first else {
            throw RotorFSCommandUsageError(message: "Name a command.")
        }
        var options = Options(command: command, values: Array(arguments.dropFirst()))
        switch command {
        case "help", "--help", "-h":
            try options.finish(positionals: 0)
            return .help
        case "--version":
            try options.finish(positionals: 0)
            return .version
        case "list":
            let refresh = try options.flag("--refresh")
            let json = try options.flag("--json")
            try options.finish(positionals: 0)
            return .list(refresh: refresh, json: json)
        case "status":
            let json = try options.flag("--json")
            try options.finish(positionals: 0)
            return .status(json: json)
        case "connect":
            let from = try options.value("--from")
            let timeout = try options.timeout(default: connectTimeoutSeconds)
            let folder = try options.finish(positionals: 1)[0]
            return .connect(folder: folder, from: from, timeoutSeconds: timeout)
        case "eject":
            let from = try options.value("--from")
            let force = try options.flag("--force")
            let timeout = try options.timeout(default: ejectTimeoutSeconds)
            let target = try options.finish(positionals: 1)[0]
            return .eject(
                target: target, from: from, force: force,
                timeoutSeconds: timeout)
        default:
            throw RotorFSCommandUsageError(
                message: "Unknown command \u{201C}\(command)\u{201D}.")
        }
    }

    /// One command's words after its name. Each option is taken out as the
    /// command asks for it, so what is left is the positionals, plus any
    /// option the command does not know.
    private struct Options {
        let command: String
        var values: [String]

        init(command: String, values: [String]) {
            self.command = command
            // Everything after `--` is a positional, so a folder whose
            // name starts with a hyphen can still be named.
            if let end = values.firstIndex(of: "--") {
                self.values = Array(values[..<end])
                self.trailing = Array(values[values.index(after: end)...])
            } else {
                self.values = values
            }
        }

        private var trailing: [String] = []

        mutating func flag(_ name: String) throws -> Bool {
            let count = values.filter { $0 == name }.count
            guard count <= 1 else { throw repeated(name) }
            values.removeAll { $0 == name }
            return count == 1
        }

        mutating func value(_ name: String) throws -> String? {
            guard let index = values.firstIndex(of: name) else { return nil }
            guard values.filter({ $0 == name }).count == 1 else {
                throw repeated(name)
            }
            let next = values.index(after: index)
            guard next < values.endIndex, !values[next].hasPrefix("--") else {
                throw RotorFSCommandUsageError(
                    message: "\(name) needs a value.")
            }
            let value = values[next]
            values.removeSubrange(index...next)
            guard !value.isEmpty else {
                throw RotorFSCommandUsageError(
                    message: "\(name) needs a value.")
            }
            return value
        }

        mutating func timeout(default seconds: UInt64) throws -> UInt64 {
            guard let text = try value("--timeout") else { return seconds }
            guard text.allSatisfy(\.isASCII), text.allSatisfy(\.isNumber),
                  let value = UInt64(text), value > 0,
                  value <= RotorFSCommandArguments.longestTimeoutSeconds else {
                throw RotorFSCommandUsageError(
                    message: "--timeout takes a whole number of seconds from 1 to \(RotorFSCommandArguments.longestTimeoutSeconds).")
            }
            return value
        }

        /// The positionals, once every option the command knows has been
        /// taken out: exactly `count` of them, and no other option.
        @discardableResult
        func finish(positionals count: Int) throws -> [String] {
            if let unknown = values.first(where: { $0.hasPrefix("-") && $0 != "-" }) {
                throw RotorFSCommandUsageError(
                    message: "\(command) does not take \(unknown).")
            }
            let positionals = values + trailing
            guard positionals.count == count else {
                switch (count, positionals.count) {
                case (0, _):
                    throw RotorFSCommandUsageError(
                        message: "\(command) takes no folder.")
                case (_, 0):
                    throw RotorFSCommandUsageError(
                        message: "\(command) needs a folder.")
                default:
                    throw RotorFSCommandUsageError(
                        message: "\(command) takes one folder.")
                }
            }
            guard positionals.allSatisfy({ !$0.isEmpty }) else {
                throw RotorFSCommandUsageError(
                    message: "\(command) needs a folder.")
            }
            return positionals
        }

        private func repeated(_ name: String) -> RotorFSCommandUsageError {
            RotorFSCommandUsageError(message: "\(name) appears more than once.")
        }
    }

    /// What `--version` prints: the version and build the information
    /// property list embedded in the tool names, the same list that holds
    /// the build identifier the tool compares with the background
    /// service's.
    static func versionLine(info: [String: Any]?) -> String {
        guard let version = info?["CFBundleShortVersionString"] as? String,
              !version.isEmpty else {
            return "rotorfs development build"
        }
        guard let build = info?["CFBundleVersion"] as? String, !build.isEmpty
        else { return "rotorfs \(version)" }
        return "rotorfs \(version) (\(build))"
    }
}
