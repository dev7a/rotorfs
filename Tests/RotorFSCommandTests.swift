import DiskArbitration
import Foundation

// The `rotorfs` command's own logic, with the background service, the
// kernel's mount table, the process list, the wait for the open-file
// check, Disk Arbitration, the clock and the writes to standard output and
// standard error replaced by fakes: the command
// line, folder matching, connect's paths, the eject decision for each mount
// table case and each Disk Arbitration result, the JSON documents, the
// text written to a terminal and to a pipe, the output silenced while a
// write waits, and the exit statuses.
@main
private enum RotorFSCommandTests {
    static func main() throws {
        checkExitStatuses()
        checkArguments()
        checkVersionLine()
        checkPaths()
        checkMatching()
        try checkList()
        checkListRefresh()
        checkListWithoutPairings()
        try checkStatus()
        checkServiceFailures()
        checkConnectStartsSavedConnection()
        checkConnectLeavesReadyFolder()
        checkConnectReconnectsInterruptedVolume()
        checkConnectSharesCatalogFolder()
        checkConnectWaitsBehindStartingConnection()
        checkConnectWatchesFolderStartedMeanwhile()
        checkConnectFailures()
        checkConnectTimeouts()
        checkConnectAmbiguity()
        checkConnectRefreshesFolderLists()
        checkConnectStillMounted()
        checkConnectFinderSentences()
        checkHintArguments()
        checkConnectDeadlineBeforeRequest()
        try checkVolumeAwaitingAccess()
        try checkTerminalText()
        checkStandardOutput()
        checkMountMatch()
        checkEject()
        checkEjectMountTableCases()
        checkEjectOtherUsersVolumes()
        checkEjectHolders()
        checkEjectCheckDeadline()
        checkEjectRereadsMountTable()
        checkEjectDissents()
        checkEjectConfirmation()
        checkEjectOtherOutcomes()
        checkEjectTargets()
        checkDissentMapping()
        print("RotorFSCommandTests passed")
    }

    // MARK: Command line

    private static func checkExitStatuses() {
        let statuses: [(RotorFSCommandExit, Int32)] = [
            (.success, 0), (.failure, 1), (.usage, 2),
            (.serviceUnavailable, 3), (.busy, 4), (.notPermitted, 5),
            (.timedOut, 6), (.noMatch, 7),
        ]
        for (exit, value) in statuses {
            check(exit.rawValue == value, "\(exit) exits with \(value)")
        }
    }

    private static func checkArguments() {
        func parsed(_ words: [String]) -> RotorFSCommandRequest? {
            try? RotorFSCommandArguments.parse(words)
        }
        func refusal(_ words: [String]) -> String? {
            do {
                _ = try RotorFSCommandArguments.parse(words)
                return nil
            } catch let error as RotorFSCommandUsageError {
                return error.message
            } catch {
                return "unexpected \(error)"
            }
        }
        check(parsed(["help"]) == .help, "help")
        check(parsed(["--help"]) == .help, "--help")
        check(parsed(["-h"]) == .help, "-h")
        check(parsed(["--version"]) == .version, "--version")
        check(parsed(["list"]) == .list(refresh: false, json: false), "list")
        check(
            parsed(["list", "--json", "--refresh"]) ==
                .list(refresh: true, json: true),
            "list takes its options in any order")
        check(parsed(["status"]) == .status(json: false), "status")
        check(parsed(["status", "--json"]) == .status(json: true), "status --json")
        check(
            parsed(["connect", "Projects"]) ==
                .connect(folder: "Projects", from: nil, timeoutSeconds: 60),
            "connect waits 60 seconds unless told")
        check(
            parsed(["connect", "--timeout", "5", "Projects", "--from", "Mac mini"]) ==
                .connect(folder: "Projects", from: "Mac mini", timeoutSeconds: 5),
            "connect takes its options before and after the folder")
        check(
            parsed(["connect", "--", "-odd name"]) ==
                .connect(folder: "-odd name", from: nil, timeoutSeconds: 60),
            "a folder after -- may start with a hyphen")
        check(
            parsed(["eject", "/Volumes/Projects"]) ==
                .eject(target: "/Volumes/Projects", from: nil, force: false,
                       timeoutSeconds: 30),
            "eject waits 30 seconds unless told")
        check(
            parsed(["eject", "Projects", "--force", "--from", "Studio",
                    "--timeout", "86400"]) ==
                .eject(target: "Projects", from: "Studio", force: true,
                       timeoutSeconds: 86_400),
            "eject takes --force, --from and the longest timeout")

        check(refusal([]) == "Name a command.", "no command")
        check(refusal(["mount", "Projects"]) == "Unknown command \u{201C}mount\u{201D}.",
              "an unknown command")
        check(refusal(["connect"]) == "connect needs a folder.", "connect needs a folder")
        check(refusal(["connect", "a", "b"]) == "connect takes one folder.",
              "connect takes one folder")
        check(refusal(["eject"]) == "eject needs a folder.", "eject needs a folder")
        check(refusal(["list", "Projects"]) == "list takes no folder.", "list takes no folder")
        check(refusal(["help", "connect"]) == "help takes no folder.",
              "help takes nothing")
        check(refusal(["list", "--force"]) == "list does not take --force.",
              "list refuses an option of eject")
        check(refusal(["status", "--refresh"]) == "status does not take --refresh.",
              "status refuses an option of list")
        check(refusal(["connect", "Projects", "--force"]) == "connect does not take --force.",
              "connect refuses --force")
        check(refusal(["connect", "Projects", "-x"]) == "connect does not take -x.",
              "a short option is refused")
        check(refusal(["list", "--json", "--json"]) == "--json appears more than once.",
              "a repeated flag")
        check(refusal(["connect", "Projects", "--from", "a", "--from", "b"]) ==
                "--from appears more than once.", "a repeated option")
        check(refusal(["connect", "Projects", "--from"]) == "--from needs a value.",
              "--from at the end")
        check(refusal(["connect", "Projects", "--from", "--timeout", "3"]) ==
                "--from needs a value.", "--from does not take an option as its value")
        let timeoutRefusal =
            "--timeout takes a whole number of seconds from 1 to 86400."
        for value in ["0", "-1", "1.5", "abc", "86401", "", "١٢"] {
            check(refusal(["connect", "Projects", "--timeout", value]) ==
                    (value.isEmpty ? "--timeout needs a value." : timeoutRefusal),
                  "--timeout \(value) is refused")
        }
        for line in [
            "rotorfs list [--refresh] [--json]",
            "rotorfs connect <folder> [--from <mac>] [--timeout <seconds>]",
            "rotorfs eject <folder> [--from <mac>] [--force] [--timeout <seconds>]",
            "rotorfs status [--json]", "rotorfs help", "rotorfs --version",
        ] {
            check(RotorFSCommandArguments.synopsis.contains(line),
                  "the synopsis lists \(line)")
            check(RotorFSCommandArguments.usage.contains(line),
                  "the usage lists \(line)")
        }
        check(RotorFSCommandArguments.usage.contains("7 no folder or more than one matches"),
              "the usage lists the exit statuses")
    }

    private static func checkVersionLine() {
        check(RotorFSCommandArguments.versionLine(info: nil) ==
                "rotorfs development build", "a tool with no information list")
        check(RotorFSCommandArguments.versionLine(
                info: ["CFBundleShortVersionString": "0.1.0"]) == "rotorfs 0.1.0",
              "a version without a build")
        check(RotorFSCommandArguments.versionLine(info: [
                "CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "172",
              ]) == "rotorfs 0.1.0 (172)", "a version and its build")
    }

    private static func checkPaths() {
        for (path, expected) in [
            ("/Volumes/Projects/", "/Volumes/Projects"), ("//Volumes//Projects", "/Volumes/Projects"),
            ("/Volumes/./Projects", "/Volumes/Projects"), ("/", "/"),
            ("/Volumes/Projects 1", "/Volumes/Projects 1"),
        ] {
            check(RotorFSCommandPath.normalized(path) == expected,
                  "\(path) is spelled \(expected)")
        }
    }

    // MARK: Folders

    private static func checkMatching() {
        let studio = UUID(), mini = UUID()
        let studioProjects = UUID(), miniProjects = UUID(), media = UUID(), lower = UUID()
        let saved = UUID()
        let status = serviceStatus(
            peers: [
                peer(studio, "Studio", shares: [
                    share(studioProjects, "Projects"), share(media, "Media"),
                    share(lower, "notes"),
                ]),
                peer(mini, "Mac mini", shares: [
                    share(miniProjects, "Projects"), share(UUID(), "Notes"),
                ]),
            ],
            connections: [
                connection(saved, trust: studio, share: media, name: "Movies",
                           mac: "Studio"),
            ])
        let macs = RotorFSCommandInventory.macs(in: status)
        let folders = macs.flatMap(\.folders)
        check(folders.count == 5,
              "a catalog folder and its saved connection are one folder")
        func find(_ name: String, _ mac: String? = nil) -> Result<RotorFSCommandFolder, RotorFSCommandFailure> {
            do {
                return .success(try RotorFSCommandInventory.match(
                    name, from: mac, in: folders, unmatched: "none"))
            } catch let failure as RotorFSCommandFailure {
                return .failure(failure)
            } catch {
                fatalError("unexpected \(error)")
            }
        }
        guard case .failure(let ambiguous) = find("Projects") else {
            fatalError("Failed: two Mac computers sharing Projects is ambiguous")
        }
        check(ambiguous.exit == .noMatch, "ambiguity exits 7")
        check(ambiguous.message ==
                "More than one folder is named \u{201C}Projects\u{201D}. Name its Mac with --from:",
              "ambiguity asks for --from")
        check(ambiguous.details == ["  Projects from Studio", "  Projects from Mac mini"],
              "ambiguity lists each candidate with its Mac")
        guard case .success(let fromMini) = find("Projects", "Mac mini") else {
            fatalError("Failed: --from picks the folder of one Mac")
        }
        check(fromMini.shareID == miniProjects && fromMini.macID == mini,
              "--from picks the folder of the Mac it names")
        guard case .success(let anyCase) = find("Projects", "mac MINI") else {
            fatalError("Failed: --from ignores case")
        }
        check(anyCase.shareID == miniProjects, "--from matches without case")
        guard case .failure(let noMac) = find("Projects", "Laptop") else {
            fatalError("Failed: an unknown Mac is refused")
        }
        check(noMac.exit == .noMatch &&
                noMac.message.contains("\u{201C}Laptop\u{201D}"),
              "an unknown Mac exits 7 and names it")
        guard case .failure(let none) = find("Pictures") else {
            fatalError("Failed: an unknown folder is refused")
        }
        check(none.exit == .noMatch && none.message == "none",
              "an unknown folder exits 7 with the caller's sentence")
        guard case .success(let exact) = find("notes") else {
            fatalError("Failed: an exact name wins over one in another case")
        }
        check(exact.shareID == lower, "an exact name wins over another case")
        guard case .failure(let folded) = find("NOTES") else {
            fatalError("Failed: names in another case can be ambiguous")
        }
        check(folded.details.count == 2, "a name in another case matches both")
        guard case .success(let renamed) = find("Movies") else {
            fatalError("Failed: a saved connection's own name finds it")
        }
        check(renamed.shareID == media && renamed.name == "Media" &&
                renamed.connection?.connection.id == saved,
              "a folder answers to its saved connection's name too")
        check(RotorFSCommandInventory.candidates("Projects", from: nil, in: folders).count == 2 &&
                RotorFSCommandInventory.candidates("Pictures", from: nil, in: folders).isEmpty &&
                RotorFSCommandInventory.candidates("Projects", from: "Laptop", in: folders).isEmpty &&
                RotorFSCommandInventory.candidates("projects", from: "mac mini", in: folders)
                    .map(\.shareID) == [miniProjects],
              "the candidates are what match picks from, and none for an unknown folder or Mac")
    }

    private static func checkList() throws {
        let studio = UUID(), mini = UUID(), laptop = UUID()
        let projects = UUID(), documents = UUID(), mediaShare = UUID(), oldShare = UUID()
        let projectsConnection = UUID(), oldConnection = UUID(), downloads = UUID()
        let status = serviceStatus(
            peers: [
                peer(studio, "Studio", shares: [
                    share(projects, "Projects"), share(documents, "Documents"),
                    share(mediaShare, "Media", available: false),
                ]),
                peer(mini, "Mac mini", shares: nil),
                peer(laptop, "Laptop", shares: [], state: .revoked),
            ],
            connections: [
                connection(projectsConnection, trust: studio, share: projects, name: "Projects",
                           mac: "Studio", state: .running, mounted: true,
                           mountPath: "/Volumes/Projects"),
                connection(oldConnection, trust: studio, share: oldShare,
                           name: "Old", mac: "Studio"),
                connection(downloads, trust: laptop, share: UUID(),
                           name: "Downloads", mac: "Laptop", state: .stopped,
                           mounted: true, mountPath: "/Volumes/Downloads"),
            ])
        let harness = Harness(FakeService([status]))
        check(harness.run(.list(refresh: false, json: false)) == .success,
              "list succeeds")
        func spaces(_ count: Int) -> String { String(repeating: " ", count: count) }
        check(harness.output.results == [
            "Studio (folders listed 5 minutes ago)",
            "  Projects" + spaces(3) + "connected" + spaces(6) + "/Volumes/Projects",
            "  Documents  not connected",
            "  Media" + spaces(6) + "unavailable",
            "  Old" + spaces(8) + "not shared",
            "Mac mini (no folder list yet)",
            "  No folders.",
            "Laptop (not paired)",
            "  Downloads  mounted" + spaces(8) + "/Volumes/Downloads",
        ], "list shows each Mac, its folders, their states and volumes: \(harness.output.results)")
        check(harness.output.messages.isEmpty, "list writes no message")
        check(harness.service.calls == ["status"], "list reads the status once")

        let json = Harness(FakeService([status]))
        check(json.run(.list(refresh: false, json: true)) == .success,
              "list --json succeeds")
        check(json.output.results.count == 1, "list --json prints one object")
        let document = try object(json.output.results[0])
        guard let macs = document["macs"] as? [[String: Any]], macs.count == 3 else {
            fatalError("Failed: list --json holds the three Mac computers")
        }
        check(Set(document.keys) == ["macs"], "the list document holds macs")
        check(Set(macs[0].keys) ==
                ["id", "name", "paired", "foldersListedAt", "folders"],
              "a paired Mac with a folder list: \(macs[0].keys.sorted())")
        check(macs[0]["id"] as? String == studio.uuidString &&
                macs[0]["name"] as? String == "Studio" &&
                macs[0]["paired"] as? Bool == true &&
                macs[0]["foldersListedAt"] as? String == "2026-12-20T10:00:00Z",
              "the identifier, name, pairing and list time of a Mac")
        check(macs[1]["foldersListedAt"] == nil, "a Mac with no folder list")
        check(macs[2]["paired"] as? Bool == false &&
                macs[2]["name"] as? String == "Laptop",
              "saved connections of a Mac that is not paired")
        guard let folders = macs[0]["folders"] as? [[String: Any]],
              folders.count == 4 else {
            fatalError("Failed: Studio's four folders")
        }
        check(Set(folders[0].keys) ==
                ["name", "shareID", "connectionID", "state", "mountPath", "access"],
              "a connected folder: \(folders[0].keys.sorted())")
        check(folders[0]["state"] as? String == "connected" &&
                folders[0]["mountPath"] as? String == "/Volumes/Projects" &&
                folders[0]["connectionID"] as? String == projectsConnection.uuidString &&
                folders[0]["shareID"] as? String == projects.uuidString &&
                folders[0]["access"] as? String == "read_write",
              "a connected folder's state, volume and identifiers")
        check(Set(folders[1].keys) == ["name", "shareID", "state", "access"] &&
                folders[1]["state"] as? String == "not_connected",
              "a folder with no saved connection")
        check(folders[2]["state"] as? String == "unavailable" &&
                folders[2]["detail"] as? String ==
                    "The other Mac isn't sharing it right now.",
              "an unavailable folder carries its reason")
        check(folders[3]["state"] as? String == "not_shared",
              "a saved connection its Mac does not list")
    }

