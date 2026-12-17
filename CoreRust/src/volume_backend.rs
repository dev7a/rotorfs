//! Volume backend operations call the retained Rust reader directly. Native
//! code supplies FSKit's record identity and packer; the clock, a read
//! buffer's bytes and every error are Rust's.
#[path = "volume_names.rs"]
mod names;
use super::*;
use crate::{
    buffers::Buffers,
    client::Segment,
    protocol::Request,
    read_profile::elapsed_ns,
    reader::{
        self,
        metadata::{self, Attributes, Input, OperationResult, Value},
    },
    write_profile::BatchPhases,
};
#[cfg(test)]
pub(crate) use names::CORE_LAYOUT as NAMES_LAYOUT;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Space {
    total: u64,
    free: u64,
    unit: u64,
    growth: u64,
    released: u64,
}
impl Default for Space {
    fn default() -> Self {
        Self {
            total: 0,
            free: 0,
            unit: 4096,
            growth: 0,
            released: 0,
        }
    }
}
impl Space {
    fn adjusted(mut self, released: u64, settled_growth: u64) -> Self {
        self.free = self
            .free
            .saturating_add(released.saturating_sub(self.released))
            .saturating_sub(settled_growth.saturating_sub(self.growth))
            .min(self.total);
        if self.unit == 0 || self.unit > i64::MAX as u64 {
            self.unit = 4096;
        }
        self
    }
}
#[cfg(test)]
mod tests {
    use super::Space;
    #[test]
    fn space_adjustment_saturates_and_tolerates_reset_counters() {
        let sample = Space {
            total: 200,
            free: 100,
            unit: u64::MAX,
            growth: 30,
            released: 40,
        };
        let released = sample.adjusted(u64::MAX, 30);
        assert_eq!((released.free, released.unit), (200, 4096));
        assert_eq!(sample.adjusted(0, 0).free, 100);
        assert_eq!(sample.adjusted(40, u64::MAX).free, 0);
        assert_eq!(sample.adjusted(50, 60).free, 80);
    }
}
/// The attributes FSKit is handed for a file: its facts, with the bytes still
/// buffered for it, and its own and its parent's identifiers.
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Projection {
    facts: Facts,
    identifier: u64,
    parent: u64,
}

