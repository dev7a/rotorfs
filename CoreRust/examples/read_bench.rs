//! Sequential read throughput of one local or mounted file:
//!
//!   read_bench PATH [--threads N] [--chunk-mib N] [--bytes-gib N] [--nocache]
//!
//! Each reader thread runs at QoS user-initiated, opens PATH itself (with
//! F_NOCACHE under --nocache) and preads the next unclaimed chunk until the
//! first --bytes-gib GiB of the file, or all of it, have been read; a short or
//! failed read stops every reader. One JSON record on stdout reports the
//! bytes, the time between the first thread's creation and the last one's
//! join on CLOCK_MONOTONIC_RAW, the rates and the process's CPU over that
//! time. script/build_benchmark.sh builds it. Exit status: 0 when every read
//! completed, 1 when one failed or PATH cannot be stat'ed, 2 for a malformed
//! command line.
//!
//! It calls Darwin through libc, reads errno through errno, and does not use
//! the core library.
use errno::{Errno, errno, set_errno};
use std::{
    ffi::{CString, OsStr},
    io::Write,
    mem::MaybeUninit,
    os::unix::ffi::OsStrExt,
    process::{ExitCode, exit},
    ptr,
    sync::atomic::{AtomicBool, AtomicU64, Ordering::SeqCst},
};

const BUFFER_ALIGNMENT: usize = 16 * 1024;

struct Shared {
    path: CString,
    chunk_size: usize,
    total_bytes: u64,
    next_offset: AtomicU64,
    bytes_read: AtomicU64,
    operations: AtomicU64,
    failed: AtomicBool,
    no_cache: bool,
}

/// `end - start` in seconds.
fn seconds_between(start: libc::timespec, end: libc::timespec) -> f64 {
    (end.tv_sec - start.tv_sec) as f64 + (end.tv_nsec - start.tv_nsec) as f64 / 1e9
}

fn timespec(time: libc::timeval) -> libc::timespec {
    libc::timespec {
        tv_sec: time.tv_sec,
        tv_nsec: libc::c_long::from(time.tv_usec) * 1000,
    }
}

fn monotonic_raw() -> libc::timespec {
    let mut now = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: now is a writable timespec for the duration of the call.
    unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC_RAW, &mut now) };
    now
}

fn process_usage() -> libc::rusage {
    let mut usage = MaybeUninit::<libc::rusage>::zeroed();
    // SAFETY: usage is a writable rusage for the duration of the call, and
    // all zeroes, the value it keeps if the call fails, is a valid rusage.
    unsafe {
        libc::getrusage(libc::RUSAGE_SELF, usage.as_mut_ptr());
        usage.assume_init()
    }
}

/// One reader thread: claims chunks in file order and reads each one whole.
fn reader(state: &Shared) {
    // SAFETY: sets the QoS class of the calling thread only.
    let qos = unsafe {
        libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_USER_INITIATED, 0)
    };
    if qos != 0 {
        state.failed.store(true, SeqCst);
        return;
    }
    // SAFETY: path is a NUL-terminated string that outlives the call.
    let descriptor = unsafe { libc::open(state.path.as_ptr(), libc::O_RDONLY) };
    if descriptor < 0 {
        state.failed.store(true, SeqCst);
        return;
    }
    // SAFETY: descriptor is open, and this thread alone uses and closes it.
    if state.no_cache && unsafe { libc::fcntl(descriptor, libc::F_NOCACHE, 1) } != 0 {
        state.failed.store(true, SeqCst);
        // SAFETY: as above; nothing uses descriptor after this.
        unsafe { libc::close(descriptor) };
        return;
    }

    let mut buffer = ptr::null_mut();
    // SAFETY: buffer receives a new allocation of chunk_size bytes, which this
    // thread alone writes and frees.
    if unsafe { libc::posix_memalign(&mut buffer, BUFFER_ALIGNMENT, state.chunk_size) } != 0 {
        state.failed.store(true, SeqCst);
        // SAFETY: descriptor is open, and nothing uses it after this.
        unsafe { libc::close(descriptor) };
        return;
    }

    while !state.failed.load(SeqCst) {
        let offset = state.next_offset.fetch_add(state.chunk_size as u64, SeqCst);
        if offset >= state.total_bytes {
            break;
        }
        let mut requested = state.chunk_size;
        if state.total_bytes - offset < requested as u64 {
            requested = (state.total_bytes - offset) as usize;
        }

        // SAFETY: buffer holds chunk_size >= requested writable bytes, and
        // descriptor is open.
        let count = unsafe { libc::pread(descriptor, buffer, requested, offset as libc::off_t) };
        if count < 0 || count as usize != requested {
            state.failed.store(true, SeqCst);
            break;
        }
        state.bytes_read.fetch_add(requested as u64, SeqCst);
        state.operations.fetch_add(1, SeqCst);
    }

    // SAFETY: buffer came from posix_memalign and descriptor from open above,
    // and neither is used after this.
    unsafe {
        libc::free(buffer);
        libc::close(descriptor);
    }
}