    private static func checkListRefresh() {
        let studio = UUID(), mini = UUID(), gone = UUID(), projects = UUID()
        let before = serviceStatus(
            peers: [
                peer(studio, "Studio", shares: nil),
                peer(mini, "Mac mini", shares: nil),
                peer(gone, "Laptop", shares: nil, state: .revoked),
            ], connections: [])
        let after = serviceStatus(
            peers: [
                peer(studio, "Studio", shares: nil),
                peer(mini, "Mac mini", shares: [share(projects, "Projects")]),
            ], connections: [])
        let service = FakeService([before, after])
        service.browseAnswers[studio] = .failure(.refused(RotorFSCommandError(
            code: "peer_control", step: "peer_browse",
            message: "Peer-control transport failed: ECONNRESET 10.0.0.7",
            recovery: "")))
        service.browseAnswers[mini] = .success([share(projects, "Projects")])
        let harness = Harness(service)
        check(harness.run(.list(refresh: true, json: false)) == .success,
              "a refresh that fails for one Mac still lists")
        check(service.calls == [
            "status", "browse \(studio) 40", "browse \(mini) 40", "status",
        ], "--refresh asks each paired Mac, then reads the saved lists: \(service.calls)")
        check(harness.output.messages == [
            "Could not refresh the folders of Studio.",
            "rotorfs: The connection to the other Mac failed. (RFS-350)",
        ], "a refused refresh is shown as the catalog shows it: \(harness.output.messages)")
        check(!(harness.output.messages + harness.output.results)
                .joined().contains("10.0.0.7"),
              "the service's raw diagnostic is not shown")
        check(harness.output.results.contains("  Projects  not connected"),
              "the refreshed list is shown")

        let lost = FakeService([before])
        lost.browseAnswers[studio] = .failure(.unavailable)
        let lostHarness = Harness(lost)
        check(lostHarness.run(.list(refresh: true, json: false)) ==
                .serviceUnavailable,
              "a service that goes away during a refresh exits 3")
    }

    private static func checkListWithoutPairings() {
        let trust = UUID()
        let status = serviceStatus(peers: nil, connections: [
            connection(UUID(), trust: trust, share: UUID(), name: "Projects",
                       mac: "Studio"),
        ])
        let harness = Harness(FakeService([status]))
        check(harness.run(.list(refresh: false, json: false)) == .success,
              "list succeeds without the pairings")
        check(harness.output.messages == [
            "rotorfs: \(RotorFSReportCode.rfs107.message) (RFS-107)",
        ], "list says it cannot read the pairings")
        check(harness.output.results == ["Studio", "  Projects  not connected"],
              "saved connections are listed without a pairing note")

        let empty = Harness(FakeService([serviceStatus(peers: [], connections: [])]))
        check(empty.run(.list(refresh: false, json: false)) == .success,
              "an empty list succeeds")
        check(empty.output.results.isEmpty && empty.output.messages == [
            "No Mac is paired with this one. Pair them in the RotorFS app.",
        ], "an empty list says so on standard error")
    }

    private static func checkStatus() throws {
        let studio = UUID(), projects = UUID(), projectsConnection = UUID()
        let status = serviceStatus(
            peers: [peer(studio, "Studio", shares: [share(projects, "Projects"), share(UUID(), "Documents")])],
            connections: [
                connection(projectsConnection, trust: studio, share: projects, name: "Projects",
                           mac: "Studio", state: .running, mounted: true,
                           mountPath: "/Volumes/Projects"),
            ])
        let harness = Harness(FakeService([status]))
        check(harness.run(.status(json: false)) == .success, "status succeeds")
        check(harness.output.results == [
            "Background service: running, build Release-test-171",
            "Connections:",
            "  Projects from Studio  connected  /Volumes/Projects",
        ], "status shows the service and the saved connections: \(harness.output.results)")

        let json = Harness(FakeService([status]))
        check(json.run(.status(json: true)) == .success, "status --json succeeds")
        check(json.output.results.count == 1, "status --json prints one object")
        let document = try object(json.output.results[0])
        let service = document["service"] as? [String: Any]
        check(service?["running"] as? Bool == true &&
                service?["buildIdentifier"] as? String == "Release-test-171" &&
                service?["processIdentifier"] as? Int == 4242,
              "the service's state, build and process")
        let connections = document["connections"] as? [[String: Any]]
        check(connections?.count == 1 &&
                connections?[0]["id"] as? String == projectsConnection.uuidString &&
                connections?[0]["name"] as? String == "Projects" &&
                connections?[0]["mac"] as? String == "Studio" &&
                connections?[0]["state"] as? String == "connected" &&
                connections?[0]["mountPath"] as? String == "/Volumes/Projects",
              "each saved connection with its state and volume")

        let none = Harness(FakeService([serviceStatus(peers: [], connections: [])]))
        check(none.run(.status(json: false)) == .success &&
                none.output.results.last == "No saved connections.",
              "status with no saved connection")

        var broken = serviceStatus(peers: [], connections: [])
        broken = RotorFSServiceStatus(
            agentProcessIdentifier: 4242,
            inventoryError: "Invalid RotorFS configuration: schema 99 at /Users/x",
            presentationError: nil, identity: nil, discoveryAvailable: nil,
            trustedPeers: nil, peerControl: broken.peerControl, shares: [],
            connections: [])
        let unreadable = Harness(FakeService([broken]))
        check(unreadable.run(.status(json: false)) == .failure,
              "a configuration the service cannot read exits 1")
        check(unreadable.output.messages ==
                ["rotorfs: RotorFS can’t read its saved settings. (RFS-343)"],
              "the service's sentence is shown as the catalog shows it: \(unreadable.output.messages)")
    }

    private static func checkServiceFailures() {
        let unavailable = Harness(FakeService([serviceStatus(peers: [], connections: [])]))
        unavailable.serviceFailure = RotorFSCommandServiceError.unavailable
        check(unavailable.run(.status(json: false)) == .serviceUnavailable,
              "a service that cannot be reached exits 3")
        check(unavailable.output.messages == [
            "rotorfs: RotorFS’s background service isn’t running for this user, or isn’t responding.",
            "It runs while this user is logged in at the screen of this Mac.",
            "If RotorFS was just updated, try again once the update finishes.",
        ], "and says the service is not running: \(unavailable.output.messages)")

        // launchd's job advertises the app's service and not the command's:
        // it was loaded from a copy of RotorFS without the command.
        let agentName = rotorFSAgentMachServiceName(teamIdentifier: testTeamIdentifier)
        let commandName = rotorFSAgentCommandMachServiceName(
            teamIdentifier: testTeamIdentifier)
        let predates = Harness(FakeService([serviceStatus(peers: [], connections: [])]))
        predates.serviceFailure = RotorFSCommandServiceError.unavailable
        predates.advertised = [agentName: true, commandName: false]
        check(predates.run(.status(json: false)) == .serviceUnavailable,
              "a job loaded before the update exits 3")
        check(predates.output.messages == [
            "rotorfs: RotorFS’s background service started before RotorFS was updated, so it doesn’t accept the rotorfs command yet.",
            "Eject RotorFS volumes in Finder, then turn RotorFS off and on in System Settings → General → Login Items & Extensions.",
            "Logging out of this Mac and back in, or restarting it, works too.",
        ], "and says how to start the current service: \(predates.output.messages)")
        let notRunning: [(RotorFSCommandServiceError, [String: Bool])] = [
            (.unavailable, [:]),
            (.unavailable, [agentName: false, commandName: false]),
            (.unavailable, [agentName: true, commandName: true]),
            (.unavailable, [agentName: true]),
            (.unavailable, [commandName: false]),
            (.timedOut, [agentName: true, commandName: false]),
        ]
        for (error, advertised) in notRunning {
            let harness = Harness(FakeService([serviceStatus(peers: [], connections: [])]))
            harness.serviceFailure = error
            harness.advertised = advertised
            check(harness.run(.status(json: false)) == .serviceUnavailable &&
                    harness.output.messages.first ==
                        "rotorfs: RotorFS’s background service isn’t running for this user, or isn’t responding.",
                  "\(error) with \(advertised) says the service is not running")
        }

        let incompatible = Harness(FakeService([serviceStatus(peers: [], connections: [])]))
        incompatible.serviceFailure = RotorFSCommandServiceError.incompatible
        check(incompatible.run(.list(refresh: false, json: true)) == .serviceUnavailable,
              "a service from another build exits 3")
        check(incompatible.output.messages == [
            "rotorfs: \(RotorFSReportCode.rfs321.message) (RFS-321)",
            "Use the rotorfs command inside the RotorFS app that is installed.",
            "If RotorFS is finishing an update, try again once no volume on this Mac and no other computer uses its folders.",
        ], "and says so with its report code: \(incompatible.output.messages)")
        check(incompatible.output.results.isEmpty, "and prints no JSON")

        let unsigned = Harness(FakeService([serviceStatus(peers: [], connections: [])]))
        unsigned.serviceFailure = RotorFSCommandFailure(exit: .failure, message: "unsigned")
        check(unsigned.run(.status(json: false)) == .failure &&
                unsigned.output.messages == ["rotorfs: unsigned"],
              "a failure making the service passes through")

        for request in [RotorFSCommandRequest.help, .version] {
            let local = Harness(FakeService([serviceStatus(peers: [], connections: [])]))
            local.serviceFailure = RotorFSCommandServiceError.unavailable
            check(local.run(request) == .success, "\(request) needs no service")
            check(local.serviceMade == 0, "\(request) does not connect")
            check(local.output.results ==
                    [request == .help ? RotorFSCommandArguments.usage : "rotorfs 9.9 (99)"],
                  "\(request) prints on standard output")
        }

        let silent = FakeService([serviceStatus(peers: [], connections: [])])
        silent.statusError = .timedOut
        check(Harness(silent).run(.status(json: false)) == .serviceUnavailable,
              "a service that does not answer exits 3")
        let garbled = FakeService([serviceStatus(peers: [], connections: [])])
        garbled.statusError = .invalidReply
        check(Harness(garbled).run(.status(json: false)) == .failure,
              "an answer the command cannot read exits 1")

        let once = Harness(FakeService([serviceStatus(peers: [], connections: [])]))
        check(once.run(.status(json: false)) == .success && once.serviceMade == 1,
              "one connection serves the whole command")
    }

    // MARK: connect

    fileprivate struct ConnectFixture {
        let studio = UUID()
        let projects = UUID()
        let connectionID = UUID()

        func status(
            _ state: RotorFSServiceRuntimeState?, mounted: Bool = false,
            detail: String? = nil,
            interruption: RotorFSConnectionInterruption? = nil,
            trust: RotorFSTrustedPeerState = .active,
            others: [RotorFSServiceConnectionStatus] = [],
            opening: Bool = false
        ) -> RotorFSServiceStatus {
            let saved = state.map {
                [connection(
                    connectionID, trust: studio, share: projects, name: "Projects",
                    mac: "Studio", state: $0, mounted: mounted,
                    mountPath: mounted ? "/Volumes/Projects" : "", detail: detail,
                    interruption: interruption, opening: opening)]
            } ?? []
            return serviceStatus(
                peers: [peer(studio, "Studio", shares: [share(projects, "Projects")], state: trust)],
                connections: saved + others)
        }
    }

    private static func connectRequest(timeout: UInt64 = 60) -> RotorFSCommandRequest {
        .connect(folder: "Projects", from: nil, timeoutSeconds: timeout)
    }

    private static func checkConnectStartsSavedConnection() {
        let fixture = ConnectFixture()
        let service = FakeService([
            fixture.status(.stopped), fixture.status(.starting),
            fixture.status(.starting), fixture.status(.running, mounted: true),
        ])
        let harness = Harness(service)
        check(harness.run(connectRequest()) == .success, "a saved connection connects")
        check(service.calls == [
            "status", "start \(fixture.connectionID)", "status", "status",
        ], "it is started once, then watched: \(service.calls)")
        check(harness.clock.pauses == 2, "the status is read once a second")
        check(harness.output.results == ["/Volumes/Projects"], "the volume's path is printed")
        check(harness.output.messages == ["Connecting \u{201C}Projects\u{201D} from Studio\u{2026}"],
              "and the folder being connected is named")
    }

    private static func checkConnectLeavesReadyFolder() {
        let fixture = ConnectFixture()
        let service = FakeService([fixture.status(.running, mounted: true)])
        let harness = Harness(service)
        check(harness.run(connectRequest()) == .success, "a connected folder succeeds")
        check(service.calls == ["status"], "a connected folder is not started again")
        check(harness.output.results == ["/Volumes/Projects"] &&
                harness.output.messages.isEmpty,
              "its path is printed at once")

        let mountedOnly = FakeService([
            fixture.status(.running), fixture.status(.running, mounted: true),
        ])
        let watched = Harness(mountedOnly)
        check(watched.run(connectRequest()) == .success &&
                mountedOnly.calls == ["status", "status"],
              "a running folder whose volume is not mounted yet is watched")
    }

    private static func checkConnectReconnectsInterruptedVolume() {
        let fixture = ConnectFixture()
        let event = UUID()
        let interruption = RotorFSConnectionInterruption(
            eventID: event, connectionID: fixture.connectionID,
            occurredAt: observed, previousTransport: "rdma",
            cause: .transportLost, mountOutcome: .exactPresent,
            detail: RotorFSReportCode.rfs112.message, resumable: true,
            diagnosticReason: .relayEnded)
        let service = FakeService([
            fixture.status(.failed, mounted: true,
                           detail: RotorFSReportCode.rfs112.message,
                           interruption: interruption),
            fixture.status(.starting, mounted: true, interruption: interruption),
            fixture.status(.running, mounted: true),
        ])
        let harness = Harness(service)
        check(harness.run(connectRequest()) == .success,
              "an interrupted volume reconnects")
        check(service.calls == [
            "status", "reconnect \(fixture.connectionID) \(event)", "status",
        ], "it is resumed through its interruption, not started: \(service.calls)")
        check(harness.output.results == ["/Volumes/Projects"], "and its path printed")
    }

