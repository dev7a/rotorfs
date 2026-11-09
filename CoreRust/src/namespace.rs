//! Namespace policy and ownership. Only ARC weak references, native record
//! projection and FSKit object construction remain behind the copied adapter.
use crate::{file_state::Object, protocol};
use std::{
    collections::{BTreeMap, BTreeSet},
    ffi::{CStr, CString, c_void},
};

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Facts {
    pub(crate) identity: u64,
    pub(crate) parent_identity: u64,
    pub(crate) size: u64,
    pub(crate) allocated: u64,
    pub(crate) kind: u32,
    pub(crate) mode: u32,
    pub(crate) uid: u32,
    pub(crate) gid: u32,
    pub(crate) links: u32,
    pub(crate) modified_seconds: i64,
    pub(crate) modified_nanoseconds: i32,
}
#[repr(C)]
#[derive(Clone, Copy, Default, PartialEq, Eq)]
pub struct FileRef {
    pub(crate) object: *mut c_void,
    pub(crate) identifier: u64,
}
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Identity {
    identifier: u64,
    kind: u32,
}
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Io {
    release: unsafe extern "C" fn(*mut c_void),
    lookup_identity: unsafe extern "C" fn(*mut c_void, u64, *mut Identity) -> *mut c_void,
    create_identity: unsafe extern "C" fn(*mut c_void, u64, Identity) -> *mut c_void,
    forget_identity: unsafe extern "C" fn(*mut c_void, u64),
    create_file: unsafe extern "C" fn(*mut c_void, *const Facts) -> *mut c_void,
    create_item: unsafe extern "C" fn(*mut c_void) -> *mut c_void,
    record: unsafe extern "C" fn(*mut c_void) -> *mut crate::file_record::Record,
}

core_layout! {
    RotorFSFileFacts(Facts): size 72, align 8 {
        identity: 0,
        parentIdentity = parent_identity: 8,
        size: 16,
        allocated: 24,
        type = kind: 32,
        mode: 36,
        uid: 40,
        gid: 44,
        links: 48,
        modifiedSeconds = modified_seconds: 56,
        modifiedNanoseconds = modified_nanoseconds: 64,
    }
    RotorFSFileRef(FileRef): size 16, align 8 {
        object: 0,
        identifier: 8,
    }
    RotorFSFileIdentity(Identity): size 16, align 8 {
        identifier: 0,
        type = kind: 8,
    }
    RotorFSNamespaceIO(Io): size 56, align 8 {
        release: 0,
        lookupIdentity = lookup_identity: 8,
        createIdentity = create_identity: 16,
        forgetIdentity = forget_identity: 24,
        createFile = create_file: 32,
        createItem = create_item: 40,
        record: 48,
    }
}

/// The most ancestors a walk up the names follows: one-byte names and their
/// separators fill a share path (TLShareMaximumPathBytes) with this many.
const DEPTH: usize = protocol::TLShareMaximumPathBytes as usize / 2;
/// The most comparisons by CoreFoundation, about a microsecond each, that
/// one Namespace::below makes, so they add about a quarter of a millisecond
/// at most to its hold of the volume's condition. A directory whose names
/// would take more is covered whole instead, with everything below it.
const COMPARISONS: usize = 256;

/// Whether `name` and `held` spell the same name by the server's rule
/// (filesystem::names_match): canonically equivalent spellings match, and
/// so does any case on a case-insensitive share.
fn same_name(name: &CStr, held: &str, insensitive: bool) -> bool {
    CString::new(held).is_ok_and(|held| crate::filesystem::names_match(name, &held, !insensitive))
}

