//! Volume namespace operations. Names cross as UTF-8 bytes and results as
//! projections; native code supplies FSKit's items and packer. Name authority
//! and publication decisions remain in Rust.
use super::*;
use crate::namespace::{self as ns, valid_component as valid_name};

/// The text of a name FSKit handed over as `bytes`: UTF-8 of at most
/// `limit` bytes.
fn limited_text(bytes: &[u8], limit: usize) -> Option<&str> {
    if bytes.len() > limit {
        return None;
    }
    std::str::from_utf8(bytes).ok()
}
/// The namespace key of a name the server spelled as `bytes`: one leading
/// byte-order mark dropped, as NSString drops exactly one, then UTF-8 that
/// names a single component. FSKit is handed the original bytes.
fn canonical_key(bytes: &[u8]) -> Option<&str> {
    let decoded = bytes.strip_prefix(&[0xef, 0xbb, 0xbf]).unwrap_or(bytes);
    std::str::from_utf8(decoded).ok().filter(|s| valid_name(s))
}
/// The share path of `name` in the directory at `parent`, the root's being
/// empty: refused when the protocol cannot carry it.
fn child_of(mut parent: String, name: &str) -> Result<String, c_int> {
    if !parent.is_empty() {
        parent.push('/');
    }
    parent.push_str(name);
    if parent.len() > protocol::TLShareMaximumPathBytes as usize {
        return Err(libc::ENAMETOOLONG);
    }
    Ok(parent)
}
/// Whether a symbolic link can hold `target`: some text, and no NUL.
fn valid_target(target: &str) -> bool {
    !target.is_empty() && !target.as_bytes().contains(&0)
}
/// The item kinds a volume creates: files, directories and symbolic links.
fn creatable(kind: u32) -> bool {
    const FILE: u64 = protocol::TLShareItemTypeFile as u64;
    const DIRECTORY: u64 = protocol::TLShareItemTypeDirectory as u64;
    const SYMLINK: u64 = protocol::TLShareItemTypeSymlink as u64;
    matches!(kind as u64, FILE | DIRECTORY | SYMLINK)
}
/// The mode an item of `kind` is created with when the caller names none.
fn default_mode(kind: u32) -> u32 {
    if kind as u64 == protocol::TLShareItemTypeDirectory as u64 {
        0o755
    } else {
        0o644
    }
}
/// The link count an item of `kind` keeps once one of its names is removed:
/// none for a directory, one fewer for anything else.
fn unlinked(kind: u32, links: u32) -> u32 {
    if kind as u64 == protocol::TLShareItemTypeDirectory as u64 {
        0
    } else {
        links.saturating_sub(1)
    }
}
/// The entries of a listing of `entries` names a packing from `cookie`
/// under `verifier` spans, as its prefix of "." and ".." (present unless
/// the caller asks for attributes) and its count with them; None when the
/// cookie is stale: one past the end, or any but the first without a
/// verifier.
fn listing_span(
    entries: usize,
    attributes: bool,
    cookie: u64,
    verifier: u64,
) -> Option<(u64, u64)> {
    let prefix = if attributes { 0 } else { 2 };
    let count = (entries as u64).checked_add(prefix)?;
    if (verifier == 0 && cookie != 0) || cookie > count {
        return None;
    }
    Some((prefix, count))
}

/// A name's UTF-8 bytes: borrowed when FSKit hands one over, where null bytes
/// stand for a name with no text, and owned by a result that hands one back,
/// until RotorFSVolumeNameResultRelease.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Text {
    bytes: *const u8,
    length: usize,
}
impl Default for Text {
    fn default() -> Self {
        Self {
            bytes: ptr::null(),
            length: 0,
        }
    }
}
impl Text {
    /// An owned copy for a result.
    fn owned(bytes: Box<[u8]>) -> Self {
        let length = bytes.len();
        Self {
            bytes: Box::into_raw(bytes).cast::<u8>().cast_const(),
            length,
        }
    }
    /// Frees an owned copy once, leaving no text.
    unsafe fn release(&mut self) {
        if !self.bytes.is_null() {
            // SAFETY: Text::owned leaked exactly this box.
            drop(unsafe {
                Box::from_raw(ptr::slice_from_raw_parts_mut(
                    self.bytes.cast_mut(),
                    self.length,
                ))
            });
        }
        *self = Self::default();
    }
}
/// What a namespace operation hands back on success: the FSKit item (+1) a
/// lookup or a creation found, the name (or a link's contents) FSKit is
/// handed, and the projections of the files the reply describes.
#[repr(C)]
pub struct Output {
    item: *mut c_void,
    name: Text,
    contents: Text,
    file: Projection,
    parent: Projection,
    destination: Projection,
    replaced: Projection,
    has_replaced: bool,
    consumed: bool,
}

core_layout! {
    RotorFSVolumeText(Text): size 16, align 8 {
        bytes: 0,
        length: 8,
    }
    RotorFSVolumeNameResult(Output): size 400, align 8 {
        item: 0,
        name: 8,
        contents: 24,
        file: 40,
        parent: 128,
        destination: 216,
        replaced: 304,
        hasReplaced = has_replaced: 392,
        consumed: 393,
    }
}

