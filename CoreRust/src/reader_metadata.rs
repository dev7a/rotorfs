//! Metadata operations above the complete request transaction. Rust owns
//! validation, iteration and updates; native reads the results as plain
//! values: response records, names and text bytes.
use super::*;
use crate::protocol;
use std::ffi::CStr;
use std::sync::atomic::{AtomicU32, AtomicU64};
#[repr(C)]
#[derive(Default)]
pub struct State {
    pub(super) active: AtomicU64,
    pub(super) file_size: AtomicU64,
    pub(crate) case: AtomicU32,
    pub(crate) lanes: u32,
    pub(crate) lane: u32,
    pub(crate) slot: u32,
    pub(crate) depth: u32,
    pub(crate) retries: u32,
    pub(crate) writable: std::sync::atomic::AtomicBool,
    pub(crate) tcp: bool,
    pub(crate) session_id: [u8; protocol::TLShareSessionIDBytes as usize],
    pub(crate) session_secret: [u8; protocol::TLShareSessionSecretBytes as usize],
}
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Input {
    pub(crate) request: Request,
    pub(crate) path: Text,
    pub(crate) second: Text,
    pub(crate) previous: u64,
    pub(crate) valid: bool,
    pub(crate) nonempty: bool,
    pub(crate) truncate_handle: bool,
    pub(crate) directory_attributes: bool,
}
impl Input {
    // The caller must keep both byte slices live until execute returns.
    pub(crate) fn new(request: Request, path: &[u8], second: &[u8]) -> Self {
        Self {
            request,
            path: Text {
                bytes: path.as_ptr(),
                length: path.len(),
            },
            second: Text {
                bytes: second.as_ptr(),
                length: second.len(),
            },
            previous: 0,
            valid: true,
            nonempty: !path.is_empty(),
            truncate_handle: false,
            directory_attributes: false,
        }
    }
}
#[repr(C)]
pub struct ResultValue {
    success: bool,
    failure: NativeFailure,
    /// What the operation produced, +1, or null for nothing.
    value: *mut Projection,
    handle: u64,
    generation: u64,
    total: u64,
    free: u64,
    block: u64,
    counters: Counters,
}
pub(crate) struct Attributes {
    pub(crate) wire: Response,
    pub(crate) name: Option<Vec<u8>>,
}
impl Attributes {
    pub(crate) fn facts(&self) -> crate::namespace::Facts {
        facts(&self.wire)
    }
}
pub(crate) fn facts(wire: &Response) -> crate::namespace::Facts {
    crate::namespace::Facts {
        identity: wire.u64(64),
        parent_identity: wire.u64(72),
        size: wire.u64(48),
        allocated: wire.u64(56),
        kind: wire.u32(12),
        mode: wire.u32(80),
        uid: wire.u32(84),
        gid: wire.u32(88),
        links: wire.u32(92),
        modified_seconds: wire.u64(96) as i64,
        modified_nanoseconds: wire.u32(104) as i32,
    }
}
pub(crate) enum Value {
    Attributes(Attributes),
    Directory(Vec<Attributes>),
    Text(Vec<u8>),
    /// A Changes reply: the share's change journal, the cursor to send next,
    /// whether the journal reset, the directories (server inodes) where names
    /// appeared after the cursor, the names in directories at which a
    /// directory moved away, went away or was replaced
    /// (TLShareChangeSubtree), so that a name may have changed anywhere below
    /// what was there, and the names at which another item went away
    /// (TLShareChangeGone), each as (directory, name), an empty name where
    /// more went away than the server names.
    Changes {
        journal: u64,
        cursor: u64,
        reset: bool,
        directories: Vec<u64>,
        subtrees: Vec<(u64, String)>,
        gone: Vec<(u64, String)>,
    },
}
pub(crate) struct OperationResult<E = Failure> {
    pub(crate) success: bool,
    pub(crate) error: Option<E>,
    pub(crate) value: Option<Value>,
    pub(crate) attributes: Option<Attributes>,
    pub(crate) handle: u64,
    pub(crate) generation: u64,
    pub(crate) total: u64,
    pub(crate) free: u64,
    pub(crate) block: u64,
    pub(crate) counters: Counters,
}
impl OperationResult {
    /// The same result with its failure as `project` turns it.
    pub(crate) fn map_error<E>(self, project: impl FnOnce(Failure) -> E) -> OperationResult<E> {
        OperationResult {
            success: self.success,
            error: self.error.map(project),
            value: self.value,
            attributes: self.attributes,
            handle: self.handle,
            generation: self.generation,
            total: self.total,
            free: self.free,
            block: self.block,
            counters: self.counters,
        }
    }
}
/// The caller retains the reader and borrowed paths and holds its monitor.
/// Metadata and payloads remain Rust-owned. No mutable state borrow spans
/// cancellation.
pub(crate) unsafe fn execute(owner: *mut Reader, input: Input) -> OperationResult {
    // SAFETY: the caller's monitor is the whole-family operation barrier.
    unsafe { execute_inner(owner, input, false, false) }
}