/// Of `held`, each directory's names as (name, file), the files whose name
/// matches one of the names `lost` in the same directory, as the server
/// compares names: on a share `insensitive` to case, ASCII names ignoring
/// ASCII case, and by CoreFoundation each pair where either is not all
/// ASCII (same_name), so canonically equivalent spellings match on either
/// kind of share; and the directories whose names would take the call past
/// COMPARISONS comparisons by CoreFoundation, which it compares no further.
/// A name `held` repeats byte for byte from `lost` is the caller's to find.
fn matching(
    lost: &BTreeMap<u64, Vec<&str>>,
    held: &BTreeMap<u64, Vec<(&str, u64)>>,
    insensitive: bool,
) -> (BTreeSet<u64>, BTreeSet<u64>) {
    let (mut found, mut whole) = (BTreeSet::new(), BTreeSet::new());
    let mut comparisons = 0;
    for (&parent, held) in held {
        let mut left = lost[&parent].clone();
        if insensitive && left.iter().any(|name| name.is_ascii()) {
            // Each ASCII name left, folded to lower case, against each held
            // ASCII name folded once.
            let mut folded: BTreeMap<String, bool> = left
                .iter()
                .filter(|name| name.is_ascii())
                .map(|name| (name.to_ascii_lowercase(), false))
                .collect();
            for &(name, file) in held.iter().filter(|(name, _)| name.is_ascii()) {
                if let Some(matched) = folded.get_mut(&name.to_ascii_lowercase()) {
                    found.insert(file);
                    *matched = true;
                }
            }
            left.retain(|name| !(name.is_ascii() && folded[&name.to_ascii_lowercase()]));
        }
        // By CoreFoundation, each pair where either spelling is not all
        // ASCII.
        let others = held.iter().filter(|(name, _)| !name.is_ascii()).count();
        let needed: usize = left
            .iter()
            .map(|name| if name.is_ascii() { others } else { held.len() })
            .sum();
        if comparisons + needed > COMPARISONS {
            whole.insert(parent);
            continue;
        }
        comparisons += needed;
        for name in left {
            let ascii = name.is_ascii();
            let Ok(name) = CString::new(name) else {
                continue;
            };
            for &(held, file) in held {
                if !(ascii && held.is_ascii()) && same_name(&name, held, insensitive) {
                    found.insert(file);
                }
            }
        }
    }
    (found, whole)
}