    private static func checkConnectSharesCatalogFolder() {
        let fixture = ConnectFixture()
        let service = FakeService([
            fixture.status(nil), fixture.status(.starting),
            fixture.status(.running, mounted: true),
        ])
        service.connectShareAnswer = .success(connectResult(fixture, .trustActiveMountStarted))
        let harness = Harness(service)
        check(harness.run(connectRequest(timeout: 45)) == .success,
              "a folder with no saved connection connects")
        check(service.calls == [
            "status", "connectShare \(fixture.studio) \(fixture.projects) 45",
            "status", "status",
        ], "the service connects it from its Mac within the time left: \(service.calls)")
        check(harness.output.results == ["/Volumes/Projects"], "and its path is printed")
    }

    private static func checkConnectWaitsBehindStartingConnection() {
        let fixture = ConnectFixture()
        let documents = UUID()
        func other(_ state: RotorFSServiceRuntimeState) -> [RotorFSServiceConnectionStatus] {
            [connection(documents, trust: fixture.studio, share: UUID(),
                        name: "Documents", mac: "Studio", state: state)]
        }
        let service = FakeService([
            fixture.status(.stopped, others: other(.starting)),
            fixture.status(.stopped, others: other(.starting)),
            fixture.status(.stopped, others: other(.running)),
            fixture.status(.starting, others: other(.running)),
            fixture.status(.running, mounted: true, others: other(.running)),
        ])
        let harness = Harness(service)
        check(harness.run(connectRequest()) == .success,
              "a folder connects after the one before it")
        check(service.calls == [
            "status", "status", "status", "start \(fixture.connectionID)", "status",
        ], "it starts only once the other folder stopped starting: \(service.calls)")
        check(harness.clock.pauses == 3, "two pauses waiting, one watching")
        check(harness.output.messages == [
            "Connecting \u{201C}Projects\u{201D} from Studio\u{2026}",
            "Waiting for \u{201C}Documents\u{201D} to finish connecting\u{2026}",
        ], "the wait is said once: \(harness.output.messages)")

        let stuck = FakeService([fixture.status(.stopped, others: other(.starting))])
        let stuckHarness = Harness(stuck)
        check(stuckHarness.run(connectRequest(timeout: 2)) == .timedOut,
              "a wait that outlasts the timeout exits 6")
        check(stuck.calls == ["status", "status"],
              "and starts nothing, nor reads the status at the deadline: \(stuck.calls)")
        check(stuckHarness.output.messages.last ==
                "rotorfs: \u{201C}Documents\u{201D} was still connecting when the time ran out.",
              "and names the folder it waited for")
    }

    private static func checkConnectWatchesFolderStartedMeanwhile() {
        let fixture = ConnectFixture()
        let documents = UUID()
        let starting = [connection(
            documents, trust: fixture.studio, share: UUID(), name: "Documents",
            mac: "Studio", state: .starting)]
        let service = FakeService([
            fixture.status(.stopped, others: starting),
            fixture.status(.starting, others: starting),
            fixture.status(.running, mounted: true, others: starting),
        ])
        let harness = Harness(service)
        check(harness.run(connectRequest()) == .success,
              "a folder another client started while the command waited")
        check(service.calls == ["status", "status", "status"],
              "is watched, not started again: \(service.calls)")
    }

    private static func checkConnectFailures() {
        let fixture = ConnectFixture()

        let refused = FakeService([fixture.status(.stopped)])
        refused.startAnswer = RotorFSServiceReply(
            success: false, message: "\u{201C}Projects\u{201D} is temporarily paused.",
            status: fixture.status(.stopped), recovery: "Try again later.")
        let refusedHarness = Harness(refused)
        check(refusedHarness.run(connectRequest()) == .failure,
              "a refused start exits 1")
        check(refusedHarness.output.messages.suffix(2) == [
            "rotorfs: \u{201C}Projects\u{201D} is temporarily paused.", "Try again later.",
        ], "with the service's sentence and recovery")

        let failed = FakeService([
            fixture.status(.stopped),
            fixture.status(.failed, detail: RotorFSReportCode.rfs112.message),
        ])
        let failedHarness = Harness(failed)
        check(failedHarness.run(connectRequest()) == .failure,
              "a connection that fails exits 1")
        check(failedHarness.output.messages.last ==
                "rotorfs: \(RotorFSReportCode.rfs112.message) (RFS-112)",
              "its sentence is followed by its code, never holds it")

        let failedQuietly = FakeService([fixture.status(.stopped), fixture.status(.failed)])
        let quietHarness = Harness(failedQuietly)
        check(quietHarness.run(connectRequest()) == .failure &&
                quietHarness.output.messages.last ==
                    "rotorfs: \(RotorFSReportCode.rfs155.message) (RFS-155)",
              "a failure with no detail says the connection could not mount")

        let stopped = FakeService([fixture.status(.stopped), fixture.status(.stopped)])
        let stoppedHarness = Harness(stopped)
        check(stoppedHarness.run(connectRequest()) == .failure &&
                stoppedHarness.output.messages.last ==
                    "rotorfs: \(RotorFSReportCode.rfs118.message) (RFS-118)",
              "a connection that stops before it is ready exits 1")

        let unpaired = FakeService([
            fixture.status(.stopped), fixture.status(.starting, trust: .revoked),
        ])
        let unpairedHarness = Harness(unpaired)
        check(unpairedHarness.run(connectRequest()) == .failure &&
                unpairedHarness.output.messages.last ==
                    "rotorfs: \(RotorFSReportCode.rfs402.message) (RFS-402)",
              "a Mac that is unpaired ends the wait")

        let removed = FakeService([
            fixture.status(.stopped), fixture.status(.starting), fixture.status(nil),
        ])
        let removedHarness = Harness(removed)
        check(removedHarness.run(connectRequest()) == .failure &&
                removedHarness.output.messages.last ==
                    "rotorfs: The saved connection was removed before the folder was ready.",
              "a connection removed during the wait exits 1")

        let notMounted = FakeService([fixture.status(nil)])
        var unmountedError = connectResult(fixture, .trustActiveMountFailed)
        unmountedError = RotorFSTrustAndConnectResult(
            peer: unmountedError.peer, share: unmountedError.share,
            connection: unmountedError.connection, transaction: nil,
            outcome: .trustActiveMountFailed,
            mountError: RotorFSCommandError(
                code: "mount_failed", step: "connection",
                message: RotorFSReportCode.rfs122.message,
                recovery: RotorFSReportCode.rfs122.recovery))
        notMounted.connectShareAnswer = .success(unmountedError)
        let notMountedHarness = Harness(notMounted)
        check(notMountedHarness.run(connectRequest()) == .failure,
              "a saved connection that did not mount exits 1")
        check(notMountedHarness.output.messages.suffix(2) == [
            "rotorfs: \(RotorFSReportCode.rfs122.message) (RFS-122)",
            RotorFSReportCode.rfs122.recovery,
        ], "with the mount error's sentence and recovery")

        let bare = FakeService([fixture.status(nil)])
        bare.connectShareAnswer = .success(connectResult(fixture, .trustActiveMountFailed))
        let bareHarness = Harness(bare)
        check(bareHarness.run(connectRequest()) == .failure &&
                bareHarness.output.messages.last ==
                    "rotorfs: \(RotorFSReportCode.rfs401.message) (RFS-401)",
              "a mount failure with no error of its own")

        let unreachable = FakeService([fixture.status(nil)])
        unreachable.connectShareAnswer = .failure(.refused(RotorFSCommandError(
            code: "peer_unreachable", step: "peer_connect_share",
            message: "Studio isn’t reachable on the cable or the network.",
            recovery: "")))
        let unreachableHarness = Harness(unreachable)
        check(unreachableHarness.run(connectRequest()) == .failure &&
                unreachableHarness.output.messages.last ==
                    "rotorfs: Studio isn’t reachable on the cable or the network. (RFS-119)",
              "a refusal names the Mac and carries its code")
    }

    private static func checkConnectTimeouts() {
        let fixture = ConnectFixture()
        let slow = FakeService([fixture.status(.stopped), fixture.status(.starting)])
        let slowHarness = Harness(slow)
        check(slowHarness.run(connectRequest(timeout: 3)) == .timedOut,
              "a folder not ready in time exits 6")
        check(slowHarness.clock.pauses == 3 && slow.calls == [
                "status", "start \(fixture.connectionID)", "status", "status",
              ], "after the timeout's seconds, with no read once the last pause reaches the deadline: \(slow.calls)")
        check(slowHarness.output.messages.suffix(2) == [
            "rotorfs: \(RotorFSReportCode.rfs117.message) (RFS-117)",
            "Run rotorfs status to see where it stands.",
        ], "it says the folder was not ready in time")

        let event = UUID()
        let interruption = RotorFSConnectionInterruption(
            eventID: event, connectionID: fixture.connectionID,
            occurredAt: observed, previousTransport: nil,
            cause: .transportLost, mountOutcome: .exactPresent,
            detail: "", resumable: true, diagnosticReason: .relayEnded)
        let resume = FakeService([
            fixture.status(.failed, mounted: true, interruption: interruption),
            fixture.status(.starting, mounted: true, interruption: interruption),
        ])
        let resumeHarness = Harness(resume)
        check(resumeHarness.run(connectRequest(timeout: 1)) == .timedOut &&
                resumeHarness.output.messages.contains(
                    "rotorfs: \(RotorFSReportCode.rfs116.message) (RFS-116)"),
              "a reconnect not ready in time says so")

        let hung = FakeService([fixture.status(nil)])
        hung.connectShareAnswer = .failure(.timedOut)
        let hungHarness = Harness(hung)
        check(hungHarness.run(connectRequest(timeout: 7)) == .timedOut,
              "a connect request that outlasts the timeout exits 6")
        check(hung.cancelled, "and is cancelled, so the service cancels it too")
        check(hung.calls.contains("connectShare \(fixture.studio) \(fixture.projects) 7"),
              "the request is given the time that is left")

        // A service that stops answering while the folder starts: each
        // status read gets the time left before the deadline, so the
        // command ends when the time runs out, with status 6, not when the
        // request's own limit would have ended it.
        let silent = FakeService([fixture.status(.stopped), fixture.status(.starting)])
        silent.statusHangsAfterReads = 2
        let silentHarness = Harness(silent)
        silent.clock = silentHarness.clock
        check(silentHarness.run(connectRequest(timeout: 3)) == .timedOut &&
                silentHarness.clock.nowNanoseconds == 4_000_000_000,
              "a status read that gets no answer ends at the deadline with status 6: \(silentHarness.clock.nowNanoseconds)")
        check(silent.statusSeconds == [3, 2, 1] &&
                silentHarness.output.messages.contains(
                    "rotorfs: \(RotorFSReportCode.rfs117.message) (RFS-117)"),
              "each read is given the seconds left, and the folder is reported not ready in time: \(silent.statusSeconds)")

        let patient = FakeService([fixture.status(.stopped), fixture.status(.starting)])
        patient.statusHangsAfterReads = 2
        let patientHarness = Harness(patient)
        patient.clock = patientHarness.clock
        check(patientHarness.run(connectRequest(timeout: 100)) == .serviceUnavailable &&
                patient.statusSeconds == [40, 40, 40],
              "with more time left than a request waits, a read is given the request's limit, and its failure is the service's: \(patient.statusSeconds)")

        let firstRead = FakeService([fixture.status(.stopped)])
        firstRead.statusHangsAfterReads = 0
        let firstHarness = Harness(firstRead)
        firstRead.clock = firstHarness.clock
        check(firstHarness.run(connectRequest(timeout: 5)) == .timedOut &&
                firstRead.statusSeconds == [5] &&
                firstHarness.output.messages.first ==
                    "rotorfs: The time ran out before \u{201C}Projects\u{201D} started connecting.",
              "the first read keeps to the timeout too: \(firstHarness.output.messages)")

        let stalled = FakeService([fixture.status(.stopped)])
        stalled.startHangs = true
        let stalledHarness = Harness(stalled)
        stalled.clock = stalledHarness.clock
        check(stalledHarness.run(connectRequest(timeout: 6)) == .timedOut &&
                stalled.startSeconds == [6] &&
                stalledHarness.output.messages.contains(
                    "rotorfs: \(RotorFSReportCode.rfs117.message) (RFS-117)"),
              "a start request is given the time left, and one with no answer by then exits 6: \(stalled.startSeconds)")

        let unanswered = FakeService([
            fixture.status(.failed, mounted: true, interruption: interruption),
        ])
        unanswered.startHangs = true
        let unansweredHarness = Harness(unanswered)
        unanswered.clock = unansweredHarness.clock
        check(unansweredHarness.run(connectRequest(timeout: 4)) == .timedOut &&
                unanswered.calls.last == "reconnect \(fixture.connectionID) \(event)" &&
                unanswered.startSeconds == [4] &&
                unansweredHarness.output.messages.contains(
                    "rotorfs: \(RotorFSReportCode.rfs116.message) (RFS-116)"),
              "a reconnect request is given the time left, and one with no answer by then exits 6: \(unanswered.startSeconds)")

        // The handshake waits its own time: a service that does not answer
        // it is not responding, and a slow one leaves the status read the
        // time that is left after it.
        let deaf = FakeService([fixture.status(.stopped)])
        let deafHarness = Harness(deaf)
        deafHarness.handshakeSeconds = 10
        deafHarness.serviceFailure = RotorFSCommandServiceError.timedOut
        check(deafHarness.run(connectRequest(timeout: 5)) == .serviceUnavailable &&
                deaf.calls.isEmpty,
              "a handshake with no answer exits 3, not 6: \(deafHarness.output.messages)")
        let slowHandshake = FakeService([fixture.status(.stopped)])
        slowHandshake.statusHangsAfterReads = 0
        let slowHandshakeHarness = Harness(slowHandshake)
        slowHandshake.clock = slowHandshakeHarness.clock
        slowHandshakeHarness.handshakeSeconds = 4
        check(slowHandshakeHarness.run(connectRequest(timeout: 5)) == .timedOut &&
                slowHandshake.statusSeconds == [1] &&
                slowHandshakeHarness.clock.nowNanoseconds == 6_000_000_000,
              "after a slow handshake the status read gets only the time left: \(slowHandshake.statusSeconds)")
    }

    private static func checkConnectAmbiguity() {
        let studio = UUID(), mini = UUID()
        let service = FakeService([serviceStatus(peers: [
            peer(studio, "Studio", shares: [share(UUID(), "Projects")]),
            peer(mini, "Mac mini", shares: [share(UUID(), "Projects")]),
        ], connections: [])])
        let harness = Harness(service)
        check(harness.run(connectRequest()) == .noMatch, "an ambiguous name exits 7")
        check(service.calls == ["status"], "and asks nothing more")
        check(harness.output.messages.suffix(2) == ["  Projects from Studio", "  Projects from Mac mini"],
              "it lists the candidates with their Mac computers")

        let noneService = FakeService([serviceStatus(peers: [], connections: [])])
        let none = Harness(noneService)
        check(none.run(connectRequest()) == .noMatch, "an unknown folder exits 7")
        check(noneService.calls == ["status"], "with no paired Mac to ask")
        check(none.output.messages == [
            "rotorfs: No paired Mac lists a folder named \u{201C}Projects\u{201D}, and no saved connection has that name.",
            "Run rotorfs list to see the folders.",
        ], "and says no Mac lists it: \(none.output.messages)")
    }

