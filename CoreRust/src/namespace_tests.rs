//! Namespace contracts with deterministic native-object effects. ARC/FSKit
//! construction is checked separately by the native production-adapter fixtures.
//! The fixture's objects keep a ledger, as the extension's do through ARC:
//! every lease the namespace takes and every release it makes, and each
//! file's record, which its file destroys when it goes
//! (Extension/RotorFSFileState.swift).
use super::*;
use crate::{
    file_record::{Record, RotorFSFileRecordCreate, RotorFSFileRecordDestroy},
    volume::Failure,
};
use std::{
    cell::{Cell, RefCell},
    mem::ManuallyDrop,
    ptr,
    rc::{Rc, Weak},
    sync::Arc,
};
/// The native objects' ledger on this test's thread: the leases the
/// namespace holds of each object, a release of a lease it did not hold, and
/// how many times each record went, by the serial its file was made with.
#[derive(Default)]
struct Ledger {
    leases: BTreeMap<usize, usize>,
    over_released: bool,
    records: u64,
    destroyed: BTreeMap<u64, u32>,
}
thread_local! {
    static LEDGER: RefCell<Ledger> = RefCell::default();
}
fn ledger<T>(body: impl FnOnce(&mut Ledger) -> T) -> T {
    LEDGER.with(|ledger| body(&mut ledger.borrow_mut()))
}
/// A file's Rust record, which its native file owns and destroys exactly
/// when it goes, as `RotorFSFile`'s deinit does.
struct OwnedRecord {
    record: *mut Record,
    serial: u64,
}
impl OwnedRecord {
    fn new(facts: Facts) -> Self {
        let record = RotorFSFileRecordCreate();
        // SAFETY: the record was just made and nothing else holds it.
        unsafe { (*record).data.facts = facts };
        let serial = ledger(|l| {
            l.records += 1;
            l.records
        });
        Self { record, serial }
    }
}
impl Drop for OwnedRecord {
    fn drop(&mut self) {
        ledger(|l| *l.destroyed.entry(self.serial).or_default() += 1);
        // SAFETY: the file is the record's only owner, and goes once.
        unsafe { RotorFSFileRecordDestroy(self.record) };
    }
}
#[derive(Default)]
struct Context {
    identities: RefCell<BTreeMap<u64, Weak<Native>>>,
    fail: Cell<u8>,
}
enum Native {
    Identity(Identity, *const Context),
    File(Rc<Native>, OwnedRecord),
    Item(Rc<Native>),
}
impl Native {
    fn identity(&self) -> Identity {
        match self {
            Self::Identity(i, _) => *i,
            Self::File(i, _) => i.identity(),
            Self::Item(f) => f.identity(),
        }
    }
    fn context(&self) -> *const Context {
        match self {
            Self::Identity(_, c) => *c,
            Self::File(i, _) => i.context(),
            Self::Item(f) => f.context(),
        }
    }
}
/// Hands the namespace a lease of `value`.
fn pointer(value: Rc<Native>) -> *mut c_void {
    let pointer = Rc::into_raw(value).cast_mut().cast::<c_void>();
    ledger(|l| *l.leases.entry(pointer as usize).or_default() += 1);
    pointer
}
unsafe fn keep(value: *mut c_void) -> Rc<Native> {
    // SAFETY: caller lends a live native fixture object; acquire a separate lease.
    unsafe {
        Rc::increment_strong_count(value.cast::<Native>());
        Rc::from_raw(value.cast::<Native>())
    }
}
unsafe extern "C" fn release(value: *mut c_void) {
    // A release of a lease the namespace does not hold is recorded, not
    // made: unwinding cannot leave this callback.
    let held = ledger(|l| match l.leases.get_mut(&(value as usize)) {
        Some(1) => l.leases.remove(&(value as usize)).is_some(),
        Some(count) => {
            *count -= 1;
            true
        }
        None => {
            l.over_released = true;
            false
        }
    });
    if held {
        // SAFETY: balances one previously transferred fixture lease.
        unsafe { Rc::decrement_strong_count(value.cast::<Native>()) };
    }
}
unsafe extern "C" fn lookup(
    context: *mut c_void,
    remote: u64,
    output: *mut Identity,
) -> *mut c_void {
    // SAFETY: fixture context and disjoint output live through synchronous callback.
    let context = unsafe { &*context.cast::<Context>() };
    let value = context
        .identities
        .borrow()
        .get(&remote)
        .and_then(Weak::upgrade);
    value.map_or(ptr::null_mut(), |value| {
        // SAFETY: independent initialized output, copied identity has no borrows.
        unsafe { *output = value.identity() };
        pointer(value)
    })
}
unsafe extern "C" fn native_identity(
    context: *mut c_void,
    remote: u64,
    value: Identity,
) -> *mut c_void {
    // SAFETY: fixture context lives through all namespace operations.
    let context = unsafe { &*context.cast::<Context>() };
    if context.fail.get() == 1 {
        return ptr::null_mut();
    }
    let identity = Rc::new(Native::Identity(value, ptr::from_ref(context)));
    let mut map = context.identities.borrow_mut();
    map.retain(|_, value| value.strong_count() != 0);
    map.insert(remote, Rc::downgrade(&identity));
    pointer(identity)
}
unsafe extern "C" fn forget_identity(context: *mut c_void, remote: u64) {
    // SAFETY: live fixture context, this callback cannot reenter namespace state.
    unsafe { &*context.cast::<Context>() }
        .identities
        .borrow_mut()
        .remove(&remote);
}
unsafe extern "C" fn file(identity: *mut c_void, facts: *const Facts) -> *mut c_void {
    // SAFETY: namespace retains identity and lends initialized facts until return.
    unsafe {
        let identity = keep(identity);
        if (*identity.context()).fail.get() == 2 {
            return ptr::null_mut();
        }
        pointer(Rc::new(Native::File(identity, OwnedRecord::new(*facts))))
    }
}
unsafe extern "C" fn item(file: *mut c_void) -> *mut c_void {
    // SAFETY: namespace lends retained file; item takes its independent file lease.
    unsafe {
        let file = keep(file);
        if (*file.context()).fail.get() == 3 {
            return ptr::null_mut();
        }
        pointer(Rc::new(Native::Item(file)))
    }
}
unsafe extern "C" fn record(file: *mut c_void) -> *mut Record {
    // SAFETY: record allocation remains stable within retained native file;
    // fixture serializes all mutable record access with namespace operations.
    unsafe {
        let Native::File(_, record) = &*file.cast::<Native>() else {
            panic!("file expected")
        };
        record.record
    }
}
const IO: Io = Io {
    release,
    lookup_identity: lookup,
    create_identity: native_identity,
    forget_identity,
    create_file: file,
    create_item: item,
    record,
};
fn facts(id: u64, kind: u64, links: u32) -> Facts {
    Facts {
        identity: id,
        kind: kind as u32,
        links,
        ..Facts::default()
    }
}
fn reference(file: &Rc<Native>) -> FileRef {
    FileRef {
        object: Rc::as_ptr(file).cast_mut().cast(),
        identifier: file.identity().identifier,
    }
}
/// A namespace over its own context. When it goes, the namespace goes
/// first, and the ledger must show no release of a lease it did not hold, in
/// this test so far, and no lease of this context's objects still held.
struct Fixture {
    owner: ManuallyDrop<Box<Namespace>>,
    context: Box<Context>,
}
impl Drop for Fixture {
    fn drop(&mut self) {
        // SAFETY: the namespace goes once, here, before the context it borrows.
        unsafe { ManuallyDrop::drop(&mut self.owner) };
        if std::thread::panicking() {
            return;
        }
        let context = ptr::from_ref(self.context.as_ref());
        ledger(|l| {
            assert!(
                !l.over_released,
                "a release of a lease the namespace did not hold"
            );
            let held = l
                .leases
                .keys()
                .filter(|&&object| {
                    // SAFETY: a lease the ledger still counts keeps its object alive.
                    unsafe { (*(object as *const Native)).context() == context }
                })
                .count();
            assert_eq!(held, 0, "leases the namespace kept after it went");
        });
    }
}
impl Fixture {
    fn new() -> Self {
        let context = Box::<Context>::default();
        // SAFETY: stable context/table and initialized root facts; fixture drops
        // namespace before context, and holds all accesses on this test thread.
        let owner = unsafe {
            Box::from_raw(create(
                ptr::from_ref(context.as_ref()).cast_mut().cast(),
                &IO,
                &facts(1, protocol::TLShareItemTypeDirectory as u64, 1),
                1,
            ))
        };
        Self {
            owner: ManuallyDrop::new(owner),
            context,
        }
    }
    fn root(&self) -> Rc<Native> {
        // SAFETY: namespace owns its root file throughout the fixture lifetime.
        unsafe { keep(self.owner.root.object) }
    }
    fn observe(&mut self, facts: Facts, name: &str, parent: &Rc<Native>) -> Option<Rc<Native>> {
        self.owner
            .observe(facts, name.into(), reference(parent))
            .map(|f| {
                // SAFETY: namespace retained accepted file before returning reference.
                unsafe { keep(f.object) }
            })
    }
    fn item(&mut self, file: &Rc<Native>) -> Rc<Native> {
        let item = self.owner.item(reference(file));
        assert!(!item.is_null());
        // SAFETY: namespace owns item until forget; fixture takes an external lease.
        unsafe { keep(item) }
    }
    fn forget(&mut self, item: &Rc<Native>) {
        let Native::Item(file) = item.as_ref() else {
            panic!("item expected")
        };
        // SAFETY: live retained item/file and exclusive owner, opaque values only.
        unsafe {
            forget(
                self.owner.as_mut(),
                reference(file),
                Rc::as_ptr(item).cast(),
            )
        };
    }
    fn valid_item(&self, item: &Rc<Native>) -> bool {
        let Native::Item(file) = item.as_ref() else {
            panic!("item expected")
        };
        // SAFETY: immutable owner and retained item/file for reference validation.
        unsafe {
            file_for_item(
                self.owner.as_ref(),
                reference(file),
                Rc::as_ptr(item).cast(),
            ) == reference(file).object
        }
    }
    fn move_file(
        &mut self,
        file: &Rc<Native>,
        name: &str,
        parent: &Rc<Native>,
        new: &str,
        to: &Rc<Native>,
    ) -> bool {
        // SAFETY: all objects and bounded UTF-8 slices stay live through operation.
        unsafe {
            move_file(
                self.owner.as_mut(),
                reference(file),
                name.as_bytes(),
                reference(parent),
                new.as_bytes(),
                reference(to),
            )
        }
    }
}
#[test]
fn aliases_replacement_reclaim_and_identity_reuse() {
    let mut f = Fixture::new();
    let root = f.root();
    let a = f
        .observe(
            facts(200, protocol::TLShareItemTypeFile as u64, 2),
            "a",
            &root,
        )
        .unwrap();
    let item = f.item(&a);
    let b = f
        .observe(
            facts(200, protocol::TLShareItemTypeFile as u64, 2),
            "b",
            &root,
        )
        .unwrap();
    assert!(Rc::ptr_eq(&a, &b));
    assert!(Rc::ptr_eq(&item, &f.item(&b)));
    assert!(f.owner.contains(reference(&a), "a", reference(&root)));
    assert!(f.move_file(&a, "a", &root, "b", &root));
    assert!(f.owner.contains(reference(&a), "a", reference(&root)));
    f.owner.remove_name("a", reference(&root));
    assert_eq!(f.owner.paths(reference(&a)), ["b"]);
    assert!(f.valid_item(&item));
    assert!(f.move_file(&a, "b", &root, "c", &root));
    assert_eq!(f.owner.paths(reference(&a)), ["c"]);
    let dir = f
        .observe(
            facts(300, protocol::TLShareItemTypeDirectory as u64, 3),
            "dir",
            &root,
        )
        .unwrap();
    let dir_item = f.item(&dir);
    let child = f
        .observe(
            facts(301, protocol::TLShareItemTypeFile as u64, 1),
            "child",
            &dir,
        )
        .unwrap();
    let child_item = f.item(&child);
    f.forget(&dir_item);
    assert!(!f.valid_item(&dir_item));
    assert_eq!(f.owner.paths(reference(&child)), ["dir/child"]);
    assert!(Rc::ptr_eq(
        &f.observe(
            facts(300, protocol::TLShareItemTypeDirectory as u64, 3),
            "moved",
            &root
        )
        .unwrap(),
        &dir
    ));
    assert_eq!(f.owner.paths(reference(&child)), ["moved/child"]);
    let revived = f.item(&dir);
    assert!(!Rc::ptr_eq(&revived, &dir_item));
    assert_eq!(
        revived.identity().identifier,
        dir_item.identity().identifier
    );
    let mut wrong = facts(302, protocol::TLShareItemTypeFile as u64, 1);
    wrong.parent_identity = 999;
    assert!(f.observe(wrong, "wrong", &dir).is_none());
    assert!(!f.move_file(&dir, "moved", &root, "loop", &dir));
    let replacement = f
        .observe(
            facts(400, protocol::TLShareItemTypeDirectory as u64, 2),
            "moved",
            &root,
        )
        .unwrap();
    assert!(!Rc::ptr_eq(&replacement, &dir));
    assert!(f.owner.paths(reference(&child)).is_empty());
    assert!(f.valid_item(&child_item));
    assert!(!f.owner.remote.contains_key(&300));
    let reused = f
        .observe(
            facts(300, protocol::TLShareItemTypeDirectory as u64, 2),
            "reused",
            &root,
        )
        .unwrap();
    assert!(!Rc::ptr_eq(&reused, &dir));
    assert_ne!(reused.identity().identifier, dir.identity().identifier);
    assert!(f.valid_item(&revived));
    let removed = f
        .observe(
            facts(600, protocol::TLShareItemTypeDirectory as u64, 2),
            "removed",
            &root,
        )
        .unwrap();
    let removed_item = f.item(&removed);
    f.owner.remove_name("removed", reference(&root));
    assert!(!f.owner.remote.contains_key(&600));
    let after = f
        .observe(
            facts(600, protocol::TLShareItemTypeDirectory as u64, 2),
            "after",
            &root,
        )
        .unwrap();
    assert_ne!(after.identity().identifier, removed.identity().identifier);
    assert!(f.valid_item(&removed_item));
    f.forget(&removed_item);
    f.forget(&revived);
    f.forget(&child_item);
    assert!(!f.owner.files.contains_key(&dir.identity().identifier));
    assert!(f.owner.remote.contains_key(&300));
    f.owner.retire(reference(&a));
    let again = f
        .observe(
            facts(200, protocol::TLShareItemTypeFile as u64, 2),
            "again",
            &root,
        )
        .unwrap();
    assert_ne!(again.identity().identifier, a.identity().identifier);
    assert!(f.valid_item(&item));
    let again_item = f.item(&again);
    let stable = again.identity().identifier;
    f.forget(&again_item);
    let current = f
        .observe(
            facts(200, protocol::TLShareItemTypeFile as u64, 2),
            "again",
            &root,
        )
        .unwrap();
    assert_eq!(current.identity().identifier, stable);
    let old = f
        .owner
        .identity(facts(500, protocol::TLShareItemTypeFile as u64, 1))
        .unwrap();
    let new = f
        .owner
        .identity(facts(500, protocol::TLShareItemTypeDirectory as u64, 1))
        .unwrap();
    assert_ne!(old.1.identifier, new.1.identifier);
    assert_eq!(
        f.owner
            .identity(facts(200, protocol::TLShareItemTypeFile as u64, 2))
            .unwrap()
            .1
            .identifier,
        stable
    );
}
#[test]
fn held_items_are_found_and_never_made() {
    let mut f = Fixture::new();
    let root = f.root();
    let dir = f
        .observe(
            facts(300, protocol::TLShareItemTypeDirectory as u64, 2),
            "dir",
            &root,
        )
        .unwrap();
    // A child keeps the directory's file in the namespace without an item.
    let _child = f
        .observe(
            facts(301, protocol::TLShareItemTypeFile as u64, 1),
            "child",
            &dir,
        )
        .unwrap();
    let identifier = dir.identity().identifier;
    let leases = ledger(|l| l.leases.len());
    // SAFETY: the fixture's live namespace, on its own thread.
    let held = |f: &Fixture| unsafe { super::held(f.owner.as_ref(), identifier) };
    assert!(held(&f).is_null(), "no item was made for the directory");
    assert_eq!(ledger(|l| l.leases.len()), leases, "looking makes nothing");
    let item = f.item(&dir);
    assert_eq!(held(&f), Rc::as_ptr(&item).cast_mut().cast());
    // An item the kernel reclaimed is gone, and stays gone while the
    // namespace still knows its file.
    f.forget(&item);
    assert!(f.owner.files.contains_key(&identifier));
    assert!(held(&f).is_null());
}
/// A directory `id` on the share named `name` in `parent`, observed, with
/// an item, as an armed directory has.
fn directory(
    f: &mut Fixture,
    id: u64,
    name: &str,
    parent: &Rc<Native>,
) -> (Rc<Native>, Rc<Native>) {
    let file = f
        .observe(
            facts(id, protocol::TLShareItemTypeDirectory as u64, 2),
            name,
            parent,
        )
        .unwrap();
    let item = f.item(&file);
    (file, item)
}
fn id(file: &Rc<Native>) -> u64 {
    file.identity().identifier
}
/// Of `asked`, those the subtrees `roots` cover, each a directory's
/// identity on the share and a name in it.
fn covered(f: &Fixture, asked: &[u64], roots: &[(u64, &str)], insensitive: bool) -> BTreeSet<u64> {
    let roots: Vec<(u64, String)> = roots
        .iter()
        .map(|&(remote, name)| (remote, name.to_owned()))
        .collect();
    // SAFETY: the fixture's live namespace, on its own thread.
    unsafe { super::below(f.owner.as_ref(), asked.to_vec(), &roots, insensitive) }
}
/// A subtree, a directory P and a name N in it, covers the directory the
/// namespace holds at P/N, itself and every directory below it, and P
/// itself, but no other directory in P; one whose P the namespace does not
/// hold covers nothing. On a case-sensitive share N matches byte for byte;
/// on a case-insensitive one, ignoring ASCII case.
#[test]
fn a_subtree_covers_what_the_namespace_holds_at_its_name() {
    let mut f = Fixture::new();
    let root = f.root();
    // a (10) / sub (11) / deep (12), a / other (13), and e (20) / g (21),
    // under the root (1).
    let (a, _a) = directory(&mut f, 10, "a", &root);
    let (sub, _sub) = directory(&mut f, 11, "sub", &a);
    let (deep, _deep) = directory(&mut f, 12, "deep", &sub);
    let (other, _other) = directory(&mut f, 13, "other", &a);
    let (e, _e) = directory(&mut f, 20, "e", &root);
    let (g, _g) = directory(&mut f, 21, "g", &e);
    let asked = [&a, &sub, &deep, &other, &e, &g].map(id);
    for insensitive in [false, true] {
        let covered = |roots: &[(u64, &str)]| covered(&f, &asked, roots, insensitive);
        assert_eq!(
            covered(&[(10, "sub")]),
            BTreeSet::from([id(&a), id(&sub), id(&deep)]),
            "insensitive {insensitive}"
        );
        assert_eq!(
            covered(&[(99, "sub")]),
            BTreeSet::new(),
            "insensitive {insensitive}"
        );
        assert_eq!(
            covered(&[(1, "a")]),
            BTreeSet::from([id(&a), id(&sub), id(&deep), id(&other)]),
            "insensitive {insensitive}"
        );
        assert_eq!(
            covered(&[(11, "deep"), (20, "g"), (10, "other")]),
            [&a, &sub, &deep, &other, &e, &g].map(id).into(),
            "insensitive {insensitive}"
        );
    }
    assert_eq!(
        covered(&f, &asked, &[(10, "SUB")], false),
        BTreeSet::from([id(&a)]),
        "case-sensitive"
    );
    assert_eq!(
        covered(&f, &asked, &[(10, "SuB")], true),
        BTreeSet::from([id(&a), id(&sub), id(&deep)]),
        "case-insensitive"
    );
}
/// A subtree covers its directory P, alone, when the namespace holds
/// nothing at N, since P's kernel entry for N may be stale all the same:
/// at a name P never held, at one the namespace stopped holding there, and
/// in a P that holds no name at all. P is among those asked about only
/// when it is armed.
#[test]
fn a_subtree_covers_its_directory_whatever_it_holds_at_the_name() {
    let mut f = Fixture::new();
    let root = f.root();
    // a (10) / sub (11) / deep (12), and a / other (13), under the root (1).
    let (a, _a) = directory(&mut f, 10, "a", &root);
    let (sub, _sub) = directory(&mut f, 11, "sub", &a);
    let (deep, _deep) = directory(&mut f, 12, "deep", &sub);
    let (other, _other) = directory(&mut f, 13, "other", &a);
    let asked = [&a, &sub, &deep, &other].map(id);
    for insensitive in [false, true] {
        assert_eq!(
            covered(&f, &asked, &[(10, "gone")], insensitive),
            BTreeSet::from([id(&a)]),
            "a name a never held, insensitive {insensitive}"
        );
        assert_eq!(
            covered(&f, &asked, &[(12, "x")], insensitive),
            BTreeSet::from([id(&deep)]),
            "a directory that holds no name, insensitive {insensitive}"
        );
        assert_eq!(
            covered(&f, &asked[1..], &[(10, "gone")], insensitive),
            BTreeSet::new(),
            "a not asked about, insensitive {insensitive}"
        );
    }
    // The share answered that other is gone from a.
    f.owner.remove_name("other", reference(&a));
    let asked = [&a, &sub, &deep].map(id);
    for insensitive in [false, true] {
        assert_eq!(
            covered(&f, &asked, &[(10, "other")], insensitive),
            BTreeSet::from([id(&a)]),
            "a name a no longer holds, insensitive {insensitive}"
        );
    }
}
/// Of the items the kernel holds, those at a name where something went away
/// on the share: the item held at P/N, matched byte for byte, in another
/// ASCII case on a case-insensitive share, and canonically equivalent on
/// either, a directory as well as a file; for no name, every item held in
/// P; not a file the namespace knows without an item, not one at the same
/// name in another directory, not P itself, and nothing in a P the
/// namespace does not hold.
#[test]
fn the_items_held_where_something_went_away_are_found() {
    let mut f = Fixture::new();
    let root = f.root();
    let file_facts = |id| facts(id, protocol::TLShareItemTypeFile as u64, 1);
    // a (10) / file (11), bare (12), the NFD r\u{e9}sum\u{e9} (13); and
    // b (20) / file (21), under the root (1).
    let (a, _a) = directory(&mut f, 10, "a", &root);
    let file = f.observe(file_facts(11), "file", &a).unwrap();
    let _file = f.item(&file);
    let _bare = f.observe(file_facts(12), "bare", &a).unwrap();
    let resume = f
        .observe(file_facts(13), "re\u{301}sume\u{301}", &a)
        .unwrap();
    let _resume = f.item(&resume);
    let (b, _b) = directory(&mut f, 20, "b", &root);
    let other = f.observe(file_facts(21), "file", &b).unwrap();
    let _other = f.item(&other);
    let found = |roots: &[(u64, &str)], insensitive: bool| -> BTreeSet<u64> {
        let roots: Vec<(u64, String)> = roots
            .iter()
            .map(|&(remote, name)| (remote, name.to_owned()))
            .collect();
        // SAFETY: the fixture's live namespace, on its own thread.
        unsafe { super::held_at(f.owner.as_ref(), &roots, insensitive) }
    };
    for insensitive in [false, true] {
        for (roots, expected, case) in [
            (&[(10, "file")][..], BTreeSet::from([id(&file)]), "a file"),
            (&[(1, "a")], BTreeSet::from([id(&a)]), "a directory"),
            (
                &[(10, "r\u{e9}sum\u{e9}")],
                BTreeSet::from([id(&resume)]),
                "an NFC name for a held NFD one",
            ),
            (
                &[(10, "file"), (20, "file")],
                BTreeSet::from([id(&file), id(&other)]),
                "one name in two directories",
            ),
            (&[(10, "bare")], BTreeSet::new(), "a file with no item"),
            (
                &[(10, "")],
                BTreeSet::from([id(&file), id(&resume)]),
                "every item held in a, where more went away than the share names",
            ),
            (&[(10, "missing")], BTreeSet::new(), "a name a never held"),
            (&[(99, "file")], BTreeSet::new(), "a directory not held"),
        ] {
            assert_eq!(
                found(roots, insensitive),
                expected,
                "{case}, insensitive {insensitive}"
            );
        }
    }
    assert_eq!(
        found(&[(10, "FILE")], false),
        BTreeSet::new(),
        "case-sensitive"
    );
    assert_eq!(
        found(&[(10, "FILE")], true),
        BTreeSet::from([id(&file)]),
        "case-insensitive"
    );
}
/// A subtree's name matches a name held in its directory as the server
/// compares names: canonically equivalent spellings match on either kind of
/// share, and different cases, not only ASCII ones, on a case-insensitive
/// share, with one leading byte-order mark dropped as the namespace drops it.
/// A name that matches no held name covers its directory alone, whatever
/// names the directory holds, and each subtree in a directory is matched on
/// its own. A held name matches whether its directory is asked about or
/// is above one that is.
#[test]
fn a_subtree_name_matches_as_the_server_compares_names() {
    let mut f = Fixture::new();
    let root = f.root();
    // a (10) / sub (11) / deep (12), a / other (13), and, in e (20), g (21),
    // na\u{ef}ve (22), the NFD r\u{e9}sum\u{e9} (23) / drafts (24), the
    // KELVIN SIGN \u{212a} (25), \u{df} (26) and bom (27), held as the
    // namespace holds \u{feff}bom, under the root (1).
    let (a, _a) = directory(&mut f, 10, "a", &root);
    let (sub, _sub) = directory(&mut f, 11, "sub", &a);
    let (deep, _deep) = directory(&mut f, 12, "deep", &sub);
    let (other, _other) = directory(&mut f, 13, "other", &a);
    let (e, _e) = directory(&mut f, 20, "e", &root);
    let (g, _g) = directory(&mut f, 21, "g", &e);
    let (naive, _naive) = directory(&mut f, 22, "na\u{ef}ve", &e);
    let (resume, _resume) = directory(&mut f, 23, "re\u{301}sume\u{301}", &e);
    let (drafts, _drafts) = directory(&mut f, 24, "drafts", &resume);
    let (kelvin, _kelvin) = directory(&mut f, 25, "\u{212a}", &e);
    let (sharp, _sharp) = directory(&mut f, 26, "\u{df}", &e);
    let (bom, _bom) = directory(&mut f, 27, "bom", &e);
    let asked = [
        &a, &sub, &deep, &other, &e, &g, &naive, &resume, &drafts, &kelvin, &sharp, &bom,
    ]
    .map(id);
    let at = |held: &[&Rc<Native>]| -> BTreeSet<u64> {
        held.iter().map(|file| id(file)).chain([id(&e)]).collect()
    };
    for insensitive in [false, true] {
        for (roots, expected, case) in [
            (
                &[(20, "r\u{e9}sum\u{e9}")][..],
                at(&[&resume, &drafts]),
                "an NFC name for a held NFD one",
            ),
            (&[(20, "K")], at(&[&kelvin]), "a canonical singleton"),
            (
                &[(20, "\u{feff}bom")],
                at(&[&bom]),
                "a leading byte-order mark",
            ),
            (
                &[(10, "caf\u{e9}")],
                BTreeSet::from([id(&a)]),
                "a name a holds none like",
            ),
            (&[(20, "x")], at(&[]), "an ASCII name beside others"),
            (
                &[(20, "na\u{ef}ve"), (20, "x")],
                at(&[&naive]),
                "a matched name beside an unmatched one",
            ),
            (
                &[(13, "\u{e9}")],
                BTreeSet::from([id(&other)]),
                "a directory that holds no name",
            ),
        ] {
            assert_eq!(
                covered(&f, &asked, roots, insensitive),
                expected,
                "{case}, insensitive {insensitive}"
            );
        }
        assert_eq!(
            covered(&f, &[id(&drafts)], &[(20, "r\u{e9}sum\u{e9}")], insensitive),
            BTreeSet::from([id(&drafts)]),
            "a held name whose directory holds one asked about, insensitive {insensitive}"
        );
    }
    for (roots, expected, case) in [
        (
            &[(20, "NA\u{cf}VE")][..],
            at(&[&naive]),
            "a case that is not ASCII",
        ),
        (
            &[(20, "NA\u{ef}VE")],
            at(&[&naive]),
            "ASCII case beside a name that is not ASCII",
        ),
        (&[(20, "k")], at(&[&kelvin]), "a case fold to ASCII"),
        (&[(20, "SS")], at(&[&sharp]), "a full case fold"),
        (
            &[(20, "R\u{c9}SUM\u{c9}")],
            at(&[&resume, &drafts]),
            "another case and form",
        ),
    ] {
        assert_eq!(covered(&f, &asked, roots, true), expected, "{case}");
        assert_eq!(
            covered(&f, &asked, roots, false),
            at(&[]),
            "{case}, case-sensitive"
        );
    }
}
/// A call compares by CoreFoundation at most COMPARISONS pairs of a
/// subtree's name and a name held in its directory, one of them not all
/// ASCII, the held one's directory asked about or above one that is: a
/// directory whose names would take more is covered whole, with everything
/// below it, the share's root too. A held name whose directory is neither,
/// even one that holds names, a pair of ASCII names, and a name that is
/// ASCII once its leading byte-order mark is dropped, against ASCII names,
/// take none.
#[test]
fn a_directory_whose_names_would_take_too_many_comparisons_is_covered_whole() {
    const HELD: usize = 63;
    let mut f = Fixture::new();
    let root = f.root();
    // a (10) / sub (11), HELD directories whose names are not ASCII, and b
    // (20), which holds COMPARISONS + 1 directories whose names are ASCII,
    // under the root (1).
    let (a, _a) = directory(&mut f, 10, "a", &root);
    let (sub, _sub) = directory(&mut f, 11, "sub", &a);
    let held: Vec<_> = (0..HELD as u64)
        .map(|n| directory(&mut f, 100 + n, &format!("\u{e9}{n}"), &root))
        .collect();
    let (b, _b) = directory(&mut f, 20, "b", &root);
    let ascii: Vec<_> = (0..COMPARISONS as u64 + 1)
        .map(|n| directory(&mut f, 1000 + n, &format!("d{n}"), &b))
        .collect();
    let asked: Vec<u64> = [&a, &sub]
        .into_iter()
        .chain(held.iter().map(|(file, _)| file))
        .map(id)
        .collect();
    // Each name that is not ASCII and matches none is compared with each
    // held name in the root asked about or above one that is: a's and the
    // HELD ones, not b's, so exactly COMPARISONS of them take all there are.
    let per = HELD + 1;
    assert_eq!(COMPARISONS % per, 0);
    let roots = |count: usize| -> Vec<(u64, String)> {
        (0..count).map(|n| (1, format!("\u{e8}{n}"))).collect()
    };
    let covered = |asked: &[u64], roots: &[(u64, String)]| {
        let roots: Vec<(u64, &str)> = roots.iter().map(|(p, n)| (*p, n.as_str())).collect();
        covered(&f, asked, &roots, true)
    };
    assert_eq!(covered(&asked, &roots(COMPARISONS / per)), BTreeSet::new());
    assert_eq!(
        covered(&asked, &roots(COMPARISONS / per + 1)),
        asked.iter().copied().collect(),
        "more comparisons cover the root and everything below it"
    );
    assert_eq!(
        covered(&asked[..2], &roots(COMPARISONS / per + 1)),
        BTreeSet::new(),
        "held names neither asked about nor above one that is take none"
    );
    let asked: Vec<u64> = [&b]
        .into_iter()
        .chain(ascii.iter().map(|(file, _)| file))
        .map(id)
        .collect();
    assert_eq!(
        covered(&asked, &[(20, "gone".to_owned())]),
        BTreeSet::from([id(&b)]),
        "an ASCII name against ASCII names takes none"
    );
    assert_eq!(
        covered(&asked, &[(20, "\u{feff}d0".to_owned())]),
        BTreeSet::from([id(&b), id(&ascii[0].0)]),
        "a name led by a byte-order mark, which is dropped first, takes none"
    );
}
/// An ASCII name that matches none takes one comparison by CoreFoundation
/// for each held name not all ASCII in its directory, asked about or above
/// one that is: exactly COMPARISONS of them fit, and one more covers the
/// directory whole, on either kind of share. A held name that is neither
/// takes none.
#[test]
fn an_ascii_name_is_compared_with_each_held_name_that_is_not() {
    let mut f = Fixture::new();
    let root = f.root();
    // b (20), which holds COMPARISONS + 1 directories whose names are not
    // ASCII, under the root (1).
    let (b, _b) = directory(&mut f, 20, "b", &root);
    let held: Vec<_> = (0..COMPARISONS as u64 + 1)
        .map(|n| directory(&mut f, 1000 + n, &format!("\u{e9}{n}"), &b))
        .collect();
    let all: Vec<u64> = held.iter().map(|(file, _)| id(file)).collect();
    for insensitive in [false, true] {
        assert_eq!(
            covered(&f, &all[..COMPARISONS], &[(20, "tmp")], insensitive),
            BTreeSet::new(),
            "COMPARISONS asked about, insensitive {insensitive}"
        );
        assert_eq!(
            covered(&f, &all, &[(20, "tmp")], insensitive),
            all.iter().copied().collect(),
            "one more, insensitive {insensitive}"
        );
    }
}
/// One call's comparisons by CoreFoundation count for all its directories:
/// a directory whose names fit alone but not after an earlier one's is
/// covered whole, and the earlier one is not.
#[test]
fn the_comparisons_count_across_directories() {
    const FIRST: usize = COMPARISONS * 3 / 4;
    const SECOND: usize = COMPARISONS / 2;
    let mut f = Fixture::new();
    let root = f.root();
    // c (30), which holds FIRST directories whose names are not ASCII, and
    // d (40), which holds SECOND, under the root (1). The namespace names c
    // before d, so the call compares c's names first.
    let (c, _c) = directory(&mut f, 30, "c", &root);
    let first: Vec<_> = (0..FIRST as u64)
        .map(|n| directory(&mut f, 1000 + n, &format!("\u{e9}{n}"), &c))
        .collect();
    let (d, _d) = directory(&mut f, 40, "d", &root);
    let second: Vec<_> = (0..SECOND as u64)
        .map(|n| directory(&mut f, 2000 + n, &format!("\u{e9}{n}"), &d))
        .collect();
    let first: Vec<u64> = first.iter().map(|(file, _)| id(file)).collect();
    let second: Vec<u64> = second.iter().map(|(file, _)| id(file)).collect();
    let asked: Vec<u64> = first.iter().chain(&second).copied().collect();
    for insensitive in [false, true] {
        for roots in [&[(30, "tmp")][..], &[(40, "tmp")]] {
            assert_eq!(
                covered(&f, &asked, roots, insensitive),
                BTreeSet::new(),
                "{roots:?} alone, insensitive {insensitive}"
            );
        }
        assert_eq!(
            covered(&f, &asked, &[(30, "tmp"), (40, "tmp")], insensitive),
            second.iter().copied().collect(),
            "both, insensitive {insensitive}"
        );
    }
}
/// A directory the namespace cannot place is covered by any subtree: one
/// with no name of its own or under one with none, or past the most
/// ancestors a walk follows that no earlier walk in the call visited.
#[test]
fn a_subtree_covers_the_directories_the_namespace_cannot_place() {
    let mut f = Fixture::new();
    let root = f.root();
    // a (10) / b (11) / c (12) and e (20) / g (21), under the root (1).
    let (a, _a) = directory(&mut f, 10, "a", &root);
    let (b, _b) = directory(&mut f, 11, "b", &a);
    let (c, _c) = directory(&mut f, 12, "c", &b);
    let (e, _e) = directory(&mut f, 20, "e", &root);
    let (g, _g) = directory(&mut f, 21, "g", &e);
    let asked = [&a, &b, &c, &e, &g].map(id);
    let nowhere = [(99, "x")];
    assert_eq!(covered(&f, &asked, &nowhere, false), BTreeSet::new());
    // A directory that lost its name, and every one under it, cannot be
    // placed.
    f.owner.retire(reference(&b));
    assert_eq!(
        covered(&f, &asked, &nowhere, false),
        BTreeSet::from([id(&b), id(&c)])
    );
    assert_eq!(
        covered(&f, &asked, &[(20, "g")], false),
        BTreeSet::from([id(&b), id(&c), id(&e), id(&g)])
    );
    // A walk follows at most DEPTH ancestors.
    let mut chain = vec![directory(&mut f, 100, "100", &root)];
    for identity in 101..100 + DEPTH as u64 + 2 {
        let parent = Rc::clone(&chain.last().unwrap().0);
        chain.push(directory(&mut f, identity, &identity.to_string(), &parent));
    }
    let deepest = |f: &Fixture, skip: usize| {
        covered(f, &[id(&chain[chain.len() - 1 - skip].0)], &nowhere, false)
    };
    assert_eq!(
        deepest(&f, 1),
        BTreeSet::new(),
        "DEPTH ancestors below the root"
    );
    assert_eq!(deepest(&f, 0).len(), 1, "one more");
    // One call visits each ancestor once, and DEPTH counts those a walk had
    // not visited: once a shallow directory's walk has reached the root, the
    // deepest one's stops at the first ancestor that walk visited, and is
    // placed.
    let shallow = id(&chain[1].0);
    let deep = id(&chain[chain.len() - 1].0);
    assert_eq!(
        covered(&f, &[shallow, deep], &nowhere, false),
        BTreeSet::new(),
        "the deepest one is placed too"
    );
}
#[test]
fn retirement_prunes_only_unpinned_ancestry() {
    let mut f = Fixture::new();
    let root = f.root();
    for keeper in (0..3).cycle().take(96) {
        let ancestor = f
            .observe(
                facts(2, protocol::TLShareItemTypeDirectory as u64, 4),
                "ancestor",
                &root,
            )
            .unwrap();
        let left = f
            .observe(
                facts(3, protocol::TLShareItemTypeDirectory as u64, 2),
                "left",
                &ancestor,
            )
            .unwrap();
        let right = f
            .observe(
                facts(4, protocol::TLShareItemTypeDirectory as u64, 2),
                "right",
                &ancestor,
            )
            .unwrap();
        let ancestor_item = f.item(&ancestor);
        let left_item = f.item(&left);
        let right_item = f.item(&right);
        let child = f
            .observe(
                facts(5, protocol::TLShareItemTypeFile as u64, 3),
                "child",
                &left,
            )
            .unwrap();
        assert!(Rc::ptr_eq(
            &f.observe(
                facts(5, protocol::TLShareItemTypeFile as u64, 3),
                "alias",
                &left
            )
            .unwrap(),
            &child
        ));
        assert!(Rc::ptr_eq(
            &f.observe(
                facts(5, protocol::TLShareItemTypeFile as u64, 3),
                "child",
                &right
            )
            .unwrap(),
            &child
        ));
        let child_item = f.item(&child);
        let sibling = if keeper == 1 {
            let file = f
                .observe(
                    facts(6, protocol::TLShareItemTypeFile as u64, 1),
                    "sibling",
                    &right,
                )
                .unwrap();
            Some(f.item(&file))
        } else {
            None
        };
        f.forget(&ancestor_item);
        f.forget(&left_item);
        if keeper != 2 {
            f.forget(&right_item);
        }
        assert_eq!(f.owner.paths(reference(&child)).len(), 3);
        f.owner.retire(reference(&child));
        assert!(f.owner.paths(reference(&child)).is_empty());
        assert!(!f.owner.remote.contains_key(&5));
        assert!(f.valid_item(&child_item));
        assert!(!f.owner.remote.contains_key(&3));
        if keeper != 0 {
            assert_eq!(f.owner.paths(reference(&right)), ["ancestor/right"]);
            assert!(f.owner.remote.contains_key(&2));
            assert!(f.owner.remote.contains_key(&4));
        }
        if let Some(sibling) = sibling {
            let Native::Item(file) = sibling.as_ref() else {
                unreachable!()
            };
            assert_eq!(f.owner.paths(reference(file)), ["ancestor/right/sibling"]);
            f.forget(&sibling);
        } else if keeper == 2 {
            assert!(f.valid_item(&right_item));
            f.forget(&right_item);
        }
        assert!(!f.owner.remote.contains_key(&2));
        assert!(!f.owner.remote.contains_key(&4));
        assert!(!f.owner.children.contains_key(&1));
        assert_eq!(f.owner.files.len(), 2);
        f.forget(&child_item);
        assert_eq!(f.owner.files.len(), 1);
    }
}
#[test]
fn stale_references_foreign_owners_deep_paths_and_byte_bounds() {
    let mut f = Fixture::new();
    let root = f.root();
    let mut other = Fixture::new();
    let other_root = other.root();
    let old = f
        .observe(
            facts(2, protocol::TLShareItemTypeFile as u64, 1),
            "a",
            &root,
        )
        .unwrap();
    let item = f.item(&old);
    f.forget(&item);
    let current = f
        .observe(
            facts(2, protocol::TLShareItemTypeFile as u64, 1),
            "b",
            &root,
        )
        .unwrap();
    assert!(!Rc::ptr_eq(&old, &current));
    assert_eq!(old.identity().identifier, current.identity().identifier);
    let current_item = f.item(&current);
    f.owner.retire(reference(&old));
    // SAFETY: retained stale reference and immutable path/facts; operation rejects ownership before mutation.
    unsafe {
        remove_path(f.owner.as_mut(), b"b".as_ptr(), 1, reference(&old));
        assert!(!update(
            f.owner.as_mut(),
            &facts(2, protocol::TLShareItemTypeFile as u64, 1),
            reference(&old)
        ));
    }
    f.forget(&item);
    assert!(f.owner.paths(reference(&old)).is_empty());
    assert!(!f.valid_item(&item));
    assert!(f.valid_item(&current_item));
    assert_eq!(f.owner.paths(reference(&current)), ["b"]);
    assert!(
        f.observe(
            facts(3, protocol::TLShareItemTypeFile as u64, 1),
            "foreign",
            &other_root
        )
        .is_none()
    );
    assert!(
        !other
            .owner
            .contains(reference(&current), "b", reference(&root))
    );
    // SAFETY: live unrelated owner and retained foreign reference; rejected before record mutation.
    unsafe {
        assert!(!update(
            other.owner.as_mut(),
            &facts(2, protocol::TLShareItemTypeFile as u64, 1),
            reference(&current)
        ));
    }
    f.forget(&current_item);
    assert_eq!(f.owner.files.len(), 1);
    let mut parent = Rc::clone(&root);
    let mut first = None;
    for depth in 0..1024 {
        let next = f
            .observe(
                facts(100 + depth, protocol::TLShareItemTypeDirectory as u64, 2),
                "a",
                &parent,
            )
            .unwrap();
        if first.is_none() {
            // SAFETY: fixture owns the native record exclusively at this point.
            unsafe { (*record(reference(&next).object)).data.handle = 42 };
            first = Some(Rc::clone(&next));
        }
        parent = next;
    }
    let first = first.unwrap();
    assert!(!f.move_file(&first, "a", &root, "loop", &parent));
    let leaf = f
        .observe(
            facts(2000, protocol::TLShareItemTypeFile as u64, 1),
            "z",
            &parent,
        )
        .unwrap();
    assert_eq!(f.owner.paths(reference(&leaf))[0].len(), 2049);
    let leaf_item = f.item(&leaf);
    f.forget(&leaf_item);
    assert_eq!(f.owner.files.len(), 2);
    assert_eq!(f.owner.paths(reference(&first)), ["a"]);
    // SAFETY: serialized fixture clears the remaining handle before reclaim.
    unsafe { (*record(reference(&first).object)).data.handle = 0 };
    let first_item = f.item(&first);
    f.forget(&first_item);
    assert_eq!(f.owner.files.len(), 1);
    let component = "é".repeat(127);
    let mut parent = root;
    for depth in 0..16 {
        parent = f
            .observe(
                facts(3000 + depth, protocol::TLShareItemTypeDirectory as u64, 2),
                &component,
                &parent,
            )
            .unwrap();
    }
    assert_eq!(f.owner.paths(reference(&parent))[0].len(), 4079);
    let long = f
        .observe(
            facts(4000, protocol::TLShareItemTypeFile as u64, 1),
            "abcdefghijklmnopq",
            &parent,
        )
        .unwrap();
    assert!(f.owner.paths(reference(&long)).is_empty());
    assert!(!f.move_file(&long, "abcdefghijklmnopq", &parent, "..", &f.root()));
}

