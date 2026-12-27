import Foundation

/// The `rotorfs` command: it reads its command line, runs the request
/// against the background service and the system, and exits with the
/// status the request ended with.
@main
enum RotorFSCommandMain {
    static func main() {
        let output = RotorFSCommandStandardOutput()
        let request: RotorFSCommandRequest
        do {
            request = try RotorFSCommandArguments.parse(
                Array(CommandLine.arguments.dropFirst()))
        } catch {
            let message = (error as? RotorFSCommandUsageError)?.message ??
                error.localizedDescription
            output.message("rotorfs: \(message)")
            output.message(RotorFSCommandArguments.synopsis)
            exit(RotorFSCommandExit.usage.rawValue)
        }
        // A working folder holds its volume, and one on the volume being
        // ejected would make it busy. No request reads a relative path.
        chdir("/")
        let stop = RotorFSCommandStop(output: output)
        let runner = RotorFSCommandRunner(
            makeService: {
                let teamIdentifier: String
                do {
                    teamIdentifier = try RotorFSCodeSigning.currentTeamIdentifier()
                } catch {
                    throw RotorFSCommandFailure(
                        exit: .failure,
                        message: "This copy of rotorfs is not signed as part of RotorFS, so it cannot reach the background service.")
                }
                let client = try RotorFSCommandServiceClient(
                    teamIdentifier: teamIdentifier)
                stop.cancelling(client)
                return client
            },
            clock: RotorFSCommandSystemClock(), output: output,
            mountTable: RotorFSCommandKernelMountTable(),
            processes: RotorFSCommandProcessLister(),
            unmounter: RotorFSCommandDiskArbitrationUnmounter(),
            waiter: RotorFSCommandThreadWaiter(),
            brokerRoot: {
                // The team the service's name is built from names the App
                // Group too. The home folder comes from the user database:
                // the command claims no App Group to ask Foundation with.
                guard let teamIdentifier =
                        try? RotorFSCodeSigning.currentTeamIdentifier(),
                      let entry = getpwuid(getuid()),
                      let home = entry.pointee.pw_dir else { return nil }
                return RotorFSCommandMountMatch.brokerRoot(
                    home: String(cString: home), teamIdentifier: teamIdentifier)
            },
            isAdvertised: { service in
                guard let teamIdentifier =
                        try? RotorFSCodeSigning.currentTeamIdentifier()
                else { return nil }
                return rotorFSMachServiceIsAdvertised(service(teamIdentifier))
            },
            versionLine: RotorFSCommandArguments.versionLine(
                info: Bundle.main.infoDictionary))
        let status = withExtendedLifetime(stop) { () -> RotorFSCommandExit in
            let status = runner.run(request)
            // A stop signal silenced the output and is ending the command.
            // Exiting with a status instead would tell a shell script that
            // the command handled the signal, and the script would go on.
            if output.isSilenced {
                while true { pause() }
            }
            return status
        }
        exit(status.rawValue)
    }
}

private final class RotorFSCommandSystemClock: RotorFSCommandClock {
    var nowNanoseconds: UInt64 { DispatchTime.now().uptimeNanoseconds }
    var date: Date { Date() }
    func pause() { Thread.sleep(forTimeInterval: 1) }
}

/// Control-C, a closed SSH session and a termination request cancel the
/// request in flight, so the service cancels it too, and then end the
/// command as the signal would have.
private final class RotorFSCommandStop: @unchecked Sendable {
    private let lock = NSLock()
    private var client: RotorFSCommandServiceClient?
    private var sources: [DispatchSourceSignal] = []

    init(output: RotorFSCommandStandardOutput) {
        let queue = DispatchQueue(label: "com.dev7a.RotorFS.command.stop")
        for number in [SIGINT, SIGHUP, SIGTERM] {
            // A signal the parent ignores stays ignored, as nohup and a
            // script's background job ask. A dispatch source sees a signal
            // even while it is ignored, so such a signal gets no source.
            var current = sigaction()
            if sigaction(number, nil, &current) == 0,
               unsafeBitCast(current.__sigaction_u.__sa_handler, to: Int.self) ==
                   unsafeBitCast(SIG_IGN, to: Int.self) {
                continue
            }
            let source = DispatchSource.makeSignalSource(
                signal: number, queue: queue)
            // Ignored, the signal reaches its dispatch source alone. It is
            // ignored only once the source watches for it, so a signal
            // that comes sooner still ends the command.
            source.setRegistrationHandler { signal(number, SIG_IGN) }
            source.setEventHandler { [weak self] in
                output.silence()
                self?.currentClient()?.cancel()
                signal(number, SIG_DFL)
                kill(getpid(), number)
            }
            source.resume()
            sources.append(source)
        }
    }

    func cancelling(_ client: RotorFSCommandServiceClient) {
        lock.lock()
        self.client = client
        lock.unlock()
    }

    private func currentClient() -> RotorFSCommandServiceClient? {
        lock.lock()
        defer { lock.unlock() }
        return client
    }
}
