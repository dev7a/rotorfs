//! Complete share requests and transfer outcomes. The connection worker borrows
//! its filesystem session, its channel and, for an RDMA lane, its place on
//! its link through this loop.
use crate::{
    big_endian, cell,
    cells::{server as cell_lane, server_read as cell_read, server_write as cell_write},
    filesystem::{self, Item, Session},
    links,
    protocol::{self, Request},
    response::Response,
    server::{Poll, changes_payload},
    setting::Setting,
};
use std::{
    cell::RefCell,
    ffi::{c_char, c_int, c_void},
    os::fd::{AsRawFd, OwnedFd},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::Instant,
};
/// A connection's channel and the server effects its loop reaches, called
/// with the projection's `native`.
pub(crate) struct Io {
    pub(crate) read: unsafe extern "C" fn(*mut c_void, *mut u8, usize, f64) -> c_int,
    pub(crate) write: unsafe extern "C" fn(*mut c_void, *const u8, usize, f64) -> c_int,
    pub(crate) finish: unsafe extern "C" fn(*mut c_void, f64) -> c_int,
    pub(crate) wait: unsafe extern "C" fn(*mut c_void) -> c_int,
    /// 1 when a TLS request can be read (buffered bytes count, even after
    /// EOF), 0 after the timeout in milliseconds, -1 once stopped or closed.
    pub(crate) readable: unsafe extern "C" fn(*mut c_void, c_int) -> c_int,
    /// 0 while TLS is open and the lane runs; EINTR once stopped; the
    /// channel's error or ECONNRESET once closed, even behind buffered bytes.
    pub(crate) closed: unsafe extern "C" fn(*mut c_void) -> c_int,
    pub(crate) stopped: unsafe extern "C" fn(*mut c_void) -> bool,
    pub(crate) clock: unsafe extern "C" fn() -> f64,
    pub(crate) read_failure: unsafe extern "C" fn(*mut c_void, *const c_char, c_int, u64),
    /// A whole successful read for the read profile: its bytes and its
    /// ReadBatch entry count, zero for ordinary I/O.
    pub(crate) read_profile: unsafe extern "C" fn(*mut c_void, u64, u32),
    /// The status a request of this share operation fails with before its
    /// work, 0 for none: a production host injects none.
    pub(crate) injected_status: unsafe extern "C" fn(*mut c_void, u32) -> c_int,
    /// The serving Mac's fastReads setting (RotorFSServerHostConfig.fastReads).
    pub(crate) fast_reads: unsafe extern "C" fn(*mut c_void) -> bool,
}
/// With the fastReads setting on, two helpers prepare a read group's messages
/// besides the lane thread: one for each message of a full group but one.
const PREPARE_HELPERS: u32 = protocol::TLShareDepth as u32 - 1;
// The operations as u64, the width this module matches a request's
// operation at.
const CHANGES: u64 = protocol::TLShareOperationChanges as u64;
const CLOSE: u64 = protocol::TLShareOperationClose as u64;
const CREATE_DIRECTORY: u64 = protocol::TLShareOperationCreateDirectory as u64;
const CREATE_FILE: u64 = protocol::TLShareOperationCreateFile as u64;
const CREATE_SYMLINK: u64 = protocol::TLShareOperationCreateSymlink as u64;
const LIST: u64 = protocol::TLShareOperationList as u64;
const LOOKUP: u64 = protocol::TLShareOperationLookup as u64;
const OPEN: u64 = protocol::TLShareOperationOpen as u64;
const READ_SYMLINK: u64 = protocol::TLShareOperationReadSymlink as u64;
const REMOVE: u64 = protocol::TLShareOperationRemove as u64;
const RENAME: u64 = protocol::TLShareOperationRename as u64;
const STAT: u64 = protocol::TLShareOperationStat as u64;
const STAT_FS: u64 = protocol::TLShareOperationStatFS as u64;
const SYNCHRONIZE: u64 = protocol::TLShareOperationSynchronize as u64;
const TRUNCATE: u64 = protocol::TLShareOperationTruncate as u64;
const CELL_BATCH: u64 = protocol::TLShareCellOperationBatch as u64;
const CELL_READ: u64 = protocol::TLShareCellOperationRead as u64;
const CELL_WRITE: u64 = protocol::TLShareCellOperationWrite as u64;
pub(crate) struct Context {
    pub(crate) native: *mut c_void,
    pub(crate) io: *const Io,
    pub(crate) read: *const crate::read::ReadContext,
    pub(crate) timeout: f64,
    pub(crate) writable: bool,
    pub(crate) bulk_tcp: bool,
    pub(crate) auxiliary: bool,
    pub(crate) lanes: u32,
    pub(crate) lane: u32,
    /// The session's write lanes when the connection is one of them, which
    /// serves writes only; 0 for any other connection.
    pub(crate) write_lanes: u32,
    /// The channel number of the connection's RDMA lane, which its config
    /// named; 0 without one.
    pub(crate) channel: u32,
}
/// An RDMA lane's place on its link (links.rs): the session's seat on the
/// channel its connection attached under the context's channel number, and
/// the link, whose thread the session wakes. The connection detaches the
/// channel once the loop has returned.
pub(crate) struct Place<'a> {
    pub(crate) seat: cell_lane::Seat,
    pub(crate) link: &'a links::Handle,
}
struct Engine<'a> {
    context: &'a Context,
    io: &'a Io,
    session: &'a Session,
    owner: (&'a crate::server::Server, crate::server::Role),
    /// The fastReads setting as this lane read it last.
    fast_reads: RefCell<Setting>,
    /// A writeback this lane started is still running (start_writeback).
    writeback: Arc<AtomicBool>,
}
enum Payload {
    Empty,
    Bytes(Vec<u8>),
    Filesystem(filesystem::Buffer),
}
impl Payload {
    fn bytes(&self) -> &[u8] {
        match self {
            Self::Empty => &[],
            Self::Bytes(b) => b,
            Self::Filesystem(b) => b.as_slice(),
        }
    }
}
impl Response {
    fn server(id: u64, status: c_int) -> Self {
        let mut value = Self([0; size_of::<protocol::TLShareResponseWire>()]);
        value.set32(0, protocol::TLShareResponseMagic as u32);
        value.set32(4, protocol::TLShareProtocolVersion as u32);
        value.set32(8, status as u32);
        value.set64(16, id);
        value
    }
    fn set32(&mut self, at: usize, value: u32) {
        big_endian::put_u32(&mut self.0, at, value);
    }
    fn set64(&mut self, at: usize, value: u64) {
        big_endian::put_u64(&mut self.0, at, value);
    }
    fn item(&mut self, i: &Item) {
        for (at, value) in [
            (12, i.kind),
            (80, i.mode),
            (84, i.uid),
            (88, i.gid),
            (92, i.links),
            (104, i.nanos as u32),
        ] {
            self.set32(at, value);
        }
        for (at, value) in [
            (48, i.size),
            (56, i.allocated),
            (64, i.inode),
            (72, i.parent),
            (96, i.seconds as u64),
        ] {
            self.set64(at, value);
        }
    }
}
impl Engine<'_> {
    fn deadline(&self) -> f64 {
        // SAFETY: process-lifetime native clock has no borrowed state.
        (unsafe { (self.io.clock)() }) + self.context.timeout
    }
    fn serialized<T>(&self, operation: impl FnOnce() -> Result<T, c_int>) -> Result<T, c_int> {
        self.owner.0.serialize(self.owner.1, operation)
    }
    fn read(&self, bytes: &mut [u8], deadline: f64) -> Result<(), c_int> {
        // SAFETY: writable range borrowed synchronously; full initialization on success.
        status(unsafe {
            (self.io.read)(
                self.context.native,
                bytes.as_mut_ptr(),
                bytes.len(),
                deadline,
            )
        })
    }
    fn send(&self, bytes: &[u8], deadline: f64) -> Result<(), c_int> {
        // SAFETY: immutable initialized range borrowed only through TLS completion.
        status(unsafe {
            (self.io.write)(self.context.native, bytes.as_ptr(), bytes.len(), deadline)
        })
    }
    fn no_resume(&self) {
        self.owner.0.no_resume(self.owner.1)
    }
    fn metadata(
        &self,
        q: &Request,
        path: &[u8],
        second: &[u8],
        r: &mut Response,
    ) -> Result<Payload, c_int> {
        let mut payload = Payload::Empty;
        let item = match q.operation as u64 {
            LOOKUP => {
                if q.handle != 0 {
                    return Err(libc::EINVAL);
                }
                let (item, name) = self.session.lookup(path)?;
                payload = Payload::Bytes(name.into_bytes());
                Some(item)
            }
            STAT => Some(if q.handle != 0 {
                self.session.handle_stat(q.handle)?
            } else {
                self.session.stat(path)?
            }),
            LIST => {
                let (bytes, generation, item) = self.session.list(path, q.generation)?;
                payload = Payload::Filesystem(bytes);
                r.set64(32, generation);
                Some(item)
            }
            CREATE_SYMLINK => Some(self.session.symlink(path, second)?),
            READ_SYMLINK => {
                let (bytes, item) = self.session.readlink(path)?;
                payload = Payload::Filesystem(bytes);
                Some(item)
            }
            CREATE_FILE => {
                let (handle, item) = self.serialized(|| self.session.create_file(path, q.mode))?;
                r.set64(24, handle);
                Some(item)
            }
            CREATE_DIRECTORY => Some(self.session.create_directory(path, q.mode)?),
            REMOVE => {
                self.session.remove(
                    path,
                    q.flags as u64 & protocol::TLShareRequestFlagDirectory as u64 != 0,
                )?;
                None
            }
            RENAME => Some(self.session.rename(
                path,
                second,
                q.flags as u64 & protocol::TLShareRequestFlagReplace as u64 != 0,
            )?),
            TRUNCATE => Some(self.session.truncate_item(q.handle, path, q.length)?),
            SYNCHRONIZE => {
                self.session.synchronize(q.handle, path)?;
                None
            }
            OPEN => {
                let (handle, item) = self.serialized(|| self.session.open_handle(path, q.flags))?;
                r.set64(24, handle);
                Some(item)
            }
            CLOSE => {
                self.serialized(|| self.session.close_handle(q.handle))?;
                None
            }
            STAT_FS => {
                let s = self.session.space()?;
                r.set32(80, s.case_format);
                r.set64(112, s.total);
                r.set64(120, s.free);
                r.set64(56, s.block);
                None
            }
            CHANGES => {
                if q.flags != 0 || !path.is_empty() || q.offset != 0 || q.length != 0 || q.mode != 0
                {
                    return Err(libc::EINVAL);
                }
                let (journal, cursor, mode, entries) =
                    match self.owner.0.poll_changes(q.handle, q.generation)? {
                        Poll::Changes {
                            journal,
                            cursor,
                            entries,
                        } => (journal, cursor, 0, entries),
                        Poll::Reset { journal, cursor } => (
                            journal,
                            cursor,
                            protocol::TLShareChangesReset as u32,
                            Vec::new(),
                        ),
                    };
                r.set64(24, journal);
                r.set64(40, cursor);
                r.set64(48, entries.len() as u64);
                r.set32(80, mode);
                payload = Payload::Bytes(changes_payload(&entries));
                None
            }
            _ => return Err(libc::ENOTSUP),
        };
        if let Some(item) = item {
            r.item(&item);
        }
        if (protocol::TLShareOperationCreateFile as u64..=protocol::TLShareOperationTruncate as u64)
            .contains(&(q.operation as u64))
            || q.operation as u64 == protocol::TLShareOperationCreateSymlink as u64
        {
            r.set64(32, self.session.generation());
        }
        r.set32(108, payload.bytes().len() as u32);
        Ok(payload)
    }
    fn descriptor(&self, handle: u64, writing: bool) -> Result<(OwnedFd, Item), c_int> {
        let (fd, item) = if self.context.auxiliary {
            self.owner
                .0
                .lane_descriptor(self.owner.1, handle, writing)?
        } else {
            (
                self.session.duplicate(handle, writing)?,
                self.session.handle_stat(handle)?,
            )
        };
        if item.kind as u64 != protocol::TLShareItemTypeFile as u64 {
            return Err(libc::ENOTSUP);
        }
        Ok((fd, item))
    }
    /// A committed write's attributes and the generation its stat produced.
    fn commit(&self, handle: u64) -> Result<(Item, u64), c_int> {
        if self.context.auxiliary {
            self.owner.0.lane_commit(self.owner.1, handle)
        } else {
            self.session.commit_stat(handle)
        }
    }
    /// Starts writeback after a multi-link session's write of at least one
    /// message: lanes writing disjoint ranges of one file can stop the
    /// kernel's write-behind for it. The call runs beside the lane, on its
    /// own descriptor, so the lane's next request does not wait for it, and a
    /// lane whose last call still runs starts none. Smaller writes and
    /// single-lane sessions keep the kernel's own schedule, and so does a
    /// session's only write lane.
    fn start_writeback(&self, fd: &OwnedFd, written: u64) {
        if (self.context.lanes > 1 || self.context.write_lanes > 1)
            && written >= protocol::TLSharePayloadBytes as u64
            && !self.writeback.swap(true, Ordering::Acquire)
        {
            let Ok(fd) = fd.try_clone() else {
                self.writeback.store(false, Ordering::Release);
                return;
            };
            let running = Arc::clone(&self.writeback);
            crate::dispatch::call_global(crate::dispatch::USER_INITIATED, move || {
                filesystem::start_writeback(&fd);
                drop(fd);
                running.store(false, Ordering::Release);
            });
        }
    }
    /// The final response of a write that received `written` bytes: the
    /// transfer status, and the commit's attributes once any byte landed.
    fn final_response(&self, id: u64, handle: u64, status: c_int, written: u64) -> Response {
        let mut response = Response::server(id, status);
        response.set64(24, handle);
        response.set64(40, written);
        if written > 0 {
            match self.commit(handle) {
                Ok((item, generation)) => {
                    response.item(&item);
                    response.set64(32, generation);
                }
                Err(error) if status == 0 => response.set32(8, nonzero(error) as u32),
                Err(_) => {}
            }
        }
        response
    }
    /// A BATCH's per-request checks, as the lane loop runs them for a cold
    /// batch and for one that follows a batch in flight: injected status, the
    /// handle table and the lane-local bounds, then read admission, last, so
    /// no wait separates the epoch check from DMA. The transaction, under
    /// request `id`, owns its descriptor snapshots.
    fn admit_batch(
        &self,
        id: u64,
        entries: &[protocol::ReadBatchEntry],
    ) -> Result<crate::read::Tx, c_int> {
        // SAFETY: the retained projection; a production host injects nothing.
        status(unsafe {
            (self.io.injected_status)(self.context.native, protocol::TLShareOperationReadBatch)
        })?;
        let handles: Vec<_> = entries.iter().map(|entry| entry.handle).collect();
        let (descriptors, device) = self
            .owner
            .0
            .read_batch_descriptors(self.owner.1, &handles)?;
        let reads = batch_ranges(entries, &descriptors, self.context.lanes, self.context.lane)?;
        if !self.owner.0.read_batch_admitted(self.owner.1) {
            return Err(libc::EACCES);
        }
        Ok(crate::read::Tx {
            id,
            descriptor: -1,
            offset: 0,
            length: 0,
            entries: reads,
            device,
            _fds: descriptors.into_iter().map(|(fd, _)| fd).collect(),
        })
    }
    /// A READ's per-request checks: injected status, the handle and the
    /// lane-local range. The transaction, under request `id`, owns its
    /// descriptor.
    fn admit_read(
        &self,
        id: u64,
        handle: u64,
        offset: u64,
        length: u64,
    ) -> Result<crate::read::Tx, c_int> {
        // SAFETY: the retained projection; a production host injects nothing.
        status(unsafe {
            (self.io.injected_status)(self.context.native, protocol::TLShareOperationRead)
        })?;
        let (fd, item) = self.descriptor(handle, false)?;
        let size = if self.context.lanes > 1 {
            if item.size > i64::MAX as u64 {
                return Err(libc::EOVERFLOW);
            }
            crate::lanes::lane_size(item.size, self.context.lanes, self.context.lane)
        } else {
            item.size
        };
        // A range past the lane-local end is refused, like a batch entry
        // past EOF; the client never asks for one.
        if offset > size || length > size - offset {
            return Err(libc::EIO);
        }
        Ok(crate::read::Tx {
            id,
            descriptor: fd.as_raw_fd(),
            offset,
            length,
            entries: Vec::new(),
            device: self.session.advised_device(),
            _fds: vec![fd],
        })
    }
    /// A WRITE's per-request checks: a writable share, injected status and
    /// the handle. The descriptor the write commits to.
    fn admit_write(&self, handle: u64) -> Result<OwnedFd, c_int> {
        if !self.context.writable {
            return Err(libc::EROFS);
        }
        // SAFETY: the retained projection; a production host injects nothing.
        status(unsafe {
            (self.io.injected_status)(self.context.native, protocol::TLShareOperationWrite)
        })?;
        Ok(self.descriptor(handle, true)?.0)
    }
    /// A refused write's response: the errno, and the share's generation.
    fn refused_write(&self, id: u64, error: c_int) -> Response {
        let mut refused = Response::server(id, error);
        refused.set64(32, self.session.generation());
        refused
    }
    /// What follows a write's FINAL, which carried `response`, on a lane that
    /// committed `written` of the `length` bytes its request named: the
    /// writeback hint, which the answer did not wait for, and the write
    /// telemetry. A file refusal leaves the stream in step, so the lane goes
    /// on; EBADMSG and EPROTO end it.
    fn written(
        &self,
        fd: &OwnedFd,
        response: &Response,
        written: u64,
        length: u64,
    ) -> Result<(), c_int> {
        self.start_writeback(fd, written);
        match response.status() {
            0 => {
                // The page counts only completely successful writes.
                if let Some(page) = &self.owner.0.telemetry {
                    page.add_write(length);
                }
                Ok(())
            }
            error if error != libc::EBADMSG && error != libc::EPROTO => Ok(()),
            error => Err(error),
        }
    }
    /// One read transaction ended: the server read profile, then telemetry
    /// and the read profile's event on success, the read failure on error.
    fn finished(&self, outcome: &crate::read::Finished<'_>) {
        crate::read_profile::record_server_read(
            outcome.batch,
            outcome.messages,
            outcome.bytes,
            outcome.failure.is_some(),
            outcome.phases,
        );
        let native = self.context.native;
        match outcome.failure {
            None => {
                if let Some(page) = &self.owner.0.telemetry {
                    page.add_read(outcome.bytes);
                }
                let entries = if outcome.batch {
                    outcome.messages as u32
                } else {
                    0
                };
                // SAFETY: whole-operation profile, no payload borrow escapes.
                unsafe { (self.io.read_profile)(native, outcome.bytes, entries) };
            }
            // SAFETY: retained adapter and static diagnostic stage.
            Some((error, stage)) => unsafe {
                (self.io.read_failure)(native, stage.as_ptr(), error, outcome.id)
            },
        }
    }
    /// The helpers for a read the idle lane takes: the fastReads setting,
    /// read at most once a second, decides them for its transaction and every
    /// successor that transaction brings, so a change applies from the next
    /// one. The lane reads it before the request's checks, so no preference
    /// read separates the admission check from DMA.
    fn helpers(&self) -> u32 {
        // SAFETY: process-lifetime native clock has no borrowed state.
        let now = unsafe { (self.io.clock)() };
        if self.fast_reads.borrow_mut().get(now) {
            PREPARE_HELPERS
        } else {
            0
        }
    }
    // TLS Read and Write, on bulk-TCP sessions only: an RDMA lane ends on
    // either before reaching this.
    // Ok(true) means a complete operation (including a drained file refusal).
    // Ok(false) leaves a metadata error in response; Err means abandon the stream.
    fn transfer(&self, q: &Request, r: &mut Response, writing: bool) -> Result<bool, c_int> {
        let maximum = if writing {
            protocol::TLShareMaximumWriteBytes as u64
        } else {
            protocol::TLShareMaximumReadBytes as u64
        };
        if q.handle == 0
            || q.length > maximum
            || q.offset > i64::MAX as u64
            || (writing && q.length == 0)
        {
            r.set32(8, libc::EINVAL as u32);
            return Ok(false);
        }
        let (fd, item) = match self.descriptor(q.handle, writing) {
            Ok(value) => value,
            Err(error) => {
                r.set32(8, error as u32);
                return Ok(false);
            }
        };
        r.set64(24, q.handle);
        if !writing {
            let size = if self.context.lanes > 1 {
                if item.size > i64::MAX as u64 {
                    r.set32(8, libc::EOVERFLOW as u32);
                    return Ok(false);
                }
                crate::lanes::lane_size(item.size, self.context.lanes, self.context.lane)
            } else {
                item.size
            };
            let length = q.length.min(size.saturating_sub(q.offset));
            r.item(&item);
            r.set64(40, length);
            self.send(&r.0, self.deadline())?;
            status(crate::tcp::send_read(
                self,
                fd.as_raw_fd(),
                q.request_id,
                q.offset,
                length,
            ))?;
            if let Some(page) = &self.owner.0.telemetry {
                page.add_read(length);
            }
            // SAFETY: whole-operation profile, no payload borrow escapes.
            unsafe { (self.io.read_profile)(self.context.native, length, 0) };
            return Ok(true);
        }
        r.set64(40, q.length);
        self.send(&r.0, self.deadline())?;
        let result =
            crate::tcp::receive_write(self, fd.as_raw_fd(), q.request_id, q.offset, q.length);
        status(result.transport_error)?;
        let in_step = result.stream_in_step && result.received == q.length;
        let final_response =
            self.final_response(q.request_id, q.handle, result.status, result.completed);
        self.send(&final_response.0, self.deadline())?;
        self.start_writeback(&fd, result.completed);
        let final_status = final_response.status();
        if final_status == 0 {
            // The page counts only completely successful writes.
            if let Some(page) = &self.owner.0.telemetry {
                page.add_write(q.length);
            }
            Ok(true)
        } else if in_step && final_status != libc::EBADMSG && final_status != libc::EPROTO {
            Ok(true)
        } else {
            // SAFETY: a complete terminal error response was sent above. Keep
            // this worker's channel alive through bounded ciphertext draining;
            // revocation and stop still interrupt the finish immediately.
            unsafe { (self.io.finish)(self.context.native, self.deadline()) };
            Err(final_status)
        }
    }
    fn run(&self, place: Option<Place<'_>>) -> c_int {
        if !self.context.bulk_tcp {
            // An RDMA lane serves the channel its connection attached.
            return place.map_or(-1, |place| self.run_cells(place));
        }
        loop {
            // SAFETY: wait observes retained channel and cancellation flag.
            if unsafe { (self.io.wait)(self.context.native) } != 0 {
                // SAFETY: atomic native cancellation observation.
                return if unsafe { (self.io.stopped)(self.context.native) } {
                    0
                } else {
                    -1
                };
            }
            if let Some(code) = self.control_request() {
                return code;
            }
        }
    }
    /// An RDMA lane over fixed-length cells: each REQUEST arrives as a
    /// cell on the link's queue pair, and TLS carries metadata and
    /// doorbells. The session is one channel of its link, under the
    /// number its config named, and this thread is the session's: it
    /// serves TLS and runs the operations.
    ///
    /// The link's own thread posts on the queue pair and polls it, for
    /// every channel of the link (links.rs), and sleeps once the link has
    /// been quiet for its keep-warm time. The session wakes it for the
    /// cells it queues, and for a request read from TLS, a doorbell among
    /// them, and holds it polling while a cell the session must take at
    /// once may land (cells/server.rs, `End::need`). The link ends the
    /// session's channel when it retires, and the session then ends as one
    /// whose lane failed.
    fn run_cells(&self, place: Place<'_>) -> c_int {
        let Place { seat, link } = place;
        let wake = cell_lane::Runner::Thread(Box::new(|| link.wake()));
        // SAFETY: the connection retains the native table and the TLS
        // channel until return.
        let made = unsafe {
            cell_lane::Lane::new(
                seat,
                self.io,
                self.context.native,
                self.context.timeout,
                self.context.channel,
                wake,
            )
        };
        match made {
            Ok(mut lane) => self.serve_cells(&mut lane),
            Err(_) => -1,
        }
    }
    /// The session's loop on its channel: every request the idle lane takes
    /// passes the server's checks, admission, then its operation's own, and
    /// a request those refuse gets one FINAL.
    fn serve_cells(&self, lane: &mut cell_lane::Lane) -> c_int {
        loop {
            let (id, request, taken) = match lane.idle() {
                Ok(cell_lane::Idle::Event(cell_lane::Event::Request { id, request })) => {
                    (id, request, Instant::now())
                }
                // An ACK or a DATA cell outside a transaction is a protocol
                // error.
                Ok(cell_lane::Idle::Event(cell_lane::Event::Data { slot, .. })) => {
                    lane.free(&[slot]);
                    return -1;
                }
                Ok(cell_lane::Idle::Event(cell_lane::Event::Ack { .. })) => return -1,
                // The operation that served a request acts on its CANCEL.
                // The lane hands one out only for a request it had open,
                // whose FINAL it queued: nothing is left to do for it.
                Ok(cell_lane::Idle::Event(cell_lane::Event::Cancel { .. })) => continue,
                Ok(cell_lane::Idle::Control) => {
                    // A doorbell says a cell follows it, and any request
                    // says the client is at work: the link's thread wakes
                    // and polls for its keep-warm time.
                    lane.wake();
                    match self.control_request() {
                        Some(code) => return code,
                        None => continue,
                    }
                }
                Ok(cell_lane::Idle::Stopped) => return 0,
                Ok(cell_lane::Idle::Closed) | Err(_) => return -1,
            };
            let operation = request.operation as u64;
            let helpers = match operation {
                CELL_BATCH | CELL_READ => self.helpers(),
                _ => 0,
            };
            if !self.owner.0.admitted(self.owner.1) {
                return -1;
            }
            let served = match operation {
                // A write lane serves writes and nothing else: a read on it
                // ends the lane, and with it the session.
                CELL_BATCH | CELL_READ if self.context.write_lanes != 0 => Err(libc::EPROTO),
                CELL_BATCH => {
                    let admitted = self.admit_batch(id, request.entries());
                    self.cell_read(lane, id, admitted, taken, helpers)
                }
                CELL_READ => {
                    let admitted =
                        self.admit_read(id, request.handle, request.offset, request.length);
                    self.cell_read(lane, id, admitted, taken, helpers)
                }
                CELL_WRITE => self.cell_write(lane, id, &request),
                // The lane hands out no other request.
                _ => Err(libc::EPROTO),
            };
            if served.is_err() {
                return -1;
            }
        }
    }
    /// Serves the BATCH or READ the idle lane took at `taken` as `id`, which
    /// the server's checks admitted, and each batch its client opens behind a
    /// batch in flight, until the lane serves no read; or answers the request
    /// those checks refused with one FINAL, which leaves the lane as it was.
    /// Only revoked admission (EACCES) also ends the lane; the client fails
    /// its session on any refusal, and its teardown ends this lane. Err ends
    /// the lane.
    fn cell_read(
        &self,
        lane: &mut cell_lane::Lane,
        id: u64,
        admitted: Result<crate::read::Tx, c_int>,
        taken: Instant,
        helpers: u32,
    ) -> Result<(), c_int> {
        let error = match admitted {
            Ok(tx) => {
                // SAFETY: owned descriptor snapshots, the staging and the
                // lane's registered slab remain live through the transfers
                // and their failure quiescence.
                return unsafe {
                    cell_read::serve(
                        self.context.read,
                        lane,
                        tx,
                        taken,
                        helpers,
                        &mut CellHost(self),
                    )
                };
            }
            // A FINAL that refuses carries an errno.
            Err(error) if error > 0 => error,
            Err(_) => libc::EIO,
        };
        if let Err((failure, stage)) = cell_read::refuse(lane, id, error) {
            // SAFETY: retained adapter and static diagnostic stage.
            unsafe { (self.io.read_failure)(self.context.native, stage.as_ptr(), failure, id) };
            return Err(failure);
        }
        if error == libc::EACCES {
            Err(error)
        } else {
            Ok(())
        }
    }
    /// Serves the WRITE the idle lane took as `id`: its DATA cells, then its
    /// FINAL. A write the server's checks refuse gets its FINAL at once, and
    /// the lane drops the DATA its client sent before it saw the refusal:
    /// nothing is written, so the lane goes on. It goes on too after a write
    /// its client cancelled, which has the lane's FINAL: what the write
    /// committed before stays in the file, the share's generation moves on
    /// for it, and the write is not counted.
    fn cell_write(
        &self,
        lane: &mut cell_lane::Lane,
        id: u64,
        request: &cell::Request,
    ) -> Result<(), c_int> {
        let handle = request.handle;
        let fd = match self.admit_write(handle) {
            Ok(fd) => fd,
            Err(error) => {
                // A FINAL that refuses carries an errno.
                let error = if error > 0 { error } else { libc::EIO };
                return cell_write::finish(lane, id, true, &self.refused_write(id, error).0);
            }
        };
        let served = (|| {
            let result = cell_write::receive(
                lane,
                fd.as_raw_fd(),
                id,
                request.count as usize,
                request.length,
            );
            // A lane that ended sends no FINAL.
            status(result.transport_error)?;
            if result.cancelled {
                if result.written > 0 {
                    // The file changed: the stat a later request answers
                    // with is under a new generation. The client was told
                    // of the cancellation, not of these attributes.
                    let _ = self.commit(handle);
                    self.start_writeback(&fd, result.written);
                }
                return Ok(());
            }
            let response = self.final_response(id, handle, result.status, result.written);
            cell_write::finish(lane, id, false, &response.0)?;
            self.written(&fd, &response, result.written, request.length)
        })();
        if served.is_err() {
            // Some bytes may have landed: a resumed session must not replay.
            self.no_resume();
        }
        served
    }
    /// One TLS request. None continues the loop; Some is the loop's result.
    fn control_request(&self) -> Option<c_int> {
        let deadline = self.deadline();
        let mut wire = [0; size_of::<protocol::TLShareRequestWire>()];
        if self.read(&mut wire, deadline).is_err() {
            return Some(0);
        }
        let Some(q) = protocol::request(&wire, self.context.auxiliary) else {
            if matches!(self.owner.1, crate::server::Role::Metadata(_)) {
                self.no_resume();
            }
            return Some(-1);
        };
        // Recheck every role before consuming a body. An independently
        // failed sibling closes admission even if native cancellation fails.
        if !self.owner.0.admitted(self.owner.1) {
            return Some(-1);
        }
        let metadata_only = matches!(self.owner.1, crate::server::Role::Metadata(_));
        if metadata_only && !protocol::metadata_request(&q) {
            self.no_resume();
            return Some(-1); // Reject before consuming an untrusted body or invoking any bulk path.
        }
        let op = q.operation as u64;
        let rdma = !self.context.bulk_tcp;
        if op == protocol::TLShareOperationDoorbell as u64 {
            // A doorbell has no body and no reply: the RDMA lane woke its
            // link's thread as TLS became readable, and returns to idle().
            // TCP has no lane to wake.
            return if rdma { None } else { Some(-1) };
        }
        if rdma
            && (op == protocol::TLShareOperationRead as u64
                || op == protocol::TLShareOperationWrite as u64)
        {
            return Some(-1); // An RDMA lane's transfers travel in cells.
        }
        let mut path = [0; protocol::TLShareMaximumPathBytes as usize];
        let mut second = [0; protocol::TLShareMaximumPathBytes as usize];
        let path = &mut path[..q.path_length as usize];
        let second = &mut second[..q.second_path_length as usize];
        if self.read(path, deadline).is_err() || self.read(second, deadline).is_err() {
            return Some(-1);
        }
        if metadata_only && !self.owner.0.admitted(self.owner.1) {
            return Some(-1); // A body read may have overlapped revocation.
        }
        let root = matches!(
            op,
            STAT | LIST | SYNCHRONIZE | STAT_FS | LOOKUP | CLOSE | CHANGES
        ) || q.handle != 0;
        let valid_second = if op == protocol::TLShareOperationRename as u64 {
            protocol::relative_path(second, false)
        } else if op == protocol::TLShareOperationCreateSymlink as u64 {
            !second.is_empty() && !second.contains(&0)
        } else {
            second.is_empty()
        };
        let mut response = Response::server(q.request_id, 0);
        response.set64(32, self.session.generation());
        let mut preflight = if !protocol::relative_path(path, root) || !valid_second {
            libc::EINVAL
        } else if !self.context.writable && filesystem::is_mutation(q.operation) {
            libc::EROFS
        } else {
            0
        };
        if preflight == 0 {
            // SAFETY: the retained projection; a production host injects nothing.
            preflight = unsafe { (self.io.injected_status)(self.context.native, q.operation) };
        }
        if preflight != 0 {
            response.set32(8, preflight as u32);
            if self.send(&response.0, self.deadline()).is_err() {
                return Some(-1);
            }
            return None;
        }
        let payload = if op == protocol::TLShareOperationRead as u64
            || op == protocol::TLShareOperationWrite as u64
        {
            match self.transfer(
                &q,
                &mut response,
                op == protocol::TLShareOperationWrite as u64,
            ) {
                Ok(true) => return None,
                Ok(false) => Payload::Empty,
                Err(_) => {
                    if op == protocol::TLShareOperationWrite as u64 {
                        self.no_resume();
                    }
                    return Some(-1);
                }
            }
        } else {
            match self.metadata(&q, path, second, &mut response) {
                Ok(p) => p,
                Err(error) => {
                    response.set32(8, error as u32);
                    Payload::Empty
                }
            }
        };
        if metadata_only && !self.owner.0.admitted(self.owner.1) {
            return Some(-1); // Recheck filesystem work that may have overlapped revocation.
        }
        let deadline = self.deadline();
        // The response header completes payload-free metadata operations.
        // Native TLS rejects empty writes; only send an actual payload.
        if self.send(&response.0, deadline).is_err()
            || (response.status() == 0
                && !payload.bytes().is_empty()
                && self.send(payload.bytes(), deadline).is_err())
        {
            if filesystem::is_mutation(q.operation)
                || op == protocol::TLShareOperationOpen as u64
                || op == protocol::TLShareOperationClose as u64
            {
                self.no_resume();
            }
            return Some(-1);
        }
        None
    }
}
/// The server as a lane's reads over cells see it (cell_read::Host): the
/// checks of a successor BATCH or READ that follows one in flight, and each
/// transaction's outcome, through the engine.
struct CellHost<'e, 'a>(&'e Engine<'a>);
impl cell_read::Host for CellHost<'_, '_> {
    fn admit(&mut self, id: u64, request: &cell::Request) -> Result<crate::read::Tx, c_int> {
        match request.operation {
            protocol::TLShareCellOperationBatch => self.0.admit_batch(id, request.entries()),
            protocol::TLShareCellOperationRead => {
                let tx = self
                    .0
                    .admit_read(id, request.handle, request.offset, request.length)?;
                if !self.0.owner.0.read_batch_admitted(self.0.owner.1) {
                    return Err(libc::EACCES);
                }
                Ok(tx)
            }
            _ => Err(libc::EPROTO),
        }
    }
    fn admitted(&self) -> bool {
        let (server, role) = self.0.owner;
        server.read_batch_admitted(role)
    }
    fn finished(&mut self, outcome: &crate::read::Finished<'_>) {
        self.0.finished(outcome);
    }
}
fn batch_ranges(
    entries: &[protocol::ReadBatchEntry],
    descriptors: &[(OwnedFd, Item)],
    lanes: u32,
    lane: u32,
) -> Result<Vec<crate::read::BatchEntry>, c_int> {
    // Connection projects an unstriped share as (0, 0), exactly like ReadContext.
    // It has the full file range; only striped shares partition lane-local size.
    let lanes = lanes.max(1);
    if entries.is_empty()
        || entries.len() > protocol::TLShareReadBatchMaximum as usize
        || entries.len() != descriptors.len()
        || lanes as u64 > protocol::TLShareMaximumReadLanes as u64
        || lane >= lanes
    {
        return Err(libc::EINVAL);
    }
    entries
        .iter()
        .zip(descriptors)
        .map(|(entry, (descriptor, item))| {
            if item.kind as u64 != protocol::TLShareItemTypeFile as u64 {
                return Err(libc::ENOTSUP);
            }
            if item.size > i64::MAX as u64 {
                return Err(libc::EOVERFLOW);
            }
            let size = crate::lanes::lane_size(item.size, lanes, lane);
            if entry.length == 0
                || entry.length as u64 > protocol::TLSharePayloadBytes as u64
                || entry.offset > size
                || entry.length as u64 > size - entry.offset
            {
                return Err(libc::EIO);
            }
            Ok(crate::read::BatchEntry {
                descriptor: descriptor.as_raw_fd(),
                offset: entry.offset,
                length: entry.length,
            })
        })
        .collect()
}
fn status(code: c_int) -> Result<(), c_int> {
    if code == 0 { Ok(()) } else { Err(code) }
}
fn nonzero(code: c_int) -> c_int {
    if code == 0 { libc::EIO } else { code }
}
/// A bulk-TCP session's data frames travel its channel, each call within the
/// phase timeout from its start.
impl crate::tcp::Stream for Engine<'_> {
    fn read(&self, bytes: &mut [u8]) -> Result<(), c_int> {
        Engine::read(self, bytes, self.deadline())
    }
    fn write(&self, bytes: &[u8]) -> Result<(), c_int> {
        self.send(bytes, self.deadline())
    }
}