/// A reader thread's pthread entry point; `context` points to the run's
/// `Shared`.
extern "C" fn reader_main(context: *mut libc::c_void) -> *mut libc::c_void {
    // SAFETY: context is main's Shared, which is Sync, and main joins every
    // reader it creates before it reads the totals or drops the state.
    reader(unsafe { &*context.cast_const().cast::<Shared>() });
    ptr::null_mut()
}

fn write_stderr(message: &[u8]) {
    let _ = std::io::stderr().write_all(message);
}

fn usage(program: &[u8]) {
    let mut message = b"usage: ".to_vec();
    message.extend_from_slice(program);
    message.extend_from_slice(b" PATH [--threads N] [--chunk-mib N] [--bytes-gib N] [--nocache]\n");
    write_stderr(&message);
}

/// `value` as strtoull reads it in base 10, which allows leading white space
/// and a sign; anything but a whole, nonzero, in-range number ends the
/// process with status 2.
fn parse_positive(value: &OsStr, option: &str) -> u64 {
    let text = CString::new(value.as_bytes()).expect("arguments hold no NUL");
    let mut end = ptr::null_mut();
    set_errno(Errno(0));
    // SAFETY: text is a NUL-terminated string that strtoull reads and points
    // end into.
    let parsed = unsafe { libc::strtoull(text.as_ptr(), &mut end, 10) };
    let error = errno().0;
    // SAFETY: end points into text, at its NUL at the latest.
    let rest = unsafe { *end };
    if error != 0 || end.cast_const() == text.as_ptr() || rest != 0 || parsed == 0 {
        let mut message = format!("invalid value for {option}: ").into_bytes();
        message.extend_from_slice(value.as_bytes());
        message.push(b'\n');
        write_stderr(&message);
        exit(2);
    }
    parsed
}

