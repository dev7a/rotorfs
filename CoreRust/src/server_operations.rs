//! Complete share requests and transfer outcomes. The connection worker borrows
//! its filesystem session, its channel and its verbs resources through this
//! loop.
use crate::{
    big_endian,
    filesystem::{self, Item, Session},
    protocol::{self, Request, Uplink},
    response::Response,
    server::{Poll, changes_payload},
    server_uplink::{Idle, Lane},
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
// The operations and uplink kinds as u64, the width this module matches a
// request's operation and a frame's kind at.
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
const UPLINK_BATCH: u64 = protocol::TLShareUplinkBatch as u64;
const UPLINK_READ: u64 = protocol::TLShareUplinkRead as u64;
const UPLINK_WRITE: u64 = protocol::TLShareUplinkWrite as u64;
pub(crate) struct Context {
    pub(crate) native: *mut c_void,
    pub(crate) io: *const Io,
    pub(crate) read: *const crate::read::ReadContext,
    pub(crate) write: *const crate::write::WriteContext,
    pub(crate) verbs: *const crate::verbs::Context,
    pub(crate) timeout: f64,
    pub(crate) writable: bool,
    pub(crate) bulk_tcp: bool,
    pub(crate) auxiliary: bool,
    pub(crate) lanes: u32,
    pub(crate) lane: u32,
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
    /// own descriptor, so the lane's next frame does not wait for it, and a
    /// lane whose last call still runs starts none. Smaller writes and
    /// single-lane sessions keep the kernel's own schedule.
    fn start_writeback(&self, fd: &OwnedFd, written: u64) {
        if self.context.lanes > 1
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
    /// batch and for a successor: injected status, the handle table and the
    /// lane-local bounds, then read admission, last, so no wait separates the
    /// epoch check from DMA. The transaction owns its descriptor snapshots.
    fn admit_batch(&self, frame: &Uplink) -> Result<crate::read::Tx, c_int> {
        let entries = frame.entries();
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
            id: frame.request,
            descriptor: -1,
            offset: 0,
            length: 0,
            entries: reads,
            device,
            _fds: descriptors.into_iter().map(|(fd, _)| fd).collect(),
        })
    }
    /// Serves an uplink BATCH taken by an idle lane at `taken`, and every
    /// successor that follows it while it is in flight.
    /// A BATCH that names a predecessor here has none in flight: the client
    /// and the lane disagree about the frames' order.
    fn uplink_batch(
        &self,
        uplink: &mut Lane,
        frame: Uplink,
        taken: Instant,
        helpers: u32,
    ) -> Result<(), c_int> {
        if frame.ack_request != 0 {
            return Err(libc::EPROTO);
        }
        match self.admit_batch(&frame) {
            Ok(tx) => self.serve(uplink, tx, taken, helpers),
            Err(error) => self.refuse(uplink, &frame, error),
        }
    }
    /// Serves an uplink READ, taken by an idle lane at `taken`: one
    /// lane-local range of one handle.
    fn uplink_read(
        &self,
        uplink: &mut Lane,
        frame: Uplink,
        taken: Instant,
        helpers: u32,
    ) -> Result<(), c_int> {
        let (offset, length) = (frame.offset, frame.length);
        let preflight = (|| {
            // SAFETY: the retained projection; a production host injects nothing.
            status(unsafe {
                (self.io.injected_status)(self.context.native, protocol::TLShareOperationRead)
            })?;
            let (fd, item) = self.descriptor(frame.handle, false)?;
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
            Ok(fd)
        })();
        match preflight {
            Ok(fd) => self.serve(
                uplink,
                crate::read::Tx {
                    id: frame.request,
                    descriptor: fd.as_raw_fd(),
                    offset,
                    length,
                    entries: Vec::new(),
                    device: self.session.advised_device(),
                    _fds: vec![fd],
                },
                taken,
                helpers,
            ),
            Err(error) => self.refuse(uplink, &frame, error),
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
    /// Runs the lane's read loop from an admitted transaction, `helpers`
    /// preparing its messages beside the lane thread, until the lane is idle
    /// again; Err ends the lane.
    fn serve(
        &self,
        uplink: &mut Lane,
        tx: crate::read::Tx,
        taken: Instant,
        helpers: u32,
    ) -> Result<(), c_int> {
        let mut control = LaneControl {
            engine: self,
            lane: uplink,
        };
        // SAFETY: owned descriptor snapshots, registered buffers and native
        // resources remain live through the transfers and their failure
        // quiescence.
        unsafe { crate::read::serve(self.context.read, tx, taken, helpers, &mut control) }
    }
    /// Serves an uplink WRITE. U stays unposted until the write's data has
    /// drained; the FINAL follows its repost.
    fn uplink_write(&self, uplink: &mut Lane, frame: Uplink) -> Result<(), c_int> {
        let (id, handle) = (frame.request, frame.handle);
        let preflight = (|| {
            if !self.context.writable {
                return Err(libc::EROFS);
            }
            // SAFETY: the retained projection; a production host injects nothing.
            status(unsafe {
                (self.io.injected_status)(self.context.native, protocol::TLShareOperationWrite)
            })?;
            Ok(self.descriptor(handle, true)?.0)
        })();
        // SAFETY: an RDMA connection retains its write context and registered
        // slab through this loop and any DMA retirement after it.
        let context = unsafe { &*self.context.write };
        let fd = match preflight {
            Ok(fd) => fd,
            Err(error) => {
                // The client sends its first window before it can see the
                // refusal; nothing is written, so the lane goes on.
                // SAFETY: as above; no descriptor is touched.
                unsafe {
                    crate::write::absorb(context, id, frame.count, frame.length)?;
                }
                uplink.repost()?;
                let mut refused = Response::server(id, error);
                refused.set64(32, self.session.generation());
                return uplink.final_frame(id, true, refused.0);
            }
        };
        let served = (|| {
            // SAFETY: as above; the descriptor outlives the synchronous transfer.
            let result = unsafe {
                crate::write::receive(
                    context,
                    fd.as_raw_fd(),
                    id,
                    frame.count,
                    frame.length,
                    &mut *uplink,
                )
            };
            status(result.transport_error)?;
            let response = self.final_response(id, handle, result.status, result.written);
            uplink.repost()?;
            uplink.final_frame(id, false, response.0)?;
            // After the final: its answer does not wait for the hint, and the
            // lane's next frame waits in U.
            self.start_writeback(&fd, result.written);
            match response.status() {
                0 => {
                    // The page counts only completely successful writes.
                    if let Some(page) = &self.owner.0.telemetry {
                        page.add_write(frame.length);
                    }
                    Ok(())
                }
                // A file refusal leaves the stream framed; the lane goes on.
                error if error != libc::EBADMSG && error != libc::EPROTO => Ok(()),
                error => Err(error),
            }
        })();
        if served.is_err() {
            // Some bytes may have landed: a resumed session must not replay.
            self.no_resume();
        }
        served
    }
    /// Sends a preflight refusal into the receives the client posted for the
    /// request, leaving both queues as they were. Only revoked admission
    /// (EACCES) also ends the lane; the client fails its session on any
    /// refusal, and its teardown ends this lane.
    fn refuse(&self, uplink: &mut Lane, request: &Uplink, error: c_int) -> Result<(), c_int> {
        let frames = crate::read::first_group(request);
        let control = LaneControl {
            engine: self,
            lane: uplink,
        };
        // SAFETY: bank 0 is idle between transfers; the connection retains the
        // registered slab and native resources through completion or retirement.
        let result = unsafe {
            crate::read::refuse(self.context.read, request.request, &frames, error, &control)
        };
        if let Err((failure, stage)) = result {
            // SAFETY: retained adapter and static diagnostic stage.
            unsafe {
                (self.io.read_failure)(
                    self.context.native,
                    stage.as_ptr(),
                    failure,
                    request.request,
                )
            };
            return Err(failure);
        }
        if error == libc::EACCES {
            Err(error)
        } else {
            Ok(())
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
    fn run(&self) -> c_int {
        if !self.context.bulk_tcp {
            return self.run_uplink();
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
    /// An RDMA lane: read control arrives as uplink frames on the lane's QP;
    /// TLS carries metadata and doorbells.
    fn run_uplink(&self) -> c_int {
        // SAFETY: the connection posted U after the proof and retains the verbs
        // projection, native table and TLS channel until return; this lane
        // thread is the only consumer of its receive CQ.
        let mut uplink = unsafe {
            Lane::new(
                self.context.verbs,
                self.io,
                self.context.native,
                self.context.timeout,
            )
        };
        loop {
            let (frame, taken) = match uplink.idle() {
                Ok(Idle::Frame(frame)) => (frame, Instant::now()),
                Ok(Idle::Control) => match self.control_request() {
                    Some(code) => return code,
                    None => continue,
                },
                Ok(Idle::Stopped) => return 0,
                Ok(Idle::Closed) | Err(_) => return -1,
            };
            let helpers = match frame.kind as u64 {
                UPLINK_BATCH | UPLINK_READ => self.helpers(),
                _ => 0,
            };
            if !self.owner.0.admitted(self.owner.1) {
                return -1;
            }
            let served = match frame.kind as u64 {
                UPLINK_BATCH => self.uplink_batch(&mut uplink, frame, taken, helpers),
                UPLINK_READ => self.uplink_read(&mut uplink, frame, taken, helpers),
                UPLINK_WRITE => self.uplink_write(&mut uplink, frame),
                // An ACK outside a transaction is a protocol error.
                _ => Err(libc::EPROTO),
            };
            if served.is_err() {
                return -1;
            }
        }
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
            // A doorbell has no body and no reply: the RDMA lane returns to
            // idle(), which polls its uplink again. TCP has no uplink.
            return if rdma { None } else { Some(-1) };
        }
        if rdma
            && (op == protocol::TLShareOperationRead as u64
                || op == protocol::TLShareOperationWrite as u64)
        {
            return Some(-1); // RDMA transfer control travels on the uplink.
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
/// The lane as its read loop sees it (read::Control): U, liveness and the
/// clock through the uplink, a successor's checks and outcomes through the
/// engine.
struct LaneControl<'e, 'l, 'a, 'u> {
    engine: &'e Engine<'a>,
    lane: &'l mut Lane<'u>,
}
impl crate::read::Control for LaneControl<'_, '_, '_, '_> {
    fn poll(&mut self) -> Result<Option<Uplink>, c_int> {
        self.lane.take()
    }
    fn live(&self) -> Result<(), c_int> {
        self.lane.live()
    }
    fn clock(&self) -> f64 {
        self.lane.clock()
    }
    fn timeout(&self) -> f64 {
        self.lane.timeout()
    }
    fn admit(&mut self, frame: &Uplink) -> Result<crate::read::Tx, c_int> {
        self.engine.admit_batch(frame)
    }
    fn admitted(&self) -> bool {
        let (server, role) = self.engine.owner;
        server.read_batch_admitted(role)
    }
    fn finished(&mut self, outcome: &crate::read::Finished<'_>) {
        crate::read_profile::record_server_read(
            outcome.batch,
            outcome.messages,
            outcome.bytes,
            outcome.failure.is_some(),
            outcome.phases,
        );
        let native = self.engine.context.native;
        match outcome.failure {
            None => {
                if let Some(page) = &self.engine.owner.0.telemetry {
                    page.add_read(outcome.bytes);
                }
                let entries = if outcome.batch {
                    outcome.messages as u32
                } else {
                    0
                };
                // SAFETY: whole-operation profile, no payload borrow escapes.
                unsafe { (self.engine.io.read_profile)(native, outcome.bytes, entries) };
            }
            // SAFETY: retained adapter and static diagnostic stage.
            Some((error, stage)) => unsafe {
                (self.engine.io.read_failure)(native, stage.as_ptr(), error, outcome.id)
            },
        }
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

pub(crate) unsafe fn run(
    context: &Context,
    session: &Session,
    owner: &crate::server::Server,
    role: crate::server::Role,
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
    .run()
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