#[derive(Clone)]
struct Name {
    parent: u64,
    file: u64,
    name: String,
}
pub struct Namespace {
    context: *mut c_void,
    io: Io,
    next: Option<u64>,
    root: FileRef,
    files: BTreeMap<u64, Object>,
    remote: BTreeMap<u64, u64>,
    items: BTreeMap<u64, Object>,
    children: BTreeMap<u64, BTreeMap<String, Name>>,
    names: BTreeMap<u64, Vec<Name>>,
}
impl Namespace {
    fn owned(&self, pointer: *mut c_void) -> Option<Object> {
        (!pointer.is_null()).then(|| Object {
            pointer,
            release: self.io.release,
        })
    }
    fn reference(&self, identifier: u64) -> Option<FileRef> {
        self.files.get(&identifier).map(|f| FileRef {
            object: f.pointer,
            identifier,
        })
    }
    fn owns(&self, file: FileRef) -> bool {
        self.reference(file.identifier) == Some(file)
    }
    fn facts(&self, file: FileRef) -> (Facts, u64) {
        // SAFETY: graph retains file; owner getter cannot reenter. The shared
        // volume condition protects this Rust allocation; only a copy escapes.
        let data = unsafe { (*(self.io.record)(file.object)).data };
        (data.facts, data.handle)
    }
    fn identity(&mut self, facts: Facts) -> Option<(Object, Identity)> {
        let mut value = Identity::default();
        // SAFETY: native context outlives owner; callback transfers +1 if found.
        let pointer =
            unsafe { (self.io.lookup_identity)(self.context, facts.identity, &mut value) };
        if let Some(object) = self.owned(pointer) {
            if value.kind == facts.kind {
                return Some((object, value));
            }
            if let Some(old) = self
                .remote
                .get(&facts.identity)
                .and_then(|id| self.reference(*id))
            {
                self.retire(old);
            }
            drop(object);
        }
        let identifier = self.next?;
        self.next = identifier.checked_add(1);
        value = Identity {
            identifier,
            kind: facts.kind,
        };
        // SAFETY: synchronous platform constructor stores weakly and returns +1.
        let pointer = unsafe { (self.io.create_identity)(self.context, facts.identity, value) };
        self.owned(pointer).map(|object| (object, value))
    }
    fn new_file(&mut self, facts: Facts) -> Option<FileRef> {
        let (identity, value) = self.identity(facts)?;
        // SAFETY: borrowed identity stays retained; constructor retains it and
        // copies facts, returning a separately owned native record.
        let pointer = unsafe { (self.io.create_file)(identity.pointer, &facts) };
        let file = self.owned(pointer)?;
        let reference = FileRef {
            object: pointer,
            identifier: value.identifier,
        };
        self.files.insert(value.identifier, file);
        self.remote.insert(facts.identity, value.identifier);
        Some(reference)
    }
    fn item(&mut self, file: FileRef) -> *mut c_void {
        if !self.owns(file) {
            return std::ptr::null_mut();
        }
        if let Some(item) = self.items.get(&file.identifier) {
            return item.pointer;
        }
        // SAFETY: graph retains file; native item constructor retains it too.
        let pointer = unsafe { (self.io.create_item)(file.object) };
        if let Some(item) = self.owned(pointer) {
            self.items.insert(file.identifier, item);
        }
        pointer
    }
    fn parent(&self, file: FileRef) -> Option<FileRef> {
        if !self.owns(file) {
            return None;
        }
        if file == self.root {
            return Some(file);
        }
        self.names
            .get(&file.identifier)?
            .first()
            .and_then(|n| self.reference(n.parent))
    }
    fn would_cycle(&self, file: FileRef, parent: FileRef) -> bool {
        let mut seen = BTreeSet::new();
        let mut cursor = Some(parent);
        while let Some(at) = cursor {
            if at == file || !seen.insert(at.identifier) {
                return true;
            }
            if at == self.root {
                break;
            }
            cursor = self.parent(at);
        }
        false
    }
    fn unlink(&mut self, name: &Name) {
        if let Some(children) = self.children.get_mut(&name.parent) {
            children.remove(&name.name);
            if children.is_empty() {
                self.children.remove(&name.parent);
            }
        }
        if let Some(names) = self.names.get_mut(&name.file) {
            names.retain(|n| n.parent != name.parent || n.name != name.name);
            if names.is_empty() {
                self.names.remove(&name.file);
            }
        }
    }
    fn retire_if_unaliased(&mut self, identifier: u64) {
        if self.names.contains_key(&identifier) {
            return;
        }
        if let Some(file) = self.reference(identifier) {
            let (facts, _) = self.facts(file);
            if facts.kind as u64 == protocol::TLShareItemTypeDirectory as u64 || facts.links <= 1 {
                self.retire(file);
            }
        }
    }
    fn attach(&mut self, file: FileRef, name: String, parent: FileRef) {
        let previous = self
            .children
            .get(&parent.identifier)
            .and_then(|c| c.get(&name))
            .cloned();
        if let Some(previous) = previous {
            if previous.file == file.identifier {
                return;
            }
            self.unlink(&previous);
            self.retire_if_unaliased(previous.file);
        }
        let entry = Name {
            parent: parent.identifier,
            file: file.identifier,
            name,
        };
        self.children
            .entry(parent.identifier)
            .or_default()
            .insert(entry.name.clone(), entry.clone());
        self.names.entry(file.identifier).or_default().push(entry);
    }
    fn observe(&mut self, facts: Facts, name: String, parent: FileRef) -> Option<FileRef> {
        if !self.owns(parent) {
            return None;
        }
        if facts.parent_identity != 0 && facts.parent_identity != self.facts(parent).0.identity {
            return None;
        }
        let mut file = self
            .remote
            .get(&facts.identity)
            .and_then(|id| self.reference(*id));
        if let Some(old) = file
            && self.facts(old).0.kind != facts.kind
        {
            self.retire(old);
            file = None;
        }
        let file = file.or_else(|| self.new_file(facts))?;
        if self.would_cycle(file, parent) {
            return None;
        }
        // SAFETY: graph retains file; shared condition protects its Rust record.
        unsafe { (*(self.io.record)(file.object)).data.facts = facts };
        let mut old_parents = Vec::new();
        if facts.kind as u64 == protocol::TLShareItemTypeDirectory as u64 || facts.links == 1 {
            for old in self
                .names
                .get(&file.identifier)
                .cloned()
                .unwrap_or_default()
            {
                if old.parent != parent.identifier || old.name != name {
                    old_parents.push(old.parent);
                    self.unlink(&old);
                }
            }
        }
        self.attach(file, name, parent);
        self.prune(old_parents);
        Some(file)
    }
    fn retire(&mut self, file: FileRef) {
        if file == self.root || !self.owns(file) {
            return;
        }
        let mut parents = Vec::new();
        for name in self
            .names
            .get(&file.identifier)
            .cloned()
            .unwrap_or_default()
        {
            parents.push(name.parent);
            self.unlink(&name);
        }
        let remote = self.facts(file).0.identity;
        if self.remote.get(&remote) == Some(&file.identifier) {
            self.remote.remove(&remote);
            // SAFETY: remove only the native weak association, not a strong owner.
            unsafe { (self.io.forget_identity)(self.context, remote) };
        }
        self.prune(parents);
    }
    fn prune(&mut self, mut pending: Vec<u64>) {
        // Iterative release avoids consuming stack for deep reclaimed ancestry.
        while let Some(identifier) = pending.pop() {
            let Some(file) = self.reference(identifier) else {
                continue;
            };
            if file == self.root
                || self.items.contains_key(&identifier)
                || self.children.contains_key(&identifier)
                || self.facts(file).1 != 0
            {
                continue;
            }
            for name in self.names.get(&identifier).cloned().unwrap_or_default() {
                pending.push(name.parent);
                self.unlink(&name);
            }
            let remote = self.facts(file).0.identity;
            if self.remote.get(&remote) == Some(&identifier) {
                self.remote.remove(&remote);
            }
            self.files.remove(&identifier);
        }
    }
    fn contains(&self, file: FileRef, name: &str, parent: FileRef) -> bool {
        self.owns(file)
            && self.owns(parent)
            && self
                .children
                .get(&parent.identifier)
                .and_then(|c| c.get(name))
                .is_some_and(|n| n.file == file.identifier)
    }
    fn remove_name(&mut self, name: &str, parent: FileRef) {
        if !self.owns(parent) {
            return;
        }
        let Some(entry) = self
            .children
            .get(&parent.identifier)
            .and_then(|c| c.get(name))
            .cloned()
        else {
            return;
        };
        self.unlink(&entry);
        self.retire_if_unaliased(entry.file);
        self.prune(vec![parent.identifier, entry.file]);
    }
    /// Of `files`, by identifier, those a subtree of `roots` covers, each
    /// root a directory's identity on the share, P, and the name N in it at
    /// which a directory moved away, went away or was replaced: P itself,
    /// whose entry for N may be stale even once the namespace no longer
    /// holds N there; a file the namespace holds at P/N, and every file it
    /// names below one; and a file whose names it cannot follow up to the
    /// root (a file without a name, an ancestor it no longer holds or that
    /// has no name, or a walk past DEPTH ancestors it had not visited). A P
    /// the namespace does not hold covers nothing. N, with one leading
    /// byte-order mark dropped as the namespace drops it from the names it
    /// holds, matches a name held in P as the server compares names: byte
    /// for byte; when the share is `insensitive` to case and both are
    /// ASCII, ignoring ASCII case; and when either is not all ASCII, by
    /// CoreFoundation (filesystem::names_match), so canonically equivalent
    /// spellings match on either kind of share. One lookup in P finds N
    /// byte for byte. Past that, N is compared only with the names of
    /// `files` and of all their ancestors, among them every held name whose
    /// match can cover one of `files`, so the call never reads every name P
    /// holds and its work grows with `files` and their depth, not with P. A
    /// P whose names would take the call past COMPARISONS by CoreFoundation
    /// is covered with every file below it instead. Each ancestor is visited
    /// once to gather those names and once to place `files`, with no request
    /// and no call into the native volume.
    fn below(&self, files: Vec<u64>, roots: &[(u64, String)], insensitive: bool) -> BTreeSet<u64> {
        // The files covered with everything below them, and the names gone
        // from each directory the namespace holds that it does not hold
        // there byte for byte.
        let mut marked = BTreeSet::new();
        let mut lost: BTreeMap<u64, Vec<&str>> = BTreeMap::new();
        for (remote, name) in roots {
            let Some(&parent) = self.remote.get(remote) else {
                continue;
            };
            let name = name.strip_prefix('\u{feff}').unwrap_or(name);
            let left = lost.entry(parent).or_default();
            match self
                .children
                .get(&parent)
                .map(|children| children.get(name))
            {
                Some(Some(child)) => {
                    marked.insert(child.file);
                }
                Some(None) => left.push(name),
                // A directory that holds no name covers itself alone.
                None => {}
            }
        }
        // The names, in each directory with names left, of `files` and of
        // every ancestor of theirs, each visited once.
        let mut held: BTreeMap<u64, Vec<(&str, u64)>> = BTreeMap::new();
        if lost.values().any(|left| !left.is_empty()) {
            let mut seen = BTreeSet::new();
            for &file in &files {
                let mut at = file;
                while seen.insert(at) {
                    let names = self.names.get(&at).map_or(&[][..], Vec::as_slice);
                    for name in names {
                        if lost.get(&name.parent).is_some_and(|left| !left.is_empty()) {
                            held.entry(name.parent).or_default().push((&name.name, at));
                        }
                    }
                    match names.first() {
                        Some(name) => at = name.parent,
                        None => break,
                    }
                }
            }
        }
        let (found, whole) = matching(&lost, &held, insensitive);
        marked.extend(found);
        marked.extend(whole);
        // Each ancestor visited: whether it is marked, below a mark, or not
        // followed up to the root.
        let mut covered: BTreeMap<u64, bool> = BTreeMap::new();
        let mut parent_covered = |mut at: u64| {
            let mut chain = Vec::new();
            let covers = loop {
                if let Some(&covers) = covered.get(&at) {
                    break covers;
                }
                if marked.contains(&at) {
                    chain.push(at);
                    break true;
                }
                if at == self.root.identifier {
                    chain.push(at);
                    break false;
                }
                if self.reference(at).is_none() || chain.len() == DEPTH {
                    break true;
                }
                chain.push(at);
                match self.names.get(&at).and_then(|names| names.first()) {
                    Some(name) => at = name.parent,
                    None => break true,
                }
            };
            for ancestor in chain {
                covered.insert(ancestor, covers);
            }
            covers
        };
        files
            .into_iter()
            .filter(|file| {
                lost.contains_key(file)
                    || marked.contains(file)
                    || self
                        .names
                        .get(file)
                        .and_then(|names| names.first())
                        .is_none_or(|name| parent_covered(name.parent))
            })
            .collect()
    }
    /// Of the items the kernel holds, those the namespace holds at a name
    /// of `roots`, each a directory's identity on the share, P, and the name
    /// N in it at which an item went away on the share, matched as below
    /// matches it: one lookup in P finds N byte for byte, and past that N is
    /// compared with the names in P of the items the kernel holds, so the
    /// call never reads every name P holds. An empty N, where more went
    /// away than the share names, names every item the kernel holds in P. A
    /// P the namespace does not hold names nothing, and one whose names
    /// would take the call past COMPARISONS by CoreFoundation only what it
    /// matched without them.
    fn held_at(&self, roots: &[(u64, String)], insensitive: bool) -> BTreeSet<u64> {
        let mut found = BTreeSet::new();
        let mut lost: BTreeMap<u64, Vec<&str>> = BTreeMap::new();
        for (remote, name) in roots {
            let Some(&parent) = self.remote.get(remote) else {
                continue;
            };
            if name.is_empty() {
                found.extend(
                    self.children
                        .get(&parent)
                        .into_iter()
                        .flat_map(BTreeMap::values)
                        .map(|child| child.file),
                );
                continue;
            }
            let name = name.strip_prefix('\u{feff}').unwrap_or(name);
            match self
                .children
                .get(&parent)
                .map(|children| children.get(name))
            {
                Some(Some(child)) => {
                    found.insert(child.file);
                }
                Some(None) => lost.entry(parent).or_default().push(name),
                None => {}
            }
        }
        if !lost.is_empty() {
            let mut held: BTreeMap<u64, Vec<(&str, u64)>> = BTreeMap::new();
            for &file in self.items.keys() {
                for name in self.names.get(&file).map_or(&[][..], Vec::as_slice) {
                    if lost.contains_key(&name.parent) {
                        held.entry(name.parent)
                            .or_default()
                            .push((&name.name, file));
                    }
                }
            }
            found.extend(matching(&lost, &held, insensitive).0);
        }
        found.retain(|file| *file != self.root.identifier && self.items.contains_key(file));
        found
    }
    pub(crate) fn paths(&self, file: FileRef) -> Vec<String> {
        if !self.owns(file) {
            return Vec::new();
        }
        if file == self.root {
            return vec![String::new()];
        }
        let mut paths = Vec::new();
        for name in self.names.get(&file.identifier).into_iter().flatten() {
            let mut parts = vec![name.name.as_str()];
            let mut bytes = name.name.len();
            let mut parent = name.parent;
            let mut seen = BTreeSet::from([file.identifier]);
            while parent != self.root.identifier && seen.insert(parent) {
                let Some(ancestor) = self.names.get(&parent).and_then(|n| n.first()) else {
                    break;
                };
                bytes += 1 + ancestor.name.len();
                if bytes > protocol::TLShareMaximumPathBytes as usize {
                    break;
                }
                parts.push(&ancestor.name);
                parent = ancestor.parent;
            }
            if parent == self.root.identifier && bytes <= protocol::TLShareMaximumPathBytes as usize
            {
                parts.reverse();
                paths.push(parts.join("/"));
            }
        }
        paths
    }
}