fn main() -> ExitCode {
    // A closed stdout pipe ends the tool with SIGPIPE, as it ends a C program;
    // the Rust runtime would ignore the signal.
    // SAFETY: restores the signal's default action before any thread starts.
    unsafe { libc::signal(libc::SIGPIPE, libc::SIG_DFL) };

    let arguments: Vec<_> = std::env::args_os().collect();
    let program = arguments
        .first()
        .map_or(b"(null)".as_slice(), |program| program.as_bytes());
    if arguments.len() < 2 {
        usage(program);
        return ExitCode::from(2);
    }

    let path = arguments[1].as_bytes();
    let mut thread_count: u64 = 1;
    let mut chunk_mib: u64 = 1;
    let mut bytes_gib: u64 = 32;
    let mut no_cache = false;

    let mut index = 2;
    while index < arguments.len() {
        match (arguments[index].as_bytes(), arguments.get(index + 1)) {
            (b"--threads", Some(value)) => {
                thread_count = parse_positive(value, "--threads");
                index += 1;
            }
            (b"--chunk-mib", Some(value)) => {
                chunk_mib = parse_positive(value, "--chunk-mib");
                index += 1;
            }
            (b"--bytes-gib", Some(value)) => {
                bytes_gib = parse_positive(value, "--bytes-gib");
                index += 1;
            }
            (b"--nocache", _) => no_cache = true,
            _ => {
                usage(program);
                return ExitCode::from(2);
            }
        }
        index += 1;
    }
    if thread_count > 64 || chunk_mib > 1024 || bytes_gib > 1024 {
        write_stderr(b"requested benchmark dimensions exceed safety limits\n");
        return ExitCode::from(2);
    }

    let path_text = CString::new(path).expect("arguments hold no NUL");
    let mut status = MaybeUninit::<libc::stat>::uninit();
    // SAFETY: path_text is NUL-terminated, and status is writable for the
    // duration of the call.
    if unsafe { libc::stat(path_text.as_ptr(), status.as_mut_ptr()) } != 0 {
        // SAFETY: a NUL-terminated literal; perror reads the errno stat set.
        unsafe { libc::perror(c"stat".as_ptr()) };
        return ExitCode::from(1);
    }
    // SAFETY: stat succeeded, so it filled status.
    let size = unsafe { status.assume_init() }.st_size as u64;
    let requested_bytes = bytes_gib * 1024 * 1024 * 1024;
    let total_bytes = requested_bytes.min(size);
    let chunk_size = (chunk_mib * 1024 * 1024) as usize;

    let state = Shared {
        path: path_text,
        chunk_size,
        total_bytes,
        next_offset: AtomicU64::new(0),
        bytes_read: AtomicU64::new(0),
        operations: AtomicU64::new(0),
        failed: AtomicBool::new(false),
        no_cache,
    };
    // The readers are pthreads with default attributes. The timed span
    // includes their creation and joining, which cost more per thread through
    // std::thread and would show on runs of a few milliseconds.
    let mut readers: Vec<libc::pthread_t> = Vec::with_capacity(thread_count as usize);
    let usage_start = process_usage();
    let start = monotonic_raw();
    for index in 0..thread_count {
        let mut reader_thread: libc::pthread_t = 0;
        // SAFETY: reader_thread is writable for the duration of the call, and
        // state outlives the reader, which the loop below joins.
        let created = unsafe {
            libc::pthread_create(
                &mut reader_thread,
                ptr::null(),
                reader_main,
                ptr::from_ref(&state).cast_mut().cast(),
            )
        };
        if created != 0 {
            // The record names the readers that ran.
            state.failed.store(true, SeqCst);
            thread_count = index;
            break;
        }
        readers.push(reader_thread);
    }
    for reader_thread in readers {
        // SAFETY: reader_thread is a joinable thread created above, joined
        // once.
        unsafe { libc::pthread_join(reader_thread, ptr::null_mut()) };
    }
    let end = monotonic_raw();
    let usage_end = process_usage();

    let elapsed = seconds_between(start, end);
    // Under one second of user time at the start, the start counts as zero,
    // so the user figure includes the tool's startup.
    let user_start = if usage_start.ru_utime.tv_sec == 0 {
        libc::timespec {
            tv_sec: 0,
            tv_nsec: 0,
        }
    } else {
        timespec(usage_start.ru_utime)
    };
    let user_cpu = seconds_between(user_start, timespec(usage_end.ru_utime));
    let system_cpu = seconds_between(timespec(usage_start.ru_stime), timespec(usage_end.ru_stime));
    let actual_bytes = state.bytes_read.load(SeqCst);
    let operations = state.operations.load(SeqCst);
    let failed = state.failed.load(SeqCst);
    let per_second = |amount: f64| {
        if elapsed > 0.0 { amount / elapsed } else { 0.0 }
    };

    let mut record = b"{\"path\":\"".to_vec();
    record.extend_from_slice(path);
    record.extend_from_slice(
        format!(
            concat!(
                r#"","cache_mode":"{}","cache_state":"uncontrolled_warm_possible","#,
                r#""qos":"user_initiated","threads":{},"chunk_bytes":{},"bytes":{},"#,
                r#""seconds":{:.6},"GB_per_s":{:.3},"GiB_per_s":{:.3},"#,
                r#""operations":{},"operations_per_s":{:.1},"#,
                r#""process_cpu_percent":{:.1}}}"#,
                "\n"
            ),
            if no_cache { "F_NOCACHE" } else { "normal" },
            thread_count,
            chunk_size,
            actual_bytes,
            elapsed,
            per_second(actual_bytes as f64) / 1e9,
            per_second(actual_bytes as f64) / (1024.0 * 1024.0 * 1024.0),
            operations,
            per_second(operations as f64),
            per_second(user_cpu + system_cpu) * 100.0,
        )
        .as_bytes(),
    );

    // A terminal gets the record before the failure line, and a pipe or file
    // after it, the order C stdio's buffering of stdout gives.
    // SAFETY: isatty only inspects the descriptor.
    let terminal = unsafe { libc::isatty(libc::STDOUT_FILENO) } == 1;
    let mut stdout = std::io::stdout();
    if terminal {
        let _ = stdout.write_all(&record);
    }
    if failed {
        write_stderr(b"benchmark read failed\n");
    }
    if !terminal {
        let _ = stdout.write_all(&record);
    }
    let _ = stdout.flush();
    ExitCode::from(u8::from(failed))
}
