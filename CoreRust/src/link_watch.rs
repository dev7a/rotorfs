//! The link watcher: one per process. In the Agent it serves the links and
//! the route probes' and peer proofs' endpoints. Each queue pair's owner
//! registers its fence (fence::Fence) under the name of its local RDMA
//! device, rdma_enN, for as long as the queue pair lives, and the watcher
//! fences every queue pair on a device whose Thunderbolt peer goes away and
//! marks it lost (Fence::lose). It only stores to fences, on a queue of its
//! own, off every post's path.
//!
//! The watcher also notes each device whose peer ended, and when
//! (`lost_since`), whether or not anything is registered there. The FSKit
//! extension runs one for that note alone. It owns no queue pair and
//! registers none: a lane there learns that it lost its transport from the
//! region it shares with the Agent, and the Agent's note of which link went
//! is in another process. So a lane's handshake starts the watcher of its
//! own process (`start`), and a session over more than one link reads the
//! note to tell a pulled cable, with another left, from any other failure
//! (Reader::lane_lost), as the Agent's connection session reads the
//! Agent's (RotorFSLinkLostSince).
//!
//! The signal is IOKit's: each cabled Thunderbolt port that carries RDMA has
//! an AppleThunderboltRDMAPeerInterface, which IOKit terminates when the
//! peer goes, as when the cable is pulled. The port's own
//! AppleThunderboltRDMAInterface (rdma_enN) stays registered with or without
//! a cable, so its termination says nothing about the link. Both carry a RID
//! property, which pairs a peer interface with its device. A terminated
//! notification for the peer interface class is delivered when IOKit starts
//! the termination, and the watcher maps the ended peer's RID to its
//! device's name and fences that device's lanes.
//!
//! The App Sandbox allows this in both processes. No sandbox operation
//! covers IOKit notifications (its IOKit operations open services and user
//! clients, call their methods and read or set properties). Reading a
//! property or a name is the iokit-get-properties operation, which the App
//! Sandbox profile does not deny: its (deny default) leaves that operation
//! allowed, which is why profiles that want it denied list it beside their
//! (deny default), as com.apple.parsecd.sb does. The kernel's event socket,
//! which reports KEV_DL_LINK_OFF, is not allowed: the sandbox lets an app
//! open a system socket only for kernel controls (SYSPROTO_CONTROL) and
//! routing, never for kernel events (SYSPROTO_EVENT).
//!
//! The watcher writes its own lines to the unified log, subsystem
//! com.dev7a.RotorFS, category link-watch: each ended peer, with the device,
//! the lanes it fenced and the CLOCK_UPTIME_RAW time in nanoseconds (the
//! read trace's clock), and a watcher that could not start. A hardware run
//! lines them up against configd's link state and the driver's own lines.
//!
//! The watcher cannot keep every lane from faulting on a dead link: the
//! driver removes a queue pair's doorbell pages from the process as it moves
//! the queue pair to ERR, before IOKit delivers this notification. The
//! doorbell pages can be gone well over 100 ms before the watcher's link_lost
//! line. A lane that posts in that window faults, and the fault ends the
//! process (FB25180724); the watcher fences the lanes that did not post, so
//! they post nothing more.
use crate::{dispatch, fence::Fence, oslog};
use std::{
    ffi::{CStr, c_char, c_int, c_void},
    ptr,
    sync::{Arc, Mutex, MutexGuard, Once, PoisonError},
};

/// One lane's registration: its device's name and its fence.
struct Lane {
    id: u64,
    device: Box<[u8]>,
    fence: Arc<Fence>,
}
struct Lanes {
    next: u64,
    list: Vec<Lane>,
}
static LANES: Mutex<Lanes> = Mutex::new(Lanes {
    next: 0,
    list: Vec::new(),
});
/// The registrations hold plain data, so a panic while one was held leaves
/// nothing half done.
fn lanes() -> MutexGuard<'static, Lanes> {
    LANES.lock().unwrap_or_else(PoisonError::into_inner)
}

/// A lane's watch, which ends when this drops.
pub(crate) struct Watched(u64);
impl Drop for Watched {
    fn drop(&mut self) {
        lanes().list.retain(|lane| lane.id != self.0);
    }
}