impl Default for Output {
    fn default() -> Self {
        Self {
            item: ptr::null_mut(),
            name: Text::default(),
            contents: Text::default(),
            file: Projection::default(),
            parent: Projection::default(),
            destination: Projection::default(),
            replaced: Projection::default(),
            has_replaced: false,
            consumed: false,
        }
    }
}
struct File {
    reference: FileRef,
    object: Object,
}
impl File {
    fn pointer(&self) -> *mut c_void {
        self.object.pointer
    }
}
impl Core {
    unsafe fn own_file(&self, reference: FileRef) -> Result<File, Failure> {
        if reference.object.is_null() {
            return Err(self.error(libc::ESTALE as u64));
        }
        Ok(File {
            reference,
            // SAFETY: condition/independent lease keeps the record live.
            object: unsafe { self.keep(reference.object) },
        })
    }
    pub(in crate::volume) unsafe fn file_reference(&self, file: *mut c_void) -> FileRef {
        // SAFETY: native record stays retained throughout metadata query.
        unsafe { (self.io.backend.reference)(file) }
    }
    unsafe fn checked(&self, item: *mut c_void) -> Result<File, Failure> {
        let held = self.lock();
        // SAFETY: item borrowed from caller; namespace locked and file retained
        // before releasing condition. Native callback validates FSItem class.
        let file = unsafe { self.own_file(self.file_for_item(item)) };
        drop(held);
        file
    }
    /// The text FSKit handed over as `value`, of at most `limit` bytes.
    pub(in crate::volume) unsafe fn text(&self, value: Text, limit: usize) -> Option<String> {
        if value.bytes.is_null() {
            return None;
        }
        // SAFETY: the caller lends `length` readable bytes through the call.
        let bytes = unsafe { std::slice::from_raw_parts(value.bytes, value.length) };
        limited_text(bytes, limit).map(str::to_owned)
    }
    fn canonical(&self, attributes: &Attributes) -> Result<(Box<[u8]>, String), Failure> {
        let bytes = attributes
            .name
            .as_deref()
            .ok_or_else(|| self.error(libc::EPROTO as u64))?;
        // FSKit is handed the original bytes, never encoded or decoded a
        // second time; the namespace keys the name by its canonical text.
        let text = canonical_key(bytes)
            .ok_or_else(|| self.error(libc::EPROTO as u64))?
            .to_owned();
        Ok((Box::from(bytes), text))
    }
    pub(in crate::volume) unsafe fn path_values(&self, file: FileRef) -> Vec<String> {
        let held = self.lock();
        // SAFETY: the condition excludes namespace mutation; borrow ends before
        // unlock and no native namespace API is called with this borrow alive.
        let values = unsafe { (&*self.ns()).paths(file) };
        drop(held);
        values
    }
    unsafe fn child_path(&self, parent: &File, name: Text) -> Result<String, Failure> {
        // SAFETY: parent/name remain live; helper snapshots lock and return owned
        // data. No namespace reference survives string construction or I/O.
        unsafe {
            if self.record(parent.pointer()).facts.kind as u64
                != protocol::TLShareItemTypeDirectory as u64
            {
                return Err(self.error(libc::ENOTDIR as u64));
            }
            let name = self
                .text(name, protocol::NAME_MAX as usize)
                .filter(|s| valid_name(s))
                .ok_or_else(|| self.error(libc::EINVAL as u64))?;
            let path = self
                .path_values(parent.reference)
                .into_iter()
                .next()
                .ok_or_else(|| self.error(libc::ESTALE as u64))?;
            child_of(path, &name).map_err(|code| self.error(code as u64))
        }
    }
    /// Lookup/list may refresh an already-open file without a front-end item
    /// fence. Retain its record and retire changed contents before publication.
    unsafe fn retire_observed_content(&self, facts: &Facts) -> Result<(), Failure> {
        let held = self.lock();
        // SAFETY: namespace condition owns the borrowed lookup and retain.
        let file = unsafe {
            let file = ns::known(self.ns(), facts.identity);
            (!file.is_null()).then(|| self.keep(file))
        };
        drop(held);
        if let Some(file) = file {
            // SAFETY: retained record, executor serializes later publications.
            unsafe { self.retire_changed_content(file.pointer, facts) }?;
        }
        Ok(())
    }
    unsafe fn observe_file(
        &self,
        facts: &Facts,
        name: &str,
        parent: &File,
    ) -> Result<File, Failure> {
        // SAFETY: executor owns publication; no condition held across waits.
        unsafe { self.retire_observed_content(facts) }?;
        let held = self.lock();
        // SAFETY: namespace serialized, names/facts readable through synchronous
        // call. Take record lease and set observation before releasing condition.
        let result = unsafe {
            // An answer a batch of the file crossed leaves the file's size
            // and times to the batch's own.
            let (facts, crossed) = self.settled(ns::known(self.ns(), facts.identity), facts);
            let file = ns::observe(
                self.ns(),
                &facts,
                name.as_ptr(),
                name.len(),
                parent.reference,
            );
            if file.is_null() {
                Err(self.error(libc::EPROTO as u64))
            } else {
                if !crossed {
                    self.set_observed(file, monotonic());
                }
                self.own_file(self.file_reference(file))
            }
        };
        drop(held);
        result
    }
    unsafe fn item_for(&self, file: &File) -> Result<Object, Failure> {
        let held = self.lock();
        // SAFETY: locked graph retains returned kernel item through independent lease.
        let result = unsafe {
            let item = ns::item_for_file(self.ns(), file.reference);
            if item.is_null() {
                Err(self.error(libc::EIO as u64))
            } else {
                Ok(self.keep(item))
            }
        };
        drop(held);
        result
    }
    unsafe fn named_authority(
        &self,
        file: &File,
        parent: &File,
        name: Text,
    ) -> Result<(Box<[u8]>, String), Failure> {
        // SAFETY: executor owns namespace operation, all foreign objects retained
        // through reader calls; namespace mutation is individually locked below.
        unsafe {
            let path = self.child_path(parent, name)?;
            let (attributes, error) = self.stat(0, &path);
            let attributes = attributes.ok_or_else(|| self.fallback(error, libc::EIO as u64))?;
            let (canonical, value) = self.canonical(&attributes)?;
            let held = self.lock();
            let owns = ns::contains(
                self.ns(),
                file.reference,
                value.as_ptr(),
                value.len(),
                parent.reference,
            );
            drop(held);
            if !owns {
                return Err(self.error(libc::ESTALE as u64));
            }
            let facts = attributes.facts();
            if facts.parent_identity != self.record(parent.pointer()).facts.identity {
                let held = self.lock();
                ns::retire(self.ns(), parent.reference);
                drop(held);
                return Err(self.error(libc::ESTALE as u64));
            }
            let old = self.record(file.pointer()).facts;
            if facts.identity != old.identity || facts.kind != old.kind {
                let held = self.lock();
                if ns::contains(
                    self.ns(),
                    file.reference,
                    value.as_ptr(),
                    value.len(),
                    parent.reference,
                ) {
                    ns::remove_name(self.ns(), value.as_ptr(), value.len(), parent.reference);
                }
                drop(held);
                return Err(self.error(libc::ESTALE as u64));
            }
            self.install(file.pointer(), &facts)?;
            Ok((canonical, value))
        }
    }
    unsafe fn resolve_created(
        &self,
        created: &Attributes,
        path: &str,
        parent: &File,
    ) -> Result<Attributes, Failure> {
        // SAFETY: executor, live retained objects; metadata mutation locked and
        // reader lookup outside condition. No borrowed state spans callbacks.
        unsafe {
            let held = self.lock();
            self.set_observed(parent.pointer(), 0);
            drop(held);
            self.invalidate_views();
            let (resolved, error) = self.stat(0, path);
            let resolved = resolved.ok_or_else(|| self.fallback(error, libc::EIO as u64))?;
            let before = created.facts();
            let after = resolved.facts();
            if after.identity != before.identity
                || after.kind != before.kind
                || after.parent_identity != self.record(parent.pointer()).facts.identity
            {
                return Err(self.error(libc::ESTALE as u64));
            }
            Ok(resolved)
        }
    }
    unsafe fn unlink_facts(&self, file: &File) {
        // SAFETY: caller holds condition, retained record metadata only.
        unsafe {
            let mut facts = self.record_locked(file.pointer()).facts;
            facts.links = unlinked(facts.kind, facts.links);
            self.set_facts(file.pointer(), &facts);
        }
    }
    unsafe fn lookup(&self, parent: &File, name: Text, output: &mut Output) -> Result<(), Failure> {
        // SAFETY: serial executor lends directory/name. All outputs are independent
        // leases transferred only after success; locked helpers release before I/O.
        unsafe {
            if self.record(parent.pointer()).facts.kind as u64
                != protocol::TLShareItemTypeDirectory as u64
            {
                return Err(self.error(libc::ENOTDIR as u64));
            }
            let value = self
                .text(name, protocol::NAME_MAX as usize)
                .ok_or_else(|| self.error(libc::EINVAL as u64))?;
            let (file, result_name) = if value == "." || value == ".." {
                let held = self.lock();
                let reference = if value == "." {
                    parent.reference
                } else {
                    self.file_reference(ns::parent(self.ns(), parent.reference))
                };
                let file = self.own_file(reference);
                drop(held);
                let file = file?;
                self.refresh(file.pointer(), true)?;
                (file, Box::from(value.as_bytes()))
            } else {
                let path = self.child_path(parent, name)?;
                let (attributes, error) = self.stat(0, &path);
                let Some(attributes) = attributes else {
                    let error = self.fallback(error, libc::ESTALE as u64);
                    if error.code() == libc::ENOENT {
                        // The kernel keeps this miss: the directory is armed,
                        // with this name, before the reply goes
                        // (volume_changes.rs).
                        let inode = self.record(parent.pointer()).facts.identity;
                        self.missed(parent.reference, inode, &path);
                    }
                    return Err(error);
                };
                let facts = attributes.facts();
                if facts.parent_identity != self.record(parent.pointer()).facts.identity {
                    let held = self.lock();
                    ns::retire(self.ns(), parent.reference);
                    drop(held);
                    return Err(self.error(libc::ESTALE as u64));
                }
                let (canonical, value) = self.canonical(&attributes)?;
                let file = self.observe_file(&facts, &value, parent)?;
                (file, canonical)
            };
            let item = self.item_for(&file)?;
            output.file = self.projection(file.pointer(), parent.pointer());
            output.item = transfer(item);
            output.name = Text::owned(result_name);
            Ok(())
        }
    }
}
/// Hands an object lease's +1 to native code.
fn transfer(object: Object) -> *mut c_void {
    let pointer = object.pointer;
    std::mem::forget(object);
    pointer
}
/// Releases what a successful namespace operation handed back: its item and
/// its texts.
///
/// # Safety
/// The caller owns `output`, which a namespace operation filled.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeNameResultRelease(output: *mut Output) {
    // SAFETY: the caller's output, released once.
    unsafe {
        let output = &mut *output;
        if !output.item.is_null() {
            native::release(output.item);
            output.item = ptr::null_mut();
        }
        output.name.release();
        output.contents.release();
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeChecked(
    core: *const Core,
    item: *mut c_void,
    file: *mut *mut c_void,
) -> NativeFailure {
    // SAFETY: live owner/item and exclusive initialized output; returned file owned.
    unsafe {
        *file = ptr::null_mut();
        match (&*core).checked(item) {
            Ok(value) => {
                *file = transfer(value.object);
                NativeFailure::NONE
            }
            Err(error) => error.into(),
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeReclaimAccepted(
    core: *const Core,
    item: *mut c_void,
    file: *mut c_void,
) {
    // SAFETY: native accepted-reclaim block retains owner/item/file through this
    // executor call; close does I/O outside condition before graph removal.
    unsafe {
        let core = &*core;
        core.close_file(file);
        let held = core.lock();
        ns::forget(core.ns(), core.file_reference(file), item);
        drop(held);
    }
}
/// The item at `name` in `directory`. A directory the lookup finds lost
/// (Core::lost), with no name left that leads to it, as when the name
/// resolves in another folder the serving Mac put in its place, or whose
/// revocation is pending, leaves its file (+1) in `*lost` instead: the
/// adapter starts or joins its revocation (RotorFSVolumeRevoke), which
/// answers ENOENT, so the kernel looks the directory's own name up again.
/// A name that only misses on the share says nothing about the directory.
/// A revoked directory answers ENOENT.
///
/// # Safety
/// The executor lends the core, the directory, the name and the disjoint
/// outputs.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeLookup(
    core: *const Core,
    directory: *mut c_void,
    name: Text,
    lost: *mut *mut c_void,
    output: *mut Output,
) -> NativeFailure {
    // SAFETY: executor retains inputs/core and provides disjoint output storage.
    unsafe {
        *lost = ptr::null_mut();
        *output = Output::default();
        let core = &*core;
        native_failure(
            (|| {
                let parent = core.checked(directory)?;
                let revocation = core.record(parent.pointer()).revocation;
                if revocation == crate::volume::RotorFSFileRevocationComplete as u64 {
                    return Err(core.error(libc::ENOENT as u64));
                }
                if revocation == crate::volume::RotorFSFileRevocationNone as u64 {
                    match core.lookup(&parent, name, &mut *output) {
                        Err(error)
                            if error.code() == libc::ESTALE
                                && core.lost(parent.pointer(), &error) => {}
                        result => return result,
                    }
                }
                *lost = transfer(parent.object);
                Ok(())
            })()
            .err(),
        )
    }
}
/// The attributes of `item`'s file, from the share once its last look is a
/// second old. An item the share lost (Core::lost), or whose revocation is
/// pending, leaves its file (+1) in `*lost` instead: the adapter starts or
/// joins its revocation (RotorFSVolumeRevoke), which answers ENOENT, as an
/// open's preparation does. A revoked item answers ENOENT.
///
/// # Safety
/// The executor lends the core, the item and the disjoint outputs.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeGetAttributes(
    core: *const Core,
    item: *mut c_void,
    lost: *mut *mut c_void,
    output: *mut Output,
) -> NativeFailure {
    // SAFETY: executor retains inputs/core and provides disjoint output storage.
    unsafe {
        *lost = ptr::null_mut();
        *output = Output::default();
        let core = &*core;
        native_failure(
            (|| {
                let file = core.checked(item)?;
                let revocation = core.record(file.pointer()).revocation;
                if revocation == crate::volume::RotorFSFileRevocationComplete as u64 {
                    return Err(core.error(libc::ENOENT as u64));
                }
                if revocation == crate::volume::RotorFSFileRevocationNone as u64 {
                    match core.refresh(file.pointer(), false) {
                        Ok(()) => {
                            (*output).file = core.projection(file.pointer(), ptr::null_mut());
                            return Ok(());
                        }
                        Err(error) if !core.lost(file.pointer(), &error) => return Err(error),
                        Err(_) => {}
                    }
                }
                *lost = transfer(file.object);
                Ok(())
            })()
            .err(),
        )
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeSetAttributes(
    core: *const Core,
    item: *mut c_void,
    has_size: bool,
    size: u64,
    output: *mut Output,
) -> NativeFailure {
    // SAFETY: executor owns operation, reader I/O is unlocked, output is
    // initialized before any callback.
    unsafe {
        *output = Output::default();
        let core = &*core;
        native_failure(
            (|| {
                let file = core.checked(item)?;
                if core.record(file.pointer()).facts.kind as u64
                    == protocol::TLShareItemTypeFile as u64
                    && has_size
                {
                    if size > i64::MAX as u64 {
                        return Err(core.error(libc::EINVAL as u64));
                    }
                    core.flush_before(file.pointer())?;
                    core.open_file(file.pointer(), true)?;
                    let held = core.lock();
                    let record = core.record_locked(file.pointer());
                    // The truncation goes through the handle, so the file may
                    // change on the server whatever the request's outcome.
                    core.set_unsynchronized(file.pointer(), true);
                    // Defensive: `open_file(true)` above already withdrew any
                    // active hint behind `RotorFSVolumeReadBarrierAll`, and
                    // `unsynchronized` keeps hints suppressed across resume
                    // until close.
                    core.cancel_advice(Some(file.reference.identifier));
                    drop(held);
                    let mut input = Input::new(
                        Request {
                            operation: protocol::TLShareOperationTruncate,
                            handle: record.handle,
                            length: size,
                            ..Default::default()
                        },
                        &[],
                        &[],
                    );
                    input.previous = record.facts.allocated;
                    input.truncate_handle = true;
                    let attributes = core.attribute_request(input)?;
                    core.install(file.pointer(), &attributes.facts())?;
                    (*output).consumed = true;
                    core.invalidate_views();
                    core.sample_space();
                }
                (*output).file = core.projection(file.pointer(), ptr::null_mut());
                Ok(())
            })()
            .err(),
        )
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeCreateItem(
    core: *const Core,
    directory: *mut c_void,
    name: Text,
    kind: u32,
    has_mode: bool,
    mode: u32,
    target: Text,
    output: *mut Output,
) -> NativeFailure {
    // SAFETY: executor lends initialized native inputs and exclusive output. Owned
    // reader results and local file leases span all namespace mutations.
    unsafe {
        *output = Output::default();
        let core = &*core;
        native_failure(
            (|| {
                let parent = core.checked(directory);
                let symlink = kind as u64 == protocol::TLShareItemTypeSymlink as u64;
                if !creatable(kind) {
                    return Err(core.error(libc::ENOTSUP as u64));
                }
                if core.read_only {
                    return Err(core.error(libc::EROFS as u64));
                }
                if symlink
                    && !core
                        .text(target, protocol::TLShareMaximumSymlinkBytes as usize)
                        .is_some_and(|v| valid_target(&v))
                {
                    return Err(core.error(libc::EINVAL as u64));
                }
                let parent = parent?;
                let path = core.child_path(&parent, name)?;
                core.refresh(parent.pointer(), true)?;
                let mode = if has_mode { mode } else { default_mode(kind) };
                let target_text = if symlink {
                    core.text(target, protocol::TLShareMaximumSymlinkBytes as usize)
                        .ok_or_else(|| core.error(libc::EINVAL as u64))?
                } else {
                    String::new()
                };
                let operation = if symlink {
                    protocol::TLShareOperationCreateSymlink as u64
                } else if kind as u64 == protocol::TLShareItemTypeDirectory as u64 {
                    protocol::TLShareOperationCreateDirectory as u64
                } else {
                    protocol::TLShareOperationCreateFile as u64
                };
                let result = core.metadata(Input::new(
                    Request {
                        operation: operation as u32,
                        mode,
                        ..Default::default()
                    },
                    path.as_bytes(),
                    target_text.as_bytes(),
                ));
                // A file's creation opened the file and answered its
                // writable handle, which the new file's record takes, so
                // FSKit's open that follows opens nothing by name and the
                // file's mode cannot refuse its creator. Until then this
                // creation owns the handle, and any failure closes it.
                let handle = if result.success { result.handle } else { 0 };
                let made = (|| {
                    let created = match result.value {
                        Some(Value::Attributes(attributes)) if result.success => attributes,
                        _ => return Err(core.fallback(result.error, libc::EIO as u64)),
                    };
                    let attributes = core.resolve_created(&created, &path, &parent)?;
                    let facts = attributes.facts();
                    if facts.kind != kind {
                        return Err(core.error(libc::EPROTO as u64));
                    }
                    let (canonical, value) = core.canonical(&attributes)?;
                    let file = core.observe_file(&facts, &value, &parent).map_err(|error| {
                        // A file the namespace cannot place, because it cannot
                        // make its objects or the item would be its own
                        // ancestor: a regular create reports EIO, a symlink
                        // create EPROTO.
                        if symlink {
                            error
                        } else {
                            core.error(libc::EIO as u64)
                        }
                    });
                    let held = core.lock();
                    core.set_observed(parent.pointer(), 0);
                    drop(held);
                    core.invalidate_views();
                    (*output).consumed = !symlink && has_mode;
                    let file = file?;
                    let item = core.item_for(&file)?;
                    Ok((canonical, file, item))
                })();
                let (canonical, file, item) = match made {
                    Ok(made) => made,
                    Err(error) => {
                        if handle != 0 {
                            let _ = core.handle_call(handle, false);
                        }
                        return Err(error);
                    }
                };
                if handle != 0 {
                    // The creation succeeded whatever the Close of a handle
                    // the record held before.
                    let _ = core.adopt(file.pointer(), handle, true);
                }
                // The create replies success: its name no longer needs the
                // directory purged (volume_changes.rs).
                core.created(parent.reference, &path);
                (*output).file = core.projection(file.pointer(), parent.pointer());
                (*output).parent = core.projection(parent.pointer(), ptr::null_mut());
                (*output).item = transfer(item);
                (*output).name = Text::owned(canonical);
                Ok(())
            })()
            .err(),
        )
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeReadLink(
    core: *const Core,
    item: *mut c_void,
    output: *mut Output,
) -> NativeFailure {
    // SAFETY: executor lends core/item and output. Aliases are copied from the
    // locked graph; no graph borrow spans reader callbacks or alias removal.
    unsafe {
        *output = Output::default();
        let core = &*core;
        native_failure(
            (|| {
                let file = core.checked(item)?;
                let facts = core.record(file.pointer()).facts;
                if facts.kind as u64 != protocol::TLShareItemTypeSymlink as u64 {
                    return Err(core.error(libc::EINVAL as u64));
                }
                let mut failure = None;
                for value in core.path_values(file.reference) {
                    let path = value;
                    let result = core.metadata(Input::new(
                        Request {
                            operation: protocol::TLShareOperationReadSymlink,
                            ..Default::default()
                        },
                        path.as_bytes(),
                        &[],
                    ));
                    // The contents FSKit is handed: the reader's validated
                    // UTF-8, as the server sent it.
                    let target = match result.value {
                        Some(Value::Text(bytes)) if result.success => std::str::from_utf8(&bytes)
                            .is_ok()
                            .then(|| bytes.into_boxed_slice()),
                        _ => None,
                    };
                    let attributes = result.attributes;
                    failure = result.error;
                    if let Some(target) = target {
                        if let Some(attributes) = attributes {
                            let after = attributes.facts();
                            if after.identity == facts.identity && after.kind == facts.kind {
                                core.install(file.pointer(), &after)?;
                                (*output).file = core.projection(file.pointer(), ptr::null_mut());
                                (*output).contents = Text::owned(target);
                                return Ok(());
                            }
                        }
                    } else {
                        failure = Some(core.fallback(failure, libc::EIO as u64));
                        if core.code(&failure) == libc::ENOENT as i64 {
                            continue;
                        }
                        if core.code(&failure) != libc::EINVAL as i64 {
                            break;
                        }
                    }
                    core.remove_path(file.pointer(), &path);
                    failure = Some(core.error(libc::ESTALE as u64));
                }
                Err(core.fallback(failure, libc::ESTALE as u64))
            })()
            .err(),
        )
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeRemoveItem(
    core: *const Core,
    item: *mut c_void,
    directory: *mut c_void,
    name: Text,
    output: *mut Output,
) -> NativeFailure {
    // SAFETY: executor operation with retained records, all I/O outside condition;
    // results are projected only after mutation and local publication.
    unsafe {
        *output = Output::default();
        let core = &*core;
        native_failure(
            (|| {
                let file = core.checked(item);
                let parent = core.checked(directory);
                if core.read_only {
                    return Err(core.error(libc::EROFS as u64));
                }
                let file = file?;
                let parent = parent?;
                let path = core.child_path(&parent, name)?;
                core.flush_before(file.pointer())?;
                let (_, canonical) = core.named_authority(&file, &parent, name)?;
                let held = core.lock();
                core.cancel_advice(Some(file.reference.identifier));
                drop(held);
                let flags = if core.record(file.pointer()).facts.kind as u64
                    == protocol::TLShareItemTypeDirectory as u64
                {
                    protocol::TLShareRequestFlagDirectory as u32
                } else {
                    0
                };
                let result = core.metadata(Input::new(
                    Request {
                        operation: protocol::TLShareOperationRemove,
                        flags,
                        ..Default::default()
                    },
                    path.as_bytes(),
                    &[],
                ));
                if !result.success {
                    return Err(core.fallback(result.error, libc::EIO as u64));
                }
                let held = core.lock();
                ns::remove_name(
                    core.ns(),
                    canonical.as_ptr(),
                    canonical.len(),
                    parent.reference,
                );
                core.unlink_facts(&file);
                core.cancel_advice(Some(file.reference.identifier));
                core.set_observed(parent.pointer(), 0);
                drop(held);
                core.invalidate_views();
                core.sample_space();
                (*output).file = core.projection(file.pointer(), parent.pointer());
                (*output).parent = core.projection(parent.pointer(), ptr::null_mut());
                Ok(())
            })()
            .err(),
        )
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeRenameItem(
    core: *const Core,
    item: *mut c_void,
    source: *mut c_void,
    name: Text,
    destination: *mut c_void,
    new_name: Text,
    over: *mut c_void,
    output: *mut Output,
) -> NativeFailure {
    // SAFETY: executor owns operation and all native inputs remain borrowed. File
    // leases prevent graph retirement from freeing records during publication.
    unsafe {
        *output = Output::default();
        let core = &*core;
        native_failure(
            (|| {
                let file = core.checked(item);
                let from = core.checked(source);
                let to = core.checked(destination);
                let replaced = if over.is_null() {
                    Ok(None)
                } else {
                    core.checked(over).map(Some)
                };
                if core.read_only {
                    return Err(core.error(libc::EROFS as u64));
                }
                let (file, from, to, replaced) = (file?, from?, to?, replaced?);
                let old_path = core.child_path(&from, name)?;
                let new_path = core.child_path(&to, new_name)?;
                core.flush_before(file.pointer())?;
                if let Some(old) = &replaced
                    && old.pointer() != file.pointer()
                {
                    core.flush_before(old.pointer())?;
                }
                let (_, canonical_source) = core.named_authority(&file, &from, name)?;
                core.refresh(to.pointer(), true)?;
                // The kernel still holds an item at the new name that the
                // share lost: the rename replaces nothing there, and the
                // reply hands that item back with its link gone, as a
                // replaced one, so the kernel lets go of it.
                let mut replace = replaced.is_some();
                if let Some(old) = &replaced {
                    match core.named_authority(old, &to, new_name) {
                        Ok(_) => {}
                        Err(error) if error.code() == libc::ENOENT => replace = false,
                        Err(error) => return Err(error),
                    }
                }
                let directory = core.record(file.pointer()).facts.kind as u64
                    == protocol::TLShareItemTypeDirectory as u64;
                let held = core.lock();
                if directory {
                    core.cancel_advice(None);
                } else {
                    core.cancel_advice(Some(file.reference.identifier));
                }
                if let Some(old) = &replaced {
                    core.cancel_advice(Some(old.reference.identifier));
                }
                drop(held);
                let attributes = core.attribute_request(Input::new(
                    Request {
                        operation: protocol::TLShareOperationRename,
                        flags: if replace {
                            protocol::TLShareRequestFlagReplace as u32
                        } else {
                            0
                        },
                        ..Default::default()
                    },
                    old_path.as_bytes(),
                    new_path.as_bytes(),
                ))?;
                let held = core.lock();
                core.set_observed(from.pointer(), 0);
                drop(held);
                let attributes = core.resolve_created(&attributes, &new_path, &to)?;
                let (canonical, value) = core.canonical(&attributes)?;
                core.install(file.pointer(), &attributes.facts())?;
                let held = core.lock();
                let moved = ns::move_file(
                    core.ns(),
                    file.reference,
                    canonical_source.as_bytes(),
                    from.reference,
                    value.as_bytes(),
                    to.reference,
                );
                if moved
                    && let Some(old) = &replaced
                    && old.pointer() != file.pointer()
                {
                    core.unlink_facts(old);
                }
                if directory {
                    core.cancel_advice(None);
                } else {
                    core.cancel_advice(Some(file.reference.identifier));
                }
                if let Some(old) = &replaced {
                    core.cancel_advice(Some(old.reference.identifier));
                }
                core.set_observed(from.pointer(), 0);
                core.set_observed(to.pointer(), 0);
                drop(held);
                core.invalidate_views();
                core.sample_space();
                if !moved {
                    return Err(core.error(libc::ESTALE as u64));
                }
                // The rename replies success: its new name no longer needs
                // the destination purged (volume_changes.rs).
                core.created(to.reference, &new_path);
                (*output).file = core.projection(file.pointer(), to.pointer());
                (*output).parent = core.projection(from.pointer(), ptr::null_mut());
                (*output).destination = core.projection(to.pointer(), ptr::null_mut());
                if let Some(old) = &replaced {
                    (*output).replaced = core.projection(old.pointer(), to.pointer());
                    (*output).has_replaced = true;
                }
                (*output).name = Text::owned(canonical);
                Ok(())
            })()
            .err(),
        )
    }
}
struct Texts(Vec<String>);
unsafe extern "C" fn collect_text(context: *mut c_void, bytes: *const u8, length: usize) {
    // SAFETY: synchronous namespace visitor lends valid UTF-8 and a disjoint
    // collector for this call only. Copy before namespace mutation resumes.
    unsafe {
        let output = &mut *context.cast::<Texts>();
        let bytes = if length == 0 {
            &[]
        } else {
            std::slice::from_raw_parts(bytes, length)
        };
        output.0.push(
            std::str::from_utf8(bytes)
                .expect("namespace UTF-8")
                .to_owned(),
        );
    }
}
struct Listed {
    name: Box<[u8]>,
    value: String,
    facts: Facts,
}
impl Core {
    unsafe fn directory_view(
        &self,
        directory: &File,
        token: u64,
    ) -> Result<std::rc::Rc<views::View>, Failure> {
        // SAFETY: serial executor owns views and directory operation. All reader
        // calls release condition; local record leases survive graph mutation.
        unsafe {
            if self.failed() {
                return Err(self.error(libc::EIO as u64));
            }
            if self.record(directory.pointer()).facts.kind as u64
                != protocol::TLShareItemTypeDirectory as u64
            {
                return Err(self.error(libc::ENOTDIR as u64));
            }
            if token != 0 {
                let held = self.lock();
                let view = self.state(|s| s.views.find(token, directory.reference.identifier));
                drop(held);
                return view.ok_or_else(|| self.error(libc::ESTALE as u64));
            }
            let path = self
                .path_values(directory.reference)
                .into_iter()
                .next()
                .ok_or_else(|| self.error(libc::ESTALE as u64))?;
            let mut input = Input::new(
                Request {
                    operation: protocol::TLShareOperationList,
                    ..Default::default()
                },
                path.as_bytes(),
                &[],
            );
            input.directory_attributes = true;
            let result = self.metadata(input);
            if !result.success {
                return Err(self.fallback(result.error, libc::EIO as u64));
            }
            let attributes = result
                .attributes
                .ok_or_else(|| self.error(libc::ESTALE as u64))?;
            self.install(directory.pointer(), &attributes.facts())?;
            let identity = self.record(directory.pointer()).facts.identity;
            let Some(Value::Directory(values)) = result.value else {
                return Err(self.error(libc::EIO as u64));
            };
            let mut listed = Vec::with_capacity(values.len());
            let mut fresh = BTreeMap::new();
            // Validate every name, parent and duplicate before namespace publication.
            for attributes in values {
                let facts = attributes.facts();
                let (name, value) = self.canonical(&attributes)?;
                if facts.parent_identity != identity {
                    return Err(self.error(libc::ESTALE as u64));
                }
                if fresh.insert(value.clone(), facts).is_some() {
                    return Err(self.error(libc::EPROTO as u64));
                }
                listed.push(Listed { name, value, facts });
            }
            // Full listing syntax is validated before any publication. Existing
            // opened files whose contents changed retire only their own reads.
            for row in &listed {
                self.retire_observed_content(&row.facts)?;
            }
            let held = self.lock();
            let entries = (|| {
                let mut names = Texts(Vec::new());
                ns::names(
                    self.ns(),
                    directory.reference,
                    ptr::from_mut(&mut names).cast(),
                    collect_text,
                );
                for name in names.0 {
                    let previous =
                        ns::named(self.ns(), name.as_ptr(), name.len(), directory.reference);
                    let before = if previous.is_null() {
                        Facts::default()
                    } else {
                        self.record_locked(previous).facts
                    };
                    if fresh.get(&name).is_none_or(|now| {
                        now.identity != before.identity || now.kind != before.kind
                    }) {
                        ns::remove_name(self.ns(), name.as_ptr(), name.len(), directory.reference);
                    }
                }
                let mut entries = Vec::with_capacity(listed.len());
                for row in listed {
                    // The identity Rust just selected, which the entry keeps.
                    let (identity, identifier) = ns::identity(self.ns(), &row.facts)
                        .ok_or_else(|| self.error(libc::EOVERFLOW as u64))?;
                    let known = ns::known(self.ns(), row.facts.identity);
                    let mut shown = row.facts;
                    if !known.is_null() {
                        // A row a batch of its file crossed leaves the
                        // file's size and times to the batch's own.
                        let (facts, crossed) = self.settled(known, &row.facts);
                        shown = facts;
                        let known = ns::observe(
                            self.ns(),
                            &facts,
                            row.value.as_ptr(),
                            row.value.len(),
                            directory.reference,
                        );
                        if known.is_null() {
                            return Err(self.error(libc::EPROTO as u64));
                        }
                        if !crossed {
                            self.set_observed(known, monotonic());
                        }
                    }
                    entries.push(views::Entry {
                        name: row.name,
                        facts: shown,
                        identifier,
                        _identity: identity,
                    });
                }
                Ok(entries)
            })();
            drop(held);
            let entries = entries?;
            let held = self.lock();
            let view = self.state(|s| s.views.remember(directory.reference.identifier, entries));
            drop(held);
            view.ok_or_else(|| self.error(libc::EOVERFLOW as u64))
        }
    }
    unsafe fn enumerate(
        &self,
        directory: *mut c_void,
        cookie: u64,
        verifier: u64,
        attributes: bool,
        packer: *mut c_void,
        lost: &mut *mut c_void,
    ) -> Result<u64, Failure> {
        // SAFETY: executor retains core/packer/item. The view and its entries
        // survive callbacks; no Rust graph/state borrow or condition crosses
        // FSKit packing.
        unsafe {
            let parent = self.checked(directory)?;
            let revocation = self.record(parent.pointer()).revocation;
            if revocation == crate::volume::RotorFSFileRevocationComplete as u64 {
                return Err(self.error(libc::ENOENT as u64));
            }
            let view = match (revocation == crate::volume::RotorFSFileRevocationNone as u64)
                .then(|| self.directory_view(&parent, verifier))
            {
                Some(Ok(view)) => view,
                Some(Err(error)) if !self.lost(parent.pointer(), &error) => return Err(error),
                _ => {
                    *lost = transfer(parent.object);
                    return Ok(0);
                }
            };
            let (prefix, count) = listing_span(view.entries.len(), attributes, cookie, verifier)
                .ok_or_else(|| self.error(libc::ESTALE as u64))?;
            for index in cookie..count {
                let held = self.lock();
                let (name, projection): (&[u8], Projection) = if index < prefix {
                    let reference = if index == 0 {
                        parent.reference
                    } else {
                        let above = ns::parent(self.ns(), parent.reference);
                        if above.is_null() {
                            parent.reference
                        } else {
                            self.file_reference(above)
                        }
                    };
                    let facts = Facts {
                        kind: protocol::TLShareItemTypeDirectory as u32,
                        ..Default::default()
                    };
                    (
                        if index == 0 { b"." } else { b".." },
                        Projection {
                            facts,
                            identifier: reference.identifier,
                            parent: parent.reference.identifier,
                        },
                    )
                } else {
                    let entry = &view.entries[(index - prefix) as usize];
                    let mut facts = entry.facts;
                    let known = ns::known(self.ns(), facts.identity);
                    if !known.is_null() && self.file_reference(known).identifier == entry.identifier
                    {
                        facts = self.record_locked(known).facts;
                        facts.size = self.state(|s| s.writes.visible_size(known, facts.size));
                    }
                    (
                        &entry.name,
                        Projection {
                            facts,
                            identifier: entry.identifier,
                            parent: parent.reference.identifier,
                        },
                    )
                };
                drop(held);
                if !(self.io.backend.pack)(
                    packer,
                    name.as_ptr(),
                    name.len(),
                    &projection,
                    index + 1,
                    attributes,
                ) {
                    break;
                }
            }
            Ok(view.token)
        }
    }
}
/// Packs `directory`'s entries from `cookie` under `verifier`, leaving the
/// listing's verifier in `*token`. A folder the share lost (Core::lost), as
/// one the serving Mac moved away or replaced is, or whose revocation is
/// pending, leaves its file (+1) in `*lost` instead: the adapter starts or
/// joins its revocation (RotorFSVolumeRevoke), which answers ENOENT, as an
/// attribute read does, so the kernel looks its name up again. A revoked
/// folder answers ENOENT.
///
/// # Safety
/// The serial executor lends the core, the directory, the packer and the
/// disjoint outputs.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeEnumerate(
    core: *const Core,
    directory: *mut c_void,
    cookie: u64,
    verifier: u64,
    attributes: bool,
    packer: *mut c_void,
    lost: *mut *mut c_void,
    token: *mut u64,
) -> NativeFailure {
    // SAFETY: the serial executor supplies live borrowed inputs and disjoint output.
    unsafe {
        *lost = ptr::null_mut();
        *token = 0;
        match (&*core).enumerate(directory, cookie, verifier, attributes, packer, &mut *lost) {
            Ok(value) => {
                *token = value;
                NativeFailure::NONE
            }
            Err(error) => error.into(),
        }
    }
}
#[cfg(test)]
#[path = "volume_names_tests.rs"]
mod tests;