    private static func checkConnectRefreshesFolderLists() {
        let fixture = ConnectFixture()
        let mini = UUID(), documents = UUID()
        // The saved lists hold no Projects; Studio shares it in the list it
        // gives when asked.
        let saved = serviceStatus(peers: [
            peer(fixture.studio, "Studio", shares: [share(documents, "Documents")]),
            peer(mini, "Mac mini", shares: nil),
            peer(UUID(), "Laptop", shares: nil, state: .revoked),
        ], connections: [])
        let refreshed = serviceStatus(peers: [
            peer(fixture.studio, "Studio", shares: [
                share(documents, "Documents"), share(fixture.projects, "Projects"),
            ]),
            peer(mini, "Mac mini", shares: nil),
        ], connections: [])
        let service = FakeService([
            saved, refreshed, fixture.status(.running, mounted: true),
        ])
        service.browseAnswers[fixture.studio] = .success([
            share(documents, "Documents"), share(fixture.projects, "Projects"),
        ])
        service.browseAnswers[mini] = .failure(.timedOut)
        service.connectShareAnswer = .success(
            connectResult(fixture, .trustActiveMountStarted))
        service.browseElapsedSeconds = 5
        let harness = Harness(service)
        service.clock = harness.clock
        check(harness.run(connectRequest()) == .success,
              "a folder missing from the saved lists connects once its Mac lists it")
        check(service.calls == [
            "status", "browse \(fixture.studio) 60", "browse \(mini) 55", "status",
            "connectShare \(fixture.studio) \(fixture.projects) 50", "status",
        ], "each paired Mac is asked within the time left, then the folder connects: \(service.calls)")
        check(harness.output.messages == [
            "Asking Studio for its folders\u{2026}",
            "Asking Mac mini for its folders\u{2026}",
            "Connecting \u{201C}Projects\u{201D} from Studio\u{2026}",
        ], "each Mac asked is named: \(harness.output.messages)")
        check(harness.output.results == ["/Volumes/Projects"], "and the path is printed")

        // The time runs out after the first Mac answers: the second is not
        // asked, and the hint asks for a refresh.
        let late = FakeService([saved])
        late.browseAnswers[fixture.studio] = .success([share(documents, "Documents")])
        late.browseElapsedSeconds = 5
        let lateHarness = Harness(late)
        late.clock = lateHarness.clock
        check(lateHarness.run(connectRequest(timeout: 4)) == .noMatch,
              "a folder no list holds by the deadline exits 7")
        check(late.calls == ["status", "browse \(fixture.studio) 4", "status"] &&
                late.statusSeconds == [4, 1],
              "asking stops at the deadline, and the lists are read in one second: \(late.calls) \(late.statusSeconds)")
        check(lateHarness.output.messages.suffix(2) == [
            "rotorfs: No paired Mac lists a folder named \u{201C}Projects\u{201D}, and no saved connection has that name.",
            "Run rotorfs list --refresh to see the folders.",
        ], "and the hint asks for every list: \(lateHarness.output.messages)")

        // --from asks only the Mac it names, in any case. Every Mac asked
        // answered, so the lists the hint shows are current.
        let named = FakeService([saved])
        named.browseAnswers[fixture.studio] = .success([share(documents, "Documents")])
        let namedHarness = Harness(named)
        check(namedHarness.run(.connect(
                folder: "Projects", from: "studio", timeoutSeconds: 60)) == .noMatch,
              "a folder the named Mac does not list exits 7")
        check(named.calls == ["status", "browse \(fixture.studio) 60", "status"],
              "only the named Mac is asked: \(named.calls)")
        check(namedHarness.output.messages.suffix(2) == [
            "rotorfs: No paired Mac lists a folder named \u{201C}Projects\u{201D}, and no saved connection has that name.",
            "Run rotorfs list to see the folders.",
        ], "and the hint shows the lists: \(namedHarness.output.messages)")

        // A Mac that refuses is passed over.
        let refused = FakeService([saved])
        refused.browseAnswers[fixture.studio] = .failure(.refused(RotorFSCommandError(
            code: "peer_unreachable", step: "peer_browse",
            message: "Studio isn’t reachable on the cable or the network.",
            recovery: "")))
        refused.browseAnswers[mini] = .success([])
        let refusedHarness = Harness(refused)
        check(refusedHarness.run(connectRequest()) == .noMatch &&
                refusedHarness.output.messages.last ==
                    "Run rotorfs list --refresh to see the folders.",
              "a refusal leaves a list to refresh: \(refusedHarness.output.messages)")

        // A --from that names no paired Mac asks nothing.
        let unknown = FakeService([saved])
        let unknownHarness = Harness(unknown)
        check(unknownHarness.run(.connect(
                folder: "Projects", from: "Laptop", timeoutSeconds: 60)) == .noMatch &&
                unknown.calls == ["status"] &&
                unknownHarness.output.messages.first ==
                    "rotorfs: No Mac named \u{201C}Laptop\u{201D} has a folder for this Mac.",
              "a Mac that is not paired is not asked: \(unknown.calls)")
    }

    private static func checkConnectStillMounted() {
        let fixture = ConnectFixture()
        for state in [RotorFSServiceRuntimeState.stopped, .failed] {
            let service = FakeService([fixture.status(state, mounted: true)])
            let harness = Harness(service)
            check(harness.run(connectRequest()) == .failure,
                  "a \(state) connection whose volume is mounted exits 1")
            check(service.calls == ["status"], "and asks the service nothing: \(service.calls)")
            check(harness.output.messages.last ==
                    "rotorfs: \u{201C}Projects\u{201D} is still mounted from an earlier session. Run rotorfs eject Projects, then connect again.",
                  "and says to eject it from Terminal: \(harness.output.messages)")
        }

        // Another folder still connecting does not hold the answer up.
        let documents = connection(
            UUID(), trust: fixture.studio, share: UUID(), name: "Documents",
            mac: "Studio", state: .starting)
        let behind = Harness(FakeService([
            fixture.status(.stopped, mounted: true, others: [documents]),
        ]))
        check(behind.run(connectRequest()) == .failure && behind.clock.pauses == 0 &&
                behind.output.messages.last?.hasSuffix(
                    "Run rotorfs eject Projects, then connect again.") == true,
              "a volume left mounted is reported before any wait: \(behind.output.messages)")
    }

    private static func checkConnectFinderSentences() {
        let fixture = ConnectFixture()
        let terminal = "From Terminal, run: rotorfs eject Projects, then rotorfs connect Projects."

        // A hint the person may paste quotes the name as a shell reads it.
        for (name, word) in [
            ("Projects", "Projects"), ("My Projects", "'My Projects'"),
            ("Bob's", "'Bob'\\''s'"), ("a,b", "'a,b'"), ("$HOME", "'$HOME'"),
            ("Caf\u{E9}-2", "Caf\u{E9}-2"), ("", "''"), ("my_folder", "my_folder"),
            // zsh expands a leading = to a command's path.
            ("=ls", "'=ls'"),
            // A prepended letter joins the punctuation after it into one
            // character, so each scalar is judged on its own.
            ("x\u{0D4E};id", "'x\u{0D4E};id'"), ("x\u{0D4E} y", "'x\u{0D4E} y'"),
        ] {
            check(RotorFSCommandRunner.shellWord(name) == word,
                  "\(name) reads back as \(word): \(RotorFSCommandRunner.shellWord(name))")
        }

        let refused = FakeService([fixture.status(.stopped)])
        refused.startAnswer = RotorFSServiceReply(
            success: false,
            message: "The previous \u{201C}Projects\u{201D} volume is still mounted. Eject it in Finder, then connect again.",
            status: fixture.status(.stopped), recovery: nil)
        let refusedHarness = Harness(refused)
        check(refusedHarness.run(connectRequest()) == .failure &&
                refusedHarness.output.messages.suffix(2) == [
                    "rotorfs: The previous \u{201C}Projects\u{201D} volume is still mounted. Eject it in Finder, then connect again.",
                    terminal,
                ], "a refusal that says Finder is followed by the commands: \(refusedHarness.output.messages)")

        let failed = FakeService([
            fixture.status(.stopped),
            fixture.status(.failed, mounted: true, detail: RotorFSReportCode.rfs305.message),
        ])
        let failedHarness = Harness(failed)
        check(failedHarness.run(connectRequest()) == .failure &&
                failedHarness.output.messages.suffix(2) == [
                    "rotorfs: \(RotorFSReportCode.rfs305.message) (RFS-305)", terminal,
                ], "a failure that says Finder is followed by the commands: \(failedHarness.output.messages)")

        let mounted = FakeService([fixture.status(nil)])
        mounted.connectShareAnswer = .failure(.refused(RotorFSCommandError(
            code: "mount_present", step: "connection",
            message: "\u{201C}Projects\u{201D} is still mounted from an earlier session. Eject it in Finder, then connect again.",
            recovery: "")))
        let mountedHarness = Harness(mounted)
        check(mountedHarness.run(connectRequest()) == .failure &&
                mountedHarness.output.messages.suffix(2) == [
                    "rotorfs: \u{201C}Projects\u{201D} is still mounted from an earlier session. Eject it in Finder, then connect again. (RFS-424)",
                    terminal,
                ], "a connect refusal that says Finder is followed by the commands: \(mountedHarness.output.messages)")

        let inRecovery = RotorFSCommandFailure.service(
            "The volume is still mounted.",
            recovery: "Eject it in Finder, then connect again.", naming: "Projects")
        check(inRecovery.details == ["Eject it in Finder, then connect again.", terminal],
              "a recovery that says Finder is followed by the commands")
        check(RotorFSCommandFailure.service(RotorFSReportCode.rfs305.message).details.isEmpty,
              "without a folder, no command is suggested")
        check(RotorFSCommandFailure.service(
                RotorFSReportCode.rfs118.message, naming: "Projects").details.isEmpty,
              "a sentence that does not say Finder gets no commands")
        for sentence in [
            "Disconnected unexpectedly. Eject it in Finder; pairing with Studio again makes its folders available.",
            "Eject it in Finder, then pair again.",
        ] {
            check(RotorFSCommandFailure.service(sentence, naming: "Projects").details.isEmpty,
                  "a Finder sentence that does not end in connecting again gets no commands: \(sentence)")
        }
        check(RotorFSCommandFailure.service(
                "Connect this folder again. If a previous volume is still in Finder, eject it first.",
                naming: "Projects").details == [terminal],
              "one that says to connect the folder again does")
    }

    private static func checkHintArguments() {
        let studio = UUID(), mini = UUID()
        let status = serviceStatus(
            peers: [
                peer(studio, "Studio", shares: [share(UUID(), "Projects"), share(UUID(), "Models")]),
                peer(mini, "Mac mini", shares: [
                    share(UUID(), "Projects"), share(UUID(), "-x"),
                    share(UUID(), "/Volumes/Work"), share(UUID(), "Bad\u{1B}[2J"),
                    share(UUID(), "two\nlines"),
                ]),
            ],
            connections: [])
        let folders = RotorFSCommandInventory.macs(in: status).flatMap(\.folders)
        func arguments(_ name: String, _ mac: String) -> String? {
            guard let folder = folders.first(where: {
                $0.name == name && $0.macName == mac
            }) else { return "missing" }
            return RotorFSCommandRunner.commandArguments(for: folder, in: folders)
        }
        check(arguments("Models", "Studio") == "Models",
              "a name no other folder answers to stands alone")
        check(arguments("Projects", "Studio") == "--from Studio Projects" &&
                arguments("Projects", "Mac mini") == "--from 'Mac mini' Projects",
              "a name two Mac computers share comes with its Mac: \(String(describing: arguments("Projects", "Mac mini")))")
        check(arguments("-x", "Mac mini") == "-- -x",
              "a name that starts with a hyphen comes after --")
        check(arguments("/Volumes/Work", "Mac mini") == nil,
              "a name that starts with a slash, which eject reads as a mount point, gets no command")
        // Names that differ only in case answer to each other when the
        // exact one is missing, as it is from eject's connected folders.
        let cased = serviceStatus(
            peers: [
                peer(studio, "Studio", shares: [share(UUID(), "Models"), share(UUID(), "Docs")]),
                peer(mini, "Mac mini", shares: [share(UUID(), "models")]),
                peer(UUID(), "STUDIO", shares: [share(UUID(), "Docs")]),
            ],
            connections: [])
        let casedFolders = RotorFSCommandInventory.macs(in: cased).flatMap(\.folders)
        func casedArguments(_ name: String, _ mac: String) -> String? {
            casedFolders.first { $0.name == name && $0.macName == mac }
                .flatMap { RotorFSCommandRunner.commandArguments(for: $0, in: casedFolders) }
        }
        check(casedArguments("Models", "Studio") == "--from Studio Models",
              "a name another Mac shares in another case comes with its Mac")
        check(casedArguments("Docs", "Studio") == nil,
              "and one on a Mac whose name another Mac shares in another case gets no command")
        check(arguments("Bad\u{1B}[2J", "Mac mini") == nil &&
                arguments("two\nlines", "Mac mini") == nil,
              "a name with a control character gets no command")

        // The parser reads what the hints write back as the same folder.
        for (line, folder, mac) in [
            (["eject", "--from", "Mac mini", "--", "-x"], "-x", "Mac mini"),
            (["connect", "--from", "Studio", "Projects"], "Projects", "Studio"),
        ] {
            switch try? RotorFSCommandArguments.parse(line) {
            case .eject(let target, let from, _, _)?:
                check(target == folder && from == mac, "\(line) names \(folder) from \(mac)")
            case .connect(let target, let from, _)?:
                check(target == folder && from == mac, "\(line) names \(folder) from \(mac)")
            default:
                check(false, "\(line) parses")
            }
        }

        let fixture = ConnectFixture()
        let odd = UUID()
        let slashed = FakeService([serviceStatus(
            peers: [peer(fixture.studio, "Studio", shares: [share(odd, "/Volumes/Work")])],
            connections: [connection(
                fixture.connectionID, trust: fixture.studio, share: odd,
                name: "/Volumes/Work", mac: "Studio", state: .stopped,
                mounted: true, mountPath: "/Volumes/Work 1")])])
        let slashedHarness = Harness(slashed)
        check(slashedHarness.run(.connect(
                folder: "/Volumes/Work", from: nil, timeoutSeconds: 60)) == .failure &&
                slashedHarness.output.messages.last ==
                    "rotorfs: \u{201C}/Volumes/Work\u{201D} is still mounted from an earlier session. Eject it with rotorfs eject, then connect again.",
              "a name no command can hold is left out of the hint: \(slashedHarness.output.messages)")
    }

