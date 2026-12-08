//! The effects the owner and its connections reach through one table: thread
//! launch and join, channel cancellation, transfers and close, the clock,
//! randomness, the route list for the channel a query arrived on, the queue
//! pair a connection creates, each connection's projection, and the event
//! lines. A server RotorFSServerCreate made runs the production effects
//! (host.rs); the library's tests substitute their own.
use crate::{endpoint, server_operations};
use std::{
    ffi::{c_char, c_int, c_void},
    sync::atomic::AtomicI32,
};
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Channel(pub *mut c_void);
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Thread(pub *mut c_void);
pub(super) struct Cancellation(pub *mut c_void);
/// A connection's projection: its channel's operations, and the stop flag an
/// RDMA lane's completion waits read.
pub(super) struct Transport {
    pub(super) native: *mut c_void,
    pub(super) stop: *const AtomicI32,
    pub(super) operations: *const server_operations::Io,
}
#[derive(Clone, Copy)]
pub(super) struct Io {
    pub(super) launch: unsafe extern "C" fn(
        *mut c_void,
        unsafe extern "C" fn(*mut c_void) -> *mut c_void,
        *mut c_void,
        *mut c_int,
    ) -> *mut c_void,
    pub(super) join: unsafe extern "C" fn(*mut c_void, *mut c_void) -> c_int,
    pub(super) capture: unsafe extern "C" fn(*mut c_void, *mut c_int) -> *mut c_void,
    pub(super) cancel: unsafe extern "C" fn(*mut c_void),
    pub(super) close: unsafe extern "C" fn(*mut c_void),
    pub(super) read: unsafe extern "C" fn(*mut c_void, *mut u8, usize, f64) -> c_int,
    pub(super) write: unsafe extern "C" fn(*mut c_void, *const u8, usize, f64) -> c_int,
    pub(super) finish: unsafe extern "C" fn(*mut c_void, f64) -> c_int,
    pub(super) check: unsafe extern "C" fn(*mut c_void) -> c_int,
    pub(super) clock: unsafe extern "C" fn() -> f64,
    pub(super) random: unsafe extern "C" fn(*mut u8, usize),
    /// Fills a route-list record for the query on a channel: 0 or nonzero.
    pub(super) routes: unsafe extern "C" fn(*mut c_void, *mut u8) -> c_int,
    /// The queue pair of a connection on the route of this GID
    /// (endpoint::create_server): a route proof's for a query, a lane's or
    /// a link's otherwise.
    pub(super) endpoint: fn(&[u8; 16], bool) -> endpoint::Setup,
    pub(super) transport:
        unsafe extern "C" fn(*mut c_void, *mut c_void, u32, *mut Transport) -> c_int,
    pub(super) drop_transport: unsafe extern "C" fn(*mut c_void),
    pub(super) session_event: unsafe extern "C" fn(
        *mut c_void,
        *mut c_void,
        bool,
        *const [u8; 16],
        *const [u8; 16],
        *const [u8; 64],
        bool,
        bool,
        *const crate::telemetry::Page,
    ),
    pub(super) control_result:
        unsafe extern "C" fn(*mut c_void, *const u8, *const c_char, bool, bool, bool),
    pub(super) release: unsafe extern "C" fn(*mut c_void),
}