core_layout! {
    RotorFSVolumeSpace(Space): size 40, align 8 {
        total: 0,
        free: 8,
        unit: 16,
        growth: 24,
        released: 32,
    }
    RotorFSVolumeAttributes(Projection): size 88, align 8 {
        facts: 0,
        identifier: 72,
        parent: 80,
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Io {
    /// A native record's identity: the record and its identifier.
    pub(super) reference: unsafe extern "C" fn(*mut c_void) -> FileRef,
    /// FSKit's packer, outside the condition; borrows every input until return.
    pub(super) pack:
        unsafe extern "C" fn(*mut c_void, *const u8, usize, *const Projection, u64, bool) -> bool,
}
use crate::file_record::Data as Record;
/// A batch on its way: its writes, the file ranges they fill, their bytes,
/// the charge reserved for them and what the batch has taken so far, for
/// the write profile.
pub(super) struct Outbound {
    batch: Vec<std::rc::Rc<writes::Write>>,
    extents: Vec<protocol::WriteExtent>,
    length: u64,
    charge: u64,
    phases: BatchPhases,
}
/// A batch a flusher job sends beside the executor (`Core::launch`).
struct Flight {
    core: *const Core,
    /// Held through the job's return, so a final native release on the
    /// flusher never ends the core under it.
    owner: native::Strong,
    outbound: Outbound,
    /// The file's handle, which the executor opened for writing.
    handle: u64,
}
/// Sends a flight's batch and settles it, on a global queue, then has the
/// executor start the next batch of the flush the flight belongs to, if
/// one remains. Only the executor starts a flight, and it starts none
/// while one travels, so flights run one after another.
unsafe extern "C" fn run_flight(context: *mut c_void) {
    let _pool = native::Pool::push();
    // SAFETY: launch leaked exactly this box for exactly one call. The
    // batch's reference counts change only under the volume's condition:
    // the executor moved the batch here whole, and settle drops it there.
    let Flight {
        core,
        owner,
        mut outbound,
        handle,
    } = *unsafe { Box::from_raw(context.cast::<Flight>()) };
    // SAFETY: the flight's owner keeps the core alive through this call.
    let core = unsafe { &*core };
    let sending = Instant::now();
    // SAFETY: the executor waited for the file's reads and admits none
    // before the batch settles; the batch retains the file.
    let operation = unsafe { core.send(&outbound, handle) };
    outbound.phases.send_ns = elapsed_ns(sending);
    // SAFETY: the batch's reader I/O has ended.
    unsafe { core.settle(outbound, operation, true) };
    let held = core.lock();
    // SAFETY: condition held: whether the flush has more to send, and
    // scheduling ordered with a stop under the same condition.
    unsafe {
        let (through, sample) = core.state(|s| {
            let through = s.flush_through;
            (
                (!s.invalidated && s.writes.pending(through)).then_some(through),
                s.sample_waits && !s.stopping && !s.invalidated,
            )
        });
        // A sample of the share's space that waited for this batch goes
        // first: the flush's next batch leaves behind it.
        if sample {
            core.schedule(Kind::Sample, 0);
        }
        if let Some(through) = through {
            core.schedule(Kind::Continue(through), 0);
        }
    }
    drop(held);
    // SAFETY: a stateless effect, with no lock or state borrow held: the
    // write profile may be due.
    unsafe { (core.io.report)() };
    // The native owner goes last, after every Rust value the job dropped.
    drop(owner);
}
impl Core {
    pub(super) unsafe fn record_locked(&self, file: *mut c_void) -> Record {
        // SAFETY: caller holds the condition and lends a live native record.
        // Getter returns its stable Rust allocation; only copied data escapes.
        unsafe { (*(self.io.record)(file)).data }
    }
    pub(super) unsafe fn set_handle(&self, file: *mut c_void, handle: u64, writable: bool) {
        // SAFETY: live record, condition held, no callback during mutation.
        unsafe {
            let record = &mut *(self.io.record)(file);
            record.data.handle = handle;
            record.data.writable = writable;
        }
    }
    pub(super) unsafe fn set_observed(&self, file: *mut c_void, observed: u64) {
        // SAFETY: live record, condition held.
        unsafe { (*(self.io.record)(file)).data.observed = observed };
    }
    unsafe fn set_facts(&self, file: *mut c_void, facts: &Facts) {
        // SAFETY: live record, condition held, facts are an independent copy.
        unsafe { (*(self.io.record)(file)).data.facts = *facts };
    }
    pub(super) unsafe fn set_revocation(&self, file: *mut c_void, revocation: u64) {
        // SAFETY: live record, condition held.
        unsafe { (*(self.io.record)(file)).data.revocation = revocation };
    }
    pub(super) unsafe fn failure(&self, file: *mut c_void) -> Option<Arc<Failure>> {
        // SAFETY: live record, condition held.
        unsafe { (*(self.io.record)(file)).failure() }
    }
    pub(super) unsafe fn set_failure(&self, file: *mut c_void, failure: Option<Arc<Failure>>) {
        // SAFETY: condition held, live record.
        unsafe { (*(self.io.record)(file)).set_failure(failure) };
    }
    pub(super) unsafe fn unsynchronized(&self, file: *mut c_void) -> bool {
        // SAFETY: live record, condition held.
        unsafe { (*(self.io.record)(file)).unsynchronized }
    }
    unsafe fn set_unsynchronized(&self, file: *mut c_void, unsynchronized: bool) {
        // SAFETY: live record, condition held.
        unsafe { (*(self.io.record)(file)).unsynchronized = unsynchronized };
    }
    pub(super) unsafe fn write_open(&self, file: *mut c_void) -> bool {
        // SAFETY: live record, condition held.
        unsafe { (*(self.io.record)(file)).write_open }
    }
    unsafe fn set_write_open(&self, file: *mut c_void, write_open: bool) {
        // SAFETY: live record, condition held.
        unsafe { (*(self.io.record)(file)).write_open = write_open };
    }
    unsafe fn record(&self, file: *mut c_void) -> Record {
        let held = self.lock();
        // SAFETY: caller lends live file, condition acquired around snapshot.
        let record = unsafe { self.record_locked(file) };
        drop(held);
        record
    }
    unsafe fn is_root(&self, file: *mut c_void) -> bool {
        let held = self.lock();
        // SAFETY: caller lends live file; namespace read under the condition.
        let root = unsafe { crate::namespace::is_root(self.ns(), self.file_reference(file)) };
        drop(held);
        root
    }
    unsafe fn paths(&self, file: *mut c_void) -> Vec<String> {
        // SAFETY: caller retains file; namespace helper copies under condition.
        unsafe { self.path_values(self.file_reference(file)) }
    }
    unsafe fn remove_path(&self, file: *mut c_void, path: &str) {
        let held = self.lock();
        // SAFETY: live file and locked namespace; immutable Rust path is local.
        unsafe {
            crate::namespace::remove_path(
                self.ns(),
                path.as_ptr(),
                path.len(),
                self.file_reference(file),
            );
        }
        drop(held);
    }
    /// The projection of `file`, whose parent is `parent` or, for null, the
    /// namespace's. The caller holds the volume condition and supplies `s`.
    pub(super) unsafe fn projection_in_state(
        &self,
        s: &State,
        file: *mut c_void,
        parent: *mut c_void,
    ) -> (Projection, Record, FileRef) {
        // SAFETY: caller holds the condition and lends live native record(s).
        unsafe {
            let reference = self.file_reference(file);
            let parent = if parent.is_null() {
                crate::namespace::parent(self.ns(), reference)
            } else {
                parent
            };
            let parent = if parent.is_null() {
                reference
            } else {
                self.file_reference(parent)
            };
            let record = self.record_locked(file);
            let mut facts = record.facts;
            facts.size = s.writes.visible_size(file, facts.size);
            (
                Projection {
                    facts,
                    identifier: reference.identifier,
                    parent: parent.identifier,
                },
                record,
                reference,
            )
        }
    }
    /// The projection of `file`, whose parent is `parent` or, for null, the
    /// namespace's; thread-safe.
    pub(super) unsafe fn projection(&self, file: *mut c_void, parent: *mut c_void) -> Projection {
        let held = self.lock();
        // SAFETY: caller lends native record(s); the condition protects their
        // metadata and the graph lookup. All facts are copied.
        let projection = unsafe { self.state(|s| self.projection_in_state(s, file, parent).0) };
        drop(held);
        projection
    }
    pub(super) unsafe fn metadata(&self, input: Input) -> OperationResult<Failure> {
        const LOOKUP: u64 = protocol::TLShareOperationLookup as u64;
        const STAT: u64 = protocol::TLShareOperationStat as u64;
        const LIST: u64 = protocol::TLShareOperationList as u64;
        const READ_SYMLINK: u64 = protocol::TLShareOperationReadSymlink as u64;
        const STAT_FS: u64 = protocol::TLShareOperationStatFS as u64;
        const CLOSE: u64 = protocol::TLShareOperationClose as u64;
        const CHANGES: u64 = protocol::TLShareOperationChanges as u64;
        let operation = input.request.operation as u64;
        let scoped = matches!(
            operation,
            LOOKUP | STAT | LIST | READ_SYMLINK | STAT_FS | CLOSE | CHANGES
        ) || (operation == protocol::TLShareOperationOpen as u64
            && input.request.flags as u64 & protocol::TLShareRequestFlagOpenWrite as u64 == 0)
            || (operation == protocol::TLShareOperationSynchronize as u64
                && input.request.handle != 0);
        if !scoped {
            // SAFETY: mutations/root sync retain the global read barrier; no
            // owner condition or reader monitor is held while reads retire.
            unsafe { self.wait_reads() };
        }
        if scoped {
            // SAFETY: metadata owns its independent transaction monitor. Volume
            // executor retains file barriers and complete input lifetime.
            return unsafe { metadata::execute_scoped(self.reader, input) }
                .map_error(|failure| self.reader_error(failure));
        }
        let _monitor = self.reader().session().monitor();
        // SAFETY: global barrier passed; primary monitor owns mutation/control.
        unsafe { metadata::execute(self.reader, input) }
            .map_error(|failure| self.reader_error(failure))
    }
    /// The error FSKit gets for a reader's refusal: its errno, worded by the
    /// reader's text for it, as the reader's own operations word theirs.
    fn reader_error(&self, failure: crate::reader::Failure) -> Failure {
        Failure::reader(failure, c"operation")
    }
    unsafe fn attribute_request(&self, input: Input) -> Result<Attributes, Failure> {
        // SAFETY: forwarded borrowed paths and retained reader operation contract.
        let result = unsafe { self.metadata(input) };
        if result.success
            && let Some(Value::Attributes(attributes)) = result.value
        {
            return Ok(attributes);
        }
        Err(self.fallback(result.error, libc::EIO as u64))
    }
    fn code(&self, error: &Option<Failure>) -> i64 {
        error.as_ref().map_or(0, |e| e.code as i64)
    }
    fn fallback(&self, error: Option<Failure>, code: u64) -> Failure {
        error.unwrap_or_else(|| self.error(code))
    }
    unsafe fn retire_changed_content(
        &self,
        file: *mut c_void,
        facts: &Facts,
    ) -> Result<(), Failure> {
        // A metadata refresh can discover external content changes. Do not
        // publish those facts over a foreground borrower of the old contents.
        // Other files retain their independent banks and demand ownership.
        // SAFETY: retained record; helper snapshots facts under the condition.
        let old = unsafe { self.record(file) };
        let held = self.lock();
        // SAFETY: condition held, live record. A batch of the file that
        // crossed the answer explains the difference, and let the file's
        // read-ahead go itself.
        let crossed = unsafe { self.settled(file, facts) }.1;
        drop(held);
        if !crossed
            && old.handle != 0
            && old.facts.identity == facts.identity
            && old.facts.kind == facts.kind
            && (old.facts.size != facts.size
                || old.facts.modified_seconds != facts.modified_seconds
                || old.facts.modified_nanoseconds != facts.modified_nanoseconds)
        {
            let held = self.lock();
            // SAFETY: retained file, native immutable identity read under condition.
            let key = unsafe { self.file_reference(file).identifier };
            drop(held);
            // SAFETY: serial executor admits no new target read while waiting.
            unsafe { self.wait_file_read(key) };
            let held = self.lock();
            // SAFETY: the condition protects the scan across aliases.
            unsafe { self.cancel_advice(Some(key)) };
            drop(held);
            // SAFETY: affected reads retired; helper owns metadata lifecycle
            // guard and snapshots membership without the primary data monitor.
            unsafe { reader::read_operations::retire_handle(self.reader, old.handle) }
                .map_err(|failure| self.reader_error(failure))?;
        }
        Ok(())
    }
    pub(super) unsafe fn install(&self, file: *mut c_void, facts: &Facts) -> Result<(), Failure> {
        // SAFETY: executor owns publication, file remains retained through wait.
        unsafe { self.retire_changed_content(file, facts) }?;
        let held = self.lock();
        // SAFETY: namespace and native record share the condition; no borrowed
        // state crosses metadata callbacks. facts/file remain live throughout.
        let matches = unsafe {
            // An answer a batch of the file crossed leaves the file's size
            // and times to the batch's own.
            let (facts, crossed) = self.settled(file, facts);
            let matches = crate::namespace::update(self.ns(), &facts, self.file_reference(file));
            if matches && !crossed {
                self.set_observed(file, monotonic());
            }
            matches
        };
        drop(held);
        if matches {
            Ok(())
        } else {
            Err(self.error(libc::ESTALE as u64))
        }
    }
    pub(super) unsafe fn stat(
        &self,
        handle: u64,
        path: &str,
    ) -> (Option<Attributes>, Option<Failure>) {
        let input = Input::new(
            Request {
                operation: if handle != 0 {
                    protocol::TLShareOperationStat as u64
                } else {
                    protocol::TLShareOperationLookup as u64
                } as u32,
                handle,
                ..Default::default()
            },
            path.as_bytes(),
            &[],
        );
        // SAFETY: local path remains borrowed through serialized reader call.
        match unsafe { self.attribute_request(input) } {
            Ok(a) => (Some(a), None),
            Err(e) => (None, Some(e)),
        }
    }
    pub(super) unsafe fn refresh(&self, file: *mut c_void, force: bool) -> Result<(), Failure> {
        // SAFETY: on executor with live file/core, as refresh_record requires.
        unsafe {
            let result = self.refresh_record(file, force);
            // A volume whose session failed can only leave by the user's
            // eject, and Finder lists, and so ejects, only a volume whose
            // root answers. The root keeps the attributes it last had,
            // whether the session had already failed or this very request
            // is the one that found it failing; every other item, and
            // every operation that forces a refresh, answers the error.
            if result.is_err() && !force && self.failed() && self.is_root(file) {
                return Ok(());
            }
            result
        }
    }
    unsafe fn refresh_record(&self, file: *mut c_void, force: bool) -> Result<(), Failure> {
        // SAFETY: on executor with live file/core. Each record/namespace access
        // locks internally; reader calls hold no condition or state borrow.
        unsafe {
            if self.failed() {
                return Err(self.error(libc::EIO as u64));
            }
            let record = self.record(file);
            if !force
                && record.observed != 0
                && monotonic().wrapping_sub(record.observed) < 1_000_000_000
            {
                return Ok(());
            }
            if record.handle != 0 {
                let (attributes, error) = self.stat(record.handle, "");
                return match attributes {
                    Some(a) => self.install(file, &a.facts()),
                    None => Err(self.fallback(error, libc::EIO as u64)),
                };
            }
            let mut failure = None;
            for path in self.paths(file) {
                let (attributes, error) = self.stat(0, &path);
                failure = error;
                let Some(attributes) = attributes else {
                    if self.code(&failure) == libc::ENOENT as i64 {
                        continue;
                    }
                    return Err(self.fallback(failure, libc::EIO as u64));
                };
                let facts = attributes.facts();
                if facts.identity == record.facts.identity && facts.kind == record.facts.kind {
                    return self.install(file, &facts);
                }
                // One stale alias cannot authorize retiring the other aliases.
                self.remove_path(file, &path);
                failure = Some(self.error(libc::ESTALE as u64));
            }
            Err(self.fallback(failure, libc::ESTALE as u64))
        }
    }
    /// Whether `file` may be revoked once the share lost it: it is not the
    /// root, and holds no handle, no stored failure and no unsent write.
    /// Caller holds the condition.
    pub(super) unsafe fn revocable(&self, file: *mut c_void) -> bool {
        // SAFETY: caller retains file and holds the condition for the record,
        // the namespace and the writes.
        unsafe {
            !crate::namespace::is_root(self.ns(), self.file_reference(file))
                && self.record_locked(file).handle == 0
                && self.failure(file).is_none()
                && !self.state(|s| s.writes.has_file(file))
        }
    }
    /// Whether an operation that found `failure` on `file` must revoke it
    /// from the kernel's cache (RotorFSVolumeRevoke) before it answers
    /// ENOENT: the share lost the item, since no name the namespace held for
    /// it resolves to it any more (ENOENT from every name, each missing or
    /// another item's, or ESTALE once the namespace holds no name for it),
    /// and it is not the root and holds no handle, no stored failure and no
    /// unsent write. A server's own ESTALE, from a name that changed while
    /// it looked, leaves the names, so it says nothing. Until then the kernel
    /// keeps the item at its name, so a create there would find the old item
    /// instead of making one, whichever Mac took it away. Its revocation is
    /// then pending and the namespace names it no more, so the kernel's next
    /// lookup of the name asks the share.
    pub(super) unsafe fn lost(&self, file: *mut c_void, failure: &Failure) -> bool {
        if failure.code() != libc::ENOENT && failure.code() != libc::ESTALE {
            return false;
        }
        let held = self.lock();
        // SAFETY: caller retains file; record, namespace and writes are read
        // and changed under the condition.
        let revoke = unsafe {
            let reference = self.file_reference(file);
            let revoke = (failure.code() == libc::ENOENT
                || (&*self.ns()).paths(reference).is_empty())
                && self.revocable(file);
            if revoke {
                self.set_revocation(file, crate::volume::RotorFSFileRevocationPending as u64);
                crate::namespace::retire(self.ns(), reference);
                self.cancel_advice(Some(reference.identifier));
            }
            revoke
        };
        drop(held);
        if revoke {
            self.invalidate_views();
        }
        revoke
    }
    unsafe fn handle_call(&self, handle: u64, sync: bool) -> Result<(), Failure> {
        let input = Input::new(
            Request {
                operation: if sync {
                    protocol::TLShareOperationSynchronize as u64
                } else {
                    protocol::TLShareOperationClose as u64
                } as u32,
                handle,
                ..Default::default()
            },
            &[],
            &[],
        );
        // SAFETY: executor owns handle sequencing; no condition spans reader I/O.
        let result = unsafe { self.metadata(input) };
        if result.success {
            Ok(())
        } else {
            Err(self.fallback(result.error, libc::EIO as u64))
        }
    }
    pub(super) unsafe fn open_file(&self, file: *mut c_void, write: bool) -> Result<(), Failure> {
        // SAFETY: executor serializes handle ownership; caller lends file. Helpers
        // lock record/namespace accesses and release before every reader call.
        unsafe {
            if self.failed() {
                return Err(self.error(libc::EIO as u64));
            }
            if write && self.read_only {
                return Err(self.error(libc::EROFS as u64));
            }
            let record = self.record(file);
            if record.facts.kind as u64 != protocol::TLShareItemTypeFile as u64 {
                return Err(self.error(libc::EISDIR as u64));
            }
            if write {
                let held = self.lock();
                let key = self.file_reference(file).identifier;
                self.cancel_advice(Some(key));
                drop(held);
            }
            if record.handle != 0 && (!write || record.writable) {
                return Ok(());
            }
            let mut failure = None;
            for path in self.paths(file) {
                match self.open_path(&record, &path, write)? {
                    Opened::Same(handle, facts) => {
                        if let Err(error) = self.install(file, &facts) {
                            let _ = self.handle_call(handle, false);
                            return Err(error);
                        }
                        return self.adopt(file, handle, write);
                    }
                    Opened::Other => {
                        self.remove_path(file, &path);
                        failure = Some(self.error(libc::ESTALE as u64));
                    }
                    Opened::Missing(error) => failure = error,
                }
            }
            Err(self.fallback(failure, libc::ESTALE as u64))
        }
    }
    /// Opens `path` for `record`'s file as open_file does, for reading or
    /// also writing: the handle and facts when the path names the file's
    /// item, Other once the handle it opened on another item is closed, or
    /// Missing when the path names nothing; any other failure is open_file's
    /// answer.
    unsafe fn open_path(
        &self,
        record: &Record,
        path: &str,
        write: bool,
    ) -> Result<Opened, Failure> {
        let input = Input::new(
            Request {
                operation: protocol::TLShareOperationOpen,
                flags: (protocol::TLShareRequestFlagOpenRead as u64
                    | if write {
                        protocol::TLShareRequestFlagOpenWrite as u64
                    } else {
                        0
                    }) as u32,
                ..Default::default()
            },
            path.as_bytes(),
            &[],
        );
        // SAFETY: the path stays borrowed through the serialized reader call.
        let result = unsafe { self.metadata(input) };
        let handle = if result.success { result.handle } else { 0 };
        let facts = match result.value {
            Some(Value::Attributes(a)) if result.success => Some(a.facts()),
            _ => None,
        };
        if handle == 0 {
            return if self.code(&result.error) == libc::ENOENT as i64 {
                Ok(Opened::Missing(result.error))
            } else {
                Err(self.fallback(result.error, libc::EIO as u64))
            };
        }
        match facts {
            Some(f) if f.identity == record.facts.identity && f.kind == record.facts.kind => {
                Ok(Opened::Same(handle, f))
            }
            _ => {
                // SAFETY: the handle this call opened, closed once.
                let _ = unsafe { self.handle_call(handle, false) };
                Ok(Opened::Other)
            }
        }
    }
    /// Whether letting the session go would strand a file open on its
    /// handle. A resume drops every handle and reopens a file only by a path
    /// the namespace holds for it (open_file), so a file deleted while open,
    /// one whose every path now names another item or none, or one that now
    /// refuses the mode it is open in goes on only through the handle the old
    /// session holds. Opens each open file's paths on the session that still
    /// runs, as open_file would on the next, and closes what it opened. Stops,
    /// as if a file were stranded, once `gave_up` says the answer comes too
    /// late.
    pub(super) unsafe fn strands_open_file(&self, gave_up: impl Fn() -> bool) -> bool {
        let mut open = OpenFiles {
            core: ptr::from_ref(self),
            files: Vec::new(),
        };
        let held = self.lock();
        // SAFETY: condition held; the visitor copies each open file's record
        // and retains the file past the visit.
        unsafe {
            crate::namespace::files(self.ns(), (&raw mut open).cast(), keep_open_file);
        }
        drop(held);
        for (file, record) in &open.files {
            let mut reopens = false;
            // SAFETY: the file stays retained; the path copy and each open
            // lock internally and hold no condition across the reader call.
            for path in unsafe { self.paths(file.pointer) } {
                if gave_up() {
                    return true;
                }
                // SAFETY: as above.
                match unsafe { self.open_path(record, &path, record.writable) } {
                    Ok(Opened::Same(handle, _)) => {
                        // SAFETY: the probe's own handle, closed once.
                        let _ = unsafe { self.handle_call(handle, false) };
                        reopens = true;
                        break;
                    }
                    Ok(Opened::Other | Opened::Missing(_)) => {}
                    Err(_) => break,
                }
            }
            if !reopens {
                return true;
            }
        }
        false
    }
    /// Puts `handle` on `file`, writable or not, and closes the handle it
    /// replaces.
    unsafe fn adopt(&self, file: *mut c_void, handle: u64, writable: bool) -> Result<(), Failure> {
        // SAFETY: executor serializes handle ownership; caller lends file. The
        // condition spans the swap alone, and is released before the Close.
        unsafe {
            let held = self.lock();
            let previous = self.record_locked(file).handle;
            let key = self.file_reference(file).identifier;
            self.set_handle(file, handle, writable);
            if writable || previous != handle {
                self.cancel_advice(Some(key));
            }
            drop(held);
            if previous == 0 || previous == handle {
                Ok(())
            } else {
                self.handle_call(previous, false)
            }
        }
    }
    /// The next batch of a flush of `only`'s writes, or of every file's for
    /// null, through the write `cutoff`: empty when none remains. A batch
    /// whose first write is still being copied waits for its copier, which
    /// never waits for the executor. The batch's bytes count as sending
    /// from here until it settles.
    unsafe fn next_batch(&self, only: *mut c_void, cutoff: u64) -> Outbound {
        let mut phases = BatchPhases::default();
        let mut held = self.lock();
        let batch = loop {
            // SAFETY: the condition protects snapshot membership and Rc
            // counts. The batch retains immutable payload/file leases
            // through I/O.
            match unsafe { self.state(|s| s.writes.batch(only, cutoff)) } {
                Some(batch) => break batch,
                None => {
                    let waiting = Instant::now();
                    held = self.wait_retirement(held);
                    phases.copy_wait_ns += elapsed_ns(waiting);
                }
            }
        };
        let length: u64 = batch.iter().map(|write| write.length).sum();
        // SAFETY: the condition protects the buffer's accounting and the
        // space snapshot, copied before reader callbacks.
        let unit = unsafe {
            self.state(|s| {
                s.writes.sending = length;
                s.space.unit
            })
        };
        drop(held);
        let unit = if (4096..=1 << 30).contains(&unit) && unit.is_power_of_two() {
            unit
        } else {
            4096
        };
        let extents = writes::extents(&batch);
        let charge = extents
            .iter()
            .map(|extent| (extent.length + extent.offset % unit).div_ceil(unit) * unit)
            .sum();
        Outbound {
            batch,
            extents,
            length,
            charge,
            phases,
        }
    }
    /// Sends `outbound` through `handle`, its file's, which is open for
    /// writing, and takes the server's answer. Any thread may send: the
    /// batch retains its file and its immutable payloads through every
    /// lane's join, and the segments borrow the payloads' own bytes.
    unsafe fn send(
        &self,
        outbound: &Outbound,
        handle: u64,
    ) -> Result<reader::write_operations::ResultValue, Failure> {
        let segments = outbound
            .batch
            .iter()
            .map(|write| Segment {
                bytes: write.bytes().as_ptr(),
                length: write.bytes().len(),
            })
            .collect();
        // SAFETY: the batch keeps every payload unchanged through the write.
        let buffers =
            unsafe { Buffers::borrowed(segments) }.map_err(|code| self.error(code as u64))?;
        if buffers.info().length != outbound.length {
            return Err(self.error(libc::EINVAL as u64));
        }
        // SAFETY: the batch's reads have retired, and the core retains the
        // reader through the write.
        Ok(unsafe {
            reader::write_operations::write(
                self.reader,
                &buffers,
                handle,
                &outbound.extents,
                outbound.charge,
                true,
            )
        })
    }
    /// Settles a batch the server answered, or one that never left
    /// (`operation` is then the failure that kept it): the file's facts and
    /// its failure, the buffer's accounting and the settled growth, under
    /// the condition, on whichever thread sent it. A batch that travelled
    /// beside the executor (`flight`) ends its flight here, and the answers
    /// the executor has on their way count as crossed by it
    /// (`Core::settled`).
    unsafe fn settle(
        &self,
        outbound: Outbound,
        operation: Result<reader::write_operations::ResultValue, Failure>,
        flight: bool,
    ) {
        let Outbound {
            batch,
            extents,
            length,
            phases,
            ..
        } = outbound;
        let file = batch[0].file.pointer;
        let mut committed = 0usize;
        let mut attributes = None;
        // The batch went out through the file's handle, so some of its
        // bytes may be on the server, whatever its outcome.
        let left = operation.is_ok();
        let (mut success, mut failure) = match operation {
            Err(error) => (false, Some(error)),
            Ok(result) => {
                committed = result.written.unwrap_or(0);
                attributes = result
                    .attributes
                    .map(|wire| metadata::Attributes { wire, name: None });
                (
                    result.success,
                    result
                        .error
                        .map(|failure| Failure::reader(failure, c"write")),
                )
            }
        };
        if committed as u64 > length || (success && committed as u64 != length) {
            success = false;
            failure = Some(self.error(libc::EPROTO as u64));
            committed = committed.min(length as usize);
        }
        let held = self.lock();
        // SAFETY: the condition protects record, namespace, buffer and space
        // state. Record callbacks cannot reenter; reader I/O has ended.
        unsafe {
            if left {
                self.set_unsynchronized(file, true);
            }
            if let Some(a) = &attributes {
                if !crate::namespace::update(self.ns(), &a.facts(), self.file_reference(file)) {
                    success = false;
                    failure = Some(self.error(libc::ESTALE as u64));
                }
            } else if committed != 0 {
                let mut facts = self.record_locked(file).facts;
                facts.size = facts
                    .size
                    .max(protocol::write_extents_reach(&extents, committed as u64));
                self.set_facts(file, &facts);
            }
            self.set_observed(file, if attributes.is_some() { monotonic() } else { 0 });
            self.state(|s| {
                s.writes.settle(&batch);
                s.writes.sending = 0;
            });
            let growth = reader::RotorFSReaderCommitted(self.reader);
            self.state(|s| s.settled_growth = growth);
            if !success {
                let error = self.fallback(failure, libc::EIO as u64);
                self.record_error(file, error);
                self.state(|s| s.writes.discard(file));
            }
            if flight {
                let key = self.file_reference(file).identifier;
                self.state(|s| {
                    s.flight = None;
                    s.crossed.insert(key);
                });
            }
        }
        // The buffer let the batch's writes go above, and each write's copier
        // dropped its own reference when it filled the write, so the batch
        // holds the last one. Each write leaves its count here, under the
        // condition every count changes under, and its megabytes are freed
        // once the condition is released: reads and write admission wait
        // for the condition, and freeing a whole batch under it would hold
        // them back for as long. A write something else still holds is
        // dropped here.
        let (retired, shared): (Vec<_>, Vec<_>) = batch
            .into_iter()
            .map(std::rc::Rc::try_unwrap)
            .partition(Result::is_ok);
        drop(shared);
        self.notify();
        drop(held);
        // The payloads and the file leases, as a write's copier lets its
        // own lease go: with no lock held.
        drop(retired);
        crate::write_profile::record_batch(length, !success, &phases);
    }
    /// Sends every buffered write of `only`, or of every file for null,
    /// that was admitted before the call, batch by batch, on the serial
    /// executor, which waits for each: an operation that needs its file's
    /// writes sent, a stop, a handover, and every flush of a session with
    /// no write lane. A batch travelling beside the executor settles first:
    /// one batch travels at a time.
    ///
    /// A session with write lanes sends a batch beside the reads of other
    /// files, so only the batch's file's reads retire first; a session
    /// with none sends on its read lanes, and every read retires.
    pub(super) unsafe fn flush(&self, only: *mut c_void) {
        // SAFETY: serial executor with no condition held.
        unsafe { self.wait_flight(|_| true) };
        let held = self.lock();
        // SAFETY: caller is serial executor; pending writes share the volume condition.
        let cutoff = unsafe { self.state(|s| s.writes.last) };
        drop(held);
        // What this flush and each of its batches take, for the write
        // profile (write_profile.rs).
        let started = Instant::now();
        let mut sent = false;
        loop {
            // SAFETY: serial executor with no condition held.
            let mut outbound = unsafe { self.next_batch(only, cutoff) };
            if outbound.batch.is_empty() {
                if sent {
                    crate::write_profile::record_flush(elapsed_ns(started));
                    // SAFETY: a stateless effect, with no lock or state
                    // borrow held: the write profile may be due.
                    unsafe { (self.io.report)() };
                }
                return;
            }
            let file = outbound.batch[0].file.pointer;
            let waiting = Instant::now();
            // SAFETY: serial executor with no condition held. A real
            // buffered write of a session with no write lane still owns
            // all transport lanes. Empty read-only preparation/close does
            // not pay this global wait.
            unsafe {
                if self.duplex() {
                    let held = self.lock();
                    let key = self.file_reference(file).identifier;
                    drop(held);
                    self.wait_file_read(key);
                } else {
                    self.wait_reads();
                }
            }
            outbound.phases.read_wait_ns = elapsed_ns(waiting);
            let sending = Instant::now();
            // SAFETY: the executor owns the file's handle; the batch retains
            // the file.
            let operation = unsafe {
                self.open_file(file, true)
                    .and_then(|()| self.send(&outbound, self.record(file).handle))
            };
            outbound.phases.send_ns = elapsed_ns(sending);
            // SAFETY: the batch's reader I/O has ended.
            unsafe { self.settle(outbound, operation, false) };
            sent = true;
        }
    }
    /// Starts the next batch of a flush through the write `through` on its
    /// way and returns, on the serial executor, for a session with write
    /// lanes: the executor chooses the batch, waits for its file's reads in
    /// flight, opens the file for writing, and hands the batch to a flusher
    /// job, which sends it and settles it beside whatever the executor does
    /// next (`run_flight`), then asks for the flush's next batch. While a
    /// batch travels this only notes how far the flush goes. A batch whose
    /// file cannot be opened settles as failed here, and the next one is
    /// tried.
    ///
    /// The batch is cut at the furthest write any launch asked for, not at
    /// this one's `through`: a flight's continuation can reach the executor
    /// behind a flush that asked for more and found that flight travelling,
    /// and no batch up to the mark means the flush sent all it had to.
    pub(super) unsafe fn launch(&self, through: u64) {
        let started = Instant::now();
        loop {
            let held = self.lock();
            // SAFETY: condition held; only this executor starts a flight.
            let (travelling, through, sample) = unsafe {
                self.state(|s| {
                    s.flush_through = s.flush_through.max(through);
                    (s.flight.is_some(), s.flush_through, s.sample_waits)
                })
            };
            drop(held);
            if travelling {
                return;
            }
            if sample {
                // SAFETY: serial executor with no condition held, and no
                // batch travels: the sample that waited for one is taken
                // before the next leaves.
                unsafe { self.sample_space() };
            }
            // SAFETY: serial executor with no condition held: a unit of its
            // work begins, and no batch travels.
            let mut outbound = unsafe {
                self.begin_unit();
                self.next_batch(ptr::null_mut(), through)
            };
            if outbound.batch.is_empty() {
                let held = self.lock();
                // SAFETY: condition held: the flush sent all it had to.
                unsafe { self.state(|s| s.flush_through = 0) };
                drop(held);
                return;
            }
            let file = outbound.batch[0].file.pointer;
            let held = self.lock();
            // SAFETY: retained file, native immutable identity read under condition.
            let key = unsafe { self.file_reference(file).identifier };
            drop(held);
            let waiting = Instant::now();
            // SAFETY: serial executor with no condition held: it admits no
            // new read of the file while it waits here, or before the batch
            // settles (`reads::admit`).
            unsafe { self.wait_file_read(key) };
            outbound.phases.read_wait_ns = elapsed_ns(waiting);
            // SAFETY: the executor owns the file's handle; the batch retains
            // the file.
            if let Err(error) = unsafe { self.open_file(file, true) } {
                // SAFETY: nothing of the batch left.
                unsafe { self.settle(outbound, Err(error), false) };
                continue;
            }
            // SAFETY: the record of the file the batch retains.
            let handle = unsafe { self.record(file).handle };
            let held = self.lock();
            // SAFETY: condition held: the flight begins, and every answer on
            // its way to the executor from here counts as crossed by it.
            unsafe {
                self.state(|s| {
                    s.flight = Some(key);
                    s.crossed.insert(key);
                })
            };
            drop(held);
            let flight = Box::into_raw(Box::new(Flight {
                core: ptr::from_ref(self),
                // SAFETY: the native owner is live while its core runs a job.
                owner: unsafe { native::Strong::retain(self.native) },
                outbound,
                handle,
            }));
            crate::write_profile::record_flush(elapsed_ns(started));
            // SAFETY: run_flight consumes the flight exactly once.
            unsafe { dispatch::submit_global(USER_INITIATED, flight.cast(), run_flight) };
            return;
        }
    }
    pub(super) unsafe fn flush_before(&self, file: *mut c_void) -> Result<(), Failure> {
        // SAFETY: executor, live record borrowed through flush/ledger consumption.
        unsafe {
            self.flush(file);
            self.stored(file)
        }
    }
    /// Takes the failure an earlier write or close left on `file`.
    unsafe fn stored(&self, file: *mut c_void) -> Result<(), Failure> {
        let held = self.lock();
        // SAFETY: condition held; the record's failure leaves the ledger.
        let error = unsafe { self.take_error(file) };
        drop(held);
        error.map_or(Ok(()), Err)
    }
    pub(super) unsafe fn synchronize(&self) -> Result<(), Failure> {
        // SAFETY: executor flushes all writes before inspecting the error ledger.
        unsafe { self.flush(ptr::null_mut()) };
        let held = self.lock();
        // SAFETY: condition held; the helper takes the oldest failure.
        let error = unsafe { take_first_error(self) };
        drop(held);
        if let Some(error) = error {
            return Err(error);
        }
        // SAFETY: handle zero means root synchronization in the adapter contract.
        unsafe { self.handle_call(0, true) }
    }
    pub(super) unsafe fn close_file(&self, file: *mut c_void) {
        // SAFETY: executor owns file/handle sequencing, caller lends file through
        // return. Flush and reader calls release condition before I/O.
        unsafe {
            self.flush(file);
            let held = self.lock();
            let key = self.file_reference(file).identifier;
            drop(held);
            self.wait_file_read(key);
            // The server fsyncs a file for a Synchronize and only closes it
            // for a Close, so only a Synchronize that succeeds puts the data
            // the file wrote on the server's disk. While the file is
            // unsynchronized, a retirement, Synchronize or Close that fails
            // may mean that data is not durable, and the record keeps the
            // failure for the file's next operation. A file not written or
            // truncated since its last successful Synchronize, such as one
            // only read, keeps no failure from its close: a close while the
            // session is down leaves nothing for the file's next read, before
            // or after a resume. A read-only volume never writes, so it skips
            // Synchronize.
            let held = self.lock();
            self.cancel_advice(Some(key));
            self.set_write_open(file, false);
            let handle = self.record_locked(file).handle;
            let unsynchronized = self.unsynchronized(file);
            drop(held);
            if handle == 0 && !unsynchronized {
                return;
            }
            // An unsynchronized file with no handle lost it to a resume,
            // which sends no Synchronize, or to an earlier close that failed
            // and kept its failure. The file opens again here, so that this
            // close still synchronizes its data, and when it cannot open, as
            // while the session is down, the record keeps that failure.
            if handle == 0
                && let Err(error) = self.open_file(file, false)
            {
                let held = self.lock();
                self.record_error(file, error);
                drop(held);
                return;
            }
            let handle = self.record(file).handle;
            let retirement = {
                // No target foreground read remains. Match only that handle's
                // speculative producer/banks before sending Synchronize/Close.
                reader::read_operations::retire_handle(self.reader, handle)
                    .map_err(|failure| self.reader_error(failure))
            };
            if let Err(error) = retirement {
                let held = self.lock();
                self.set_handle(file, 0, false);
                if self.unsynchronized(file) {
                    self.record_error(file, error);
                }
                drop(held);
                return;
            }
            let sync = if self.read_only {
                None
            } else {
                Some(self.handle_call(handle, true))
            };
            let close = self.handle_call(handle, false);
            let held = self.lock();
            self.set_handle(file, 0, false);
            if matches!(sync, Some(Ok(()))) {
                self.set_unsynchronized(file, false);
            }
            if self.unsynchronized(file) {
                // The first failure stays: a Synchronize's before a Close's.
                if let Some(Err(error)) = sync {
                    self.record_error(file, error);
                }
                if let Err(error) = close {
                    self.record_error(file, error);
                }
            }
            drop(held);
        }
    }
    /// Samples the share's space, on the serial executor, unless a batch
    /// travels beside it: the server's free space and the reader's
    /// committed growth are one pair only when no write allocates between
    /// them. A sample that finds a batch travelling is taken once none
    /// does: before the executor starts the next batch (`launch`), or by
    /// the job the batch's settle schedules (`run_flight`). Only the
    /// executor starts a batch, so none starts under a sample.
    pub(super) unsafe fn sample_space(&self) {
        let held = self.lock();
        // SAFETY: condition held.
        let travelling = unsafe {
            self.state(|s| {
                s.sample_waits = s.flight.is_some();
                s.sampling |= s.sample_waits;
                s.sample_waits
            })
        };
        drop(held);
        if travelling {
            return;
        }
        let input = Input::new(
            Request {
                operation: protocol::TLShareOperationStatFS,
                ..Default::default()
            },
            &[],
            &[],
        );
        // SAFETY: serial executor outside volume condition; reader monitor held internally.
        let result = unsafe { self.metadata(input) };
        let success = result.success;
        let sample = Space {
            total: result.total,
            free: result.free,
            unit: result.block,
            growth: result.counters.committed,
            released: result.counters.released,
        };
        let now = monotonic();
        let held = self.lock();
        // SAFETY: condition protects sample and admission of subsequent refresh.
        unsafe {
            self.state(|s| {
                if success {
                    s.space = sample;
                }
                s.sample_time = now;
                s.sampling = false;
            })
        };
        drop(held);
    }
    pub(super) unsafe fn resumed_space(&self) {
        let held = self.lock();
        // SAFETY: synchronized reader counter observation precedes new space sample.
        unsafe {
            let growth = reader::RotorFSReaderCommitted(self.reader);
            self.state(|s| s.settled_growth = growth);
        }
        drop(held);
        // SAFETY: executor, no lock or state borrow crosses I/O.
        unsafe { self.sample_space() };
    }
}
/// The projection FSKit would be handed for `file` under `parent`, or under
/// its namespace parent for null. Only the volume suites read it, for a file
/// no FSKit reply describes, such as one whose session failed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeAttributesForFile(
    core: *const Core,
    file: *mut c_void,
    parent: *mut c_void,
) -> Projection {
    // SAFETY: the caller lends the core and the records; thread-safe.
    unsafe { (&*core).projection(file, parent) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeSynchronize(core: *const Core) -> NativeFailure {
    // SAFETY: the serial executor lends a live core until the operation returns.
    native_failure(unsafe { (&*core).synchronize() }.err())
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeClose(core: *const Core, file: *mut c_void) {
    // SAFETY: the serial executor lends a live core/file until the operation returns.
    unsafe { (&*core).close_file(file) };
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeSampleSpace(core: *const Core) {
    // SAFETY: the serial executor or the initializer exclusively owns sampling.
    unsafe { (&*core).sample_space() };
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeStatistics(core: *const Core) -> Space {
    // SAFETY: caller retains owner through synchronized observation/scheduling.
    let core = unsafe { &*core };
    let held = core.lock();
    // SAFETY: synchronized native counter query, platform clock, then a bounded
    // state borrow. No callbacks or waits within state closure.
    let (result, sample) = unsafe {
        let released = reader::RotorFSReaderReleased(core.reader);
        let now = monotonic();
        core.state(|s| {
            let result = s.space.adjusted(released, s.settled_growth);
            let sample =
                !s.stopping && !s.sampling && now.wrapping_sub(s.sample_time) >= 1_000_000_000;
            if sample {
                s.sampling = true;
            }
            (result, sample)
        })
    };
    if sample {
        // SAFETY: condition orders schedule with stop; the job retains the owner.
        unsafe { core.schedule(Kind::Sample, 0) };
    }
    drop(held);
    result
}
enum Opened {
    Same(u64, Facts),
    Other,
    Missing(Option<Failure>),
}
struct OpenFiles {
    core: *const Core,
    files: Vec<(Object, Record)>,
}
unsafe extern "C" fn keep_open_file(context: *mut c_void, file: *mut c_void) {
    // SAFETY: synchronous visitor with a live record and a disjoint stack context.
    let open = unsafe { &mut *context.cast::<OpenFiles>() };
    // SAFETY: the visitor's caller holds the condition.
    let core = unsafe { &*open.core };
    // SAFETY: condition held, live record; the lease keeps the file past the visit.
    unsafe {
        let record = core.record_locked(file);
        if record.handle != 0 {
            open.files.push((core.keep(file), record));
        }
    }
}
pub(super) struct PreparedRead {
    pub(super) file: Object,
    pub(super) handle: u64,
    pub(super) size: u64,
    pub(super) amount: usize,
}
impl Core {
    /// The serial executor can prepare an already-open in-bounds read without
    /// issuing a metadata transaction while other lane demands are running,
    /// nor sending buffered writes: none of its file's overlaps it.
    pub(super) unsafe fn read_ready(&self, item: *mut c_void, offset: i64, wanted: usize) -> bool {
        if offset < 0 {
            return true;
        }
        let held = self.lock();
        // SAFETY: the condition protects namespace, record and write ledger.
        let ready = unsafe {
            let file = self.file_for_item(item);
            if file.object.is_null() {
                true
            } else {
                let record = self.record_locked(file.object);
                record.handle != 0
                    && !self.state(|s| {
                        s.writes
                            .holds(file.object, offset as u64, wanted as u64, record.facts.size)
                    })
                    && (wanted == 0
                        || ((offset as u64) < record.facts.size
                            && wanted as u64 <= record.facts.size - offset as u64))
            }
        };
        drop(held);
        ready
    }
    pub(super) unsafe fn prepare_read(
        &self,
        item: *mut c_void,
        offset: i64,
        wanted: usize,
    ) -> Result<PreparedRead, Failure> {
        // SAFETY: executor owns handle/metadata sequencing; helpers release the
        // volume condition before any I/O. Caller excludes conflicting reads.
        unsafe {
            if offset < 0 {
                return Err(self.error(libc::EINVAL as u64));
            }
            let held = self.lock();
            let found = self.file_for_item(item);
            let file = if found.object.is_null() {
                None
            } else {
                Some(self.keep(found.object))
            };
            // Only when the read would see one of the file's buffered writes
            // do they go out first; the server holds every other byte.
            let flush = file.as_ref().is_some_and(|file| {
                let size = self.record_locked(file.pointer).facts.size;
                self.state(|s| {
                    s.writes
                        .holds(file.pointer, offset as u64, wanted as u64, size)
                })
            });
            drop(held);
            let file = file.ok_or_else(|| self.error(libc::ESTALE as u64))?;
            if flush {
                self.flush(file.pointer);
            }
            if let Err(error) = self.stored(file.pointer) {
                // The read is answered, before it reads anything, with the
                // failure an earlier write or close left on the record, so
                // native logs the file and the errno.
                (self.io.stored_failure)(found.identifier, error.code());
                return Err(error);
            }
            self.open_file(file.pointer, false)?;
            let mut record = self.record(file.pointer);
            let offset = offset as u64;
            if wanted != 0
                && (offset >= record.facts.size || wanted as u64 > record.facts.size - offset)
            {
                self.refresh(file.pointer, true)?;
                record = self.record(file.pointer);
            }
            Ok(PreparedRead {
                file,
                handle: record.handle,
                size: record.facts.size,
                amount: (wanted as u64).min(record.facts.size.saturating_sub(offset)) as usize,
            })
        }
    }
}
/// The serial read a fixed TCP session takes: the file and the bytes read
/// into `buffer`, or why it failed.
pub(super) unsafe fn serial_read(
    core: &Core,
    item: *mut c_void,
    offset: i64,
    wanted: usize,
    buffer: *mut c_void,
) -> Result<(Object, usize), Failure> {
    let started = std::time::Instant::now();
    // SAFETY: caller lends initialized core/item/buffer on the executor. The
    // buffer's bytes are written only during read I/O.
    let result = unsafe {
        (|| {
            let prepared = core.prepare_read(item, offset, wanted)?;
            let amount = prepared.amount;
            if amount != 0 {
                if crate::read_report::started(amount) {
                    (core.io.report)();
                }
                // The read takes the reader's monitor itself.
                let result = reader::read_operations::read_handle(
                    core.reader,
                    prepared.handle,
                    offset as u64,
                    native::mutable_bytes(buffer),
                    amount,
                );
                crate::read_report::finished(if result.success { amount } else { 0 });
                if !result.success {
                    return Err(core.fallback(
                        result
                            .error
                            .map(|failure| Failure::reader(failure, c"read")),
                        libc::EIO as u64,
                    ));
                }
            }
            Ok((prepared.file, amount))
        })()
    };
    let amount = result.as_ref().map_or(0, |(_, amount)| *amount);
    crate::read_profile::record_read(
        crate::read_profile::elapsed_ns(started),
        amount,
        result.is_err(),
    );
    result
}
/// Prepares `item` for an open: false with its file (+1) or why it failed,
/// or true once the item must be revoked (RotorFSVolumeRevoke) first.
///
/// # Safety
/// The executor lends the core, the item and the disjoint outputs.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumePrepare(
    core: *const Core,
    item: *mut c_void,
    write: bool,
    write_cache: bool,
    output: *mut *mut c_void,
    error: *mut NativeFailure,
) -> bool {
    // SAFETY: executor lends core/item and disjoint outputs. Own the file across
    // reader callbacks. No condition or core state borrow survives I/O.
    unsafe {
        *output = ptr::null_mut();
        *error = NativeFailure::NONE;
        let core = &*core;
        let held = core.lock();
        let file = core.file_for_item(item);
        if file.object.is_null() {
            drop(held);
            *error = Failure::new(libc::ESTALE).into();
            return false;
        }
        // The output's lease, which the caller adopts.
        native::retain(file.object);
        let record = core.record_locked(file.object);
        drop(held);
        *output = file.object;
        if record.revocation != crate::volume::RotorFSFileRevocationNone as u64 {
            if record.revocation == crate::volume::RotorFSFileRevocationComplete as u64 {
                *error = Failure::new(libc::ENOENT).into();
                return false;
            }
            return true;
        }
        if record.facts.kind as u64 != protocol::TLShareItemTypeFile as u64 {
            return false;
        }
        let failure = core.open_file(file.object, write).err();
        if failure.as_ref().is_some_and(|f| core.lost(file.object, f)) {
            return true;
        }
        if failure.is_none() && (write || (write_cache && !core.read_only)) {
            let held = core.lock();
            let key = core.file_reference(file.object).identifier;
            core.set_write_open(file.object, true);
            core.cancel_advice(Some(key));
            drop(held);
        }
        *error = native_failure(failure);
        false
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeCoherency(
    core: *const Core,
    file: *mut c_void,
    requested: u32,
) -> u32 {
    // SAFETY: caller lends live core and record; snapshot takes the condition.
    let (read_only, record) = unsafe {
        let core = &*core;
        (core.read_only, core.record(file))
    };
    if record.facts.kind as u64 != protocol::TLShareItemTypeFile as u64 {
        return crate::volume::RotorFSVolumeCacheNone as u32;
    }
    const READ: u64 = crate::volume::RotorFSVolumeCacheRead as u64;
    const WRITE: u64 = crate::volume::RotorFSVolumeCacheWrite as u64;
    match requested as u64 {
        READ => READ as u32,
        WRITE if read_only => READ as u32,
        WRITE => WRITE as u32,
        _ => crate::volume::RotorFSVolumeCacheNone as u32,
    }
}