/// Watches the link of the lane whose queue pair is on RDMA device `device`:
/// the watcher sets `fence` once the device's peer goes, until the returned
/// watch drops. The first watch in a process registers its lane, then starts
/// the watcher, so a peer that ends once the watcher's notification is in
/// place, during its first read included, fences that lane too. A peer that
/// ended before is not seen, which is harmless: a lane registers while its
/// queue pair is still in INIT, before it connects.
pub(crate) fn watch(device: &[u8], fence: &Arc<Fence>) -> Watched {
    // The registration is released before the start, whose first read of
    // the notification fences lanes on this thread (lost).
    let id = {
        let mut lanes = lanes();
        lanes.next += 1;
        let id = lanes.next;
        lanes.list.push(Lane {
            id,
            device: device.into(),
            fence: Arc::clone(fence),
        });
        id
    };
    start();
    Watched(id)
}

/// Each device whose peer ended, with the CLOCK_UPTIME_RAW time it last did:
/// one entry a device, so it holds no more than the Mac has ports.
static ENDED: Mutex<Vec<(Box<[u8]>, u64)>> = Mutex::new(Vec::new());

/// Records that `device`'s link ended now, for `lost_since`.
fn ended(device: &[u8]) {
    let at = crate::clock::nanoseconds(libc::CLOCK_UPTIME_RAW);
    let mut ended = ENDED.lock().unwrap_or_else(PoisonError::into_inner);
    match ended.iter_mut().find(|(name, _)| **name == *device) {
        Some(entry) => entry.1 = at,
        None => ended.push((device.into(), at)),
    }
}

/// Records that `device`'s links ended now because the user turned its
/// port off for folders (inventory.rs): this process's `lost_since` then
/// answers for it as for a cable that went, so the Agent downgrades a
/// folder that ran over this link and another to the other at once, as it
/// does then. It reaches this process alone. The extension's own record,
/// which decides how long a volume holds what apps ask (reader.rs,
/// `lane_lost`), and the other Mac's are fed by their watchers, which saw
/// no cable go. It fences nothing. The lanes watched on the device are not
/// only links: a pairing's proof is one, and the port still pairs.
pub(crate) fn turned_off(device: &[u8]) {
    ended(device);
}

/// Fences every lane watched on `device`, whose peer has gone, marks each
/// lost, records when, and returns how many lanes there were.
pub(crate) fn lost(device: &[u8]) -> usize {
    ended(device);
    let lanes = lanes();
    let mut fenced = 0;
    for lane in lanes.list.iter().filter(|lane| *lane.device == *device) {
        lane.fence.lose();
        fenced += 1;
    }
    fenced
}

/// Whether `device`'s peer ended at or after `since`, on the CLOCK_UPTIME_RAW
/// clock, as far as this process's watcher has seen: it answers whether
/// or not a lane is still watched there, so a family whose lanes cleanup
/// already retired can still tell which of its links went down.
pub(crate) fn lost_since(device: &[u8], since: u64) -> bool {
    ENDED
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .iter()
        .any(|(name, at)| **name == *device && *at >= since)
}

/// Starts this process's watcher, if nothing has: the Agent's connection
/// session asks for it before it reads a loss (RotorFSLinkLostSince), as an
/// RDMA lane's handshake does in the extension (`start`).
#[unsafe(no_mangle)]
pub extern "C" fn RotorFSLinkWatchStart() {
    start();
}

/// Whether the peer of the RDMA device named `device` ended at or after
/// `since`, on the CLOCK_UPTIME_RAW clock in nanoseconds (Swift's
/// DispatchTime.uptimeNanoseconds), as this process's watcher saw it.
///
/// # Safety
/// `device` is null or a NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSLinkLostSince(device: *const c_char, since: u64) -> bool {
    // SAFETY: the caller's contract.
    !device.is_null() && lost_since(unsafe { CStr::from_ptr(device) }.to_bytes(), since)
}

/// Writes `line` and the CLOCK_UPTIME_RAW time to the unified log, category
/// link-watch. The watcher reports each ended peer and a failed start, which
/// are rare.
fn report(kind: libc::os_log_type_t, line: std::fmt::Arguments<'_>) {
    let at = crate::clock::nanoseconds(libc::CLOCK_UPTIME_RAW);
    oslog::LINK_WATCH.write(kind, format_args!("{line} uptime_ns={at}"));
}