/// Caller retains the primary and fences affected files. An attached sibling
/// owns its independent complete transaction; it never joins unrelated producers
/// or takes the data monitor. TCP and sibling-less direct callers retain the primary path.
pub(crate) unsafe fn execute_scoped(owner: *mut Reader, input: Input) -> OperationResult {
    // SAFETY: caller retains reader; independent metadata monitor pins its
    // binding without waiting for the primary data operation monitor.
    let reader = unsafe { &*owner };
    if reader.metadata_control.attached() {
        let (mut result, binding) = {
            let _guard = reader.metadata_control.monitor();
            let binding = reader.metadata_control.binding();
            // The sibling transaction owns its complete response and payload.
            reader.metadata_control.pending(true);
            // SAFETY: metadata monitor excludes cleanup/rebind; no primary lock.
            let result = unsafe { execute_inner(owner, input, true, true) };
            // The response and payload borrow has ended; failure is atomically
            // visible before readiness can observe unread bytes.
            reader.metadata_control.pending(reader.session().failed());
            (result, binding)
        };
        // Metadata operation ended before acquiring any primary lifecycle lock.
        if reader.session().failed() {
            result.success = false;
            if result.error.is_none() {
                result.error = Some(Failure::new(c"share session is not available", libc::EIO));
            }
            // SAFETY: reader retained; metadata transaction monitor has ended.
            unsafe { crate::metadata_control::finish_failure(reader, binding) };
        }
        return result;
    }
    let _primary = reader.session.monitor();
    struct Scope(*const crate::worker::Worker);
    impl Drop for Scope {
        fn drop(&mut self) {
            // SAFETY: metadata retains the reader/worker through this scope;
            // ending exclusivity never schedules new speculation.
            unsafe { crate::worker::exclusive_end(self.0) };
        }
    }
    // SAFETY: retained primary under its monitor, no condition held. Exclusive
    // ownership prevents worker completion from extending its stream chain.
    let worker = unsafe { (*owner).storage().worker };
    // SAFETY: retained worker; the matching scope balances this ownership.
    unsafe { crate::worker::exclusive_begin(worker) };
    let _scope = Scope(worker);
    // SAFETY: the primary monitor excludes foreground CQ/control users. Worker
    // completion never needs that monitor, so joining cannot invert its locks.
    unsafe { crate::worker::join(worker) };
    // SAFETY: complete transaction uses the same retained owner/borrowed paths.
    unsafe { execute_inner(owner, input, true, false) }
}

fn scoped_operation(request: &Request) -> bool {
    const LOOKUP: u64 = protocol::TLShareOperationLookup as u64;
    const STAT: u64 = protocol::TLShareOperationStat as u64;
    const LIST: u64 = protocol::TLShareOperationList as u64;
    const READ_SYMLINK: u64 = protocol::TLShareOperationReadSymlink as u64;
    const STAT_FS: u64 = protocol::TLShareOperationStatFS as u64;
    const CHANGES: u64 = protocol::TLShareOperationChanges as u64;
    const OPEN: u64 = protocol::TLShareOperationOpen as u64;
    const CLOSE: u64 = protocol::TLShareOperationClose as u64;
    const SYNCHRONIZE: u64 = protocol::TLShareOperationSynchronize as u64;
    match request.operation as u64 {
        LOOKUP | STAT | LIST | READ_SYMLINK | STAT_FS | CHANGES => true,
        OPEN => request.flags as u64 & protocol::TLShareRequestFlagOpenWrite as u64 == 0,
        CLOSE | SYNCHRONIZE => request.handle != 0,
        _ => false,
    }
}