    private static func checkConnectDeadlineBeforeRequest() {
        let fixture = ConnectFixture()
        let documents = UUID()
        func other(_ state: RotorFSServiceRuntimeState) -> [RotorFSServiceConnectionStatus] {
            [connection(documents, trust: fixture.studio, share: UUID(),
                        name: "Documents", mac: "Studio", state: state)]
        }
        let interruption = RotorFSConnectionInterruption(
            eventID: UUID(), connectionID: fixture.connectionID,
            occurredAt: observed, previousTransport: nil,
            cause: .transportLost, mountOutcome: .exactPresent,
            detail: "", resumable: true, diagnosticReason: .relayEnded)
        // The other folder is seen to finish starting by a status read that
        // ends just as the time runs out.
        let cases: [(String, (([RotorFSServiceConnectionStatus]) -> RotorFSServiceStatus))] = [
            ("a start", { fixture.status(.stopped, others: $0) }),
            ("a reconnect", {
                fixture.status(.failed, mounted: true, interruption: interruption, others: $0)
            }),
            ("a connect request", { fixture.status(nil, others: $0) }),
        ]
        for (request, status) in cases {
            let service = FakeService([
                status(other(.starting)), status(other(.running)),
            ])
            let harness = Harness(service)
            service.clock = harness.clock
            service.statusElapsedSeconds = 1
            check(harness.run(connectRequest(timeout: 3)) == .timedOut,
                  "\(request) not made by the deadline exits 6")
            check(service.calls == ["status", "status"],
                  "and \(request) is not made after it: \(service.calls)")
            check(harness.output.messages.suffix(2) == [
                "rotorfs: The time ran out before \u{201C}Projects\u{201D} started connecting.",
                "Try again with a longer --timeout.",
            ], "and it says so: \(harness.output.messages)")
        }

    }

    // MARK: Terminal text

    private static func checkStandardOutput() {
        // Records each line it is given. With `blocks` set, its first write
        // waits, as a write to a pipe whose reader stopped reading does,
        // until it is released.
        final class Writer: @unchecked Sendable {
            private let lock = NSLock()
            private var written: [String] = []
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            var blocks = false

            func send(_ data: Data, _ stream: RotorFSCommandStandardOutput.Stream) {
                let text = String(decoding: data, as: UTF8.self)
                lock.lock()
                written.append((stream == .standardOutput ? "out " : "err ") + text)
                let wait = blocks && written.count == 1
                lock.unlock()
                if wait {
                    entered.signal()
                    release.wait()
                }
            }

            var lines: [String] {
                lock.lock()
                defer { lock.unlock() }
                return written
            }
        }

        let plain = Writer()
        let piped = RotorFSCommandStandardOutput(
            resultsReachTerminal: false, send: { plain.send($0, $1) })
        piped.result("a\u{1B}b")
        piped.message("c\u{1B}d")
        let terminal = RotorFSCommandStandardOutput(
            resultsReachTerminal: true, send: { plain.send($0, $1) })
        terminal.result("e\u{1B}f")
        check(plain.lines == [
                "out a\u{1B}b\n", "err c\u{FFFD}d\n", "out e\u{FFFD}f\n"],
              "results reach a pipe exactly and a terminal made safe, messages always safe")

        let full = Writer()
        full.blocks = true
        let output = RotorFSCommandStandardOutput(
            resultsReachTerminal: false, send: { full.send($0, $1) })
        let finished = DispatchSemaphore(value: 0)
        Thread {
            output.message("first")
            finished.signal()
        }.start()
        full.entered.wait()
        // The stop signal's handler silences the output first. If this
        // waited for the write in progress, the command could not be
        // stopped while its output waits on a pipe.
        output.silence()
        full.release.signal()
        finished.wait()
        output.result("after")
        output.message("after")
        check(full.lines == ["err first\n"],
              "silencing returns while a write waits, and nothing is written after it")
        check(output.isSilenced && !piped.isSilenced,
              "an output reports that it is silenced, and only that one")
    }

    private static func checkTerminalText() throws {
        // Names a paired Mac chose, with ESC and CSI (U+009B) sequences, a
        // window-title sequence and a bidirectional override.
        let macName = "Stu\u{1B}[2Kdio\u{9B}1A"
        let shareName = "Pro\u{1B}]0;x\u{07}jects\u{9B}2J\u{202E}"
        let safeMac = "Stu\u{FFFD}[2Kdio\u{FFFD}1A"
        let safeShare = "Pro\u{FFFD}]0;x\u{FFFD}jects\u{FFFD}2J\u{FFFD}"
        let path = "/Volumes/" + shareName
        let safePath = "/Volumes/" + safeShare
        let acting: Set<Unicode.Scalar> = ["\u{1B}", "\u{9B}", "\u{07}", "\u{202E}"]
        func raw(_ lines: [String]) -> Bool {
            lines.contains { $0.unicodeScalars.contains(where: acting.contains) }
        }

        check(RotorFSCommandTerminalText.safe(macName) == safeMac &&
                RotorFSCommandTerminalText.safe(shareName) == safeShare,
              "ESC, CSI, BEL and a bidirectional override show as U+FFFD")
        check(RotorFSCommandTerminalText.safe("a\tb\nc") == "a\tb\nc",
              "a tab and a line feed are written as they are")
        check(RotorFSCommandTerminalText.safe(
                "\u{0}\r\u{7F}\u{80}\u{9F}\u{A0}\u{202A}\u{202D}\u{2066}\u{2069}é") ==
                "\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}\u{A0}\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}é",
              "C0, DEL, C1 and the bidirectional controls, and nothing past them")

        let studio = UUID(), mini = UUID(), shareID = UUID(), connectionID = UUID()
        func status(
            _ state: RotorFSServiceRuntimeState, mounted: Bool
        ) -> RotorFSServiceStatus {
            serviceStatus(
                peers: [peer(studio, macName, shares: [share(shareID, shareName)])],
                connections: [connection(
                    connectionID, trust: studio, share: shareID, name: shareName,
                    mac: macName, state: state, mounted: mounted,
                    mountPath: mounted ? path : "")])
        }

        for terminal in [true, false] {
            let place = terminal ? "on a terminal" : "to a pipe"
            let list = Harness(
                FakeService([status(.running, mounted: true)]), terminal: terminal)
            check(list.run(.list(refresh: false, json: false)) == .success,
                  "list \(place)")
            check(list.output.results == (terminal ? [
                safeMac + " (folders listed 5 minutes ago)",
                "  " + safeShare + "  connected  " + safePath,
            ] : [
                macName + " (folders listed 5 minutes ago)",
                "  " + shareName + "  connected  " + path,
            ]), "list \(place) writes the names \(terminal ? "safely" : "exactly")")

            let shown = Harness(
                FakeService([status(.running, mounted: true)]), terminal: terminal)
            check(shown.run(.status(json: false)) == .success, "status \(place)")
            check(shown.output.results.last == (terminal
                    ? "  \(safeShare) from \(safeMac)  connected  \(safePath)"
                    : "  \(shareName) from \(macName)  connected  \(path)"),
                  "status \(place) writes the names \(terminal ? "safely" : "exactly")")

            let connect = Harness(FakeService([
                status(.stopped, mounted: false), status(.running, mounted: true),
            ]), terminal: terminal)
            check(connect.run(.connect(
                    folder: shareName, from: nil, timeoutSeconds: 60)) == .success,
                  "connect \(place)")
            check(connect.output.messages ==
                    ["Connecting \u{201C}\(safeShare)\u{201D} from \(safeMac)\u{2026}"],
                  "the connect line \(place) is written safely: \(connect.output.messages)")
            check(connect.output.results == [terminal ? safePath : path],
                  "the volume's path \(place) is written \(terminal ? "safely" : "exactly")")

            let ambiguous = Harness(FakeService([serviceStatus(peers: [
                peer(studio, macName, shares: [share(shareID, shareName)]),
                peer(mini, "Mac mini", shares: [share(UUID(), shareName)]),
            ], connections: [])]), terminal: terminal)
            check(ambiguous.run(.connect(
                    folder: shareName, from: nil, timeoutSeconds: 60)) == .noMatch,
                  "an ambiguous name \(place)")
            check(ambiguous.output.messages.suffix(2) ==
                    ["  \(safeShare) from \(safeMac)", "  \(safeShare) from Mac mini"],
                  "the ambiguity's details \(place) are written safely")
            check(!raw(ambiguous.output.messages + connect.output.messages),
                  "standard error \(place) holds no control character")
            check(raw(list.output.results + shown.output.results) == !terminal,
                  "standard output keeps control characters only for a pipe")

            for request in [
                RotorFSCommandRequest.list(refresh: false, json: true),
                .status(json: true),
            ] {
                let json = Harness(
                    FakeService([status(.running, mounted: true)]), terminal: terminal)
                check(json.run(request) == .success, "\(request) \(place)")
                check(json.output.results.count == 1 && !raw(json.output.results),
                      "\(request) \(place) escapes every control character")
                check(json.output.results[0].contains("\\u009b") &&
                        json.output.results[0].contains("\\u202e") &&
                        json.output.results[0].contains("\\u001b"),
                      "as \\u escapes: \(json.output.results)")
                let document = try object(json.output.results[0])
                if request == .status(json: true) {
                    let connections = document["connections"] as? [[String: Any]]
                    check(connections?.first?["name"] as? String == shareName &&
                            connections?.first?["mac"] as? String == macName &&
                            connections?.first?["mountPath"] as? String == path,
                          "status --json \(place) reads back as the exact names")
                } else {
                    let macs = document["macs"] as? [[String: Any]]
                    let folders = macs?.first?["folders"] as? [[String: Any]]
                    check(macs?.first?["name"] as? String == macName &&
                            folders?.first?["name"] as? String == shareName &&
                            folders?.first?["mountPath"] as? String == path,
                          "list --json \(place) reads back as the exact names")
                }
            }
        }
    }

    // MARK: a volume that awaits access

    /// The lines that say a volume awaits access, after connect and in
    /// status.
    private static let awaitsAccessLines = [
        "RotorFS is still waiting to open \u{201C}Projects\u{201D} for read-ahead. macOS is probably asking, on the screen of this Mac, whether RotorFS may access files on a network volume.",
        "Answer the prompt at the screen or through Screen Sharing. Until then, macOS cannot eject the volume.",
    ]

    private static func checkVolumeAwaitingAccess() throws {
        let fixture = ConnectFixture()
        let held = fixture.status(.running, mounted: true, opening: true)
        let opened = fixture.status(.running, mounted: true)

        // connect: the folder is connected, so its path is printed and the
        // command succeeds, and an open still in progress a second after the
        // volume was ready is reported.
        let waiting = Harness(FakeService([
            fixture.status(.stopped), fixture.status(.starting), held,
        ]))
        check(waiting.run(connectRequest()) == .success &&
                waiting.output.results == ["/Volumes/Projects"],
              "a folder whose volume awaits access is connected")
        check(waiting.output.messages ==
                ["Connecting \u{201C}Projects\u{201D} from Studio\u{2026}"] + awaitsAccessLines,
              "and connect says so: \(waiting.output.messages)")
        check(waiting.service.calls == [
                "status", "start \(fixture.connectionID)", "status", "status",
              ] && waiting.clock.pauses == 2 &&
                waiting.service.statusSeconds.last == 1,
              "after one more read, a second later: \(waiting.service.calls)")

        let connected = Harness(FakeService([held]))
        check(connected.run(connectRequest()) == .success &&
                connected.output.results == ["/Volumes/Projects"] &&
                connected.output.messages == awaitsAccessLines,
              "a folder that was connected already says so too: \(connected.output.messages)")

        // An open that returns within the second waited for nothing.
        let quick = Harness(FakeService([held, opened]))
        check(quick.run(connectRequest()) == .success &&
                quick.output.messages.isEmpty &&
                quick.service.calls == ["status", "status"],
              "an open that takes a moment is not reported: \(quick.output.messages)")

        // The folder is connected, whatever the second read does.
        let unread = FakeService([held])
        unread.statusFailsAfterReads = 1
        let unreadHarness = Harness(unread)
        check(unreadHarness.run(connectRequest()) == .success &&
                unreadHarness.output.results == ["/Volumes/Projects"] &&
                unreadHarness.output.messages.isEmpty,
              "a second read that fails changes nothing: \(unreadHarness.output.messages)")

        // status: the note follows the list, for a connection in any state,
        // since the open can outlast the connection that started it.
        let ended = Harness(FakeService([fixture.status(.failed, opening: true)]))
        check(ended.run(.status(json: false)) == .success &&
                ended.output.results.last == "  Projects from Studio  failed" &&
                ended.output.messages == awaitsAccessLines,
              "status says a volume awaits access: \(ended.output.messages)")
        for (statuses, awaits) in [([held], true), ([held, opened], false), ([opened], false)] {
            let harness = Harness(FakeService(statuses))
            check(harness.run(.status(json: true)) == .success &&
                    harness.output.messages.isEmpty, "status --json prints no message")
            let connections = try object(harness.output.results[0])["connections"]
                as? [[String: Any]]
            check(connections?.first?["awaitsAccess"] as? Bool == awaits,
                  "status --json carries it as awaitsAccess: \(awaits)")
        }

        // A second read that fails leaves the list whole, and the JSON does
        // not say what it could not tell.
        for json in [false, true] {
            let service = FakeService([held])
            service.statusFailsAfterReads = 1
            let harness = Harness(service)
            check(harness.run(.status(json: json)) == .success &&
                    harness.output.messages.isEmpty &&
                    service.calls == ["status", "status"],
                  "status succeeds when the second read fails: \(harness.output.messages)")
            guard json else {
                check(harness.output.results.last ==
                        "  Projects from Studio  connected  /Volumes/Projects",
                      "with the whole list: \(harness.output.results)")
                continue
            }
            let connections = try object(harness.output.results[0])["connections"]
                as? [[String: Any]]
            check(connections?.first?["state"] as? String == "connected" &&
                    connections?.first?["awaitsAccess"] == nil,
                  "status --json leaves awaitsAccess out when it cannot tell")
        }

        // eject: nothing is unmounted, with --force or without it, and the
        // open-file check, which cannot see the open, is not made.
        let eject = EjectFixture()
        for force in [false, true] {
            let harness = eject.harness([eject.status(mounted: true, opening: true)])
            check(harness.run(ejectRequest(force: force)) == .busy,
                  "a volume that awaits access exits 4")
            check(harness.unmounter.requests.isEmpty && harness.processes.calls.isEmpty,
                  "and macOS is not asked to unmount it")
            check(harness.output.messages == [
                "rotorfs: \u{201C}Projects\u{201D} can\u{2019}t be ejected yet: RotorFS is still waiting to open it for read-ahead.",
                "macOS is probably asking, on the screen of this Mac, whether RotorFS may access files on a network volume.",
                "Answer the prompt at the screen or through Screen Sharing, then eject the folder again."
                    + (force ? " --force can\u{2019}t eject it before that." : ""),
            ], "it says why, and what to do: \(harness.output.messages)")
        }
        let released = eject.harness([
            eject.status(mounted: true, opening: true), eject.status(mounted: true),
            eject.status(mounted: false),
        ])
        check(released.run(ejectRequest()) == .success &&
                released.unmounter.requests.count == 1,
              "a volume whose open returned within the second ejects")
        let unknown = eject.harness([eject.status(mounted: true, opening: true)])
        unknown.service.statusFailsAfterReads = 1
        check(unknown.run(ejectRequest()) != .success &&
                unknown.unmounter.requests.isEmpty,
              "a volume whose open may still wait is not unmounted when the second read fails")

        // Another folder's open holds only its own volume.
        let documents = connection(
            UUID(), trust: eject.studio, share: eject.documents, name: "Documents",
            mac: "Studio", state: .running, mounted: true,
            mountPath: "/Volumes/Documents", opening: true)
        func beside(_ status: RotorFSServiceStatus) -> RotorFSServiceStatus {
            serviceStatus(
                peers: status.trustedPeers, connections: status.connections + [documents])
        }
        let neighbour = eject.harness([
            beside(eject.status(mounted: true)), beside(eject.status(mounted: true)),
            beside(eject.status(mounted: false)),
        ])
        check(neighbour.run(ejectRequest()) == .success &&
                neighbour.unmounter.requests.count == 1 &&
                neighbour.service.calls == ["status", "status", "status"] &&
                neighbour.clock.pauses == 1,
              "a volume beside one that awaits access ejects, with no wait for the other")
    }