/// Serves a connection's requests until its session ends, and returns its
/// loop's result. `place` is an RDMA lane's place on its link, and None
/// for a session over TCP.
///
/// # Safety
/// The context's native table, channel and read context stay live through
/// the call, and a place's channel is attached to its link under the
/// context's channel number.
pub(crate) unsafe fn run(
    context: &Context,
    session: &Session,
    owner: &crate::server::Server,
    role: crate::server::Role,
    place: Option<Place<'_>>,
) -> c_int {
    // SAFETY: immutable native table retained by this connection until return.
    let io = unsafe { &*context.io };
    // SAFETY: the server connection owns native transport projections until this
    // operation loop returns; its Arc filesystem lease outlives all callbacks.
    Engine {
        context,
        session,
        owner: (owner, role),
        io,
        fast_reads: RefCell::new(Setting::new(io.fast_reads, context.native)),
        writeback: Arc::default(),
    }
    .run(place)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn batch_unstriped_connection_geometry_preserves_the_entire_file_range() {
        // server::connection projects a valid non-striped Hello as lanes=0,
        // lane=0. The Read engine also receives that exact geometry.
        let size = 2 * protocol::TLShareReadStripeBytes as u64 + 31;
        let descriptors = vec![(
            std::fs::File::open("/dev/null").unwrap().into(),
            Item {
                kind: protocol::TLShareItemTypeFile as u32,
                size,
                ..Item::default()
            },
        )];
        let mut entries = vec![protocol::ReadBatchEntry {
            handle: 1,
            offset: size - 31,
            length: 31,
        }];
        for lanes in [0, 1] {
            let result = batch_ranges(&entries, &descriptors, lanes, 0).unwrap();
            assert_eq!(result[0].offset, size - 31);
            assert_eq!(result[0].length, 31);
            assert_eq!(result[0].descriptor, descriptors[0].0.as_raw_fd());
        }
        assert!(matches!(batch_ranges(&entries, &descriptors, 0, 1),
            Err(error) if error == libc::EINVAL));
        entries[0].offset += 1;
        assert!(matches!(batch_ranges(&entries, &descriptors, 0, 0),
            Err(error) if error == libc::EIO));
    }
    #[test]
    fn batch_preflight_rejects_whole_batch_for_shortened_last_file_or_lane() {
        let descriptors: Vec<_> = (0..2)
            .map(|_| {
                (
                    std::fs::File::open("/dev/null").unwrap().into(),
                    Item {
                        kind: protocol::TLShareItemTypeFile as u32,
                        size: 2 * protocol::TLShareReadStripeBytes as u64 + 31,
                        ..Item::default()
                    },
                )
            })
            .collect();
        let mut entries = vec![
            protocol::ReadBatchEntry {
                handle: 1,
                offset: 0,
                length: 31
            };
            2
        ];
        assert_eq!(batch_ranges(&entries, &descriptors, 2, 1).unwrap().len(), 2);
        entries[1].offset = protocol::TLShareReadStripeBytes as u64 - 30;
        assert!(
            matches!(batch_ranges(&entries, &descriptors, 2, 1), Err(error) if error == libc::EIO)
        );
        entries[1].offset = protocol::TLShareReadStripeBytes as u64 - 31;
        assert!(batch_ranges(&entries, &descriptors, 2, 1).is_ok());
        let mut shorter = descriptors;
        shorter[1].1.size = protocol::TLShareReadStripeBytes as u64;
        assert!(matches!(batch_ranges(&entries, &shorter, 2, 1), Err(error) if error == libc::EIO));
        assert!(
            matches!(batch_ranges(&entries, &shorter, 0, 1), Err(error) if error == libc::EINVAL)
        );
        assert!(
            matches!(batch_ranges(&entries, &shorter, 2, 2), Err(error) if error == libc::EINVAL)
        );
    }
}
