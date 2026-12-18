//! The route proof's completion waits on the share server's side: a wait
//! that finds nothing ends at its deadline, a revocation ends it at the next
//! check, and so does a client that closed its channel, each long before a
//! deadline that only guards against a hang. The queue pair's completion
//! queues stay empty, and a poll waits at a gate while one is armed.
use super::*;
use crate::{
    channel::ChannelIo,
    helper::tests::{SOCKETS, Socket, pair, release},
    ibv::fake::{self, Device},
};
use std::{
    sync::{
        Arc, Condvar, Mutex, PoisonError,
        atomic::{AtomicBool, AtomicI32, Ordering::SeqCst},
    },
    thread,
};

const FRAME: usize = protocol::TLShareFrameBytes as usize;

/// A gate the proof's poll waits at once, while the test acts.
#[derive(Default)]
struct Gate {
    /// (armed, arrived, released)
    state: Mutex<(bool, bool, bool)>,
    changed: Condvar,
}
impl Gate {
    fn state(&self) -> std::sync::MutexGuard<'_, (bool, bool, bool)> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }
    fn pass(&self) {
        let mut state = self.state();
        if !state.0 {
            return;
        }
        state.1 = true;
        self.changed.notify_all();
        while !state.2 {
            state = self.changed.wait(state).unwrap();
        }
        state.0 = false;
    }
    fn wait_for_arrival(&self) {
        let mut state = self.state();
        while !state.1 {
            state = self.changed.wait(state).unwrap();
        }
    }
    fn release(&self) {
        self.state().2 = true;
        self.changed.notify_all();
    }
}
/// The gate this test's polls wait at, when one is set.
static GATE: Mutex<Option<Arc<Gate>>> = Mutex::new(None);
unsafe extern "C" fn post_receive(
    _: *mut ibv::ibv_qp,
    wr: *mut ibv::ibv_recv_wr,
    _: *mut *mut ibv::ibv_recv_wr,
) -> c_int {
    // SAFETY: the request the proof posted.
    let (_, length, _, id) = unsafe { fake::receive_of(wr) };
    assert_eq!((id, length), (1, FRAME as u32));
    0
}
unsafe extern "C" fn post_send(
    _: *mut ibv::ibv_qp,
    _: *mut ibv::ibv_send_wr,
    _: *mut *mut ibv::ibv_send_wr,
) -> c_int {
    panic!("the server sends nothing before the client's proof arrives")
}
unsafe extern "C" fn poll(_: *mut ibv::ibv_cq, _: c_int, _: *mut ibv::ibv_wc) -> c_int {
    let gate = GATE.lock().unwrap_or_else(PoisonError::into_inner).clone();
    if let Some(gate) = gate {
        gate.pass();
    }
    0
}

/// The server's channel as the route's transfers reach it.
struct Server {
    io: ChannelIo,
    channel: *mut c_void,
    stop: AtomicI32,
}
unsafe extern "C" fn server_read(
    native: *mut c_void,
    bytes: *mut u8,
    length: usize,
    deadline: f64,
) -> c_int {
    // SAFETY: the test's live server.
    let server = unsafe { &*native.cast::<Server>() };
    server
        .io
        .read_full(server.channel, bytes, length, deadline, &server.stop)
}
unsafe extern "C" fn server_write(
    native: *mut c_void,
    bytes: *const u8,
    length: usize,
    deadline: f64,
) -> c_int {
    // SAFETY: the test's live server.
    let server = unsafe { &*native.cast::<Server>() };
    server
        .io
        .write_full(server.channel, bytes, length, deadline)
}
unsafe extern "C" fn server_check(native: *mut c_void) -> c_int {
    // SAFETY: the test's live server.
    let server = unsafe { &*native.cast::<Server>() };
    server.io.check(server.channel, &server.stop)
}
static IO: Io = Io {
    read: server_read,
    write: server_write,
    check: server_check,
};