    // MARK: eject

    fileprivate struct EjectFixture {
        let studio = UUID()
        let projects = UUID()
        let connectionID = UUID()
        let documents = UUID()

        func status(
            mounted: Bool, state: RotorFSServiceRuntimeState = .running,
            mountPath: String = "/Volumes/Projects", opening: Bool = false
        ) -> RotorFSServiceStatus {
            serviceStatus(
                peers: [peer(studio, "Studio", shares: [
                    share(projects, "Projects"), share(documents, "Documents"),
                ])],
                connections: [connection(
                    connectionID, trust: studio, share: projects, name: "Projects",
                    mac: "Studio", state: state, mounted: mounted,
                    mountPath: mountPath, opening: opening)])
        }

        func record(
            at mountPoint: String = "/Volumes/Projects", type: String = "rotorfs",
            source: String? = nil
        ) -> RotorFSCommandMountRecord {
            RotorFSCommandMountRecord(
                source: source ?? self.source(),
                fileSystemType: type, mountPoint: mountPoint)
        }

        /// A volume's source as the background service spells it, with
        /// the broker socket `socket`, which is this user's unless told.
        func source(
            of id: UUID? = nil, socket: String? = testBrokerRoot + "a1b2c3/s"
        ) -> String {
            var components = URLComponents()
            components.scheme = "rotorfs"
            components.host = "connection"
            components.path = "/\((id ?? connectionID).uuidString.lowercased())"
            components.queryItems = socket.map {
                [URLQueryItem(name: "brokerSocket", value: $0),
                 URLQueryItem(name: "brokerPID", value: "4242")]
            }
            return components.string!
        }

        let root = RotorFSCommandMountRecord(
            source: "/dev/disk3s1s1", fileSystemType: "apfs", mountPoint: "/")

        func harness(
            _ statuses: [RotorFSServiceStatus]? = nil,
            records: [RotorFSCommandMountRecord]? = nil
        ) -> Harness {
            let harness = Harness(FakeService(
                statuses ?? [status(mounted: true), status(mounted: false)]))
            harness.mounts.table = records ?? [root, record()]
            return harness
        }
    }

    private static func ejectRequest(
        _ target: String = "Projects", from mac: String? = nil, force: Bool = false,
        timeout: UInt64 = 30
    ) -> RotorFSCommandRequest {
        .eject(target: target, from: mac, force: force, timeoutSeconds: timeout)
    }

    private static func checkMountMatch() {
        check(RotorFSCommandMountMatch.fileSystemTypes == ["rotorfs"] &&
                RotorFSCommandMountMatch.scheme == "rotorfs",
              "this build ejects rotorfs volumes alone")
        let fixture = EjectFixture()
        check(RotorFSCommandMountMatch.connectionID(of: fixture.record()) ==
                fixture.connectionID, "a record names its connection")
        check(RotorFSCommandMountMatch.connectionID(of: fixture.record(
                source: "ROTORFS://Connection/\(fixture.connectionID.uuidString)")) ==
                fixture.connectionID, "the scheme and host are read without case")
        for (type, source, reason) in [
            ("nfs", nil, "another file system with a RotorFS source"),
            ("rotorfs-synthetic", nil, "a file system whose type only starts the same"),
            ("rotorfs", "smb://connection/\(fixture.connectionID.uuidString)",
             "a RotorFS type with another scheme"),
            ("rotorfs", "rotorfs://share/\(fixture.connectionID.uuidString)",
             "a RotorFS source that names no connection"),
            ("rotorfs", "rotorfs://connection/\(fixture.connectionID.uuidString)/x",
             "a source with more than one component"),
            ("rotorfs", "rotorfs://connection/not-a-uuid", "a source with no UUID"),
        ] as [(String, String?, String)] {
            check(RotorFSCommandMountMatch.connectionID(of: fixture.record(
                    type: type, source: source)) == nil, "refused: \(reason)")
        }

        check(testBrokerRoot ==
                "/Users/me/Library/Group Containers/TEAM123456.com.dev7a.RotorFS.ipc/b/",
              "this user's broker folder is in the App Group's folder in the home folder")
        check(RotorFSCommandMountMatch.brokerRoot(
                home: "/Users/me/", teamIdentifier: "TEAM123456") == testBrokerRoot,
              "a home folder spelled with a trailing slash")
        func isThisUsers(_ record: RotorFSCommandMountRecord) -> Bool {
            RotorFSCommandMountMatch.isThisUsers(record, brokerRoot: testBrokerRoot)
        }
        check(isThisUsers(fixture.record()), "a volume whose socket is in this user's folder")
        check(isThisUsers(fixture.record(source: fixture.source(
                socket: "/Users/me//Library/Group Containers/TEAM123456.com.dev7a.RotorFS.ipc/b/./a1b2c3/s"))),
              "a socket path with empty and . components")
        for (socket, reason) in [
            (nil, "a source that names no socket"),
            ("/Users/other/Library/Group Containers/TEAM123456.com.dev7a.RotorFS.ipc/b/a1b2c3/s",
             "a socket in another home folder"),
            (String(testBrokerRoot.dropLast()) + "2/a1b2c3/s",
             "a socket in a folder whose name only starts the same"),
            (testBrokerRoot + "../b2/a1b2c3/s", "a socket path that leaves the folder"),
            ("Users/me/Library/Group Containers/TEAM123456.com.dev7a.RotorFS.ipc/b/a1b2c3/s",
             "a relative socket path"),
            ("/Users/me/Library/Group Containers/TEAM654321.com.dev7a.RotorFS.ipc/b/a1b2c3/s",
             "a socket in another team's App Group"),
        ] as [(String?, String)] {
            check(!isThisUsers(fixture.record(source: fixture.source(socket: socket))),
                  "not this user's: \(reason)")
        }
        check(!isThisUsers(fixture.record(type: "nfs")),
              "not this user's: a volume of another file system")
    }

    private static func checkEject() {
        let fixture = EjectFixture()
        let harness = fixture.harness([
            fixture.status(mounted: true), fixture.status(mounted: true),
            fixture.status(mounted: false),
        ])
        check(harness.run(ejectRequest()) == .success, "a mounted folder ejects")
        check(harness.unmounter.requests == [.init(
                mountPoint: "/Volumes/Projects", force: false, timeoutSeconds: 30)],
              "through Disk Arbitration, at the kernel's mount point")
        check(harness.processes.calls == ["/Volumes/Projects"],
              "after looking for open files there")
        check(harness.service.calls == ["status", "status", "status"] &&
                harness.clock.pauses == 1,
              "then the status is read until the service sees it gone")
        check(harness.mounts.reads == 4,
              "and the mount table at the start, after the check and at each read of the status")
        check(harness.output.messages == [
            "Ejecting \u{201C}Projects\u{201D}\u{2026}", "Ejected \u{201C}Projects\u{201D}.",
        ], "and the eject is reported: \(harness.output.messages)")
        check(harness.output.results.isEmpty, "eject prints no result")

        let moved = fixture.harness(
            [fixture.status(mounted: true), fixture.status(mounted: false)],
            records: [fixture.root, fixture.record(at: "/Volumes/Projects 1")])
        check(moved.run(ejectRequest()) == .success &&
                moved.unmounter.requests.first?.mountPoint == "/Volumes/Projects 1",
              "the mount point is the kernel's, not the one the service saved")

        let unseen = fixture.harness([fixture.status(mounted: false)])
        check(unseen.run(ejectRequest()) == .success &&
                unseen.unmounter.requests.count == 1,
              "a volume the service counts as not mounted still ejects")

        let lagging = fixture.harness([fixture.status(mounted: true)])
        check(lagging.run(ejectRequest(timeout: 12)) == .success,
              "an eject the service has not seen yet still succeeds")
        check(lagging.clock.pauses == 10 &&
                lagging.unmounter.requests.first?.timeoutSeconds == 12,
              "after ten seconds of reads, with the timeout given to macOS")
        check(lagging.output.messages.last ==
                "macOS ejected \u{201C}Projects\u{201D}, and the background service has not seen it yet.",
              "and says the service has not seen it")
        check(lagging.service.statusSeconds.first == 40 &&
                Array(lagging.service.statusSeconds.suffix(11)) ==
                    [10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 1],
              "each read while it confirms waits only for the confirmation's time left, one second at least: \(lagging.service.statusSeconds)")
    }

    private static func checkEjectMountTableCases() {
        let fixture = EjectFixture()
        let other = UUID()
        for (records, reason) in [
            ([fixture.root], "no record"),
            ([fixture.root, fixture.record(type: "nfs")], "another file system type"),
            ([fixture.root, fixture.record(type: "rotorfs-synthetic")],
             "a type that only starts the same"),
            ([fixture.root, fixture.record(source: fixture.source(of: other))],
             "another connection's volume"),
        ] {
            let harness = fixture.harness(records: records)
            check(harness.run(ejectRequest()) == .failure, "\(reason) exits 1")
            check(harness.output.messages ==
                    ["rotorfs: \u{201C}Projects\u{201D} is not mounted."],
                  "\(reason): not mounted")
            check(harness.unmounter.requests.isEmpty && harness.processes.calls.isEmpty,
                  "\(reason): nothing is checked or unmounted")
        }
        let twice = fixture.harness(records: [
            fixture.root, fixture.record(), fixture.record(at: "/Volumes/Projects 1"),
        ])
        check(twice.run(ejectRequest()) == .failure, "two volumes of one connection exit 1")
        check(twice.output.messages ==
                ["rotorfs: 2 volumes claim the connection of \u{201C}Projects\u{201D}, so rotorfs ejects neither."],
              "and neither is touched")
        check(twice.unmounter.requests.isEmpty, "nothing is unmounted")

        let unreadable = fixture.harness()
        unreadable.mounts.failure = POSIXError(.EIO)
        check(unreadable.run(ejectRequest()) == .failure &&
                unreadable.output.messages.first?.hasPrefix(
                    "rotorfs: RotorFS could not read the mount table:") == true,
              "a mount table that cannot be read exits 1")
    }

    private static func checkEjectOtherUsersVolumes() {
        let fixture = EjectFixture()
        for (socket, reason) in [
            ("/Users/other/Library/Group Containers/TEAM123456.com.dev7a.RotorFS.ipc/b/a1b2c3/s",
             "a volume whose socket is in another home folder"),
            (nil, "a volume that names no socket"),
            (String(testBrokerRoot.dropLast()) + "2/a1b2c3/s",
             "a volume whose socket folder's name only starts the same"),
        ] as [(String?, String)] {
            let foreign = fixture.record(source: fixture.source(socket: socket))
            let alone = fixture.harness(records: [fixture.root, foreign])
            check(alone.run(ejectRequest()) == .failure &&
                    alone.output.messages ==
                        ["rotorfs: \u{201C}Projects\u{201D} is not mounted."],
                  "\(reason) is not this user's: \(alone.output.messages)")
            check(alone.unmounter.requests.isEmpty && alone.processes.calls.isEmpty,
                  "\(reason): nothing is checked or unmounted")

            let beside = fixture.harness(records: [
                fixture.root,
                fixture.record(at: "/Volumes/Projects 1",
                               source: fixture.source(socket: socket)),
                fixture.record(),
            ])
            check(beside.run(ejectRequest()) == .success &&
                    beside.unmounter.requests.map(\.mountPoint) == ["/Volumes/Projects"],
                  "\(reason) does not make this user's volume ambiguous")

            let byPath = fixture.harness(
                [fixture.status(mounted: true, mountPath: "/Volumes/Elsewhere")],
                records: [fixture.root, fixture.record(
                    at: "/Volumes/Projects 1", source: fixture.source(socket: socket))])
            check(byPath.run(ejectRequest("/Volumes/Projects 1")) == .noMatch &&
                    byPath.unmounter.requests.isEmpty,
                  "\(reason) is not found by its path")
        }

        let homeless = fixture.harness()
        homeless.brokerRoot = nil
        check(homeless.run(ejectRequest()) == .failure &&
                homeless.unmounter.requests.isEmpty &&
                homeless.output.messages == [
                    "rotorfs: rotorfs could not find this user’s home folder, so it cannot tell this user’s volumes from another user’s.",
                ],
              "without this user's home folder nothing is ejected")
    }

