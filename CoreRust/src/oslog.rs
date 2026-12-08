//! The unified log as the Rust core writes to it itself, for the few lines
//! that have no reader or server to carry them: the link watcher's (category
//! link-watch), the Agent's relay's (category relay) and the links' own
//! counts (category link, links.rs). Every line is one
//! public string under the subsystem com.dev7a.RotorFS, as the Swift
//! processes' lines are (Shared/RotorFSLog.swift), so a line carries only
//! what the project's log rule lets a line show (docs/SECURITY.md, "Logs").
use std::{
    ffi::{CStr, CString, c_char, c_void},
    fmt, ptr,
    sync::OnceLock,
};

/// One category's log object, made on first use and kept for the process.
pub(crate) struct Log {
    category: &'static CStr,
    object: OnceLock<usize>,
}
pub(crate) static LINK_WATCH: Log = Log::new(c"link-watch");
pub(crate) static RELAY: Log = Log::new(c"relay");
pub(crate) static LINK: Log = Log::new(c"link");

/// The one format every line uses. The unified log reads a format back from
/// the image that logged it, in this section, as the compiler places an
/// os_log format.
#[unsafe(link_section = "__TEXT,__oslogstring,cstring_literals")]
static FORMAT: [u8; 11] = *b"%{public}s\0";
// libc declares os_log_create and os_log_type_enabled but not the image's
// header or libSystem's _os_log_impl, which os_log_with_type expands to.
unsafe extern "C" {
    /// The logging image's Mach-O header, which the static linker defines.
    static __dso_handle: u8;
    fn _os_log_impl(
        dso: *const c_void,
        log: libc::os_log_t,
        kind: libc::os_log_type_t,
        format: *const c_char,
        buffer: *mut u8,
        size: u32,
    );
}

impl Log {
    const fn new(category: &'static CStr) -> Self {
        Self {
            category,
            object: OnceLock::new(),
        }
    }
    /// Writes `line` as os_log_with_type(log, kind, "%{public}s", text) does:
    /// the compiler's argument buffer for one public C string is a summary
    /// byte (it has a non-scalar argument), the argument count, the
    /// argument's descriptor (a public string) and size, then the pointer.
    pub(crate) fn write(&self, kind: libc::os_log_type_t, line: fmt::Arguments<'_>) {
        let log = *self.object.get_or_init(|| {
            // SAFETY: two terminated names; the object lives as long as the
            // process.
            unsafe { libc::os_log_create(c"com.dev7a.RotorFS".as_ptr(), self.category.as_ptr()) }
                .expose_provenance()
        });
        let log = ptr::with_exposed_provenance_mut::<c_void>(log);
        // SAFETY: a live log object and a type os_log defines.
        if log.is_null() || !unsafe { libc::os_log_type_enabled(log, kind) } {
            return;
        }
        let Ok(text) = CString::new(line.to_string()) else {
            return;
        };
        let mut buffer = [0u8; 12];
        buffer[..4].copy_from_slice(&[0x02, 1, 0x22, 8]);
        buffer[4..].copy_from_slice(&(text.as_ptr().expose_provenance() as u64).to_ne_bytes());
        // SAFETY: the image's header, the live log, the format in its
        // section, and the buffer and the text it names, both live through
        // the call.
        unsafe {
            _os_log_impl(
                (&raw const __dso_handle).cast(),
                log,
                kind,
                FORMAT.as_ptr().cast(),
                buffer.as_mut_ptr(),
                buffer.len() as u32,
            )
        };
    }
}