/// IOKit's types: an object or iterator is a Mach port name, a notification
/// port and a CoreFoundation object are opaque pointers.
type Object = u32;
type Matched = unsafe extern "C" fn(*mut c_void, Object);
/// IOKit's default main port (kIOMainPortDefault), and the notification
/// type a service's termination is delivered under (kIOTerminatedNotification).
const MAIN_PORT: u32 = 0;
const TERMINATED: &CStr = c"IOServiceTerminate";
const PEER: &CStr = c"AppleThunderboltRDMAPeerInterface";
const INTERFACE: &CStr = c"AppleThunderboltRDMAInterface";
const RID: &CStr = c"RID";
/// CFString.h's kCFStringEncodingUTF8 and CFNumber.h's kCFNumberSInt64Type,
/// fixed in the macOS ABI.
const UTF8: u32 = 0x0800_0100;
const SINT64: c_int = 4;

#[link(name = "IOKit", kind = "framework")]
unsafe extern "C" {
    fn IONotificationPortCreate(main: u32) -> *mut c_void;
    fn IONotificationPortSetDispatchQueue(port: *mut c_void, queue: *mut c_void);
    fn IOServiceMatching(class: *const c_char) -> *mut c_void;
    fn IOServiceAddMatchingNotification(
        port: *mut c_void,
        kind: *const c_char,
        matching: *mut c_void,
        callback: Matched,
        context: *mut c_void,
        iterator: *mut Object,
    ) -> c_int;
    fn IOServiceGetMatchingServices(
        main: u32,
        matching: *mut c_void,
        iterator: *mut Object,
    ) -> c_int;
    fn IOIteratorNext(iterator: Object) -> Object;
    fn IOObjectRelease(object: Object) -> c_int;
    fn IORegistryEntryCreateCFProperty(
        entry: Object,
        key: *const c_void,
        allocator: *const c_void,
        options: u32,
    ) -> *const c_void;
    fn IORegistryEntryGetName(entry: Object, name: *mut c_char) -> c_int;
}
#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFStringCreateWithCString(
        allocator: *const c_void,
        bytes: *const c_char,
        encoding: u32,
    ) -> *const c_void;
    fn CFGetTypeID(object: *const c_void) -> usize;
    fn CFNumberGetTypeID() -> usize;
    fn CFNumberGetValue(number: *const c_void, kind: c_int, value: *mut c_void) -> u8;
    fn CFRelease(object: *const c_void);
}

/// Starts the watcher once per process: a terminated notification for every
/// peer interface, delivered on a serial queue of its own at the
/// user-interactive QoS, so its store is not queued behind the lanes it
/// fences. The port, the queue and the notification live as long as the
/// process. A watcher that cannot start says so once, in the unified log;
/// the lanes then rely on their own checks (fence::Fence), and no loss is
/// noted (`lost_since`). A watch starts it, and so does a process that
/// registers no fence and reads the note alone: an RDMA lane's handshake in
/// the extension (handshake.rs).
pub(crate) fn start() {
    static STARTED: Once = Once::new();
    STARTED.call_once(|| {
        if let Err(step) = arm() {
            report(
                libc::OS_LOG_TYPE_ERROR,
                format_args!("event=link_watch_failed step={step}"),
            );
        }
    });
}
fn arm() -> Result<(), &'static str> {
    // SAFETY: a port on IOKit's default main port, which this process keeps.
    let port = unsafe { IONotificationPortCreate(MAIN_PORT) };
    if port.is_null() {
        return Err("IONotificationPortCreate");
    }
    let queue = dispatch::Queue::serial(
        c"com.dev7a.RotorFS.link-watch",
        Some(dispatch::USER_INTERACTIVE),
    );
    // SAFETY: the live port and queue; the port's source retains the queue,
    // and this reference is never released either.
    unsafe { IONotificationPortSetDispatchQueue(port, queue.raw()) };
    std::mem::forget(queue);
    // SAFETY: a terminated class name; the dictionary the call returns is
    // consumed by the notification below.
    let matching = unsafe { IOServiceMatching(PEER.as_ptr()) };
    if matching.is_null() {
        return Err("IOServiceMatching");
    }
    let mut peers = 0;
    // SAFETY: the live port, a terminated type, the dictionary it consumes,
    // a callback that needs no context and an exclusive iterator output.
    let result = unsafe {
        IOServiceAddMatchingNotification(
            port,
            TERMINATED.as_ptr(),
            matching,
            terminated,
            ptr::null_mut(),
            &mut peers,
        )
    };
    if result != 0 {
        return Err("IOServiceAddMatchingNotification");
    }
    // IOKit delivers nothing until the new iterator has been read to its
    // end, and anything already in it ended as the watch began.
    // SAFETY: the notification's live iterator, which this process keeps.
    unsafe { terminated(ptr::null_mut(), peers) };
    Ok(())
}

