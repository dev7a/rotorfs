import Foundation

// The gate's check that its Swift test compiles can replace a function with
// @_dynamicReplacement, as the file system suite replaces functions of the
// extension: compiled with -enable-implicit-dynamic under the gate's flags,
// a plain method and a free function, neither marked dynamic, run their
// replacements. Without that flag this file does not compile. The
// binary is also the sample the packaging scripts' Mach-O check must refuse
// (script/distribution_signing_policy.sh).

final class Admission {
    private let condition = NSCondition()

    func wait(until deadline: Date) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return condition.wait(until: deadline)
    }

    func admit() -> Int32 {
        wait(until: Date(timeIntervalSinceNow: 5)) ? 0 : EAGAIN
    }
}

func revoke(_ name: String) -> Int32 { name.isEmpty ? EINVAL : 0 }

nonisolated(unsafe) private var timeouts = 0

extension Admission {
    @_dynamicReplacement(for: wait(until:))
    func timedOut(until deadline: Date) -> Bool {
        timeouts += 1
        return false
    }
}

@_dynamicReplacement(for: revoke(_:))
func refusedRevoke(_ name: String) -> Int32 { EIO }

@main
private enum RotorFSDynamicReplacementProbe {
    static func main() {
        guard Admission().admit() == EAGAIN, timeouts == 1, revoke("a") == EIO else {
            fputs("FAIL: a dynamic replacement did not take effect\n", stderr)
            exit(1)
        }
        print("RotorFSDynamicReplacementProbe passed: a method and a function replaced")
    }
}
