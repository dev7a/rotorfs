//! RotorFS core. Native adapters own Apple framework objects; protocol logic
//! owns no foreign pointers. The synchronous read loop borrows native buffers
//! through a narrow I/O boundary.
#![deny(unsafe_op_in_unsafe_fn)]

#[macro_use]
mod header;
#[macro_use]
mod layout;
mod big_endian;
pub mod broker;
mod buffers;
mod cache;
// The reader's memory budgets, for the test binaries that size reads to them.
pub use cache::{TLRemoteReaderCacheBankCount, TLRemoteReaderRangeBankCount};
mod channel;
mod client;
mod client_read;
mod client_read_batch;
mod client_write;
mod clock;
mod control;
mod crc;
mod dispatch;
mod endpoint;
mod fence;
mod file_record;
mod file_state;
mod filesystem;
mod frame;
mod handshake;
mod helper;
pub mod ibv;
mod inventory;
mod lanes;
mod link_watch;
mod metadata_control;
mod mount;
mod namespace;
mod native;
mod oslog;
mod pace;
mod parallel;
mod pattern;
mod peer_proof;
pub mod protocol;
mod queue;
mod read;
mod read_advice;
mod read_profile;
mod read_report;
mod read_trace;
mod reader;
mod resources;
mod response;
mod route_probe;
mod setting;
mod synthetic;
mod tcp;
mod telemetry;
mod uplink;
mod verbs;
mod volume;
mod watch;
mod worker;
mod write;

mod server;
mod server_operations;
mod server_protocol;
mod server_route;
mod server_uplink;
mod session;

mod relay;

#[cfg(test)]
mod clock_hooks;
#[cfg(test)]
mod control_hooks;
#[cfg(test)]
mod dispatch_hooks;
#[cfg(test)]
mod file_hooks;
#[cfg(test)]
mod header_tests;
#[cfg(test)]
mod iokit_hooks;
#[cfg(test)]
mod layout_tests;
#[cfg(test)]
mod property;
#[cfg(test)]
mod protocol_properties;
#[cfg(test)]
mod protocol_tests;
#[cfg(test)]
mod wire_layout_tests;
