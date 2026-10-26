//! A lane's fence: once set, nothing posts on the lane's queue pair again.
//!
//! When a Thunderbolt link goes down, the AppleThunderboltRDMA driver moves
//! each queue pair on it to ERR and removes the queue pair's doorbell pages
//! from the process. libthunderboltrdma keeps its pointers to them, and its
//! post_send and post_recv never check the queue pair's state, so the next
//! post's doorbell store faults. Polls read only the descriptor rings, which
//! stay mapped, so a poll on such a queue pair is safe: it finds nothing,
//! or, while work is posted, the error the kernel marked. A poll of a queue
//! with nothing posted returns before it reads a descriptor, so an idle lane
//! learns nothing from polling.
//!
//! Each post loads the fence once (queue::send(), queue::receive()) and is
//! refused with ENOTCONN once it is set; a refused post leaves the lane's
//! failure to the caller's existing failure path. It is set by what shows the
//! lane dead: an error completion, a failed poll, the queue pair's state
//! reading ERR (on a share server lane), the end of the lane's control
//! channel, its session's failure or stop, on the share server the lane
//! connection's stop, and the link watcher (link_watch.rs), which also marks
//! the lane lost (lose()), so its session fails as transport loss. Setting it
//! never touches the queue pair: moving it to ERR with ibv_modify_qp while
//! another thread may post makes the provider clear the doorbell pointers,
//! and that post faults too.
//!
//! The fence cannot stop a post made before any of these reaches the lane.
//! The driver removes the pages first, and macOS gives the process no
//! earlier sign: the doorbell pages can be gone well over 100 ms before IOKit
//! delivers the link watcher's notification. A lane with work posted sees the
//! kernel's error mark when it polls, and that error completion sets its
//! fence. An idle lane's polls show nothing, so the first post it starts in
//! that window faults, and the fault ends the process (FB25180724).
use std::sync::atomic::{AtomicU8, Ordering};

pub(crate) struct Fence(AtomicU8);
/// The fence's bits: the lane is fenced, and it was fenced because its
/// transport was lost.
const FENCED: u8 = 1;
const LOST: u8 = 2;
impl Fence {
    pub(crate) const fn new() -> Self {
        Self(AtomicU8::new(0))
    }
    /// Fences the lane. Any thread may, at any time.
    #[inline]
    pub(crate) fn set(&self) {
        self.0.fetch_or(FENCED, Ordering::Release);
    }
    /// Fences the lane and marks its transport lost: its link went down. Any
    /// thread may, at any time.
    pub(crate) fn lose(&self) {
        self.0.fetch_or(FENCED | LOST, Ordering::Release);
    }
    /// Whether the lane is fenced: the one load each post makes.
    #[inline]
    pub(crate) fn is_set(&self) -> bool {
        self.0.load(Ordering::Acquire) != 0
    }
    /// Whether the lane was fenced because its transport was lost.
    pub(crate) fn lost(&self) -> bool {
        self.0.load(Ordering::Acquire) & LOST != 0
    }
    /// Lifts the fence for a new queue pair: only a client lane's restart,
    /// after its old queue pair retired and before the new one exists.
    pub(crate) fn clear(&self) {
        self.0.store(0, Ordering::Release);
    }
}