unsafe fn execute_inner(
    owner: *mut Reader,
    mut input: Input,
    scoped: bool,
    metadata_channel: bool,
) -> OperationResult {
    // SAFETY: the caller retains the owner and holds its monitor, or for the
    // sibling its metadata monitor.
    let session = unsafe { (&*owner).session() };
    // SAFETY: stable record owned by this reader, mutated only under the monitor.
    let state = unsafe { (&*owner).metadata.get() };
    let mut error = None;
    let mut value = None;
    let mut attributes = None;
    let mut result = OperationResult {
        success: false,
        error: None,
        value: None,
        attributes: None,
        handle: 0,
        generation: 0,
        total: 0,
        free: 0,
        block: 0,
        counters: Counters {
            committed: 0,
            released: 0,
        },
    };
    let make_error = |message: &'static CStr, code: c_int| Some(Failure::new(message, code));
    let terminal = |message: &'static CStr, code: c_int| {
        // No ledger or state borrow spans cleanup.
        if metadata_channel {
            // The metadata monitor pins the binding: atomics only, no cleanup.
            session.defer_failure(true);
        } else {
            session.terminal_locked();
        }
        make_error(message, code)
    };
    let operation = input.request.operation as u64;

    let success = (|| {
        if scoped && !scoped_operation(&input.request) {
            error = make_error(
                c"metadata operation requires a global barrier",
                libc::EINVAL,
            );
            return false;
        }
        if operation == protocol::TLShareOperationStat as u64 {
            // SAFETY: copied ledger query under the operation monitor.
            let known = unsafe { reader_get_handle(owner, input.request.handle) };
            if input.request.handle == 0 || !known.has_size {
                error = make_error(c"unknown remote handle", libc::EBADF);
                return false;
            }
        }
        if operation == protocol::TLShareOperationList as u64 {
            // The monitor owns the verifier state.
            match session.wire_generation(input.request.generation) {
                Ok(generation) => input.request.generation = generation,
                Err(code) => {
                    error = make_error(c"directory verifier predates the resumed session", code);
                    return false;
                }
            }
        }
        // SAFETY: native owner/paths/table retained through full request; no
        // ledger or inline-state reference remains live through I/O callbacks.
        let reply = unsafe {
            super::request_scoped(
                &*owner,
                input.request,
                input.path,
                input.second,
                input.valid,
                scoped,
                metadata_channel,
            )
        };

        if operation == protocol::TLShareOperationClose as u64 {
            // SAFETY: monitor owns inline state; clear even if close was refused.
            unsafe {
                let _ = (*state).active.compare_exchange(
                    input.request.handle,
                    0,
                    Ordering::Relaxed,
                    Ordering::Relaxed,
                );
            }
        }
        let (response, payload) = match reply {
            Ok(reply) => reply,
            Err(failure) => {
                error = Some(failure);
                return false;
            }
        };
        let data = payload.as_slice();
        let attribute = |wire: &Response, name: Option<&[u8]>| Attributes {
            wire: Response(wire.0),
            name: name.map(<[u8]>::to_vec),
        };
        if operation == protocol::TLShareOperationLookup as u64 {
            // NSString UTF-8 decoding removes exactly one initial BOM. Validate
            // the same decoded name, but keep the original wire-byte size limit.
            let name = data.strip_prefix(&[0xef, 0xbb, 0xbf]).unwrap_or(data);
            if std::str::from_utf8(data).is_err()
                || (input.nonempty
                    && (name.is_empty()
                        || data.len() > protocol::NAME_MAX as usize
                        || name == b"."
                        || name == b".."
                        || name.contains(&b'/')
                        || data.contains(&0)))
                || (!input.nonempty && !name.is_empty())
            {
                error = terminal(c"invalid lookup spelling", libc::EPROTO);
                return false;
            }
            value = Some(Value::Attributes(attribute(&response, Some(data))));
        } else if operation == protocol::TLShareOperationList as u64 {
            if response.u32(12) as u64 != protocol::TLShareItemTypeDirectory as u64
                || response.u64(64) == 0
            {
                error = terminal(c"missing listing directory identity", libc::EPROTO);
                return false;
            }
            value = Some(Value::Directory(Vec::new()));
            let mut cursor = 0;
            while cursor < data.len() {
                let Some(length) = protocol::directory_entry(&data[cursor..]) else {
                    error = terminal(c"invalid directory entry", libc::EPROTO);
                    return false;
                };
                let wire = &data[cursor..cursor + length];
                let mut item = Response([0; size_of::<protocol::TLShareResponseWire>()]);
                for (from, to, count) in [
                    (4, 12, 4),
                    (8, 80, 4),
                    (16, 84, 12),
                    (32, 48, 32),
                    (64, 96, 12),
                ] {
                    item.0[to..to + count].copy_from_slice(&wire[from..from + count]);
                }
                let name = &wire[size_of::<protocol::TLShareDirectoryEntryWire>()..];
                // Validate the name Foundation will publish, not just wire UTF-8.
                let decoded = name.strip_prefix(&[0xef, 0xbb, 0xbf]).unwrap_or(name);
                if decoded.is_empty() || decoded == b"." || decoded == b".." {
                    error = terminal(c"unsafe directory name", libc::EPROTO);
                    return false;
                }
                if let Some(Value::Directory(entries)) = &mut value {
                    entries.push(attribute(&item, Some(name)));
                }
                cursor += length;
            }
            // The generation includes the current verifier epoch.
            result.generation = session.generation();
            if input.directory_attributes {
                attributes = Some(attribute(&response, None));
            }
        } else if operation == protocol::TLShareOperationReadSymlink as u64 {
            if data.is_empty()
                || data.len() > protocol::TLShareMaximumSymlinkBytes as usize
                || data.contains(&0)
            {
                error = terminal(c"invalid symbolic-link payload", libc::EPROTO);
                return false;
            }
            if std::str::from_utf8(data).is_err() {
                error = terminal(c"symbolic-link contents are not UTF-8", libc::EILSEQ);
                return false;
            }
            value = Some(Value::Text(data.to_vec()));
            attributes = Some(attribute(&response, None));
        } else if operation == protocol::TLShareOperationStatFS as u64 {
            let format = response.u32(80);
            // SAFETY: monitor serializes mounted case contract and updates.
            let previous = unsafe { (*state).case.load(Ordering::Relaxed) };
            if (format as u64 != protocol::TLShareCaseSensitive as u64
                && format as u64 != protocol::TLShareCaseInsensitivePreserving as u64)
                || (previous != 0 && previous != format)
            {
                error = terminal(c"unsupported or changed volume case behavior", libc::EPROTO);
                return false;
            }
            // SAFETY: sole mutation under operation monitor.
            unsafe { (*state).case.store(format, Ordering::Relaxed) };
            result.total = response.u64(112);
            result.free = response.u64(120);
            result.block = response.u64(56);
            // SAFETY: the monitor spans the server's sample and this
            // snapshot. A write on the write lanes accounts beside it, so
            // the volume samples only while none of its batches travels
            // (`Core::sample_space`).
            result.counters = unsafe { (*owner).accounting.sample() };
        } else if operation == protocol::TLShareOperationClose as u64 {
            // SAFETY: request succeeded and monitor owns ledger.
            unsafe { reader_forget(owner, input.request.handle) };
        } else if operation == protocol::TLShareOperationChanges as u64 {
            let Some(changes) = changes(&response, data) else {
                error = terminal(c"invalid folder change reply", libc::EPROTO);
                return false;
            };
            value = Some(changes);
        } else if operation != protocol::TLShareOperationRemove as u64
            && operation != protocol::TLShareOperationSynchronize as u64
        {
            value = Some(Value::Attributes(attribute(&response, None)));
            // A file's creation opens the new file, as Open does, and
            // answers its handle.
            let opens = operation == protocol::TLShareOperationOpen as u64
                || operation == protocol::TLShareOperationCreateFile as u64;
            let handle = if opens {
                response.handle()
            } else {
                input.request.handle
            };
            if opens && handle == 0 {
                error = terminal(c"server returned an invalid handle", libc::EPROTO);
                return false;
            }
            if operation == protocol::TLShareOperationStat as u64
                || opens
                || (operation == protocol::TLShareOperationTruncate as u64 && input.truncate_handle)
            {
                // SAFETY: no native attribute borrow survives callback; ledger is serialized.
                unsafe { reader_remember(owner, handle, response.u64(48), response.u64(56)) };
            }
            if operation == protocol::TLShareOperationTruncate as u64 {
                // SAFETY: retained owner and atomic lifetime counter.
                unsafe { reader_release_allocation(owner, input.previous, response.u64(56)) };
            }
            result.handle = handle;
        }
        true
    })();
    result.success = success;
    result.error = error;
    result.value = value;
    result.attributes = attributes;
    result
}
/// A Changes reply's value, or None for one no server sends: no journal, a
/// mode bit besides Reset, more entries than TLShareMaximumChanges, a Reset
/// with entries, entry flags other than Subtree or Gone alone, a plain entry
/// with a name, a Subtree entry, or a Gone entry with a name, whose name is
/// not one component (empty, longer than NAME_MAX, "." or "..", or holding
/// '/' or NUL), or entries that do not
/// exactly fill the payload. The volume holds only UTF-8 names, and the
/// invalid bytes of a name that is not UTF-8 become U+FFFD, so it matches
/// only a held name spelled with U+FFFD there, at the cost of one more
/// purge at most.
fn changes(response: &Response, payload: &[u8]) -> Option<Value> {
    use std::mem::offset_of;
    const ENTRY: usize = size_of::<protocol::TLShareChangeWire>();
    let journal = response.handle();
    let count = response.u64(48);
    let mode = response.u32(80);
    let reset = mode & protocol::TLShareChangesReset as u32 != 0;
    if journal == 0
        || mode & !(protocol::TLShareChangesReset as u32) != 0
        || count > protocol::TLShareMaximumChanges as u64
        || (reset && count != 0)
    {
        return None;
    }
    let (mut directories, mut subtrees, mut gone) = (Vec::new(), Vec::new(), Vec::new());
    let mut rest = payload;
    for _ in 0..count {
        let (entry, after) = rest.split_first_chunk::<ENTRY>()?;
        let word = |at: usize| u32::from_be_bytes(entry[at..][..4].try_into().unwrap());
        let inode = u64::from_be_bytes(
            entry[offset_of!(protocol::TLShareChangeWire, inode)..][..8]
                .try_into()
                .unwrap(),
        );
        let flags = word(offset_of!(protocol::TLShareChangeWire, flags));
        let length = word(offset_of!(protocol::TLShareChangeWire, nameLength));
        let (name, after) = after.split_at_checked(length as usize)?;
        rest = after;
        match flags {
            0 if name.is_empty() => directories.push(inode),
            // More items than the server names went away there.
            flags if flags == protocol::TLShareChangeGone as u32 && name.is_empty() => {
                gone.push((inode, String::new()));
            }
            flags
                if (flags == protocol::TLShareChangeSubtree as u32
                    || flags == protocol::TLShareChangeGone as u32)
                    && !name.contains(&b'/')
                    && protocol::relative_path(name, false) =>
            {
                let named = (inode, String::from_utf8_lossy(name).into_owned());
                if flags == protocol::TLShareChangeSubtree as u32 {
                    subtrees.push(named);
                } else {
                    gone.push(named);
                }
            }
            _ => return None,
        }
    }
    if !rest.is_empty() {
        return None;
    }
    Some(Value::Changes {
        journal,
        cursor: response.transferred(),
        reset,
        directories,
        subtrees,
        gone,
    })
}
/// What a metadata operation produced, which native reads through the
/// RotorFSMetadataProjection functions and then releases.
pub struct Projection {
    value: Option<Value>,
    attributes: Option<Attributes>,
}
/// One record of a projection: a complete response record, unaligned, and a
/// lookup's canonical spelling or a directory entry's name when named.
#[repr(C)]
pub struct Item {
    wire: *const u8,
    name: *const u8,
    name_length: usize,
    named: bool,
}

