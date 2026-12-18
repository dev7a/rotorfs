//! IOKit as the link watcher's tests see it (link_watch.rs). A test binary
//! that includes this module defines the IOKit calls the watcher makes, so
//! the static linker binds the watcher's calls to these definitions and no
//! test reaches the I/O Registry. The library's tests include it, and so
//! does the reader session binary (tests/reader_session).
//!
//! The made-up registry holds RDMA interfaces, each a name and a RID, which
//! a test adds, and peer interfaces, which exist only while a test ends one.
//! A peer that ends fences every lane on its device, and the library's tests
//! run in parallel in one process, so each test adds names and RIDs of its
//! own: one that another thread added fails the test that adds it again.
//! The watcher's terminated notification is recorded when the watcher
//! starts. `end` makes a peer interface with a RID, or with none, and
//! delivers its termination to that notification's callback on the calling
//! thread, as IOKit delivers it on the watcher's queue; it returns once the
//! callback has, with the number of references the callback was handed and
//! did not release. `end_when_armed` ends one as the notification is added,
//! before the watcher first reads its iterator, which then holds it.
//! CoreFoundation is the real one: property keys arrive as CFStrings and
//! RIDs leave as CFNumbers.
//!
//! The binary also defines the unified log's _os_log_impl, which the Rust
//! core's log writer calls (oslog.rs): it checks the writer's one format and
//! argument buffer and keeps each line, with the thread that wrote it, which
//! `logged` and `logged_by` return, instead of logging it. The watcher
//! writes lines, and in the library's tests the Agent's relay does too
//! (relay.rs).
use std::{
    cell::RefCell,
    collections::HashMap,
    ffi::{CStr, CString, c_char, c_int, c_void},
    ptr,
    sync::{Mutex, PoisonError},
    thread::{self, ThreadId},
};

type Object = u32;
type Matched = unsafe extern "C" fn(*mut c_void, Object);

/// What a made-up object is: an iterator and the references it has still to
/// hand over, a peer interface and its RID, or an RDMA interface by its
/// index among the registry's.
enum Entry {
    Iterator(Vec<Object>),
    Peer(Option<i64>),
    Interface(usize),
}
/// The watcher's notification as it asked for it.
#[derive(Clone)]
pub(crate) struct Notification {
    pub(crate) kind: CString,
    pub(crate) class: CString,
    /// Whether a dispatch queue was set on its port before it was added.
    pub(crate) queued: bool,
    /// Whether its iterator has been read to its end, which arms it.
    pub(crate) drained: bool,
    callback: Matched,
    context: usize,
    iterator: Object,
}
#[derive(Default)]
struct Model {
    next: Object,
    objects: HashMap<Object, Entry>,
    /// Each RDMA interface's name and RID, and the thread that added it.
    interfaces: Vec<(Vec<u8>, i64, ThreadId)>,
    queued: bool,
    notification: Option<Notification>,
    /// The RIDs of the peers that end as the notification is added.
    armed: Vec<Option<i64>>,
}
static MODEL: Mutex<Option<Model>> = Mutex::new(None);
/// Serializes deliveries, so each test's callback runs alone.
static DELIVERY: Mutex<()> = Mutex::new(());
thread_local! {
    /// The references handed out on this thread since its delivery began.
    static HANDED: RefCell<Vec<Object>> = const { RefCell::new(Vec::new()) };
}
fn model<R>(call: impl FnOnce(&mut Model) -> R) -> R {
    let mut model = MODEL.lock().unwrap_or_else(PoisonError::into_inner);
    call(model.get_or_insert_with(Model::default))
}
impl Model {
    /// A new reference to `entry`, not yet handed out.
    fn create(&mut self, entry: Entry) -> Object {
        self.next += 1;
        self.objects.insert(self.next, entry);
        self.next
    }
    /// A new reference to `entry`, handed out on this thread.
    fn hand(&mut self, entry: Entry) -> Object {
        let object = self.create(entry);
        HANDED.with(|handed| handed.borrow_mut().push(object));
        object
    }
}