/// IOKit's report that peer interfaces ended: fences the lanes on each
/// one's device.
///
/// # Safety
/// `peers` is the notification's live iterator.
unsafe extern "C" fn terminated(_: *mut c_void, peers: Object) {
    loop {
        // SAFETY: the caller's live iterator.
        let peer = unsafe { IOIteratorNext(peers) };
        if peer == 0 {
            return;
        }
        let rid = number(peer, RID);
        // SAFETY: the reference the iterator handed over.
        unsafe { IOObjectRelease(peer) };
        match rid.and_then(device) {
            Some(device) => {
                let fenced = lost(&device);
                report(
                    libc::OS_LOG_TYPE_DEFAULT,
                    format_args!(
                        "event=link_lost device={} lanes={fenced}",
                        String::from_utf8_lossy(&device)
                    ),
                );
            }
            None => report(
                libc::OS_LOG_TYPE_DEFAULT,
                format_args!(
                    "event=link_lost device=none rid={}",
                    rid.map_or_else(|| "none".to_owned(), |rid| rid.to_string())
                ),
            ),
        }
    }
}

/// The name of the RDMA device whose RID is `rid`, or None.
fn device(rid: i64) -> Option<Vec<u8>> {
    // SAFETY: a terminated class name; the dictionary is consumed below.
    let matching = unsafe { IOServiceMatching(INTERFACE.as_ptr()) };
    if matching.is_null() {
        return None;
    }
    let mut interfaces = 0;
    // SAFETY: the dictionary it consumes and an exclusive iterator output.
    if unsafe { IOServiceGetMatchingServices(MAIN_PORT, matching, &mut interfaces) } != 0 {
        return None;
    }
    let mut found = None;
    loop {
        // SAFETY: the live iterator returned above.
        let interface = unsafe { IOIteratorNext(interfaces) };
        if interface == 0 {
            break;
        }
        if found.is_none() && number(interface, RID) == Some(rid) {
            // IOKit's io_name_t.
            let mut name = [0 as c_char; 128];
            // SAFETY: the live entry and a buffer of io_name_t's size, which
            // the call terminates.
            if unsafe { IORegistryEntryGetName(interface, name.as_mut_ptr()) } == 0 {
                // SAFETY: as above.
                found = Some(unsafe { CStr::from_ptr(name.as_ptr()) }.to_bytes().to_vec());
            }
        }
        // SAFETY: the reference the iterator handed over.
        unsafe { IOObjectRelease(interface) };
    }
    // SAFETY: the iterator the lookup returned.
    unsafe { IOObjectRelease(interfaces) };
    found
}

/// The integer property `key` of `entry`, or None.
fn number(entry: Object, key: &CStr) -> Option<i64> {
    // SAFETY: a terminated UTF-8 key, copied; the default allocator.
    let key = unsafe { CFStringCreateWithCString(ptr::null(), key.as_ptr(), UTF8) };
    if key.is_null() {
        return None;
    }
    // SAFETY: a live entry and key; the default allocator and no options.
    let value = unsafe { IORegistryEntryCreateCFProperty(entry, key, ptr::null(), 0) };
    // SAFETY: the reference the string's creation returned.
    unsafe { CFRelease(key) };
    if value.is_null() {
        return None;
    }
    let mut number = 0_i64;
    // SAFETY: the live property, read as a number only when it is one.
    let read = unsafe {
        CFGetTypeID(value) == CFNumberGetTypeID()
            && CFNumberGetValue(value, SINT64, (&raw mut number).cast()) != 0
    };
    // SAFETY: the reference the property's copy returned.
    unsafe { CFRelease(value) };
    read.then_some(number)
}

#[cfg(test)]
#[path = "link_watch_tests.rs"]
mod tests;
