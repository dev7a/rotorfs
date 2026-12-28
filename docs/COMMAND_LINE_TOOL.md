# Command-line tool

RotorFS includes a command-line tool, `rotorfs`, so you can connect a folder and eject its volume from Terminal or over SSH. It is meant for a Mac that you reach without its screen, such as a Mac mini in a rack. The tool does the everyday steps only. Pairing, sharing a folder and settings stay in the RotorFS app.

This document describes how the tool works and why it is built this way.

## Commands

```text
rotorfs list [--refresh] [--json]
rotorfs connect <folder> [--from <mac>] [--timeout <seconds>]
rotorfs eject <folder> [--from <mac>] [--force] [--timeout <seconds>]
rotorfs status [--json]
rotorfs help
rotorfs --version
```

- `list` shows each paired Mac and the folders it shares, and whether each folder is connected and where its volume is, followed by the saved connections of any Mac that is not paired. The folder list is the one the background service saved last. `--refresh` asks each paired Mac for its current list first.
- `connect` connects a folder and waits until its volume is mounted. It then prints the volume's path. A folder name that more than one paired Mac shares needs `--from` with the name of the Mac. When no saved folder list has the name, `connect` asks the paired Mac computers for their current lists once and looks again.
- `eject` ejects a connected folder's volume. It names the processes that keep files open on the volume and stops, unless you add `--force`.
- `status` shows the build of the background service and each saved connection, with its state and where its volume is. It also says when a volume [waits for the network volume prompt](#the-network-volume-prompt).

`<folder>` is the folder's name as the RotorFS app shows it. A name that matches exactly wins over one that differs only in case. `eject` also accepts the path where the volume is mounted, under `/Volumes`.

### Exit status

| Status | Meaning |
| --- | --- |
| 0 | The command succeeded. |
| 1 | The command failed. The message says why. |
| 2 | The command line is not valid. |
| 3 | The tool cannot use the background service: it is not running or not responding, it is a different build, or it started before RotorFS was updated. The message says which. |
| 4 | The volume is busy. The message names the processes, or says that RotorFS is still waiting to open the volume. |
| 5 | macOS refused the eject. Ejecting over SSH needs an administrator account. |
| 6 | The command timed out. |
| 7 | No folder matches the name, or more than one does. |

`--json` prints one JSON object on standard output, for scripts. Messages go to standard error.

A paired Mac chooses the names of its folders, and a name can hold characters that a terminal acts on: they can move the cursor, rewrite earlier lines or set the window title. So the tool writes each control character other than a tab or a line feed, and each bidirectional embedding, override or isolate control, as the replacement character U+FFFD in its messages and in output to a terminal. Output to a pipe or a file carries the text exactly, so `$(rotorfs connect …)` gets the path as it is, and `--json` writes those characters as `\u` escapes.

## Requirements and limits

- **Someone is logged in.** The background service runs in the session of the user who is logged in at the screen of the Mac. Over SSH, log in as that user. With nobody logged in at the screen, the tool reports that the service is not running. On a Mac without a screen, turn on automatic login for the account that uses RotorFS. macOS allows automatic login only while FileVault is off.
- **Some steps happen on the screen.** Turning on the Finder integration, allowing the background service, the permission prompts at the first mount and pairing all need someone at the screen. Use Screen Sharing for these once, and again for the Finder integration after every update, because replacing the app turns Finder integration off. Until someone answers [the network volume prompt](#the-network-volume-prompt), the volume cannot be ejected. Turning off **Read ahead in large files** in **Settings → Advanced** before the first connect avoids that prompt.
- **Open RotorFS at the screen after you install or update it.** The first time a downloaded copy of RotorFS starts, macOS can ask at the screen whether to open it. While that question waits for an answer, macOS holds the tool before its first instruction. So the tool prints nothing, and `--timeout` does not end the wait. macOS can also ask when nobody opened the app: after you uninstall RotorFS and install it again, launchd starts the background service from the new copy by itself. Open RotorFS once at the screen, or through Screen Sharing, and answer macOS before you use the tool over SSH.
- **Ejecting over SSH needs an administrator account.** macOS asks a standard account for an administrator's password before it ejects a volume that another process mounted, and an SSH session cannot show that prompt.
- **Eject before an update.** Replacing the app ejects every RotorFS volume that is still mounted, and changes not yet sent to the sharing Mac can be lost. On a Mac you reach over SSH, eject each volume with `rotorfs eject` before you replace the app. If you installed RotorFS with Homebrew, `brew upgrade` replaces RotorFS too, so eject every RotorFS volume and quit RotorFS before you run it.
- **The tool and the app come from the same build.** The background service answers the handshake with its build identifier, and the tool works only with a service that carries its own, so the tool in the app matches the service that the app installed. A tool from another build of RotorFS, such as the one on a newer disk image, stops with status 3 and RFS-321, which says that the background service is from a different version. While an update finishes, the service of the replaced copy keeps running until no volume on this Mac and no other computer uses its folders. When the app is replaced in Finder, that service's code leaves the disk, so the tool cannot verify the service: it stops with status 3, says that the background service isn't running or isn't responding, and suggests trying again once the update finishes.
- **After the first update to a version with the tool, turn RotorFS off and on.** launchd keeps the job it loaded for the background service at login, or when RotorFS registered the service, with the Mach service names of the copy of RotorFS it loaded the job from. After an update from a version without the tool, the background service runs from the installed copy, but its job offers only the app's service name, not the tool's. The tool tells this case apart and stops with status 3: "RotorFS’s background service started before RotorFS was updated, so it doesn’t accept the rotorfs command yet." Its next lines say to eject RotorFS volumes in Finder, then turn RotorFS off and on in System Settings → General → Login Items & Extensions, which submits the job again from the installed copy, and that logging out and back in, or restarting the Mac, works too. Turning RotorFS off stops the background service, so do it when no volume is mounted on this Mac and no other computer is using its folders. Someone is at the screen after every update anyway, to turn Finder integration back on. [`script/install_release.sh`](DEVELOPMENT.md#install-a-disk-image-with-the-script) registers the background service again as it installs, so an update installed with it needs neither.

## How the tool reaches the background service

The tool is a client of the RotorFS background service, like the app. It does not mount anything itself.

- **A separate service name.** The background service listens on a second Mach service, below the same App Group as the app's service. The tool connects only to that one.
- **A short list of requests.** That service accepts only these requests: the handshake, status, starting a saved connection, reconnecting an interrupted one, connecting a folder that a paired Mac shares, and refreshing the folder list of a paired Mac. It cannot pair, approve or decline a pairing request, unpair, share a folder or change its access, open the folder chooser, ask for notification permission, upgrade a connection or change settings.
- **Only the tool, only the same user.** The service checks the tool's code signature (Apple-issued, the same team, the tool's own identifier) and that it runs as the same user as the service. The tool in turn checks the service's code signature.
- **Polls are not the app's.** The app's polls tell the background service that the app is open, which decides whether a pairing request shows a notification. Requests from the tool never count as the app's polls, so running `rotorfs status` in a loop does not hide a pairing request.

## Connect

1. The tool reads the service's status and finds the folder by name in the folder lists of the paired Mac computers and in the saved connections of this Mac. When the folder's volume is already mounted and ready, the tool prints its path at once and ends, after a second look when the volume [may wait for the network volume prompt](#the-network-volume-prompt). The folder lists are the ones the service saved last. When none of them has the name, the tool asks each active paired Mac, or only the one `--from` names, for its current list, within the timeout, printing "Asking <Mac> for its folders…" for each. A Mac that refuses or does not answer in time is passed over. The tool then reads the status again, within the time left or in one second when none is left, and looks once more. A name that matches more than one folder is not looked for again. When still no folder matches, the tool stops with status 7: "No paired Mac lists a folder named “<folder>”, and no saved connection has that name." Its hint is `rotorfs list --refresh` when a Mac refused or did not answer in time, or when the time ran out before every Mac was asked, and `rotorfs list` otherwise. When `--from` names a Mac that has no listed folder and no saved connection, the message is "No Mac named “<mac>” has a folder for this Mac." instead, and its hint is `rotorfs list`, also when that Mac refused or did not answer in time.
2. If the folder has a saved connection, the tool asks the service to start it. If the connection was interrupted and its volume is still mounted, it asks the service to reconnect it instead. A connection that is stopped, or that failed with nothing to resume, while its volume is still mounted, ends the command with status 1: "“<folder>” is still mounted from an earlier session. Run rotorfs eject <folder>, then connect again." Otherwise the tool asks the service to connect the folder from the paired Mac, which saves a connection and starts it.
3. While another connection is still starting, the tool waits for it first. Two connections that set up their links at the same moment can fail one of them, so the tool starts one at a time, as the app does. The tool starts nothing once the timeout has passed. When the time runs out while it waits for another connection, it stops with status 6 and names that connection's folder: "“<other folder>” was still connecting when the time ran out." When the time runs out while it asks for the folder lists, it still looks for the folder once more, and stops with status 7 when no folder matches, as in step 1. When a folder matches then, or when the time runs out at any other point before it asks the service to start, reconnect or connect the folder, it stops with status 6, "The time ran out before “<folder>” started connecting."
4. The tool reads the status once a second until the connection is running with its volume mounted, the connection fails or stops, the Mac is unpaired, or the timeout passes (60 seconds by default).

The timeout also bounds the requests to the background service on the way. Status, start and reconnect requests, like the requests for folder lists, wait for the time left, in whole seconds rounded up, and never more than 40 seconds. A status, start or reconnect request still waiting when the time runs out ends the command with status 6. One that reaches its 40 seconds while time is left ends it with status 3, as for a service that isn't responding. A folder list request that gets no answer in its time does not end the command: the tool passes over that Mac, as in step 1. The request to connect a folder from a paired Mac waits for all the time left. The status read after asking for the folder lists is made even when no time is left, and waits one second. The first request also connects to the service, and the handshake waits up to 10 seconds of its own: a service that does not answer it ends the command with status 3.

When the service refuses, or the connection fails, the tool prints the service's sentence with its report code. A sentence that says to eject the volume in Finder and connect again is followed by the same steps for Terminal: "From Terminal, run: rotorfs eject <folder>, then rotorfs connect <folder>." In these commands, and in the one after "still mounted from an earlier session", `<folder>` is written so that bash and zsh read it back as the folder's name: in single quotes when it holds anything but letters, digits and `._-+@%:/`. It comes after `--` when it starts with a hyphen, and after `--from` and the name of its Mac when another folder answers to the same name, even in another case. No command is written for a name that starts with a slash, which `rotorfs eject` reads as a mount point, for a name with a control character, or for a name that `--from` cannot single out. The service's sentence then stands alone, and the earlier-session message says "Eject it with rotorfs eject, then connect again." A Finder sentence that says to pair again, not to connect again, gets no commands either.

Interrupting the tool with Control-C ends its request, and so do a closed SSH session (SIGHUP) and a termination request (SIGTERM). The service cancels a request whose client went away. A connection that the service has already started is not cancelled: it goes on connecting after the tool ends, whether a signal or the timeout ended it, and `rotorfs status` shows it. A signal ends the tool even while its output waits on a pipe that nobody reads, and the tool then ends by that signal, as a shell script expects of an interrupted command. An eject that has already asked macOS to unmount the volume may still finish. A signal that the parent process set to be ignored stays ignored: `nohup rotorfs connect …` keeps waiting after the SSH session closes, and Control-C in the terminal does not stop a background job that a script started.

## The network volume prompt

Each time a folder connects or reconnects over Thunderbolt RDMA, or its connection is upgraded to it, while **Read ahead in large files** is on, the background service opens the volume's root folder. The first time, macOS asks whether RotorFS may access files on a network volume, and holds the open until someone answers. An open in progress keeps the volume from unmounting. A forced unmount takes the volume out of the mount table, which ends the connection, and then waits for the open. Until it finishes, the volume's folder stays in `/Volumes` and the folder cannot connect again. It finishes by itself once someone answers the prompt. No process has a file open on the volume in the meantime, so a list of open files does not show it.

The background service therefore notes each such open, from before it starts until it returns, and its status says for each saved connection whether one is in progress. The note names the connection and not the volume's mount point, because the open can outlast both the connection and the volume's place in the mount table.

An open that macOS does not hold is over in a moment. When the status shows one in progress, the tool reads the status again a second later, and reports the volumes that both reads show:

- `connect` prints the volume's path and succeeds, then says that RotorFS is still waiting to open the volume. This read comes after the volume is ready and takes two seconds at most with the wait before it, so the command can end after the timeout. If it fails, the command succeeds without the message.
- `status` says so after the list of connections, also for a connection that has ended while its open still waits. `status --json` gives each connection an `awaitsAccess` value. If the second read fails, the list stands: the message and the value are left out.
- `eject` stops with status 4 before it checks for open files, with `--force` too: "“<folder>” can’t be ejected yet: RotorFS is still waiting to open it for read-ahead." It reads the status again only when the first read shows an open of the folder's own volume, and if that read fails, it ejects nothing.

The background service knows that the open waits, but not what it waits for. macOS does not tell an app that its prompt is showing. So each message says that macOS is probably asking, on the screen of this Mac, and to answer the prompt there or through Screen Sharing.

## Eject

The background service cannot unmount a volume. The tool is not sandboxed, so it can ask macOS to unmount one, the same way Finder does. `--timeout` (30 seconds by default) bounds the open-file check and the unmount together.

Before it checks for open files, the tool stops with status 4 when the volume [waits for the network volume prompt](#the-network-volume-prompt).

1. **Find the volume.** The tool reads the kernel's mount table, which lists the mounts of every user, and keeps only this user's RotorFS volumes: the mounts whose file system type is `rotorfs` and whose source names, as its broker socket, a path in this user's App Group folder, `~/Library/Group Containers/<team>.com.dev7a.RotorFS.ipc/b/`. The background service mounts each volume through a socket in that folder, and the file system extension refuses a socket outside it, so another user's volume never matches, and a mount whose source names no socket counts as another user's. Of those mounts, the tool requires one whose source names the connection's identifier. It takes the mount point from that record, never from the command line, so it cannot eject anything that is not the volume of one of this user's saved connections. Disk Arbitration's description of the disk at that mount point must name the same file system type and mount point too.
2. **Check for open files.** The tool lists the processes that have files open on the volume, a working folder on it, or a file from it mapped into memory. If there are any, it prints each process's name and ID and stops with status 4. An attempt to unmount a busy volume fails, and the attempt itself can leave the connection unable to read until the volume is ejected. The tool lists only the processes this user can see, and a process can open a file after the check, so the check narrows that window without closing it. The tool works from the root folder, so its own working folder never holds the volume. A file it inherited can, such as output redirected to a file on the volume, and then the tool lists itself. The check reads the open files of every process this user can see, on every volume, and a file system that does not answer holds it up, so it gets the eject's time and no more. If it has not finished by then, the tool stops with status 6: "rotorfs could not check which processes have files open on <mount point> in <seconds> seconds." If the list cannot be read, the tool stops with status 1. With `--force`, the tool says that it could not check and goes on, in both cases. The time starts when the check does, after the tool reads the status and the mount table. After the check, the tool reads the mount table again and goes on only if the same connection's volume is still at that mount point.
3. **Unmount.** The tool asks Disk Arbitration to unmount the volume and waits for the rest of the eject's time, one second at least. A busy volume ends the command with status 4, a refusal for lack of rights with status 5, and no answer in time with status 6, which names the seconds macOS had. When Disk Arbitration does not recognize the disk at the mount point, the tool stops with status 1: "macOS does not recognize the volume at <mount point> right now." `--force` names the processes and unmounts even while files are open: the processes that hold them lose them, and changes not yet written to the sharing Mac can be lost. When Disk Arbitration finds no volume to unmount, the tool says "macOS does not find the volume: it is ejected, or another eject is under way." and goes on to confirm.
4. **Confirm.** After Disk Arbitration unmounts the volume, the tool reads the kernel's mount table and the service's status once a second, for up to 10 seconds. Each read of the status waits only for the time left, one second at least. It prints "Ejected" once the mount table does not list the volume and the service does not show it as mounted. A connection that was interrupted keeps its failed state after the eject, so the volume, not the state, is what the tool waits for. A Finder eject is noticed the same way. When the mount table does not list the volume but the service still shows it after 10 seconds, or its status cannot be read, the tool says that macOS ejected the volume and ends with status 0. When the mount table still lists the volume after 10 seconds, the tool stops with status 1: "“<folder>” is mounted again." When Disk Arbitration found no volume to unmount, one read without the volume is not enough, because a volume leaves the mount table while another process tries to unmount it and comes back when that attempt fails. In that case the tool reads the table once a second for the whole 10 seconds and the service's status only at the end. A read that lists the volume stops the tool at once with status 1: "“<folder>” is still mounted; another eject may be under way." A table it cannot read stops it with status 1 too: "The mount table could not be read, so rotorfs cannot tell whether “<folder>” is ejected." After Disk Arbitration unmounted the volume, by contrast, a table the tool cannot read counts as the volume gone. When no read lists the volume, the tool prints "Ejected" if the service shows it gone, and otherwise says that macOS ejected it; both end with status 0. A volume that another process's unmount attempt hides for longer than 10 seconds is still reported as ejected.

The tool uses Disk Arbitration directly, not `diskutil`. `diskutil` reads the volume's root folder before it unmounts, and on a network volume that read can wait for a privacy approval that nobody can give over SSH.

## Packaging

- The tool is `RotorFS.app/Contents/Helpers/rotorfs`, next to the background service.
- It is signed with the same Developer ID and the hardened runtime, and notarized with the app. It claims no entitlements, so it needs no provisioning profile. Its target names an empty entitlements file, because Xcode signs a command-line tool target without one with `com.apple.application-identifier`.
- It is not sandboxed, because macOS lets only an unsandboxed process unmount a volume that another process mounted.
- It carries its own information property list, embedded in the binary, with its identifier and the build identifier it compares with the service's.

### Homebrew

A Homebrew cask installs the app and links the tool onto the path:

```ruby
cask "rotorfs" do
  version "1.2.3,9"
  sha256 "…"

  url "https://github.com/dev7a/rotorfs/releases/download/v#{version.csv.first}/RotorFS-#{version.csv.first}-#{version.csv.second}.dmg"
  name "RotorFS"
  desc "Fast shared folders between Mac computers over Thunderbolt 5"
  homepage "https://dev7a.github.io/rotorfs/"

  livecheck do
    url :url
    regex(/^RotorFS-(\d+(?:\.\d+)+(?:-beta\.\d+)?)-(\d+)\.dmg$/)
    strategy :github_releases do |json, regex|
      json.flat_map do |release|
        next [] if release["draft"]

        release["assets"].filter_map do |asset|
          match = asset["name"].match(regex)
          "#{match[1]},#{match[2]}" if match
        end
      end
    end
  end

  depends_on macos: :golden_gate

  app "RotorFS.app"
  binary "#{appdir}/RotorFS.app/Contents/Helpers/rotorfs"
end
```

`script/release/cask.py` writes this file from a release's version and build number and its disk image, or the image's SHA-256 from the release's `SHA256SUMS`. The image's name carries the build number as well as the version, so the cask's version carries both, separated by a comma as Homebrew's convention is, and the download address takes them apart with `version.csv`. The `livecheck` block lets `brew livecheck` find the newest release, betas included: it reads the version and the build number from the names of the disk images that GitHub lists. Without the block, Homebrew reads only the repository's tags, which carry no build number, and leaves out every beta. The description says that RotorFS works between Mac computers. `brew style` reports that as one offense, "Description shouldn't contain the platform", which does not affect installing. The file goes in the `dev7a/homebrew-tap` repository, from which `brew install --cask dev7a/tap/rotorfs` installs it. A manual step of each release publishes it there, once the release and its `SHA256SUMS` are public: the step generates the cask from that file and commits it to the tap.

## Testing

- `script/test.sh` builds the tool in its release configuration and runs its unit tests: the command line, folder matching and the second look after the folder lists are refreshed, the service failures, including a job that offers only the app's service name, the eject decision for each mount table case, another user's volumes, the deadline of the open-file check, the exit status for each Disk Arbitration result, the confirmation against the mount table, a volume that waits for the network volume prompt, the terminal text and the JSON output.
- The service tests pin the tool's listener: its code requirement admits the tool alone, its interface carries only the requests above, and its requests never count as the app's polls.
- The packaging checks require exactly the background service and the tool in `Contents/Helpers`, the tool's identifier and team, no entitlements, and its embedded build identifier.
- `script/release/test_cask.py` checks the cask's text, the download address its version expands to, the image's hash, and every input the generator refuses.
- On hardware: connect and eject over SSH on a Mac where the user is logged in, eject a busy volume (status 4, the volume keeps working), connect the first folder over Thunderbolt RDMA and leave the network volume prompt unanswered (`connect` and `status` say so, `eject` stops with status 4, and the volume ejects once the prompt is answered), and run the tool with nobody logged in (status 3).

## Known gaps

- **An eject in Finder during the network volume prompt.** The tool refuses to eject a volume that waits for [the prompt](#the-network-volume-prompt), but Finder does not ask it. A forced eject there leaves the volume's folder in `/Volumes` until someone answers the prompt.
- **A failed unmount of a busy volume.** While macOS tries to unmount a volume, the volume leaves the mount table even when the attempt then fails. The connection reads that as an eject and stops, and the volume stays mounted without a working connection. The tool's open-file check avoids this for its own ejects. The fix belongs in the connection, for every eject, including one in Finder.
- **Connections started from the app and the tool at the same time.** The tool waits while a connection starts, but the app does not wait for the tool. Moving the one-at-a-time rule into the background service covers both.
- **The first update to a version with the tool.** After it, the tool stops with status 3 and the message that the background service started before RotorFS was updated, until this user turns RotorFS off and on in Login Items & Extensions, logs out and back in, or restarts the Mac, unless `script/install_release.sh` installed the update. The app does not register the background service again for this: registering it again stops a running service, which may be serving volumes on this Mac or other computers, so the app would have to wait until nothing uses it.
- **`brew upgrade` is checked only in a virtual machine, with no volume mounted.** The cask replaces the app as a drag does, and neither ejects the volumes nor quits RotorFS first. Eject every RotorFS volume and quit RotorFS before you run it.
