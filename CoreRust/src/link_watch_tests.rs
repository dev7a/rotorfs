//! The link watcher over the made-up registry (iokit_hooks): its watches,
//! the one notification it starts, and what an ended peer interface fences.
//! Tests run in parallel, so each uses device names and RIDs of its own.
use super::*;
use crate::iokit_hooks;

fn fence() -> Arc<Fence> {
    Arc::new(Fence::new())
}

/// A lost link fences every lane watched on its device, and marks each lost,
/// and nothing else; a watch that dropped is no longer fenced.
#[test]
fn a_lost_link_fences_only_the_lanes_watched_on_its_device() {
    let (first, second, other) = (fence(), fence(), fence());
    let first_watch = watch(b"rdma_test10", &first);
    let _second = watch(b"rdma_test10", &second);
    let _other = watch(b"rdma_test11", &other);
    assert_eq!(lost(b"rdma_test10"), 2);
    assert!(first.is_set() && second.is_set() && !other.is_set());
    assert!(first.lost() && second.lost() && !other.lost());
    // A name is matched whole.
    assert_eq!(lost(b"rdma_test1"), 0);
    drop(first_watch);
    first.clear();
    second.clear();
    assert_eq!(lost(b"rdma_test10"), 1);
    assert!(!first.is_set() && second.is_set() && !other.is_set());
}

/// The first watch starts the watcher: one terminated notification for the
/// peer interface class, on a port with a dispatch queue, whose iterator it
/// has read to the end, which arms it.
#[test]
fn the_watcher_starts_one_terminated_notification_on_its_own_queue() {
    let _watch = watch(b"rdma_test20", &fence());
    let _again = watch(b"rdma_test21", &fence());
    let n = iokit_hooks::notification().expect("started");
    assert_eq!(n.kind.as_bytes(), b"IOServiceTerminate");
    assert_eq!(n.class.as_bytes(), b"AppleThunderboltRDMAPeerInterface");
    assert!(n.queued && n.drained);
}

/// An ended peer interface fences the lanes on the device whose RID it
/// carries and marks them lost, the watcher releases every reference it was
/// handed, and it writes one line to the unified log: the device, the lanes
/// it fenced and the uptime clock's time.
#[test]
fn an_ended_peer_fences_the_lanes_on_its_device() {
    iokit_hooks::interface(b"rdma_test30", 330);
    iokit_hooks::interface(b"rdma_test31", 331);
    let (on, off) = (fence(), fence());
    let _on = watch(b"rdma_test31", &on);
    let _off = watch(b"rdma_test30", &off);
    assert_eq!(iokit_hooks::end(Some(331)), 0);
    assert!(on.is_set() && on.lost() && !off.is_set());
    let lines = iokit_hooks::logged("device=rdma_test31 ");
    assert_eq!(lines.len(), 1);
    let (kind, line) = &lines[0];
    assert_eq!(*kind, libc::OS_LOG_TYPE_DEFAULT);
    let at = line
        .strip_prefix("event=link_lost device=rdma_test31 lanes=1 uptime_ns=")
        .expect("the line's fields");
    assert!(at.parse::<u64>().is_ok_and(|at| at > 0), "{line}");
}

/// A peer interface with no RID, or whose RID names no RDMA device, fences
/// nothing, and the watcher still releases what it was handed.
#[test]
fn an_ended_peer_of_no_known_device_fences_nothing() {
    iokit_hooks::interface(b"rdma_test40", 340);
    let lane = fence();
    let _lane = watch(b"rdma_test40", &lane);
    assert_eq!(iokit_hooks::end(Some(341)), 0);
    assert_eq!(iokit_hooks::end(None), 0);
    assert!(!lane.is_set());
    assert_eq!(
        iokit_hooks::logged("device=none rid=341 ").len(),
        1,
        "the unknown peer is logged"
    );
}

/// A peer that ends once the watcher's notification is added, before the
/// watcher first reads its iterator, fences the lane whose watch started the
/// watcher: that lane is registered before the watcher starts. The lane's
/// watch must be the process's first, so the test runs alone in a child.
#[test]
fn a_peer_ending_as_the_watcher_starts_fences_the_first_lane() {
    const CHILD: &str = "ROTORFS_LINK_WATCH_FIRST_CHILD";
    if std::env::var_os(CHILD).is_none() {
        let output = crate::child_process::output(
            &std::env::current_exe().unwrap(),
            &[
                "--exact",
                "link_watch::tests::a_peer_ending_as_the_watcher_starts_fences_the_first_lane",
                "--test-threads=1",
            ],
            &[(CHILD, "1")],
        );
        // A child that matched no test would also succeed.
        let stdout = String::from_utf8_lossy(&output.stdout);
        assert!(
            output.status.success() && stdout.contains("test result: ok. 1 passed;"),
            "{stdout}\n{}",
            String::from_utf8_lossy(&output.stderr)
        );
        return;
    }
    iokit_hooks::interface(b"rdma_test80", 380);
    iokit_hooks::end_when_armed(Some(380));
    let lane = fence();
    let _lane = watch(b"rdma_test80", &lane);
    assert!(lane.is_set() && lane.lost());
    assert_eq!(
        iokit_hooks::logged("device=rdma_test80 lanes=1 ").len(),
        1,
        "the ended peer is logged with the lane it fenced"
    );
}

/// A lost link is recorded for its device, whether or not a lane is watched
/// there, with the time it went: a loss since a time is answered by name,
/// matched whole, and a later loss of the same device moves its time on.
#[test]
fn a_lost_link_is_recorded_for_its_device() {
    let before = crate::clock::nanoseconds(libc::CLOCK_UPTIME_RAW);
    assert!(!lost_since(b"rdma_test50", 0));
    assert_eq!(lost(b"rdma_test50"), 0);
    assert!(lost_since(b"rdma_test50", before));
    assert!(!lost_since(b"rdma_test5", 0) && !lost_since(b"rdma_test51", 0));
    let after = crate::clock::nanoseconds(libc::CLOCK_UPTIME_RAW) + 1;
    assert!(!lost_since(b"rdma_test50", after));
    // The clock moves in steps longer than a nanosecond, so the second loss
    // waits until the clock reaches `after`: the time it records is then at
    // or past it.
    while crate::clock::nanoseconds(libc::CLOCK_UPTIME_RAW) < after {
        std::hint::spin_loop();
    }
    lost(b"rdma_test50");
    assert!(lost_since(b"rdma_test50", after));
    // SAFETY: a terminated name, and no name at all.
    unsafe {
        assert!(RotorFSLinkLostSince(c"rdma_test50".as_ptr(), before));
        assert!(!RotorFSLinkLostSince(c"rdma_test52".as_ptr(), 0));
        assert!(!RotorFSLinkLostSince(ptr::null(), 0));
    }
}

/// An ended peer interface records its device's loss as the lanes there
/// are fenced.
#[test]
fn an_ended_peer_records_its_device() {
    iokit_hooks::interface(b"rdma_test60", 360);
    let before = crate::clock::nanoseconds(libc::CLOCK_UPTIME_RAW);
    let _watch = watch(b"rdma_test60", &fence());
    assert_eq!(iokit_hooks::end(Some(360)), 0);
    assert!(lost_since(b"rdma_test60", before));
}