#[test]
fn construction_failures_exhaustion_and_metadata_boundaries() {
    let context = Box::<Context>::default();
    for failed in 1..=3 {
        context.fail.set(failed);
        // SAFETY: live context/table/facts; constructor faults return null before publication.
        let owner = unsafe {
            create(
                ptr::from_ref(context.as_ref()).cast_mut().cast(),
                &IO,
                &facts(1, protocol::TLShareItemTypeDirectory as u64, 1),
                1,
            )
        };
        assert!(owner.is_null());
        assert!(
            context
                .identities
                .borrow()
                .values()
                .all(|w| w.upgrade().is_none())
        );
    }
    let mut f = Fixture::new();
    let root = f.root();
    f.context.fail.set(2);
    assert!(
        f.observe(
            facts(2, protocol::TLShareItemTypeFile as u64, 1),
            "x",
            &root
        )
        .is_none()
    );
    assert!(!f.owner.remote.contains_key(&2));
    f.context.fail.set(0);
    assert!(
        f.observe(
            facts(2, protocol::TLShareItemTypeFile as u64, 1),
            "x",
            &root
        )
        .is_some()
    );
    context.fail.set(0);
    // SAFETY: fixture retains context beyond owner and all initialized input/table borrows.
    let mut owner = unsafe {
        Box::from_raw(create(
            ptr::from_ref(context.as_ref()).cast_mut().cast(),
            &IO,
            &facts(1, protocol::TLShareItemTypeDirectory as u64, 1),
            u64::MAX - 1,
        ))
    };
    let parent = owner.root;
    let child = Facts {
        identity: 2,
        parent_identity: 1,
        size: 123,
        allocated: 456,
        kind: protocol::TLShareItemTypeFile as u32,
        mode: 0o640,
        uid: 501,
        gid: 20,
        links: 1,
        modified_seconds: -1234567,
        modified_nanoseconds: 987654321,
    };
    // SAFETY: rejected sizes/null inputs must be checked before dereferencing;
    // every valid request below lends real initialized bytes, facts and owners.
    unsafe {
        assert!(
            observe(
                owner.as_mut(),
                &child,
                ptr::without_provenance(1),
                usize::MAX,
                parent
            )
            .is_null()
        );
        assert!(observe(owner.as_mut(), &child, ptr::null(), 1, parent).is_null());
        for bytes in [
            &b".."[..],
            &b"a/b"[..],
            &b"/\xcc\x81"[..],
            &b"a\0b"[..],
            &[255][..],
        ] {
            assert!(observe(owner.as_mut(), &child, bytes.as_ptr(), bytes.len(), parent).is_null());
        }
        let child_pointer = observe(owner.as_mut(), &child, b"x".as_ptr(), 1, parent);
        assert!(!child_pointer.is_null());
        let escaped = keep(child_pointer);
        let reference = reference(&escaped);
        assert_eq!(reference.identifier, u64::MAX);
        let actual = (*record(child_pointer)).data.facts;
        assert_eq!(
            (
                actual.parent_identity,
                actual.size,
                actual.allocated,
                actual.kind,
                actual.mode,
                actual.uid,
                actual.gid,
                actual.links,
                actual.modified_seconds,
                actual.modified_nanoseconds
            ),
            (
                1,
                123,
                456,
                protocol::TLShareItemTypeFile as u32,
                0o640,
                501,
                20,
                1,
                -1234567,
                987654321
            )
        );
        let updated = Facts { size: 789, ..child };
        assert!(update(owner.as_mut(), &updated, reference));
        assert_eq!((*record(child_pointer)).data.facts.size, 789);
        let other = Facts {
            identity: 3,
            ..child
        };
        assert!(observe(owner.as_mut(), &other, b"y".as_ptr(), 1, parent).is_null());
        assert!(identity(owner.as_mut(), &other).is_none());
        assert_eq!(
            observe(owner.as_mut(), &child, b"x".as_ptr(), 1, parent),
            child_pointer
        );
        assert!(contains(
            owner.as_ref(),
            reference,
            b"x".as_ptr(),
            1,
            parent
        ));
        remove_path(
            owner.as_mut(),
            ptr::without_provenance(1),
            usize::MAX,
            reference,
        );
        assert_eq!(known(owner.as_ref(), 2), child_pointer);
        drop(owner);
        assert_eq!(escaped.identity().identifier, u64::MAX);
        assert_eq!((*record(child_pointer)).data.facts.identity, 2);
    }
}
#[test]
fn listing_identities_have_only_their_actual_object_lifetime() {
    let mut f = Fixture::new();
    let root = f.root();
    let pinned = f
        .observe(
            facts(2, protocol::TLShareItemTypeFile as u64, 1),
            "pinned",
            &root,
        )
        .unwrap();
    let _item = f.item(&pinned);
    let stable = pinned.identity().identifier;
    let mut entries = Vec::new();
    for batch in 0..200 {
        entries = (0..128)
            .map(|index| {
                f.owner
                    .identity(facts(
                        1000 + batch * 128 + index,
                        protocol::TLShareItemTypeFile as u64,
                        1,
                    ))
                    .unwrap()
                    .0
            })
            .collect();
    }
    assert!(
        f.context
            .identities
            .borrow()
            .values()
            .filter(|w| w.strong_count() != 0)
            .count()
            < 4096
    );
    assert_eq!(
        f.observe(
            facts(2, protocol::TLShareItemTypeFile as u64, 1),
            "pinned",
            &root
        )
        .unwrap()
        .identity()
        .identifier,
        stable
    );
    assert_eq!(entries.len(), 128);
    drop(entries);
    let identity = f
        .owner
        .identity(facts(900000, protocol::TLShareItemTypeFile as u64, 1))
        .unwrap();
    let weak = f.context.identities.borrow().get(&900000).unwrap().clone();
    assert_eq!(
        f.owner
            .identity(facts(900000, protocol::TLShareItemTypeFile as u64, 1))
            .unwrap()
            .1
            .identifier,
        identity.1.identifier
    );
    assert!(weak.upgrade().is_some());
    drop(identity);
    assert!(weak.upgrade().is_none());
}
/// The serial of the record `file` owns.
fn serial(file: &Rc<Native>) -> u64 {
    let Native::File(_, record) = file.as_ref() else {
        panic!("file expected")
    };
    record.serial
}
/// How many times the record with `serial` went.
fn destroyed(serial: u64) -> u32 {
    ledger(|l| l.destroyed.get(&serial).copied().unwrap_or(0))
}
/// Has `file`'s record hold `failure`, as a failed write leaves it.
fn hold(file: &Rc<Native>, failure: &Arc<Failure>) {
    let file = Rc::as_ptr(file).cast_mut().cast();
    // SAFETY: the test holds the file, and no namespace call runs.
    unsafe { (*record(file)).set_failure(Some(Arc::clone(failure))) };
}
#[test]
fn a_file_record_goes_exactly_once_with_its_last_native_lease() {
    let failure = Arc::new(Failure::new(libc::ENOSPC));
    let mut f = Fixture::new();
    let root = f.root();
    let root_serial = serial(&root);
    hold(&root, &failure);
    // A file named twice, with an item; a directory with a child and the
    // child's item; and a file the namespace alone holds.
    let a = f
        .observe(
            facts(200, protocol::TLShareItemTypeFile as u64, 2),
            "a",
            &root,
        )
        .unwrap();
    let alias = f
        .observe(
            facts(200, protocol::TLShareItemTypeFile as u64, 2),
            "b",
            &root,
        )
        .unwrap();
    assert!(Rc::ptr_eq(&a, &alias));
    let a_item = f.item(&a);
    let dir = f
        .observe(
            facts(300, protocol::TLShareItemTypeDirectory as u64, 2),
            "dir",
            &root,
        )
        .unwrap();
    let child = f
        .observe(
            facts(301, protocol::TLShareItemTypeFile as u64, 1),
            "child",
            &dir,
        )
        .unwrap();
    let child_item = f.item(&child);
    let named = f
        .observe(
            facts(400, protocol::TLShareItemTypeFile as u64, 1),
            "named",
            &root,
        )
        .unwrap();
    for file in [&a, &dir, &child, &named] {
        hold(file, &failure);
    }
    let serials = [&a, &dir, &child, &named].map(serial);
    let [a_serial, dir_serial, child_serial, named_serial] = serials;
    drop((a, alias, dir, child, named));
    assert!(serials.iter().all(|s| destroyed(*s) == 0));
    assert_eq!(Arc::strong_count(&failure), 6);

    // A name removed while another names the file, then the last name
    // while an item holds it: the file stays until the item goes.
    f.owner.remove_name("a", reference(&root));
    f.owner.remove_name("b", reference(&root));
    assert_eq!(destroyed(a_serial), 0);
    f.forget(&a_item);
    assert_eq!(destroyed(a_serial), 0);
    drop(a_item);
    assert_eq!(destroyed(a_serial), 1);

    // A file the namespace alone holds goes with its name.
    f.owner.remove_name("named", reference(&root));
    assert_eq!(destroyed(named_serial), 1);

    // A directory replaced under its name stays while its child's name
    // pins it, and goes with that name; the child stays with its item.
    let replacement = f
        .observe(
            facts(500, protocol::TLShareItemTypeDirectory as u64, 2),
            "dir",
            &root,
        )
        .unwrap();
    let replacement_serial = serial(&replacement);
    drop(replacement);
    assert_eq!(destroyed(dir_serial), 0);
    let Native::Item(child) = child_item.as_ref() else {
        unreachable!()
    };
    let child = Rc::clone(child);
    f.owner.retire(reference(&child));
    assert_eq!((destroyed(dir_serial), destroyed(child_serial)), (1, 0));
    f.forget(&child_item);
    drop((child_item, child));
    assert_eq!(destroyed(child_serial), 1);
    assert_eq!(Arc::strong_count(&failure), 2);

    // The namespace's end releases every lease it still holds, the root's
    // among them, and each record goes once.
    drop(f);
    assert_eq!(destroyed(root_serial), 0);
    drop(root);
    for serial in [
        root_serial,
        a_serial,
        dir_serial,
        child_serial,
        named_serial,
        replacement_serial,
    ] {
        assert_eq!(destroyed(serial), 1, "record {serial}");
    }
    ledger(|l| {
        assert!(!l.over_released);
        assert!(l.leases.is_empty());
        assert!(l.destroyed.values().all(|count| *count == 1));
    });
    assert_eq!(Arc::strong_count(&failure), 1);
}
