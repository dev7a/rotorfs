//! Watch ownership and balanced source effects, on real read sources over a
//! socketpair. The test holds the watch's queue (dispatch_hooks), so every
//! source's suspensions and cancellation are recorded as libdispatch applies
//! them; a source left suspended at release would end the process.
use super::*;
use crate::{
    control_hooks,
    dispatch_hooks::{self, Hold},
};
use std::{
    io::Write,
    os::{fd::IntoRawFd, unix::net::UnixStream},
    sync::atomic::{AtomicUsize, Ordering},
};

/// Fields drop in order: the hold goes before the watch releases its queue,
/// whose address a later queue may take.
struct Fixture {
    hold: Hold,
    watch: Watch,
    control: Option<Box<Control>>,
    /// The descriptor the control owns.
    descriptor: c_int,
    peer: UnixStream,
    events: Arc<AtomicUsize>,
}
impl Fixture {
    fn new() -> Self {
        let (local, peer) = UnixStream::pair().unwrap();
        let watch = Watch::new(Arc::new(Condition::new()), c"com.dev7a.RotorFS.test-watch");
        let hold = dispatch_hooks::hold(watch.queue.raw());
        let descriptor = local.into_raw_fd();
        Self {
            watch,
            control: crate::control::create(descriptor),
            descriptor,
            peer,
            events: Arc::new(AtomicUsize::new(0)),
            hold,
        }
    }
    fn start(&self) -> c_int {
        let events = Arc::clone(&self.events);
        let readable: Readable = Arc::new(move |_| {
            events.fetch_add(1, Ordering::SeqCst);
        });
        // SAFETY: the exclusive fixture stands in for the reader monitor.
        match unsafe { self.watch.start(self.control.as_deref(), readable) } {
            Ok(()) => 0,
            Err((_, code)) => code,
        }
    }
    fn pending(&self, pending: bool) {
        self.watch.pending(pending);
    }
    fn stop(&self) {
        // SAFETY: as above.
        unsafe { self.watch.stop() };
    }
    fn sources(&self) -> Vec<dispatch_hooks::Source> {
        self.hold.sources()
    }
    /// Waits until the watch queue has run everything delivered so far,
    /// cancel handlers included.
    fn fence(&self) {
        self.watch.queue.fence();
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        self.stop();
        self.fence();
    }
}
/// Waits until the watched duplicate is closed: libdispatch runs a cancel
/// handler on the queue once it has taken the source's descriptor back.
fn await_close(close: &control_hooks::CloseWatch) {
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(60);
    while !close.closed() {
        assert!(
            std::time::Instant::now() < deadline,
            "the duplicate was not closed within 60 s"
        );
        std::thread::sleep(std::time::Duration::from_millis(1));
    }
}
/// Watches every recorded source's duplicate for its close, from now on.
fn watch_closes(sources: &[dispatch_hooks::Source]) -> Vec<control_hooks::CloseWatch> {
    sources
        .iter()
        .map(|source| control_hooks::watch_close(source.descriptor))
        .collect()
}
/// Holds the serial queue busy until the returned sender sends or drops,
/// and returns once the work that holds it runs on the queue.
fn block(queue: &Queue) -> std::sync::mpsc::Sender<()> {
    /// The work's signal that it runs, and the test's release.
    type Context = (std::sync::mpsc::Sender<()>, std::sync::mpsc::Receiver<()>);
    unsafe extern "C" fn wait(context: *mut c_void) {
        // SAFETY: the blocker's boxed pair, consumed once.
        let (running, release) = *unsafe { Box::from_raw(context.cast::<Context>()) };
        let _ = running.send(());
        let _ = release.recv();
    }
    unsafe extern "C" {
        fn dispatch_sync_f(
            queue: *mut c_void,
            context: *mut c_void,
            work: unsafe extern "C" fn(*mut c_void),
        );
    }
    let (sender, release) = std::sync::mpsc::channel();
    let (running, ran) = std::sync::mpsc::channel::<()>();
    let queue = queue.raw() as usize;
    std::thread::spawn(move || {
        let context: *mut Context = Box::into_raw(Box::new((running, release)));
        // SAFETY: a live queue; the work consumes the boxed pair.
        unsafe { dispatch_sync_f(queue as *mut c_void, context.cast(), wait) };
    });
    ran.recv_timeout(std::time::Duration::from_secs(60))
        .expect("the blocker did not run on the queue within 60 s");
    sender
}
#[test]
fn pending_replacement_cancellation_and_delayed_handler_release() {
    for complete in [false, true] {
        let f = Fixture::new();
        // A blocked queue delays every cancel handler, as an event still
        // running delays its own source's.
        let release = block(&f.watch.queue);
        assert_eq!(f.start(), 0);
        f.pending(true);
        f.pending(true);
        f.stop();
        f.stop();
        assert_eq!(f.start(), 0);
        assert_eq!(f.start(), 0);
        let sources = f.sources();
        assert_eq!(sources.len(), 3);
        assert!(sources[0].cancelled && sources[1].cancelled && !sources[2].cancelled);
        assert_eq!(sources[0].resumes, 2);
        assert_eq!(sources[1].resumes, 1);
        assert_eq!(sources[2].suspended, 1);
        // The blocked queue holds every cancel handler: nothing closed yet.
        let closes = watch_closes(&sources);
        assert!(closes.iter().all(|c| !c.closed()));
        if complete {
            f.pending(false);
            f.pending(false);
        }
        f.stop();
        f.stop();
        // SAFETY: the fixture serialized every transition.
        assert_eq!(unsafe { (*f.watch.state.get()).descriptor }, -1);
        let sources = f.sources();
        assert!(sources.iter().all(|s| s.cancelled && s.suspended == 0));
        assert_eq!(sources[2].resumes, 1);
        assert!(closes.iter().all(|c| !c.closed()));
        drop(release);
        closes.iter().for_each(await_close);
        assert_eq!(f.events.load(Ordering::SeqCst), 0);
    }
}
#[test]
fn an_event_reaches_the_watch_with_its_own_duplicate() {
    let mut f = Fixture::new();
    let delivered = Arc::new(std::sync::Mutex::new(Vec::new()));
    let seen = Arc::clone(&delivered);
    let readable: Readable = Arc::new(move |descriptor| seen.lock().unwrap().push(descriptor));
    // SAFETY: the exclusive fixture stands in for the reader monitor.
    unsafe { f.watch.start(f.control.as_deref(), readable) }.unwrap();
    f.peer.write_all(&[1]).unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(60);
    while delivered.lock().unwrap().is_empty() {
        assert!(
            std::time::Instant::now() < deadline,
            "the unread byte's event did not reach the watch within 60 s"
        );
        std::thread::sleep(std::time::Duration::from_millis(1));
    }
    let watched = f.sources()[0].descriptor;
    let close = control_hooks::watch_close(watched);
    assert_eq!(delivered.lock().unwrap().first(), Some(&watched));
    // A pending response suspends the source, so the unread byte delivers
    // nothing more once the queue has run the events it was given before.
    f.pending(true);
    let source = f.sources()[0];
    assert_eq!((source.suspended, source.suspends), (1, 1));
    f.fence();
    let count = delivered.lock().unwrap().len();
    f.fence();
    assert_eq!(delivered.lock().unwrap().len(), count);
    f.pending(false);
    assert!(!close.closed());
    f.stop();
    await_close(&close);
}
#[test]
fn demand_leases_keep_watch_live_and_preserve_response_suspension() {
    for stop_while_held in [false, true] {
        let f = Fixture::new();
        assert_eq!(f.start(), 0);
        // SAFETY: the fixture models two successive retained demand families;
        // each lease is balanced even if cancellation retires the source.
        let leases = unsafe { [f.watch.acquire_demand(), f.watch.acquire_demand()] };
        f.pending(true);
        f.pending(false);
        let source = f.sources()[0];
        assert_eq!(source.suspends, 1);
        assert_eq!(source.suspended, 0);
        // SAFETY: releases the first family's independently held lease.
        assert_eq!(unsafe { f.watch.release_demand(leases[0]) }, Some(false));
        assert_eq!(f.sources()[0].suspended, 0);
        if stop_while_held {
            f.stop();
            assert_eq!(f.sources()[0].suspended, 0);
            assert_eq!(f.start(), 0);
            assert_eq!(f.sources()[1].suspended, 0);
        }
        f.pending(true);
        // SAFETY: releases the final family; the pending response still suspends.
        assert_eq!(unsafe { f.watch.release_demand(leases[1]) }, Some(true));
        assert_eq!(f.sources().last().unwrap().suspended, 1);
        f.pending(false);
        assert_eq!(f.sources().last().unwrap().suspended, 0);
        f.stop();
    }
}
#[test]
fn observed_failure_suspends_only_until_the_last_demand_lease_retires() {
    let f = Fixture::new();
    assert_eq!(f.start(), 0);
    // SAFETY: independent families retain this watch; the fixture models
    // monitor ownership.
    let leases = unsafe { [f.watch.acquire_demand(), f.watch.acquire_demand()] };
    assert_eq!(f.sources()[0].suspended, 0);
    // SAFETY: models a metadata/session failure under the reader monitor.
    // Repeat publication must not double-suspend a source already held for it.
    unsafe {
        assert!(f.watch.defer_if_demand());
        assert!(f.watch.defer_if_demand());
    }
    assert_eq!(f.sources()[0].suspended, 1);
    f.pending(true);
    f.pending(false);
    // SAFETY: each family releases exactly once; the first is not the final owner.
    assert_eq!(unsafe { f.watch.release_demand(leases[0]) }, Some(false));
    assert_eq!(f.sources()[0].suspended, 1);
    // SAFETY: the final lease release permits cleanup and balances the EOF
    // suspension.
    assert_eq!(unsafe { f.watch.release_demand(leases[1]) }, Some(true));
    let source = f.sources()[0];
    assert_eq!(
        (source.suspended, source.suspends, source.resumes),
        (0, 1, 2)
    );
    // SAFETY: no borrower remains; a new failure must take immediate cleanup.
    assert!(!unsafe { f.watch.defer_if_demand() });
}
#[test]
fn retired_callback_tokens_cannot_release_or_suspend_a_replacement_watch() {
    for pending in [false, true] {
        let f = Fixture::new();
        assert_eq!(f.start(), 0);
        // SAFETY: models two callback-held families whose actual borrowers
        // have returned at the failed volume's final retirement election.
        let old = unsafe { [f.watch.acquire_demand(), f.watch.acquire_demand()] };
        // SAFETY: reader monitor held; failure only publishes/suspends here.
        assert!(unsafe { f.watch.defer_if_demand() });
        f.pending(pending);
        // SAFETY: known-final failure, no remaining foreground borrower.
        unsafe { f.watch.retire_demands() };
        assert_eq!(f.sources()[0].suspended, i32::from(pending));
        f.stop();
        f.pending(false); // a joined restart clears the pending response
        assert_eq!(f.start(), 0);
        assert_eq!(f.sources()[1].suspended, 0);
        // SAFETY: no new demand exists. Old callback objects cannot defer an
        // idle EOF or metadata failure in this replacement connection.
        assert!(!unsafe { f.watch.defer_if_demand() });
        // SAFETY: acquire a real new borrower, then drop old callback leases.
        let current = unsafe { f.watch.acquire_demand() };
        assert_ne!(current, old[0]);
        // SAFETY: stale tokens are rejected without changing current ownership.
        assert_eq!(unsafe { f.watch.release_demand(old[0]) }, None);
        // SAFETY: the actual new demand must still defer its failure.
        assert!(unsafe { f.watch.defer_if_demand() });
        assert_eq!(f.sources()[1].suspended, 1);
        // SAFETY: the second old callback is equally stale after a new failure.
        assert_eq!(unsafe { f.watch.release_demand(old[1]) }, None);
        assert_eq!(f.sources()[1].suspended, 1);
        // SAFETY: only the real new borrower releases the new suspension.
        assert_eq!(unsafe { f.watch.release_demand(current) }, Some(true));
        assert_eq!(f.sources()[1].suspended, 0);
        // SAFETY: current and old demands are retired, so idle cleanup proceeds.
        assert!(!unsafe { f.watch.defer_if_demand() });
    }
}
fn no_transfer(_: *mut u8, _: usize, _: bool, _: bool) -> Result<usize, c_int> {
    panic!("the watch never transfers")
}
fn no_poll(_: bool, _: c_int) -> Result<(c_int, c_int), c_int> {
    panic!("the watch never polls")
}
fn made_up_duplicate() -> Result<c_int, c_int> {
    Ok(control_hooks::open(control_hooks::Peer {
        transfer: no_transfer,
        poll: no_poll,
        duplicate: made_up_duplicate,
    }))
}
static DUPLICATE: std::sync::atomic::AtomicI32 = std::sync::atomic::AtomicI32::new(-1);
fn recorded_duplicate() -> Result<c_int, c_int> {
    let duplicate = made_up_duplicate()?;
    DUPLICATE.store(duplicate, Ordering::SeqCst);
    Ok(duplicate)
}
#[test]
fn initialization_failures_close_only_the_descriptors_they_own() {
    let mut f = Fixture::new();
    for (injected, expected) in [(0, libc::EIO), (libc::EBADF, libc::EBADF)] {
        control_hooks::fail_next_dup(f.descriptor, injected);
        assert_eq!(f.start(), expected);
        assert!(f.sources().is_empty());
    }
    // A source that cannot be created closes the duplicate it was given.
    let made_up = control_hooks::open(control_hooks::Peer {
        transfer: no_transfer,
        poll: no_poll,
        duplicate: recorded_duplicate,
    });
    let real = f.control.replace(crate::control::create(made_up).unwrap());
    f.hold.fail_creation(true);
    assert_eq!(f.start(), libc::EIO);
    let duplicate = DUPLICATE.load(Ordering::SeqCst);
    assert!(duplicate >= 0 && !control_hooks::is_open(duplicate));
    assert!(f.sources().is_empty());
    f.hold.fail_creation(false);
    f.control = real;
    assert_eq!(f.start(), 0);
    f.stop();
    f.control.take();
    assert_eq!(f.start(), libc::ECANCELED);
    // SAFETY: serialized transitions leave no source on any failure.
    assert!(unsafe { (*f.watch.state.get()).source.is_none() });
}