core_layout! {
    RotorFSMetadataState(State): size 96, align 8 {
        activeHandle = active: 0,
        fileSize = file_size: 8,
        caseFormat = case: 16,
        laneCount = lanes: 20,
        laneIndex = lane: 24,
        slotBytes = slot: 28,
        depth: 32,
        maximumRetries = retries: 36,
        writable: 40,
        tcp: 41,
        sessionID = session_id: 42,
        sessionSecret = session_secret: 58,
    }
    RotorFSMetadataInput(Input): size 112, align 8 {
        request: 0,
        path: 64,
        second: 80,
        previousAllocated = previous: 96,
        validPaths = valid: 104,
        pathNonempty = nonempty: 105,
        handleTruncate = truncate_handle: 106,
        directoryAttributes = directory_attributes: 107,
    }
    RotorFSMetadataItem(Item): size 32, align 8 {
        wire: 0,
        name: 8,
        nameLength = name_length: 16,
        named: 24,
    }
    RotorFSMetadataResult(ResultValue): size 88, align 8 {
        success: 0,
        failure: 8,
        value: 24,
        handle: 32,
        generation: 40,
        total: 48,
        free: 56,
        block: 64,
        counters: 72,
    }
}

impl Item {
    const NONE: Self = Self {
        wire: ptr::null(),
        name: ptr::null(),
        name_length: 0,
        named: false,
    };
    fn of(value: &Attributes) -> Self {
        let name = value.name.as_deref();
        Self {
            wire: value.wire.0.as_ptr(),
            name: name.map_or(ptr::null(), <[u8]>::as_ptr),
            name_length: name.map_or(0, <[u8]>::len),
            named: name.is_some(),
        }
    }
}
/// Runs one metadata operation under the reader's monitor.
///
/// # Safety
/// `owner` is live and its native owner retained through the call; `input`
/// and the paths it names are readable for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSReaderMetadata(
    owner: *mut Reader,
    input: *const Input,
) -> ResultValue {
    // SAFETY: the caller's contract.
    let _held = unsafe { &*owner }.session().monitor();
    // SAFETY: the monitor is held; the caller retains owner and paths.
    let raw = unsafe { execute(owner, *input) };
    let produced = raw.value.is_some() || raw.attributes.is_some();
    ResultValue {
        success: raw.success,
        failure: raw.error.map_or(NativeFailure::NONE, NativeFailure::from),
        value: if produced {
            Box::into_raw(Box::new(Projection {
                value: raw.value,
                attributes: raw.attributes,
            }))
        } else {
            ptr::null_mut()
        },
        handle: raw.handle,
        generation: raw.generation,
        total: raw.total,
        free: raw.free,
        block: raw.block,
        counters: raw.counters,
    }
}
/// 0 for no value, 1 attributes, 2 a directory listing, 3 text, 4 folder
/// changes, which have no records.
///
/// # Safety
/// `projection` is null or live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSMetadataProjectionKind(projection: *const Projection) -> u32 {
    // SAFETY: the caller's contract.
    match unsafe { projection.as_ref() }.and_then(|p| p.value.as_ref()) {
        None => 0,
        Some(Value::Attributes(_)) => 1,
        Some(Value::Directory(_)) => 2,
        Some(Value::Text(_)) => 3,
        Some(Value::Changes { .. }) => 4,
    }
}
/// The number of records: one for attributes, a listing's entries. Only the
/// reader session tests call it, through their own declaration; the mount
/// reads the root's one item.
///
/// # Safety
/// As for RotorFSMetadataProjectionKind.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSMetadataProjectionCount(projection: *const Projection) -> usize {
    // SAFETY: the caller's contract.
    match unsafe { projection.as_ref() }.and_then(|p| p.value.as_ref()) {
        Some(Value::Attributes(_)) => 1,
        Some(Value::Directory(entries)) => entries.len(),
        _ => 0,
    }
}
/// Record `index`, borrowed until the projection's release; none past the end.
///
/// # Safety
/// As for RotorFSMetadataProjectionKind.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSMetadataProjectionItem(
    projection: *const Projection,
    index: usize,
) -> Item {
    // SAFETY: the caller's contract.
    match unsafe { projection.as_ref() }.and_then(|p| p.value.as_ref()) {
        Some(Value::Attributes(value)) if index == 0 => Item::of(value),
        Some(Value::Directory(entries)) => entries.get(index).map_or(Item::NONE, Item::of),
        _ => Item::NONE,
    }
}
/// The extra attributes a listing's directory or a link carries, none when
/// absent. Only the reader session tests call it, through their own
/// declaration.
///
/// # Safety
/// As for RotorFSMetadataProjectionKind.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSMetadataProjectionAttributes(
    projection: *const Projection,
) -> Item {
    // SAFETY: the caller's contract.
    unsafe { projection.as_ref() }
        .and_then(|p| p.attributes.as_ref())
        .map_or(Item::NONE, Item::of)
}
/// # Safety
/// `projection` is null or a +1 projection, released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSMetadataProjectionRelease(projection: *mut Projection) {
    if !projection.is_null() {
        // SAFETY: the caller's contract.
        drop(unsafe { Box::from_raw(projection) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    use std::mem::offset_of;
    /// A Changes reply of `journal` at `cursor` with `mode`, naming `count`
    /// directories, at the header's offsets.
    fn reply(journal: u64, cursor: u64, mode: u32, count: u64) -> Response {
        let mut wire = Response([0; size_of::<protocol::TLShareResponseWire>()]);
        for (at, value) in [
            (offset_of!(protocol::TLShareResponseWire, handle), journal),
            (
                offset_of!(protocol::TLShareResponseWire, bytesTransferred),
                cursor,
            ),
            (offset_of!(protocol::TLShareResponseWire, size), count),
        ] {
            wire.0[at..][..8].copy_from_slice(&value.to_be_bytes());
        }
        wire.0[offset_of!(protocol::TLShareResponseWire, mode)..][..4]
            .copy_from_slice(&mode.to_be_bytes());
        wire
    }
    /// One Changes entry: a TLShareChangeWire of `inode`, `flags` and
    /// `length` at the record's offsets, and then `name`.
    fn entry(inode: u64, flags: u32, length: u32, name: &[u8]) -> Vec<u8> {
        let mut wire = [0; size_of::<protocol::TLShareChangeWire>()];
        wire[offset_of!(protocol::TLShareChangeWire, inode)..][..8]
            .copy_from_slice(&inode.to_be_bytes());
        wire[offset_of!(protocol::TLShareChangeWire, flags)..][..4]
            .copy_from_slice(&flags.to_be_bytes());
        wire[offset_of!(protocol::TLShareChangeWire, nameLength)..][..4]
            .copy_from_slice(&length.to_be_bytes());
        [&wire[..], name].concat()
    }
    /// Changes entries of (inode, flags, name), each name's length its own.
    fn entries(values: &[(u64, u32, &[u8])]) -> Vec<u8> {
        values
            .iter()
            .flat_map(|&(inode, flags, name)| entry(inode, flags, name.len() as u32, name))
            .collect()
    }
    /// Plain entries name directories where names appeared, SUBTREE ones the
    /// (directory, name) subtrees and GONE ones the (directory, name) of the
    /// other items that went away, each list in the reply's order; a name of
    /// any length up to NAME_MAX, of any UTF-8, and one that is not UTF-8,
    /// whose invalid bytes become U+FFFD.
    #[test]
    fn changes_reply_carries_journal_cursor_and_directories() {
        let reset = protocol::TLShareChangesReset as u32;
        let subtree = protocol::TLShareChangeSubtree as u32;
        let gone = protocol::TLShareChangeGone as u32;
        let most = protocol::TLShareMaximumChanges as u64;
        let longest = "n".repeat(protocol::NAME_MAX as usize);
        let all: Vec<u64> = (1..=most).collect();
        // The most entries, every other one a subtree with the longest name.
        let every: Vec<(u64, u32, &[u8])> = all
            .iter()
            .map(|&inode| match inode % 2 {
                1 => (inode, subtree, longest.as_bytes()),
                _ => (inode, 0, &b""[..]),
            })
            .collect();
        let (odd, even): (Vec<u64>, Vec<u64>) = all.iter().partition(|&&inode| inode % 2 == 1);
        let named = |inodes: &[u64], name: &str| -> Vec<(u64, String)> {
            inodes
                .iter()
                .map(|&inode| (inode, name.to_owned()))
                .collect()
        };
        for (wire, payload, expected) in [
            (
                reply(7, 9, 0, 3),
                entries(&[(5, 0, b""), (1 << 40, subtree, b"gone"), (6, 0, b"")]),
                (
                    7,
                    9,
                    false,
                    vec![5, 6],
                    named(&[1 << 40], "gone"),
                    Vec::new(),
                ),
            ),
            (
                reply(7, 9, 0, 5),
                entries(&[
                    (5, gone, b"file"),
                    (5, 0, b""),
                    (6, subtree, b"file"),
                    (1 << 40, gone, b"a\xffb"),
                    (7, gone, b""),
                ]),
                (
                    7,
                    9,
                    false,
                    vec![5],
                    named(&[6], "file"),
                    vec![
                        (5, "file".to_owned()),
                        (1 << 40, "a\u{fffd}b".to_owned()),
                        (7, String::new()),
                    ],
                ),
            ),
            (
                reply(7, 9, 0, 4),
                entries(&[
                    (5, subtree, b"x"),
                    (6, subtree, "caf\u{e9}".as_bytes()),
                    (7, subtree, b"..."),
                    (8, subtree, b"a\xffb"),
                ]),
                (
                    7,
                    9,
                    false,
                    Vec::new(),
                    vec![
                        (5, "x".to_owned()),
                        (6, "caf\u{e9}".to_owned()),
                        (7, "...".to_owned()),
                        (8, "a\u{fffd}b".to_owned()),
                    ],
                    Vec::new(),
                ),
            ),
            (
                reply(7, 9, 0, 0),
                Vec::new(),
                (7, 9, false, Vec::new(), Vec::new(), Vec::new()),
            ),
            (
                reply(u64::MAX, 0, reset, 0),
                Vec::new(),
                (u64::MAX, 0, true, Vec::new(), Vec::new(), Vec::new()),
            ),
            (
                reply(7, 9, 0, most),
                entries(&every),
                (7, 9, false, even, named(&odd, &longest), Vec::new()),
            ),
        ] {
            let Some(Value::Changes {
                journal,
                cursor,
                reset,
                directories,
                subtrees,
                gone,
            }) = changes(&wire, &payload)
            else {
                panic!("a well-formed Changes reply parses");
            };
            assert_eq!(
                (journal, cursor, reset, directories, subtrees, gone),
                expected
            );
        }
    }
    #[test]
    fn malformed_changes_replies_are_refused() {
        let reset = protocol::TLShareChangesReset as u32;
        let subtree = protocol::TLShareChangeSubtree as u32;
        let gone = protocol::TLShareChangeGone as u32;
        let most = protocol::TLShareMaximumChanges as u64;
        let plain = |count: u64| {
            (0..count)
                .flat_map(|inode| entry(inode, 0, 0, b""))
                .collect::<Vec<_>>()
        };
        let long = "n".repeat(protocol::NAME_MAX as usize + 1);
        for (case, wire, payload) in [
            ("no journal", reply(0, 9, 0, 1), plain(1)),
            ("an unknown mode bit", reply(7, 9, 2, 0), Vec::new()),
            (
                "Reset and an unknown bit",
                reply(7, 9, reset | 4, 0),
                Vec::new(),
            ),
            (
                "an unknown entry flag",
                reply(7, 9, 0, 1),
                entries(&[(5, 4, b"")]),
            ),
            (
                "Subtree and Gone",
                reply(7, 9, 0, 1),
                entries(&[(5, subtree | gone, b"x")]),
            ),
            (
                "Gone and an unknown entry flag",
                reply(7, 9, 0, 1),
                entries(&[(5, gone | 1 << 31, b"x")]),
            ),
            (
                "a Gone name with a '/'",
                reply(7, 9, 0, 1),
                entries(&[(5, gone, b"a/b")]),
            ),
            (
                "the Gone name \"..\"",
                reply(7, 9, 0, 1),
                entries(&[(5, gone, b"..")]),
            ),
            (
                "Subtree and an unknown entry flag",
                reply(7, 9, 0, 2),
                entries(&[(5, 0, b""), (6, subtree | 1 << 31, b"x")]),
            ),
            (
                "a plain entry with a name",
                reply(7, 9, 0, 1),
                entries(&[(5, 0, b"x")]),
            ),
            (
                "a Subtree entry with no name",
                reply(7, 9, 0, 1),
                entries(&[(5, subtree, b"")]),
            ),
            (
                "a name longer than NAME_MAX",
                reply(7, 9, 0, 1),
                entries(&[(5, subtree, long.as_bytes())]),
            ),
            (
                "a name with a '/'",
                reply(7, 9, 0, 1),
                entries(&[(5, subtree, b"a/b")]),
            ),
            (
                "a name with a NUL",
                reply(7, 9, 0, 1),
                entries(&[(5, subtree, b"a\0b")]),
            ),
            (
                "the name \".\"",
                reply(7, 9, 0, 1),
                entries(&[(5, subtree, b".")]),
            ),
            (
                "the name \"..\"",
                reply(7, 9, 0, 1),
                entries(&[(5, subtree, b"..")]),
            ),
            ("a short payload", reply(7, 9, 0, 2), plain(1)),
            (
                "a name cut short",
                reply(7, 9, 0, 1),
                entry(5, subtree, 4, b"ab"),
            ),
            (
                "a name past the payload",
                reply(7, 9, 0, 1),
                entry(5, subtree, u32::MAX, b"gone"),
            ),
            (
                "an entry with 64-bit flags",
                reply(7, 9, 0, 2),
                [5u64, subtree as u64, 6, 0]
                    .iter()
                    .flat_map(|word| word.to_be_bytes())
                    .collect(),
            ),
            (
                "a long payload",
                reply(7, 9, 0, 1),
                [plain(1), vec![0]].concat(),
            ),
            (
                "a payload past the last name",
                reply(7, 9, 0, 1),
                [entries(&[(5, subtree, b"gone")]), vec![0]].concat(),
            ),
            ("a payload without a count", reply(7, 9, 0, 0), plain(1)),
            (
                "too many entries",
                reply(7, 9, 0, most + 1),
                plain(most + 1),
            ),
            (
                "a count that overflows",
                reply(7, 9, 0, u64::MAX),
                Vec::new(),
            ),
            ("Reset with entries", reply(7, 9, reset, 1), plain(1)),
        ] {
            assert!(changes(&wire, &payload).is_none(), "{case}");
        }
    }
    /// A decoded Changes reply: its journal, cursor, Reset, directories,
    /// subtrees and gone names.
    type Decoded = (
        u64,
        u64,
        bool,
        Vec<u64>,
        Vec<(u64, String)>,
        Vec<(u64, String)>,
    );
    fn decoded(value: Option<Value>) -> Option<Decoded> {
        let Value::Changes {
            journal,
            cursor,
            reset,
            directories,
            subtrees,
            gone,
        } = value?
        else {
            panic!("a Changes reply decodes to Changes");
        };
        Some((journal, cursor, reset, directories, subtrees, gone))
    }
    /// Whether the client takes `name` for a SUBTREE or GONE entry's: one component
    /// of 1 to NAME_MAX bytes, neither "." nor "..", with no '/' or NUL.
    fn component(name: &[u8]) -> bool {
        (1..=protocol::NAME_MAX as usize).contains(&name.len())
            && name != b"."
            && name != b".."
            && !name.iter().any(|&byte| byte == b'/' || byte == 0)
    }
    /// Mostly short names of bytes that spell UTF-8, bytes that do not, and
    /// dots, some around NAME_MAX, and some empty or holding a '/' or NUL.
    fn name() -> impl Strategy<Value = Vec<u8>> {
        prop_oneof![
            8 => prop::collection::vec(
                prop::sample::select(vec![b'a', b'.', b' ', 0xc3, 0xa9, 0xff]),
                1..6,
            ),
            1 => (250..=260_usize).prop_map(|length| vec![b'n'; length]),
            1 => prop::collection::vec(prop::sample::select(vec![b'a', b'/', 0]), 0..4),
        ]
    }
    /// Names that are always one component.
    fn component_name() -> impl Strategy<Value = Vec<u8>> {
        prop::collection::vec(prop::sample::select(vec![b'a', b'.', 0xc3, 0xa9]), 3..20)
    }
    /// Entry flags: plain, SUBTREE, GONE, and others.
    fn flags() -> impl Strategy<Value = u32> {
        let subtree = protocol::TLShareChangeSubtree as u32;
        let gone = protocol::TLShareChangeGone as u32;
        prop_oneof![
            4 => Just(0),
            4 => Just(subtree),
            4 => Just(gone),
            1 => Just(4),
            1 => Just(subtree | gone),
            1 => Just(subtree | 1 << 31),
            1 => any::<u32>(),
        ]
    }
    /// A server journal's entry: plain with no name, or SUBTREE or GONE with
    /// one of `name`.
    fn server_entry(
        name: impl Strategy<Value = Vec<u8>>,
    ) -> impl Strategy<Value = (u64, u32, Vec<u8>)> {
        let flags = [
            0,
            protocol::TLShareChangeSubtree as u32,
            protocol::TLShareChangeGone as u32,
        ];
        (any::<u64>(), prop::sample::select(flags.to_vec()), name).prop_map(
            |(inode, flags, name)| (inode, flags, if flags == 0 { Vec::new() } else { name }),
        )
    }
    /// A server journal's entries as the client sees them in a reply of
    /// `journal` at `cursor`: the directories, the subtrees and the gone
    /// names, each in the reply's order, with U+FFFD for the invalid bytes of
    /// a name that is not UTF-8, or nothing when a name is not one component.
    fn seen(journal: u64, cursor: u64, entries: &[(u64, u32, Vec<u8>)]) -> Option<Decoded> {
        let (mut directories, mut subtrees, mut gone) = (Vec::new(), Vec::new(), Vec::new());
        for (inode, flags, name) in entries {
            match *flags {
                0 => directories.push(*inode),
                flags if flags == protocol::TLShareChangeGone as u32 && name.is_empty() => {
                    gone.push((*inode, String::new()));
                }
                _ if component(name) => {
                    let named = (*inode, String::from_utf8_lossy(name).into_owned());
                    if *flags == protocol::TLShareChangeSubtree as u32 {
                        subtrees.push(named);
                    } else {
                        gone.push(named);
                    }
                }
                _ => return None,
            }
        }
        Some((journal, cursor, false, directories, subtrees, gone))
    }
    crate::property::properties! {
        cases = 256;

        /// What the server writes for a poll's entries the client reads back:
        /// the journal, the cursor, and each entry in order, or nothing when
        /// a name is not one component.
        #[test]
        fn server_changes_payloads_decode_to_their_entries(
            journal in 1..=u64::MAX,
            cursor in any::<u64>(),
            entries in prop::collection::vec(server_entry(name()), 0..24),
        ) {
            let payload = crate::server::changes_payload(&entries);
            prop_assert_eq!(
                payload.len(),
                entries
                    .iter()
                    .map(|(_, _, name)| size_of::<protocol::TLShareChangeWire>() + name.len())
                    .sum::<usize>()
            );
            prop_assert_eq!(
                decoded(changes(&reply(journal, cursor, 0, entries.len() as u64), &payload)),
                seen(journal, cursor, &entries)
            );
        }

        /// A reply parses exactly when every entry is plain, with flags 0
        /// and no name, SUBTREE alone with a name of one component, or GONE
        /// alone with one or none; any other flags, a plain entry with a
        /// name, or a SUBTREE entry without one refuses the whole reply.
        #[test]
        fn each_entry_is_plain_or_named(
            journal in 1..=u64::MAX,
            cursor in any::<u64>(),
            records in prop::collection::vec(
                (any::<u64>(), flags(), prop_oneof![1 => Just(Vec::new()), 4 => name()]),
                0..16,
            ),
        ) {
            let subtree = protocol::TLShareChangeSubtree as u32;
            let gone = protocol::TLShareChangeGone as u32;
            let values: Vec<(u64, u32, &[u8])> = records
                .iter()
                .map(|(inode, flags, name)| (*inode, *flags, name.as_slice()))
                .collect();
            let expected = records.iter().try_fold(
                (journal, cursor, false, Vec::new(), Vec::new(), Vec::new()),
                |(journal, cursor, reset, mut directories, mut subtrees, mut gones),
                 (inode, flags, name)| {
                    match *flags {
                        0 if name.is_empty() => directories.push(*inode),
                        flags if flags == gone && name.is_empty() => {
                            gones.push((*inode, String::new()));
                        }
                        flags if (flags == subtree || flags == gone) && component(name) => {
                            let named = (*inode, String::from_utf8_lossy(name).into_owned());
                            if flags == subtree {
                                subtrees.push(named);
                            } else {
                                gones.push(named);
                            }
                        }
                        _ => return None,
                    }
                    Some((journal, cursor, reset, directories, subtrees, gones))
                },
            );
            prop_assert_eq!(
                decoded(changes(
                    &reply(journal, cursor, 0, records.len() as u64),
                    &entries(&values)
                )),
                expected
            );
        }

        /// The entries fill the payload exactly: every shorter payload, one
        /// more byte, a count one more or one less, and a name length that
        /// runs past the payload's end each refuse a reply that parses.
        #[test]
        fn a_payload_holds_exactly_its_counted_entries(
            entries in prop::collection::vec(server_entry(component_name()), 1..8),
            extra in any::<u8>(),
            at in any::<prop::sample::Index>(),
            excess in 1..=u32::MAX,
        ) {
            let count = entries.len() as u64;
            let payload = crate::server::changes_payload(&entries);
            let wire = reply(7, 9, 0, count);
            prop_assert!(changes(&wire, &payload).is_some());
            for length in 0..payload.len() {
                prop_assert!(changes(&wire, &payload[..length]).is_none(), "{} bytes", length);
            }
            prop_assert!(changes(&wire, &[&payload[..], &[extra]].concat()).is_none());
            prop_assert!(changes(&reply(7, 9, 0, count + 1), &payload).is_none());
            prop_assert!(changes(&reply(7, 9, 0, count - 1), &payload).is_none());
            let index = at.index(entries.len());
            let start: usize = crate::server::changes_payload(&entries[..index]).len();
            let fixed = size_of::<protocol::TLShareChangeWire>();
            let after = payload.len() - start - fixed;
            let mut long = payload.clone();
            let field = start + offset_of!(protocol::TLShareChangeWire, nameLength);
            long[field..][..4]
                .copy_from_slice(&(after as u32).saturating_add(excess).to_be_bytes());
            prop_assert!(changes(&wire, &long).is_none());
        }

        /// The reply's own fields bound its entries: no journal, a mode bit
        /// besides Reset, more entries than TLShareMaximumChanges, or Reset
        /// with entries refuse it, and a Reset reply carries no entries.
        #[test]
        fn reply_fields_bound_its_entries(
            journal in prop_oneof![1 => Just(0), 4 => any::<u64>()],
            cursor in any::<u64>(),
            mode in prop_oneof![
                2 => Just(0),
                2 => Just(protocol::TLShareChangesReset as u32),
                1 => any::<u32>(),
            ],
            count in prop_oneof![
                1 => Just(0),
                3 => 1..=protocol::TLShareMaximumChanges as u64,
                1 => Just(protocol::TLShareMaximumChanges as u64),
                1 => Just(protocol::TLShareMaximumChanges as u64 + 1),
                1 => protocol::TLShareMaximumChanges as u64 + 2..=u64::MAX,
            ],
        ) {
            let most = protocol::TLShareMaximumChanges as u64;
            let reset = protocol::TLShareChangesReset as u32;
            let payload: Vec<u8> = (0..count.min(most + 1))
                .flat_map(|inode| entry(inode, 0, 0, b""))
                .collect();
            let expected = (journal != 0
                && mode & !reset == 0
                && count <= most
                && (mode == 0 || count == 0))
                .then(|| {
                    (
                        journal,
                        cursor,
                        mode == reset,
                        (0..count).collect(),
                        Vec::new(),
                        Vec::new(),
                    )
                });
            prop_assert_eq!(
                decoded(changes(&reply(journal, cursor, mode, count), &payload)),
                expected
            );
        }

        /// No reply makes the decoder panic: any fields with any payload
        /// bytes, or with entries whose name lengths say anything.
        #[test]
        fn no_changes_reply_panics(
            journal in any::<u64>(),
            cursor in any::<u64>(),
            mode in prop_oneof![Just(0), Just(protocol::TLShareChangesReset as u32), any::<u32>()],
            count in prop_oneof![4 => 0..=16_u64, 1 => any::<u64>()],
            payload in prop_oneof![
                prop::collection::vec(any::<u8>(), 0..512),
                prop::collection::vec(
                    (
                        any::<u64>(),
                        flags(),
                        prop_oneof![3 => 0..64_u32, 1 => any::<u32>()],
                        prop::collection::vec(any::<u8>(), 0..64),
                    ),
                    0..16,
                )
                .prop_map(|records| {
                    records
                        .iter()
                        .flat_map(|(inode, flags, length, name)| {
                            entry(*inode, *flags, *length, name)
                        })
                        .collect()
                }),
            ],
        ) {
            let _ = changes(&reply(journal, cursor, mode, count), &payload);
        }
    }
    #[test]
    fn changes_ride_the_scoped_metadata_path() {
        assert!(scoped_operation(&Request {
            operation: protocol::TLShareOperationChanges,
            handle: 7,
            generation: 9,
            ..Request::default()
        }));
    }
}