    private static func checkEjectHolders() {
        let fixture = EjectFixture()
        let holders = [
            RotorFSCommandHolder(processIdentifier: 801, name: "zsh"),
            RotorFSCommandHolder(processIdentifier: 802, name: "Preview"),
        ]
        let busy = fixture.harness()
        busy.processes.answers = [.success(holders)]
        check(busy.run(ejectRequest()) == .busy, "a volume with open files exits 4")
        check(busy.unmounter.requests.isEmpty, "and is not unmounted")
        check(busy.output.messages == [
            "rotorfs: \u{201C}Projects\u{201D} is in use. These processes have files open on /Volumes/Projects:",
            "  zsh (801)", "  Preview (802)",
            "Quit them, or add --force to eject the volume anyway.",
        ], "each process is named with its ID: \(busy.output.messages)")

        let forced = fixture.harness()
        forced.processes.answers = [.success(holders)]
        check(forced.run(ejectRequest(force: true)) == .success,
              "--force ejects a volume with open files")
        check(forced.unmounter.requests == [.init(
                mountPoint: "/Volumes/Projects", force: true, timeoutSeconds: 30)],
              "with Disk Arbitration's force option")
        check(Array(forced.output.messages.prefix(3)) == [
            "These processes lose the files they have open on /Volumes/Projects:",
            "  zsh (801)", "  Preview (802)",
        ], "after naming the processes that lose their files")

        let unknown = fixture.harness()
        unknown.processes.answers = [.failure(POSIXError(.EIO))]
        check(unknown.run(ejectRequest()) == .failure,
              "open files that cannot be checked exit 1")
        check(unknown.unmounter.requests.isEmpty &&
                unknown.output.messages.last == "Add --force to eject it without the check.",
              "without unmounting, and --force is offered")
        let unknownForced = fixture.harness()
        unknownForced.processes.answers = [.failure(POSIXError(.EIO))]
        check(unknownForced.run(ejectRequest(force: true)) == .success &&
                unknownForced.unmounter.requests.first?.force == true,
              "--force ejects without the check")

        // Output redirected to a file on the volume makes the command one
        // of the processes that hold it.
        let own = fixture.harness()
        own.processes.answers = [.success([
            RotorFSCommandHolder(processIdentifier: getpid(), name: "rotorfs"),
        ])]
        check(own.run(ejectRequest()) == .busy && own.unmounter.requests.isEmpty,
              "the command's own process holding the volume keeps it mounted")
        check(own.output.messages.contains("  rotorfs (\(getpid()))"),
              "and is named like any other: \(own.output.messages)")
    }

    private static func checkEjectCheckDeadline() {
        let fixture = EjectFixture()
        let timed = fixture.harness()
        check(timed.run(ejectRequest(timeout: 30)) == .success, "an eject in time")
        check(timed.waiter.deadlines == [31_000_000_000],
              "the open-file check gets the --timeout seconds from the moment it starts: \(timed.waiter.deadlines)")

        // A status read that takes seven seconds does not eat into the
        // check's time.
        let slowStatus = fixture.harness()
        slowStatus.service.clock = slowStatus.clock
        slowStatus.service.statusElapsedSeconds = 7
        check(slowStatus.run(ejectRequest(timeout: 30)) == .success &&
                slowStatus.waiter.deadlines == [38_000_000_000] &&
                slowStatus.unmounter.requests.first?.timeoutSeconds == 30,
              "the --timeout seconds start after the status is read: \(slowStatus.waiter.deadlines)")

        let stuck = fixture.harness()
        stuck.waiter.timesOut = true
        check(stuck.run(ejectRequest(timeout: 20)) == .timedOut,
              "an open-file check that outlasts --timeout exits 6")
        check(stuck.unmounter.requests.isEmpty, "and nothing is unmounted")
        check(stuck.output.messages == [
            "rotorfs: rotorfs could not check which processes have files open on /Volumes/Projects in 20 seconds.",
            "Add --force to eject it without the check.",
        ], "and says the check did not finish: \(stuck.output.messages)")

        let forced = fixture.harness()
        forced.waiter.timesOut = true
        check(forced.run(ejectRequest(force: true, timeout: 20)) == .success,
              "--force ejects after a check that outlasted --timeout")
        check(forced.output.messages.first ==
                "Could not check which processes have files open on /Volumes/Projects. Ejecting it anyway.",
              "and says the check was skipped: \(forced.output.messages)")
        check(forced.unmounter.requests == [.init(
                mountPoint: "/Volumes/Projects", force: true, timeoutSeconds: 1)],
              "macOS gets one second at least once the time is up")

        let forcedSlow = fixture.harness()
        forcedSlow.waiter.timesOut = true
        forcedSlow.unmounter.outcome = .timedOut
        check(forcedSlow.run(ejectRequest(force: true, timeout: 20)) == .timedOut &&
                forcedSlow.output.messages.contains(
                    "rotorfs: macOS did not finish ejecting \u{201C}Projects\u{201D} in 1 second."),
              "an unmount that outlasts its second names the time macOS had: \(forcedSlow.output.messages)")

        let shortCheck = fixture.harness()
        shortCheck.waiter.timesOut = true
        check(shortCheck.run(ejectRequest(timeout: 1)) == .timedOut &&
                shortCheck.output.messages.first ==
                    "rotorfs: rotorfs could not check which processes have files open on /Volumes/Projects in 1 second.",
              "one second reads as one: \(shortCheck.output.messages)")

        let slow = fixture.harness()
        slow.waiter.elapsedSeconds = 25
        check(slow.run(ejectRequest(timeout: 30)) == .success &&
                slow.unmounter.requests.first?.timeoutSeconds == 5,
              "macOS gets the time the open-file check left")

        // The system's waiter, with no wait on the clock: a deadline far
        // ahead that the work beats, and one that has passed.
        let waiter = RotorFSCommandThreadWaiter()
        let now = DispatchTime.now().uptimeNanoseconds
        check(waiter.result(by: now + 600_000_000_000) { Thread.isMainThread } == false,
              "the system's waiter runs the check on a thread of its own and gives its answer")
        check(waiter.result(by: now) { true } == nil,
              "and gives nothing once the deadline has passed")
    }

    private static func checkEjectRereadsMountTable() {
        let fixture = EjectFixture()
        let present = [fixture.root, fixture.record()]
        for (after, reason) in [
            ([fixture.root], "a volume that left during the check"),
            ([fixture.root, fixture.record(at: "/Volumes/Projects 1")],
             "a volume mounted somewhere else during the check"),
        ] {
            let harness = fixture.harness(records: present)
            harness.mounts.upcoming = [present, after]
            harness.processes.answers = [.success([
                RotorFSCommandHolder(processIdentifier: 801, name: "zsh"),
            ])]
            check(harness.run(ejectRequest(force: true)) == .failure,
                  "\(reason) exits 1")
            check(harness.output.messages ==
                    ["rotorfs: \u{201C}Projects\u{201D} is not mounted."],
                  "\(reason): not mounted, and the processes found are not named: \(harness.output.messages)")
            check(harness.unmounter.requests.isEmpty && harness.mounts.reads == 2,
                  "\(reason): the table is read again after the check, and nothing is unmounted")
        }
    }

    private static func checkEjectDissents() {
        let fixture = EjectFixture()
        func dissent(_ status: Int, _ text: String? = nil) -> RotorFSCommandUnmountOutcome {
            .dissented(status: Int32(truncatingIfNeeded: status), text: text)
        }

        let busy = fixture.harness()
        busy.processes.answers = [
            .success([]),
            .success([RotorFSCommandHolder(processIdentifier: 901, name: "mds")]),
        ]
        busy.unmounter.outcome = dissent(kDAReturnBusy)
        check(busy.run(ejectRequest()) == .busy, "macOS finding the volume busy exits 4")
        check(busy.processes.calls.count == 2, "the open files are looked for again")
        check(busy.output.messages.suffix(3) == [
            "rotorfs: macOS says \u{201C}Projects\u{201D} is in use.",
            "These processes have files open on /Volumes/Projects:", "  mds (901)",
        ], "and the processes named: \(busy.output.messages)")

        for status in [kDAReturnNotPrivileged, kDAReturnNotPermitted] {
            let refused = fixture.harness()
            refused.unmounter.outcome = dissent(status)
            check(refused.run(ejectRequest()) == .notPermitted,
                  "macOS refusing the eject exits 5")
            check(refused.output.messages.suffix(2) == [
                "rotorfs: macOS refused to eject \u{201C}Projects\u{201D}.",
                "Ejecting a volume over SSH needs an administrator account.",
            ], "and says an administrator account is needed")
        }

        func saysEjected(_ messages: [String]) -> Bool {
            messages.contains { $0.hasPrefix("Ejected") || $0.hasPrefix("macOS ejected") }
        }
        for status in [kDAReturnNotFound, kDAReturnNotMounted] {
            let gone = fixture.harness()
            gone.unmounter.outcome = dissent(status)
            gone.unmounter.tableAfter = [fixture.root]
            check(gone.run(ejectRequest()) == .success,
                  "a volume macOS does not find, and the mount table does not hold, is ejected")
            check(gone.output.messages == [
                "Ejecting \u{201C}Projects\u{201D}\u{2026}",
                "macOS does not find the volume: it is ejected, or another eject is under way.",
                "Ejected \u{201C}Projects\u{201D}.",
            ], "and says so: \(gone.output.messages)")
            check(gone.clock.pauses == 10 && gone.mounts.reads == 13,
                  "only after the table lacks the volume at every read for ten seconds: \(gone.clock.pauses) pauses, \(gone.mounts.reads) reads")
            check(gone.service.statusSeconds.last == 1,
                  "and its last status read, at the end of that time, waits one second: \(gone.service.statusSeconds)")

            // A volume hides from the table while another process tries
            // to unmount it, and comes back when that attempt fails.
            let present = [fixture.root, fixture.record()]
            let hidden = fixture.harness(records: present)
            hidden.unmounter.outcome = dissent(status)
            hidden.mounts.upcoming = [
                present, present, [fixture.root], [fixture.root], present,
            ]
            check(hidden.run(ejectRequest()) == .failure,
                  "a volume that leaves the table for a moment and comes back exits 1")
            check(hidden.output.messages.last ==
                    "rotorfs: \u{201C}Projects\u{201D} is still mounted; another eject may be under way.",
                  "and says it is still mounted: \(hidden.output.messages)")
            check(hidden.clock.pauses == 2 && !saysEjected(hidden.output.messages),
                  "as soon as it is back, never saying it is ejected")

            let lagging = fixture.harness([fixture.status(mounted: true)])
            lagging.unmounter.outcome = dissent(status)
            lagging.unmounter.tableAfter = [fixture.root]
            check(lagging.run(ejectRequest()) == .success &&
                    lagging.output.messages.last ==
                        "macOS ejected \u{201C}Projects\u{201D}, and the background service has not seen it yet.",
                  "a volume gone from the table that the service still shows: \(lagging.output.messages)")
            check(lagging.clock.pauses == 10, "after the ten seconds of reads")

            let silent = fixture.harness()
            silent.unmounter.outcome = dissent(status)
            silent.unmounter.tableAfter = [fixture.root]
            silent.service.statusFailsAfterReads = 1
            check(silent.run(ejectRequest()) == .success &&
                    silent.output.messages.last == "macOS ejected \u{201C}Projects\u{201D}.",
                  "a volume gone from the table, with no status to read: \(silent.output.messages)")

            let unread = fixture.harness()
            unread.unmounter.outcome = dissent(status)
            unread.unmounter.tableFailureAfter = POSIXError(.EIO)
            check(unread.run(ejectRequest()) == .failure,
                  "a mount table that cannot be read after macOS finds no volume exits 1")
            check(unread.output.messages.last ==
                    "rotorfs: The mount table could not be read, so rotorfs cannot tell whether \u{201C}Projects\u{201D} is ejected.",
                  "and says the eject is not confirmed: \(unread.output.messages)")
            check(!saysEjected(unread.output.messages), "never saying it is ejected")

            let held = fixture.harness()
            held.unmounter.outcome = dissent(status)
            check(held.run(ejectRequest()) == .failure,
                  "a volume macOS does not find, but the mount table holds, exits 1")
            check(held.output.messages.last ==
                    "rotorfs: \u{201C}Projects\u{201D} is still mounted; another eject may be under way.",
                  "and says it is still mounted: \(held.output.messages)")
            check(held.clock.pauses == 0 && !saysEjected(held.output.messages),
                  "at the first read, never saying it is ejected")
        }

        let other = fixture.harness()
        other.unmounter.outcome = dissent(kDAReturnError, "Something went wrong")
        check(other.run(ejectRequest()) == .failure, "any other dissent exits 1")
        let hex = String(UInt32(bitPattern: Int32(truncatingIfNeeded: kDAReturnError)), radix: 16)
        check(other.output.messages.last ==
                "rotorfs: macOS could not eject \u{201C}Projects\u{201D} (0x\(hex)): Something went wrong",
              "with the status in hexadecimal and its text: \(other.output.messages)")
        let wordless = fixture.harness()
        wordless.unmounter.outcome = dissent(kDAReturnError)
        check(wordless.run(ejectRequest()) == .failure &&
                wordless.output.messages.last ==
                    "rotorfs: macOS could not eject \u{201C}Projects\u{201D} (0x\(hex)).",
              "and without text where it has none")
    }

    private static func checkEjectConfirmation() {
        let fixture = EjectFixture()
        let present = [fixture.root, fixture.record()]

        // The service counts the volume as gone two seconds before the
        // kernel's mount table does.
        let early = fixture.harness(records: present)
        early.mounts.upcoming = [present, present, present, present]
        check(early.run(ejectRequest()) == .success, "an eject the table shows late")
        check(early.clock.pauses == 2 && early.mounts.reads == 5,
              "is read until the table holds no record of the connection")
        check(early.output.messages.last == "Ejected \u{201C}Projects\u{201D}.",
              "and only then reported: \(early.output.messages)")

        let back = fixture.harness()
        back.unmounter.tableAfter = present
        check(back.run(ejectRequest()) == .failure,
              "a volume of the connection in the table after macOS unmounted it exits 1")
        check(back.output.messages.last ==
                "rotorfs: \u{201C}Projects\u{201D} is mounted again.",
              "and says so: \(back.output.messages)")
        check(back.clock.pauses == 10 && !back.output.messages.contains {
                $0.hasPrefix("Ejected") || $0.hasPrefix("macOS ejected")
              }, "once the confirmation's ten seconds are up, never saying it is ejected")
    }

    private static func checkEjectOtherOutcomes() {
        let fixture = EjectFixture()
        let cases: [(RotorFSCommandUnmountOutcome, RotorFSCommandExit, String)] = [
            (.diskUnavailable, .failure,
             "rotorfs: macOS does not recognize the volume at /Volumes/Projects right now."),
            (.notThisVolume, .failure,
             "rotorfs: The disk macOS has at /Volumes/Projects is not the volume of \u{201C}Projects\u{201D}, so rotorfs leaves it alone."),
            (.timedOut, .timedOut,
             "rotorfs: macOS did not finish ejecting \u{201C}Projects\u{201D} in 30 seconds."),
            (.sessionUnavailable, .failure,
             "rotorfs: rotorfs could not reach Disk Arbitration to eject the volume."),
        ]
        for (outcome, exit, sentence) in cases {
            let harness = fixture.harness()
            harness.unmounter.outcome = outcome
            check(harness.run(ejectRequest()) == exit, "\(outcome) exits \(exit)")
            check(harness.output.messages.contains(sentence),
                  "\(outcome): \(harness.output.messages)")
            check(harness.service.calls == ["status"],
                  "\(outcome): the status is not read for a confirmation")
        }
    }