unsafe fn component<'a>(bytes: *const u8, length: usize) -> Option<&'a str> {
    if bytes.is_null() || length == 0 || length > protocol::NAME_MAX as usize {
        return None;
    }
    // SAFETY: caller supplies length readable bytes; bound checked before borrow.
    let bytes = unsafe { std::slice::from_raw_parts(bytes, length) };
    let value = std::str::from_utf8(bytes).ok()?;
    valid_component(value).then_some(value)
}
pub(crate) fn valid_component(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= protocol::NAME_MAX as usize
        && value != "."
        && value != ".."
        && !value.as_bytes().contains(&0)
        && !value.contains('/')
}
pub(crate) unsafe fn create(
    context: *mut c_void,
    io: *const Io,
    facts: *const Facts,
    root_id: u64,
) -> *mut Namespace {
    let mut owner = Box::new(Namespace {
        context,
        // SAFETY: readable callback table copied for lifetime of owner.
        io: unsafe { *io },
        next: Some(root_id),
        root: FileRef::default(),
        files: BTreeMap::new(),
        remote: BTreeMap::new(),
        items: BTreeMap::new(),
        children: BTreeMap::new(),
        names: BTreeMap::new(),
    });
    // SAFETY: caller provides initialized root facts for this call.
    let Some(root) = owner.new_file(unsafe { *facts }) else {
        return std::ptr::null_mut();
    };
    owner.root = root;
    if owner.item(root).is_null() {
        return std::ptr::null_mut();
    }
    Box::into_raw(owner)
}
/// Whether this is the volume's root: the one item a failed session still
/// answers attributes for.
pub(crate) unsafe fn is_root(owner: *const Namespace, file: FileRef) -> bool {
    // SAFETY: serialized live owner; the root is fixed at creation.
    unsafe { &*owner }.root == file
}
pub(crate) unsafe fn root(owner: *const Namespace) -> *mut c_void {
    // SAFETY: serialized live owner; root item retained for entire lifetime.
    let owner = unsafe { &*owner };
    owner.items[&owner.root.identifier].pointer
}
pub(crate) unsafe fn files(
    owner: *const Namespace,
    context: *mut c_void,
    emit: unsafe extern "C" fn(*mut c_void, *mut c_void),
) {
    // SAFETY: serialized owner; callback retains each object, without reentry.
    for file in unsafe { &*owner }.files.values() {
        // SAFETY: graph retains file through synchronous output callback.
        unsafe { emit(context, file.pointer) };
    }
}
pub(crate) unsafe fn known(owner: *const Namespace, remote: u64) -> *mut c_void {
    // SAFETY: serialized live owner.
    let owner = unsafe { &*owner };
    owner
        .remote
        .get(&remote)
        .and_then(|id| owner.reference(*id))
        .map_or(std::ptr::null_mut(), |f| f.object)
}
/// The FSKit item the namespace holds for `identifier`, or null. Unlike
/// item_for_file it never makes one, so an item the kernel reclaimed stays
/// gone.
pub(crate) unsafe fn held(owner: *const Namespace, identifier: u64) -> *mut c_void {
    // SAFETY: serialized live owner.
    unsafe { &*owner }
        .items
        .get(&identifier)
        .map_or(std::ptr::null_mut(), |item| item.pointer)
}
/// Of `files`, by identifier, those the subtrees `roots` cover, each a
/// directory's identity on the share and a name in it, matched by the
/// share's case rule, or whose names the namespace cannot follow up to the
/// root (Namespace::below).
pub(crate) unsafe fn below(
    owner: *const Namespace,
    files: Vec<u64>,
    roots: &[(u64, String)],
    insensitive: bool,
) -> BTreeSet<u64> {
    // SAFETY: serialized live owner.
    unsafe { &*owner }.below(files, roots, insensitive)
}
/// Of the items the kernel holds, those the namespace holds at a name of
/// `roots`, each a directory's identity on the share and a name in it at
/// which an item went away, matched by the share's case rule
/// (Namespace::held_at).
pub(crate) unsafe fn held_at(
    owner: *const Namespace,
    roots: &[(u64, String)],
    insensitive: bool,
) -> BTreeSet<u64> {
    // SAFETY: serialized live owner.
    unsafe { &*owner }.held_at(roots, insensitive)
}
pub(crate) unsafe fn file_for_item(
    owner: *const Namespace,
    file: FileRef,
    item: *const c_void,
) -> *mut c_void {
    // SAFETY: serialized owner; opaque native pointers compared only.
    let owner = unsafe { &*owner };
    if owner.owns(file)
        && owner
            .items
            .get(&file.identifier)
            .is_some_and(|i| i.pointer.cast_const() == item)
    {
        file.object
    } else {
        std::ptr::null_mut()
    }
}
pub(crate) unsafe fn item_for_file(owner: *mut Namespace, file: FileRef) -> *mut c_void {
    // SAFETY: exclusively serialized owner, borrowed file stays live.
    unsafe { &mut *owner }.item(file)
}
/// The identity the namespace chose for `facts`' remote item, and its
/// identifier, or None when it has none to give.
pub(crate) unsafe fn identity(owner: *mut Namespace, facts: *const Facts) -> Option<(Object, u64)> {
    // SAFETY: owner exclusive, facts initialized for the duration of the call.
    let (identity, value) = unsafe { &mut *owner }.identity(unsafe { *facts })?;
    Some((identity, value.identifier))
}
pub(crate) unsafe fn observe(
    owner: *mut Namespace,
    facts: *const Facts,
    bytes: *const u8,
    length: usize,
    parent: FileRef,
) -> *mut c_void {
    // SAFETY: bounded borrowed name, copied before owner mutation.
    let Some(name) = (unsafe { component(bytes, length) }).map(str::to_owned) else {
        return std::ptr::null_mut();
    };
    // SAFETY: exclusively serialized owner and initialized facts input.
    unsafe { &mut *owner }
        .observe(unsafe { *facts }, name, parent)
        .map_or(std::ptr::null_mut(), |f| f.object)
}
pub(crate) unsafe fn update(owner: *mut Namespace, facts: *const Facts, file: FileRef) -> bool {
    // SAFETY: exclusive live owner and borrowed initialized facts.
    let owner = unsafe { &mut *owner };
    // SAFETY: facts readable for this call.
    let facts = unsafe { *facts };
    if !owner.owns(file) {
        return false;
    }
    let old = owner.facts(file).0;
    if old.identity != facts.identity || old.kind != facts.kind {
        owner.retire(file);
        return false;
    }
    // SAFETY: retained file, synchronous fact copy, no reentry.
    unsafe { (*(owner.io.record)(file.object)).data.facts = facts };
    true
}
pub(crate) unsafe fn parent(owner: *const Namespace, file: FileRef) -> *mut c_void {
    // SAFETY: serialized live owner.
    unsafe { &*owner }
        .parent(file)
        .map_or(std::ptr::null_mut(), |f| f.object)
}
pub(crate) unsafe fn contains(
    owner: *const Namespace,
    file: FileRef,
    bytes: *const u8,
    length: usize,
    parent: FileRef,
) -> bool {
    // SAFETY: bounded name borrowed until return.
    let Some(name) = (unsafe { component(bytes, length) }) else {
        return false;
    };
    // SAFETY: serialized owner, opaque references compared before access.
    unsafe { &*owner }.contains(file, name, parent)
}
pub(crate) unsafe fn named(
    owner: *const Namespace,
    bytes: *const u8,
    length: usize,
    parent: FileRef,
) -> *mut c_void {
    // SAFETY: bounded name borrowed until return.
    let Some(name) = (unsafe { component(bytes, length) }) else {
        return std::ptr::null_mut();
    };
    // SAFETY: serialized owner.
    let owner = unsafe { &*owner };
    if !owner.owns(parent) {
        return std::ptr::null_mut();
    }
    owner
        .children
        .get(&parent.identifier)
        .and_then(|c| c.get(name))
        .and_then(|n| owner.reference(n.file))
        .map_or(std::ptr::null_mut(), |f| f.object)
}
type EmitBytes = unsafe extern "C" fn(*mut c_void, *const u8, usize);
pub(crate) unsafe fn names(
    owner: *const Namespace,
    file: FileRef,
    context: *mut c_void,
    emit: EmitBytes,
) {
    // SAFETY: serialized live owner, callback only copies bytes.
    let owner = unsafe { &*owner };
    if !owner.owns(file) {
        return;
    }
    for name in owner
        .children
        .get(&file.identifier)
        .into_iter()
        .flat_map(|c| c.keys())
    {
        // SAFETY: names retained by graph through non-reentrant callback.
        unsafe { emit(context, name.as_ptr(), name.len()) };
    }
}
pub(crate) unsafe fn remove_path(
    owner: *mut Namespace,
    bytes: *const u8,
    length: usize,
    file: FileRef,
) {
    if bytes.is_null() || length == 0 || length > protocol::TLShareMaximumPathBytes as usize {
        return;
    }
    // SAFETY: bounded initialized bytes borrowed for this call.
    let Ok(path) = std::str::from_utf8(unsafe { std::slice::from_raw_parts(bytes, length) }) else {
        return;
    };
    // SAFETY: exclusively serialized owner.
    let owner = unsafe { &mut *owner };
    if !owner.owns(file) {
        return;
    }
    for name in owner
        .names
        .get(&file.identifier)
        .cloned()
        .unwrap_or_default()
    {
        let Some(parent) = owner.reference(name.parent) else {
            continue;
        };
        if let Some(mut candidate) = owner.paths(parent).into_iter().next() {
            if !candidate.is_empty() {
                candidate.push('/')
            }
            candidate.push_str(&name.name);
            if candidate == path {
                owner.remove_name(&name.name, parent);
            }
        }
    }
}
pub(crate) unsafe fn remove_name(
    owner: *mut Namespace,
    bytes: *const u8,
    length: usize,
    parent: FileRef,
) {
    // SAFETY: bounded input copied before owner mutation.
    let Some(name) = (unsafe { component(bytes, length) }).map(str::to_owned) else {
        return;
    };
    // SAFETY: exclusive live owner.
    unsafe { &mut *owner }.remove_name(&name, parent);
}
pub(crate) unsafe fn move_file(
    owner: *mut Namespace,
    file: FileRef,
    name: &[u8],
    parent: FileRef,
    new_name: &[u8],
    new_parent: FileRef,
) -> bool {
    // SAFETY: borrowed bounded names copied before owner mutation.
    let Some(name) = (unsafe { component(name.as_ptr(), name.len()) }).map(str::to_owned) else {
        return false;
    };
    // SAFETY: second bounded name is readable for new_length bytes.
    let Some(new_name) =
        (unsafe { component(new_name.as_ptr(), new_name.len()) }).map(str::to_owned)
    else {
        return false;
    };
    // SAFETY: exclusively serialized owner.
    let owner = unsafe { &mut *owner };
    if !owner.owns(new_parent)
        || !owner.contains(file, &name, parent)
        || owner.would_cycle(file, new_parent)
    {
        return false;
    }
    if owner.contains(file, &new_name, new_parent) {
        return true;
    }
    let old = owner.children[&parent.identifier][&name].clone();
    owner.attach(file, new_name, new_parent);
    owner.unlink(&old);
    owner.prune(vec![parent.identifier]);
    true
}
pub(crate) unsafe fn retire(owner: *mut Namespace, file: FileRef) {
    // SAFETY: exclusively serialized live owner.
    unsafe { &mut *owner }.retire(file);
}
pub(crate) unsafe fn forget(owner: *mut Namespace, file: FileRef, item: *const c_void) {
    // SAFETY: exclusively serialized owner; opaque item pointer compared only.
    let owner = unsafe { &mut *owner };
    if file == owner.root
        || !owner.owns(file)
        || !owner
            .items
            .get(&file.identifier)
            .is_some_and(|i| i.pointer.cast_const() == item)
    {
        return;
    }
    owner.items.remove(&file.identifier);
    owner.prune(vec![file.identifier]);
}

#[cfg(test)]
#[path = "namespace_tests.rs"]
mod tests;