/// Adds the RDMA interface `name` with RID `rid`, unless this thread added
/// it before. A name or a RID that another thread added, or that came with
/// another RID or name, fails the test, whichever of the two runs first.
pub(crate) fn interface(name: &[u8], rid: i64) {
    let thread = thread::current().id();
    let added = model(|m| {
        let found = m.interfaces.iter().find(|(n, r, _)| n == name || *r == rid);
        let found = found.cloned();
        if found.is_none() {
            m.interfaces.push((name.to_vec(), rid, thread));
        }
        found
    });
    if let Some((n, r, by)) = added {
        let shown = String::from_utf8_lossy(name);
        assert!(
            n == name && r == rid,
            "{shown} with RID {rid} clashes with {} with RID {r}: each test adds its own",
            String::from_utf8_lossy(&n),
        );
        assert!(
            by == thread,
            "{shown} with RID {rid} was added by another test's thread: each test adds its own"
        );
    }
}
/// Ends a peer interface whose RID is `rid` (or that has none) once the
/// watcher's notification is added, before the watcher reads its iterator:
/// the new iterator holds its termination. The reader session binary, which
/// includes this module too, does not use it.
#[allow(dead_code)]
pub(crate) fn end_when_armed(rid: Option<i64>) {
    model(|m| m.armed.push(rid));
}
/// The watcher's notification, once it has started.
pub(crate) fn notification() -> Option<Notification> {
    model(|m| m.notification.clone())
}
/// The unified log's lines the core wrote that contain `text`, each with
/// its os_log type.
pub(crate) fn logged(text: &str) -> Vec<(u8, String)> {
    lines(|_| true, text)
}
/// The lines that contain `text` which `thread` wrote, each with its os_log
/// type: a test counts its own, whatever the tests beside it write.
pub(crate) fn logged_by(thread: ThreadId, text: &str) -> Vec<(u8, String)> {
    lines(|by| by == thread, text)
}
fn lines(by: impl Fn(ThreadId) -> bool, text: &str) -> Vec<(u8, String)> {
    LOGGED
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .iter()
        .filter(|(thread, _, line)| by(*thread) && line.contains(text))
        .map(|(_, kind, line)| (*kind, line.clone()))
        .collect()
}
/// Each line the core wrote: the thread that wrote it, its os_log type and
/// its text.
static LOGGED: Mutex<Vec<(ThreadId, u8, String)>> = Mutex::new(Vec::new());
/// One line of the log writer's: `format` is "%{public}s", and `buffer` the
/// compiler's encoding of one public C string, `size` bytes long.
///
/// # Safety
/// `format` is terminated, `buffer` readable for `size` bytes, and the
/// string it names terminated.
#[unsafe(no_mangle)]
unsafe extern "C" fn _os_log_impl(
    dso: *const c_void,
    log: *mut c_void,
    kind: u8,
    format: *const c_char,
    buffer: *mut u8,
    size: u32,
) {
    assert!(!dso.is_null() && !log.is_null());
    // SAFETY: the caller's terminated format.
    assert_eq!(unsafe { CStr::from_ptr(format) }, c"%{public}s");
    assert_eq!(size, 12);
    // SAFETY: the caller's 12 readable bytes.
    let bytes = unsafe { std::slice::from_raw_parts(buffer, 12) };
    assert_eq!(bytes[..4], [0x02, 1, 0x22, 8], "one public C string");
    let text = u64::from_ne_bytes(bytes[4..].try_into().unwrap()) as usize;
    // SAFETY: the terminated string the buffer names.
    let line = unsafe { CStr::from_ptr(ptr::with_exposed_provenance(text)) };
    LOGGED.lock().unwrap_or_else(PoisonError::into_inner).push((
        thread::current().id(),
        kind,
        line.to_string_lossy().into_owned(),
    ));
}