    private static func checkEjectTargets() {
        let fixture = EjectFixture()
        let byPath = fixture.harness()
        check(byPath.run(ejectRequest("/Volumes/Projects/")) == .success &&
                byPath.unmounter.requests.first?.mountPoint == "/Volumes/Projects",
              "a volume's path names its connection")

        let savedPath = fixture.harness(
            [fixture.status(mounted: true), fixture.status(mounted: false)],
            records: [fixture.root, fixture.record(at: "/Volumes/Projects 1")])
        check(savedPath.run(ejectRequest("/Volumes/Projects")) == .success &&
                savedPath.unmounter.requests.first?.mountPoint == "/Volumes/Projects 1",
              "the path the service saved finds the connection, and the kernel the volume")

        let elsewhere = fixture.harness()
        check(elsewhere.run(ejectRequest("/Volumes/Other")) == .noMatch,
              "a path no RotorFS volume of this Mac is at exits 7")
        check(elsewhere.output.messages.first ==
                "rotorfs: No RotorFS volume of this Mac is mounted at /Volumes/Other.",
              "and names the path")

        let catalogOnly = fixture.harness()
        check(catalogOnly.run(ejectRequest("Documents")) == .noMatch,
              "a folder with no saved connection exits 7")
        check(catalogOnly.output.messages.first ==
                "rotorfs: No saved connection is named \u{201C}Documents\u{201D}.",
              "and says no connection has that name")

        let otherMac = fixture.harness()
        check(otherMac.run(ejectRequest("Projects", from: "Mac mini")) == .noMatch,
              "--from a Mac with no such connection exits 7")
        check(otherMac.unmounter.requests.isEmpty, "and nothing is unmounted")
    }

    private static func checkDissentMapping() {
        func dissent(_ status: Int) -> RotorFSCommandUnmountDissent {
            RotorFSCommandUnmountDissent(status: Int32(truncatingIfNeeded: status))
        }
        check(dissent(kDAReturnBusy) == .busy, "busy")
        check(dissent(kDAReturnNotPrivileged) == .notPermitted, "not privileged")
        check(dissent(kDAReturnNotPermitted) == .notPermitted, "not permitted")
        check(dissent(kDAReturnNotFound) == .notFound, "not found")
        check(dissent(kDAReturnNotMounted) == .notFound, "not mounted")
        check(dissent(kDAReturnError) == .other, "an error")
        check(dissent(kDAReturnExclusiveAccess) == .other, "exclusive access")
    }

    private static func check(
        _ condition: @autoclosure () -> Bool, _ message: String,
        line: UInt = #line
    ) {
        guard condition() else { fatalError("Failed (line \(line)): \(message)") }
    }

    private static func object(_ text: String) throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(
            with: Data(text.utf8)) as? [String: Any] else {
            fatalError("Failed: \(text) is not one JSON object")
        }
        return value
    }
}

// MARK: Fixtures

private let observed = ISO8601DateFormatter().date(from: "2026-12-20T10:00:00Z")!

/// The team that signed the command in the tests.
private let testTeamIdentifier = "TEAM123456"

/// This user's broker folder in the tests.
private let testBrokerRoot = RotorFSCommandMountMatch.brokerRoot(
    home: "/Users/me", teamIdentifier: testTeamIdentifier)

private func share(
    _ id: UUID, _ name: String, available: Bool = true
) -> RotorFSRemoteShare {
    RotorFSRemoteShare(
        id: id, name: name, port: 19_820, access: .readWrite,
        desiredState: .running, available: available,
        unavailableReason: available ? nil : "The other Mac isn't sharing it right now.")
}

private func peer(
    _ id: UUID, _ name: String, shares: [RotorFSRemoteShare]?,
    state: RotorFSTrustedPeerState = .active
) -> RotorFSTrustedPeer {
    RotorFSTrustedPeer(
        id: id, displayName: name, fingerprint: "SHA256:test", state: state,
        createdAt: observed, activatedAt: observed, revokedAt: nil,
        remoteRevocationAcknowledgedAt: nil, routeHints: [],
        catalog: shares.map {
            RotorFSPeerCatalogSnapshot(observedAt: observed, shares: $0)
        })
}

private func connection(
    _ id: UUID, trust: UUID, share: UUID, name: String, mac: String,
    state: RotorFSServiceRuntimeState = .stopped, mounted: Bool = false,
    mountPath: String = "", detail: String? = nil,
    interruption: RotorFSConnectionInterruption? = nil,
    opening: Bool = false
) -> RotorFSServiceConnectionStatus {
    RotorFSServiceConnectionStatus(
        connection: RotorFSConnectionRecord(
            id: id, peerTrustID: trust, remoteShareID: share,
            cachedPeerName: mac, cachedShareName: name, cachedPort: 19_820,
            mountPath: mountPath, mounted: mounted, cachedAccess: .readWrite,
            catalogObservedAt: observed, trustState: "active",
            runtimeTransport: nil, routeClass: nil),
        state: state, processIdentifier: nil, detail: detail,
        interruption: interruption, readAheadIsOpeningVolume: opening)
}

private func serviceStatus(
    peers: [RotorFSTrustedPeer]?, connections: [RotorFSServiceConnectionStatus]
) -> RotorFSServiceStatus {
    RotorFSServiceStatus(
        agentProcessIdentifier: 4242, inventoryError: nil,
        presentationError: nil, identity: nil, discoveryAvailable: nil,
        trustedPeers: peers,
        peerControl: RotorFSServicePeerControlStatus(
            state: .running, processIdentifier: nil, detail: nil),
        shares: [], connections: connections)
}

private func connectResult(
    _ fixture: RotorFSCommandTests.ConnectFixture,
    _ outcome: RotorFSTrustAndConnectOutcome
) -> RotorFSTrustAndConnectResult {
    let status = fixture.status(.starting)
    return RotorFSTrustAndConnectResult(
        peer: status.trustedPeers![0],
        share: status.trustedPeers![0].catalog!.shares[0],
        connection: status.connections[0].connection, transaction: nil,
        outcome: outcome, mountError: nil)
}

// MARK: Fakes

/// The background service, answering from a script of statuses: each read
/// takes the next one, and the last one stays.
private final class FakeService: RotorFSCommandService {
    let buildIdentifier = "Release-test-171"
    var statuses: [RotorFSServiceStatus]
    var statusError: RotorFSCommandServiceError?
    var startAnswer: RotorFSServiceReply?
    var connectShareAnswer: Result<RotorFSTrustAndConnectResult, RotorFSCommandServiceError>?
    var browseAnswers: [UUID: Result<[RotorFSRemoteShare], RotorFSCommandServiceError>] = [:]
    /// The clock each browse and status read moves, where set.
    var clock: ManualClock?
    var browseElapsedSeconds: UInt64 = 0
    /// The seconds each status read moves `clock` by.
    var statusElapsedSeconds: UInt64 = 0
    /// The number of status reads that answer before every later one fails.
    var statusFailsAfterReads: Int?
    /// The number of status reads that answer before every later one, like
    /// a request to a service that hangs, waits its whole time and fails.
    var statusHangsAfterReads: Int?
    /// Whether a start or reconnect request waits its whole time and fails.
    var startHangs = false
    /// The seconds each status read, and each start or reconnect request,
    /// was given.
    private(set) var statusSeconds: [UInt64] = []
    private(set) var startSeconds: [UInt64] = []
    private(set) var calls: [String] = []
    private(set) var cancelled = false

    init(_ statuses: [RotorFSServiceStatus]) { self.statuses = statuses }

    private func next() -> RotorFSServiceReply {
        let current = statuses.count > 1 ? statuses.removeFirst() : statuses[0]
        return RotorFSServiceReply(success: true, message: nil, status: current)
    }

    func status(seconds: UInt64) throws -> RotorFSServiceReply {
        calls.append("status")
        statusSeconds.append(seconds)
        clock?.advance(by: statusElapsedSeconds)
        if let statusError { throw statusError }
        let reads = calls.filter({ $0 == "status" }).count
        if let statusFailsAfterReads, reads > statusFailsAfterReads {
            throw RotorFSCommandServiceError.unavailable
        }
        if let statusHangsAfterReads, reads > statusHangsAfterReads {
            clock?.advance(by: seconds)
            throw RotorFSCommandServiceError.timedOut
        }
        return next()
    }

    func startConnection(id: UUID, seconds: UInt64) throws -> RotorFSServiceReply {
        calls.append("start \(id)")
        startSeconds.append(seconds)
        if startHangs {
            clock?.advance(by: seconds)
            throw RotorFSCommandServiceError.timedOut
        }
        return startAnswer ?? next()
    }

    func reconnectConnection(
        id: UUID, eventID: UUID, seconds: UInt64
    ) throws -> RotorFSServiceReply {
        calls.append("reconnect \(id) \(eventID)")
        startSeconds.append(seconds)
        if startHangs {
            clock?.advance(by: seconds)
            throw RotorFSCommandServiceError.timedOut
        }
        return next()
    }

    func connectShare(
        trustID: UUID, shareID: UUID, timeoutSeconds: UInt64
    ) throws -> RotorFSTrustAndConnectResult {
        calls.append("connectShare \(trustID) \(shareID) \(timeoutSeconds)")
        guard let connectShareAnswer else { fatalError("Failed: no connectShare answer") }
        return try connectShareAnswer.get()
    }

    func browsePeer(trustID: UUID, seconds: UInt64) throws -> [RotorFSRemoteShare] {
        calls.append("browse \(trustID) \(seconds)")
        clock?.advance(by: browseElapsedSeconds)
        guard let answer = browseAnswers[trustID] else {
            fatalError("Failed: no browse answer")
        }
        return try answer.get()
    }

    func cancel() { cancelled = true }
}

/// A clock that moves one second at each pause, and as the fake waiter
/// says, and never waits.
private final class ManualClock: RotorFSCommandClock {
    private(set) var nowNanoseconds: UInt64 = 1_000_000_000
    let date = observed.addingTimeInterval(300)
    private(set) var pauses = 0

    func pause() {
        pauses += 1
        nowNanoseconds += 1_000_000_000
    }

    func advance(by seconds: UInt64) {
        nowNanoseconds += seconds * 1_000_000_000
    }

    func advance(to reading: UInt64) {
        nowNanoseconds = max(nowNanoseconds, reading)
    }
}

/// Records each line. With `terminal` set, a line is recorded as the
/// command writes it to a terminal or, for false, to a pipe; without it, as
/// the runner passes it.
private final class RecordingOutput: RotorFSCommandOutput {
    let terminal: Bool?
    private(set) var results: [String] = []
    private(set) var messages: [String] = []

    init(terminal: Bool?) { self.terminal = terminal }

    func result(_ text: String) {
        results.append(terminal.map {
            RotorFSCommandTerminalText.result(text, toTerminal: $0)
        } ?? text)
    }

    func message(_ text: String) {
        messages.append(
            terminal == nil ? text : RotorFSCommandTerminalText.message(text))
    }
}

/// Each read takes the next table of `upcoming`, then `table`.
private final class FakeMountTable: RotorFSCommandMountTableReading {
    var table: [RotorFSCommandMountRecord] = []
    var upcoming: [[RotorFSCommandMountRecord]] = []
    var failure: Error?
    private(set) var reads = 0

    func records() throws -> [RotorFSCommandMountRecord] {
        reads += 1
        if let failure { throw failure }
        return upcoming.isEmpty ? table : upcoming.removeFirst()
    }
}

/// Each look takes the next answer; the last one stays. Unchecked: the fake
/// waiter runs every check on the caller's thread.
private final class FakeProcesses: RotorFSCommandProcessListing, @unchecked Sendable {
    var answers: [Result<[RotorFSCommandHolder], POSIXError>] = [.success([])]
    private(set) var calls: [String] = []

    func holders(of mountPoint: String) throws -> [RotorFSCommandHolder] {
        calls.append(mountPoint)
        let answer = answers.count > 1 ? answers.removeFirst() : answers[0]
        return try answer.get()
    }
}

/// Runs each check at once on the caller's thread. With `timesOut`, it
/// answers as for a check still running at its deadline, with the clock at
/// the deadline; `elapsedSeconds` is the time each finished check takes.
private final class FakeWaiter: RotorFSCommandBoundedWaiting {
    let clock: ManualClock
    var timesOut = false
    var elapsedSeconds: UInt64 = 0
    private(set) var deadlines: [UInt64] = []

    init(clock: ManualClock) { self.clock = clock }

    func result<Value: Sendable>(
        by deadline: UInt64, of work: @escaping @Sendable () -> Value
    ) -> Value? {
        deadlines.append(deadline)
        guard !timesOut else {
            clock.advance(to: deadline)
            return nil
        }
        let value = work()
        clock.advance(by: elapsedSeconds)
        return value
    }
}

/// Answers `outcome`. The kernel's table is `tableAfter` once a request is
/// made, where set; otherwise a volume macOS unmounted leaves it, and any
/// other answer leaves it as it is.
private final class FakeUnmounter: RotorFSCommandUnmounting {
    struct Request: Equatable {
        let mountPoint: String
        let force: Bool
        let timeoutSeconds: UInt64
    }

    var outcome = RotorFSCommandUnmountOutcome.unmounted
    var tableAfter: [RotorFSCommandMountRecord]?
    var tableFailureAfter: Error?
    var mounts: FakeMountTable?
    private(set) var requests: [Request] = []

    func unmount(
        mountPoint: String, force: Bool, timeoutSeconds: UInt64
    ) -> RotorFSCommandUnmountOutcome {
        requests.append(Request(
            mountPoint: mountPoint, force: force, timeoutSeconds: timeoutSeconds))
        if let tableFailureAfter {
            mounts?.failure = tableFailureAfter
        } else if let tableAfter {
            mounts?.table = tableAfter
        } else if outcome == .unmounted {
            mounts?.table.removeAll { $0.mountPoint == mountPoint }
        }
        return outcome
    }
}

/// One run of the command against the fakes.
private final class Harness {
    let service: FakeService
    let clock: ManualClock
    let output: RecordingOutput
    let mounts = FakeMountTable()
    let processes = FakeProcesses()
    let unmounter = FakeUnmounter()
    let waiter: FakeWaiter
    var brokerRoot: String? = testBrokerRoot
    /// The Mach service names launchd advertises, by name; nil for any
    /// other, as for a lookup that cannot be made.
    var advertised: [String: Bool] = [:]
    var serviceFailure: Error?
    /// The seconds making the service, and its handshake, move the clock.
    var handshakeSeconds: UInt64 = 0
    private(set) var serviceMade = 0

    init(_ service: FakeService, terminal: Bool? = nil) {
        self.service = service
        let clock = ManualClock()
        self.clock = clock
        output = RecordingOutput(terminal: terminal)
        waiter = FakeWaiter(clock: clock)
        unmounter.mounts = mounts
    }

    func run(_ request: RotorFSCommandRequest) -> RotorFSCommandExit {
        let runner = RotorFSCommandRunner(
            makeService: { [unowned self] in
                self.serviceMade += 1
                self.clock.advance(by: self.handshakeSeconds)
                if let failure = self.serviceFailure { throw failure }
                return self.service
            },
            clock: clock, output: output, mountTable: mounts,
            processes: processes, unmounter: unmounter, waiter: waiter,
            brokerRoot: { [unowned self] in self.brokerRoot },
            isAdvertised: { [unowned self] service in
                self.advertised[service(testTeamIdentifier)]
            },
            versionLine: "rotorfs 9.9 (99)")
        return runner.run(request)
    }
}
