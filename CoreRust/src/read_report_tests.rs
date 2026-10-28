use super::*;
use std::sync::atomic::AtomicU64;

/// This test thread's raw monotonic clock, in seconds (clock_hooks).
static NOW: AtomicU64 = AtomicU64::new(0);
fn now() -> f64 {
    f64::from_bits(NOW.load(Relaxed))
}
fn set(seconds: f64) {
    NOW.store(seconds.to_bits(), Relaxed);
}

fn take(force: bool) -> Option<Report> {
    let mut report = Report::default();
    // SAFETY: a local report.
    unsafe { RotorFSReadReportTake(force, &mut report) }.then_some(report)
}

#[test]
fn a_report_covers_its_window_and_resets_it() {
    let _clock = crate::clock_hooks::arm(now, None);
    set(100.0);
    RotorFSReadReportOpen();
    // A forced report closes whatever window was open; the next opens at 100.
    assert!(take(true).is_some());
    set(100.5);
    assert!(take(false).is_none(), "no report is due within the second");

    let total = TOTAL_CALLBACKS.load(Relaxed);
    let lengths = |index: u64| match index {
        2 => 16,
        7 => 3 << 20,
        _ => 4096,
    };
    let mut due = Vec::new();
    for index in 1..=300 {
        if started(lengths(index) as usize) {
            due.push(index);
        }
    }
    let expected: Vec<u64> = (1..=300)
        .filter(|index| (total + index).is_multiple_of(256))
        .collect();
    assert_eq!(due, expected, "every 256th admitted read asks for a report");
    for index in 1..=300 {
        finished(if index == 3 {
            0
        } else {
            lengths(index) as usize
        });
    }
    // Two reads still in flight when the window closes.
    started(4096);
    started(4096);

    set(102.0);
    let report = take(false).expect("a report is due a second after the window opened");
    let bytes: u64 = (1..=300).filter(|&index| index != 3).map(lengths).sum();
    assert_eq!(report.callbacks, 302);
    assert_eq!(report.bytes, bytes);
    assert_eq!(
        (
            report.request_minimum,
            report.request_maximum,
            report.request_latest
        ),
        (16, 3 << 20, 4096)
    );
    assert_eq!(
        report.maximum_concurrency, 300,
        "the peak of reads in flight"
    );
    assert_eq!(report.total_callbacks, total + 302);
    assert_eq!(report.callbacks_per_second, 302.0 / 2.0);
    assert_eq!(report.gigabytes_per_second, bytes as f64 / 2.0 / 1e9);

    // The next window starts from the reads still in flight, and a request
    // size it never saw reports zero.
    finished(4096);
    finished(4096);
    set(102.25);
    let forced = take(true).expect("a forced report is always due");
    assert_eq!(
        (
            forced.callbacks,
            forced.bytes,
            forced.request_minimum,
            forced.request_maximum
        ),
        (0, 8192, 0, 0)
    );
    assert_eq!(forced.maximum_concurrency, 2);
    assert_eq!(forced.callbacks_per_second, 0.0);

    // A report another thread is taking is not waited for.
    let held = WINDOW.lock().unwrap();
    std::thread::scope(|scope| {
        let refused = scope.spawn(|| take(false).is_none()).join().unwrap();
        assert!(
            refused,
            "an unforced report does not wait for the window's lock"
        );
    });
    drop(held);
}