/// Ends a peer interface whose RID is `rid` (or that has none): delivers its
/// termination to the watcher's callback on this thread and returns, once
/// the callback has, how many references it was handed and kept.
pub(crate) fn end(rid: Option<i64>) -> usize {
    let _delivery = DELIVERY.lock().unwrap_or_else(PoisonError::into_inner);
    HANDED.with(|handed| handed.borrow_mut().clear());
    let notification = notification().expect("the link watcher started");
    model(|m| {
        let peer = m.create(Entry::Peer(rid));
        match m.objects.get_mut(&notification.iterator) {
            Some(Entry::Iterator(pending)) => pending.push(peer),
            _ => unreachable!("the notification's iterator lives as long as the process"),
        }
    });
    // SAFETY: the watcher's callback and context, with its live iterator.
    unsafe {
        (notification.callback)(
            ptr::without_provenance_mut(notification.context),
            notification.iterator,
        )
    };
    let handed = HANDED.with(|handed| std::mem::take(&mut *handed.borrow_mut()));
    model(|m| handed.iter().filter(|o| m.objects.contains_key(o)).count())
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFStringGetCString(
        string: *const c_void,
        buffer: *mut c_char,
        length: isize,
        encoding: u32,
    ) -> u8;
    fn CFNumberCreate(allocator: *const c_void, kind: c_int, value: *const c_void)
    -> *const c_void;
}
/// CFString.h's kCFStringEncodingUTF8 and CFNumber.h's kCFNumberSInt64Type.
const UTF8: u32 = 0x0800_0100;
const SINT64: c_int = 4;

