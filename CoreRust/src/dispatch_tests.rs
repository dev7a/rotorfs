//! The hand-declared libdispatch calls, against libdispatch itself.
use super::*;
use crate::dispatch_hooks;
use std::{
    io::Write,
    os::{fd::AsRawFd, unix::net::UnixStream},
    sync::{
        Mutex,
        atomic::{AtomicUsize, Ordering},
        mpsc,
    },
    time::{Duration, Instant},
};

static KEY: u8 = 0;
/// How long a test waits for what libdispatch must do: only a guard
/// against a hang, as its threads serve every test of the process.
const GUARD: Duration = Duration::from_secs(60);

#[test]
fn delayed_work_runs_once_on_its_queue_after_the_delay() {
    let queue = Queue::serial(c"com.dev7a.RotorFS.test-after", None);
    let marker = 0u8;
    queue.set_specific(&raw const KEY, (&raw const marker).cast());
    assert!(!Queue::is_current(
        &raw const KEY,
        (&raw const marker).cast()
    ));
    let (sender, receiver) = mpsc::channel();
    let started = Instant::now();
    let address = &raw const marker as usize;
    queue.call_after(0.05, move || {
        sender
            .send((
                Queue::is_current(&raw const KEY, address as *const c_void),
                started.elapsed(),
            ))
            .unwrap();
    });
    let (current, elapsed) = receiver
        .recv_timeout(GUARD)
        .unwrap_or_else(|error| panic!("the delayed work did not run within {GUARD:?}: {error:?}"));
    assert!(current && elapsed >= Duration::from_millis(45));
    // The work ran once: its sender dropped with it, and sent nothing more.
    assert_eq!(
        receiver.recv_timeout(GUARD),
        Err(mpsc::RecvTimeoutError::Disconnected)
    );
}

struct Counted {
    events: AtomicUsize,
    cancels: AtomicUsize,
    closed: Mutex<Option<mpsc::Sender<()>>>,
}
impl Drop for Counted {
    fn drop(&mut self) {
        if let Some(closed) = self.closed.lock().unwrap().take() {
            closed.send(()).unwrap();
        }
    }
}
unsafe extern "C" fn counted_event(context: *mut c_void) {
    // SAFETY: the source's live context.
    let counted = unsafe { &*context.cast_const().cast::<Counted>() };
    counted.events.fetch_add(1, Ordering::SeqCst);
}
unsafe extern "C" fn counted_cancel(context: *mut c_void) {
    // SAFETY: as above.
    let counted = unsafe { &*context.cast_const().cast::<Counted>() };
    counted.cancels.fetch_add(1, Ordering::SeqCst);
}

#[test]
fn a_read_source_runs_its_handlers_and_finalizes_its_context() {
    let queue = Queue::serial(c"com.dev7a.RotorFS.test-source", None);
    let (local, mut peer) = UnixStream::pair().unwrap();
    let (finalized, gone) = mpsc::channel();
    let context = Arc::new(Counted {
        events: AtomicUsize::new(0),
        cancels: AtomicUsize::new(0),
        closed: Mutex::new(Some(finalized)),
    });
    // The test holds the queue, so the source's suspensions are recorded as
    // libdispatch applies them. The hold drops before the queue, whose
    // address a later queue may take.
    let hold = dispatch_hooks::hold(queue.raw());
    let source = Source::read(
        local.as_raw_fd(),
        &queue,
        Handlers {
            context: Arc::clone(&context),
            event: counted_event,
            cancel: counted_cancel,
        },
    )
    .unwrap();
    // Inactive until resumed: the source is as libdispatch created it,
    // suspended once and never resumed, so an unread byte delivers nothing.
    peer.write_all(&[1]).unwrap();
    let recorded = hold.sources()[0];
    assert_eq!((recorded.suspended, recorded.resumes), (1, 0));
    queue.fence();
    assert_eq!(context.events.load(Ordering::SeqCst), 0);
    source.resume();
    let deadline = Instant::now() + GUARD;
    while context.events.load(Ordering::SeqCst) == 0 {
        assert!(
            Instant::now() < deadline,
            "the unread byte's event did not arrive within {GUARD:?}"
        );
        std::thread::sleep(Duration::from_millis(1));
    }
    // Suspended again, the source delivers nothing more once the queue has
    // run the events it was given before.
    source.suspend();
    let recorded = hold.sources()[0];
    assert_eq!((recorded.suspended, recorded.suspends), (1, 1));
    queue.fence();
    let events = context.events.load(Ordering::SeqCst);
    queue.fence();
    assert_eq!(context.events.load(Ordering::SeqCst), events);
    source.cancel();
    source.resume();
    drop(source);
    queue.fence();
    assert_eq!(context.cancels.load(Ordering::SeqCst), 1);
    // The finalizer releases the source's reference after its handlers.
    drop(context);
    gone.recv_timeout(GUARD).unwrap_or_else(|error| {
        panic!("the source's finalizer did not run within {GUARD:?}: {error:?}")
    });
    drop(local);
}

#[test]
fn a_group_waits_for_every_job() {
    let group = Group::new();
    let done = Arc::new(AtomicUsize::new(0));
    for _ in 0..8 {
        let done = Arc::clone(&done);
        group.submit(USER_INITIATED, move || {
            std::thread::sleep(Duration::from_millis(5));
            done.fetch_add(1, Ordering::SeqCst);
        });
    }
    group.wait();
    assert_eq!(done.load(Ordering::SeqCst), 8);
}