/// Runs the server's side of the proof over one end of a socketpair with
/// `deadline` seconds left, admitted while `authorized` holds: its result.
fn prove(end: std::os::fd::OwnedFd, deadline: f64, authorized: &AtomicBool) -> Result<(), c_int> {
    let mut device = Device::new(post_send, post_receive, poll, 0x77);
    let mut slab = vec![0u8; 2 * FRAME];
    let view = device.view(slab.as_mut_ptr(), slab.len(), slab.len());
    // SAFETY: the made-up device's memory region and fence.
    let queue = unsafe { queue::Queue::new(&view, 0, &device.fence) };
    let verbs = verbs::Context {
        native: ptr::from_ref(&queue).cast_mut().cast(),
        send: view.send.cast(),
        receive: view.receive.cast(),
        slab: view.slab.cast(),
        data: view.data_bytes,
        slab_bytes: view.slab_bytes,
        slot: 0,
        stop: ptr::null(),
        control: ptr::null(),
        fence: queue.fence,
    };
    let server = Server {
        io: ChannelIo::complete(&SOCKETS).unwrap(),
        channel: Socket::new(end, &[b'a'; 64], b"").into_channel(),
        stop: AtomicI32::new(0),
    };
    let context = Context {
        native: ptr::from_ref(&server).cast_mut().cast(),
        qp: view.qp,
        verbs: &verbs,
        local: [0; size_of::<protocol::TLRangePeerWire>()],
    };
    let admitted = || {
        if authorized.load(SeqCst) {
            0
        } else {
            libc::EACCES
        }
    };
    let hello = [0; size_of::<protocol::TLShareHelloWire>()];
    let route = Route {
        c: &context,
        io: &IO,
        hello: &hello,
        deadline: queue::monotonic() + deadline,
        admission: Some(&admitted),
    };
    let result = route.prove(true, &mut [0; 80]);
    // SAFETY: the test's channel, which nothing uses any more.
    unsafe { release(server.channel) };
    result
}

/// A deadline that only guards against a hang: the revocation or the closed
/// client ends the wait long before it, with an errno its expiry does not
/// give.
const GUARD: f64 = 60.;

#[test]
fn server_proof_waits_end_at_their_deadline_a_revocation_or_a_closed_client() {
    let authorized = AtomicBool::new(true);
    let (ours, _theirs) = pair();
    assert_eq!(prove(ours, 0.01, &authorized), Err(libc::ETIMEDOUT));

    let gate = Arc::new(Gate::default());
    gate.state().0 = true;
    *GATE.lock().unwrap() = Some(Arc::clone(&gate));
    let (ours, _theirs) = pair();
    let result = thread::scope(|scope| {
        let waiting = scope.spawn(|| prove(ours, GUARD, &authorized));
        gate.wait_for_arrival();
        authorized.store(false, SeqCst);
        gate.release();
        waiting.join().unwrap()
    });
    assert_eq!(
        result,
        Err(libc::EACCES),
        "the revocation did not end the wait"
    );

    // A client that timed out tears down its channel before it tries the
    // next GID; the server sees that while it polls rather than holding its
    // worker for the rest of the proof deadline.
    authorized.store(true, SeqCst);
    let gate = Arc::new(Gate::default());
    gate.state().0 = true;
    *GATE.lock().unwrap() = Some(Arc::clone(&gate));
    let (ours, theirs) = pair();
    let result = thread::scope(|scope| {
        let waiting = scope.spawn(|| prove(ours, GUARD, &authorized));
        gate.wait_for_arrival();
        // The client ends its socket, which a child that is mid-spawn and
        // holds a copy of the descriptor cannot hold back, as it could a
        // close alone.
        rustix::net::shutdown(&theirs, rustix::net::Shutdown::Both).unwrap();
        drop(theirs);
        gate.release();
        waiting.join().unwrap()
    });
    assert_eq!(
        result,
        Err(libc::ECONNRESET),
        "the closed client did not end the wait"
    );
    *GATE.lock().unwrap() = None;
}
