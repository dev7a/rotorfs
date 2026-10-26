//! Read-only generated volume, a no-network test volume for FSKit's own read
//! path: one pattern file whose reads fill synchronously in the FSKit read
//! callback, with no lanes or executor in between. FSKit supplies object
//! identity and buffer facts; Rust owns namespace, metadata, cookies, read
//! bounds and cache policy.
use crate::{native, pattern, protocol};
use std::ffi::{c_char, c_int, c_void};
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Core {
    file_size: u64,
    root_id: u64,
    file_id: u64,
    verifier: u64,
    block_size: u32,
    io_size: u32,
    maximum_links: u32,
    maximum_name: u32,
    mutation_error: c_int,
    readlink_error: c_int,
    restrict_ownership: bool,
    truncate_names: bool,
    read_only: bool,
    inhibit_data_cache: bool,
    persistent_ids: bool,
    symbolic_links: bool,
    hard_links: bool,
    sparse_files: bool,
    fast_stat_fs: bool,
    large_files: bool,
    wide_ids: bool,
    immutable_unsupported: bool,
    permissions_unsupported: bool,
    case_sensitive: bool,
}
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Item {
    item_id: u64,
    parent_id: u64,
    size: u64,
    epoch: i64,
    mode: u32,
    links: u32,
    kind: u32,
    inhibit_offloaded_io: bool,
}
#[repr(C)]
#[derive(Default)]
pub struct Read {
    item: Item,
    length: usize,
    error: c_int,
}