/// A port the watcher keeps; any nonnull address names it.
#[unsafe(no_mangle)]
extern "C" fn IONotificationPortCreate(main: u32) -> *mut c_void {
    assert_eq!(main, 0, "the default main port");
    ptr::without_provenance_mut(0x1000)
}
#[unsafe(no_mangle)]
extern "C" fn IONotificationPortSetDispatchQueue(port: *mut c_void, queue: *mut c_void) {
    assert!(!port.is_null() && !queue.is_null());
    model(|m| m.queued = true);
}
/// A matching dictionary: here the boxed class name, which the call that
/// consumes it frees.
///
/// # Safety
/// `class` is terminated.
#[unsafe(no_mangle)]
unsafe extern "C" fn IOServiceMatching(class: *const c_char) -> *mut c_void {
    // SAFETY: the caller's terminated name.
    let class = unsafe { CStr::from_ptr(class) }.to_owned();
    Box::into_raw(Box::new(class)).cast()
}
/// # Safety
/// `matching` came from IOServiceMatching and is consumed.
unsafe fn consume(matching: *mut c_void) -> CString {
    // SAFETY: the caller's dictionary, freed once.
    *unsafe { Box::from_raw(matching.cast::<CString>()) }
}
/// # Safety
/// `kind` is terminated, `matching` came from IOServiceMatching and is
/// consumed, and `iterator` is writable.
#[unsafe(no_mangle)]
unsafe extern "C" fn IOServiceAddMatchingNotification(
    _port: *mut c_void,
    kind: *const c_char,
    matching: *mut c_void,
    callback: Matched,
    context: *mut c_void,
    iterator: *mut Object,
) -> c_int {
    // SAFETY: the caller's dictionary and terminated type.
    let (class, kind) = unsafe { (consume(matching), CStr::from_ptr(kind).to_owned()) };
    model(|m| {
        assert!(m.notification.is_none(), "the watcher starts once");
        let ended = std::mem::take(&mut m.armed)
            .into_iter()
            .map(|rid| m.create(Entry::Peer(rid)))
            .collect();
        let object = m.hand(Entry::Iterator(ended));
        m.notification = Some(Notification {
            kind,
            class,
            queued: m.queued,
            drained: false,
            callback,
            context: context.expose_provenance(),
            iterator: object,
        });
        // SAFETY: the caller's writable output.
        unsafe { *iterator = object };
    });
    0
}
/// An iterator over every RDMA interface when `matching` names their class,
/// or over none.
///
/// # Safety
/// `matching` came from IOServiceMatching and is consumed, and `iterator` is
/// writable.
#[unsafe(no_mangle)]
unsafe extern "C" fn IOServiceGetMatchingServices(
    main: u32,
    matching: *mut c_void,
    iterator: *mut Object,
) -> c_int {
    assert_eq!(main, 0, "the default main port");
    // SAFETY: the caller's dictionary.
    let class = unsafe { consume(matching) };
    model(|m| {
        let count = if class.as_bytes() == b"AppleThunderboltRDMAInterface" {
            m.interfaces.len()
        } else {
            0
        };
        let mut found: Vec<Object> = (0..count).map(|i| m.create(Entry::Interface(i))).collect();
        found.reverse();
        // SAFETY: the caller's writable output.
        unsafe { *iterator = m.hand(Entry::Iterator(found)) };
    });
    0
}
#[unsafe(no_mangle)]
extern "C" fn IOIteratorNext(iterator: Object) -> Object {
    model(|m| {
        let next = match m.objects.get_mut(&iterator) {
            Some(Entry::Iterator(pending)) => pending.pop(),
            _ => panic!("IOIteratorNext on {iterator}, which is no live iterator"),
        };
        match next {
            Some(object) => {
                HANDED.with(|handed| handed.borrow_mut().push(object));
                object
            }
            None => {
                if let Some(n) = m.notification.as_mut()
                    && n.iterator == iterator
                {
                    n.drained = true;
                }
                0
            }
        }
    })
}
#[unsafe(no_mangle)]
extern "C" fn IOObjectRelease(object: Object) -> c_int {
    model(|m| {
        assert!(
            m.objects.remove(&object).is_some(),
            "IOObjectRelease of {object}, which no reference names"
        );
    });
    0
}
/// The RID of a peer that has one or of an interface, as a CFNumber; null
/// for any other key.
///
/// # Safety
/// `key` is a live CFString.
#[unsafe(no_mangle)]
unsafe extern "C" fn IORegistryEntryCreateCFProperty(
    entry: Object,
    key: *const c_void,
    _allocator: *const c_void,
    _options: u32,
) -> *const c_void {
    let mut name = [0 as c_char; 64];
    // SAFETY: the caller's live string and a buffer of the length given.
    let read = unsafe { CFStringGetCString(key, name.as_mut_ptr(), 64, UTF8) } != 0;
    // SAFETY: terminated by the call above when it succeeded.
    if !read || unsafe { CStr::from_ptr(name.as_ptr()) } != c"RID" {
        return ptr::null();
    }
    let rid = model(|m| match m.objects.get(&entry) {
        Some(Entry::Peer(rid)) => *rid,
        Some(Entry::Interface(index)) => Some(m.interfaces[*index].1),
        _ => panic!("a property of {entry}, which is no live entry"),
    });
    rid.map_or(ptr::null(), |rid| {
        // SAFETY: the default allocator and a readable 64-bit value.
        unsafe { CFNumberCreate(ptr::null(), SINT64, (&raw const rid).cast()) }
    })
}
/// # Safety
/// `name` has room for io_name_t's 128 bytes.
#[unsafe(no_mangle)]
unsafe extern "C" fn IORegistryEntryGetName(entry: Object, name: *mut c_char) -> c_int {
    let spelled = model(|m| match m.objects.get(&entry) {
        Some(Entry::Interface(index)) => m.interfaces[*index].0.clone(),
        Some(Entry::Peer(_)) => b"AppleThunderboltRDMAPeerInterface".to_vec(),
        _ => panic!("the name of {entry}, which is no live entry"),
    });
    assert!(spelled.len() < 128);
    // SAFETY: the caller's 128 bytes hold the name and its terminator.
    unsafe {
        ptr::copy_nonoverlapping(spelled.as_ptr().cast(), name, spelled.len());
        *name.add(spelled.len()) = 0;
    }
    0
}