core_layout! {
    RotorFSSyntheticCore(Core): size 72, align 8 {
        fileSize = file_size: 0,
        rootID = root_id: 8,
        fileID = file_id: 16,
        verifier: 24,
        blockSize = block_size: 32,
        ioSize = io_size: 36,
        maximumLinks = maximum_links: 40,
        maximumName = maximum_name: 44,
        mutationError = mutation_error: 48,
        readlinkError = readlink_error: 52,
        restrictOwnership = restrict_ownership: 56,
        truncateNames = truncate_names: 57,
        readOnly = read_only: 58,
        inhibitDataCache = inhibit_data_cache: 59,
        persistentIDs = persistent_ids: 60,
        symbolicLinks = symbolic_links: 61,
        hardLinks = hard_links: 62,
        sparseFiles = sparse_files: 63,
        fastStatFS = fast_stat_fs: 64,
        largeFiles = large_files: 65,
        wideIDs = wide_ids: 66,
        immutableUnsupported = immutable_unsupported: 67,
        permissionsUnsupported = permissions_unsupported: 68,
        caseSensitive = case_sensitive: 69,
    }
    RotorFSSyntheticItem(Item): size 48, align 8 {
        itemID = item_id: 0,
        parentID = parent_id: 8,
        size: 16,
        epoch: 24,
        mode: 32,
        links: 36,
        kind: 40,
        inhibitOffloadedIO = inhibit_offloaded_io: 44,
    }
    RotorFSSyntheticRead(Read): size 64, align 8 {
        item: 0,
        length: 48,
        error: 56,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn RotorFSSyntheticCreate(file_size: u64, root_id: u64) -> Core {
    Core {
        file_size,
        root_id,
        file_id: 3,
        verifier: 1,
        block_size: 4096,
        io_size: pattern::CHUNK_BYTES as u32,
        maximum_links: 1,
        maximum_name: protocol::NAME_MAX as u32,
        mutation_error: libc::EROFS,
        readlink_error: libc::EINVAL,
        restrict_ownership: true,
        truncate_names: false,
        read_only: true,
        inhibit_data_cache: false,
        persistent_ids: false,
        symbolic_links: false,
        hard_links: false,
        sparse_files: false,
        fast_stat_fs: true,
        large_files: true,
        wide_ids: true,
        immutable_unsupported: true,
        permissions_unsupported: true,
        case_sensitive: true,
    }
}
impl Core {
    fn item(&self, item_id: u64, kind: u32) -> Item {
        Item {
            item_id,
            parent_id: self.root_id,
            size: if kind == 2 { self.file_size } else { 0 },
            epoch: 1_700_000_000,
            mode: if kind == 1 { 0o555 } else { 0o444 },
            links: if kind == 1 { 2 } else { 1 },
            kind,
            inhibit_offloaded_io: true,
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSSyntheticAttributes(
    core: *const Core,
    valid: bool,
    id: u64,
    kind: u32,
    output: *mut Item,
) -> c_int {
    if !valid {
        return libc::ENOENT;
    }
    // SAFETY: caller supplies immutable core and distinct writable output.
    unsafe {
        *output = (*core).item(id, kind);
    }
    0
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSSyntheticLookup(
    core: *const Core,
    root: bool,
    name: *const u8,
    length: usize,
    output: *mut Item,
) -> c_int {
    if !root {
        return libc::ENOTDIR;
    }
    if length == 0 || length > isize::MAX as usize || name.is_null() {
        return libc::ENOENT;
    }
    // SAFETY: name covers length readable bytes; core is immutable through call.
    let (name, core) = unsafe { (std::slice::from_raw_parts(name, length), &*core) };
    let item = match name {
        b"." | b".." => core.item(core.root_id, 1),
        b"pattern-32g.bin" => core.item(core.file_id, 2),
        _ => return libc::ENOENT,
    };
    // SAFETY: output is writable and distinct from borrowed inputs.
    unsafe {
        *output = item;
    }
    0
}
type Pack = unsafe extern "C" fn(*mut c_void, *const c_char, *const Item, u64, bool) -> bool;
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSSyntheticEnumerate(
    core: *const Core,
    root: bool,
    initial: bool,
    cookie: u64,
    attributes: bool,
    context: *mut c_void,
    pack: Pack,
) -> c_int {
    if !root {
        return libc::ENOTDIR;
    }
    let cursor = if initial { 0 } else { cookie };
    let prefix = if attributes { 0 } else { 2 };
    if cursor > prefix + 1 {
        return libc::ESTALE;
    }
    // SAFETY: immutable core remains live, including during synchronous callbacks.
    let core = unsafe { &*core };
    for index in cursor..prefix + 1 {
        let (name, item) = if index < prefix {
            (
                if index == 0 { c"." } else { c".." },
                core.item(core.root_id, 1),
            )
        } else {
            (c"pattern-32g.bin", core.item(core.file_id, 2))
        };
        // SAFETY: callback/context remain live and do not unwind. Stack metadata
        // is borrowed only until return; names have static lifetime.
        if !unsafe { pack(context, name.as_ptr(), &item, index + 1, attributes) } {
            break;
        }
    }
    0
}
/// Fills `buffer`, an FSKit read buffer of `capacity` bytes, with the pattern
/// file's bytes at `offset`, up to `length` of them and the file's end. Its
/// bytes are read with -[FSMutableFileDataBuffer mutableBytes] only for a
/// positive read, so a null buffer is accepted for an empty one.
///
/// # Safety
/// `core` is live; a nonnull `buffer` is a live FSMutableFileDataBuffer whose
/// bytes cover `capacity`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSSyntheticReadFile(
    core: *const Core,
    file: bool,
    offset: i64,
    length: usize,
    buffer: *mut c_void,
    capacity: usize,
) -> Read {
    if !file || offset < 0 {
        return Read {
            error: libc::EINVAL,
            ..Read::default()
        };
    }
    // SAFETY: core remains immutable and live through this call.
    let core = unsafe { &*core };
    let length = length
        .min(capacity)
        .min(core.file_size.saturating_sub(offset as u64) as usize);
    if length > isize::MAX as usize || (length > 0 && buffer.is_null()) {
        return Read {
            error: libc::EINVAL,
            ..Read::default()
        };
    }
    if length > 0 {
        // SAFETY: the caller's live buffer, whose bytes cover the bounded
        // extent; no reference aliases them.
        unsafe { pattern::fill(native::mutable_bytes(buffer).cast(), length, offset as u64) };
    }
    Read {
        item: core.item(core.file_id, 2),
        length,
        error: 0,
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSSyntheticOpen(
    core: *const Core,
    writing: bool,
    cache: bool,
    output: *mut bool,
) -> c_int {
    // SAFETY: caller supplies live core and distinct writable output.
    unsafe {
        if writing {
            return (*core).mutation_error;
        }
        *output = cache && !(*core).inhibit_data_cache;
    }
    0
}
