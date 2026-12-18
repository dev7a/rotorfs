//! Child processes of the library's tests. The tests share one process, and
//! many of them make descriptors that are not close-on-exec for a while: a
//! socketpair or pipe until its maker sets the flag, and a descriptor passed
//! with SCM_RIGHTS until its reader closes it. A child that inherited one
//! would hold the other side's end of stream back for as long as it lives,
//! so a child starts here with POSIX_SPAWN_CLOEXEC_DEFAULT and holds only
//! what the spawn gives it: standard input from /dev/null, and standard
//! output and error to pipes this process drains. Every child of a library
//! test starts here: one that `std::process::Command` starts keeps each
//! descriptor that is not close-on-exec.
//!
//! A child that is mid-spawn still holds a copy of every descriptor until it
//! execs, so a test that closes the last copy of one end and then looks for
//! the end of stream at the other waits for it (`await_end`), or shuts the
//! socket down before it closes it.
use std::{
    ffi::{CString, c_short},
    io::{PipeReader, Read},
    iter,
    os::{
        fd::{AsFd, AsRawFd},
        unix::{ffi::OsStrExt, process::ExitStatusExt},
    },
    path::Path,
    process::{ExitStatus, Output},
    ptr,
    thread::{self, JoinHandle},
};

use rustix::{
    event::{PollFd, PollFlags, Timespec},
    io::Errno,
    process::{Pid, WaitOptions},
};

/// How long `await_end` waits: only a guard against a hang.
const GUARD_SECONDS: i64 = 60;

/// A running child, and the threads that drain its standard output and
/// error.
pub(crate) struct Child {
    pid: Pid,
    stdout: JoinHandle<Vec<u8>>,
    stderr: JoinHandle<Vec<u8>>,
}
impl Child {
    /// Starts `program` with `arguments`, and with this process's
    /// environment and `environment` over it.
    pub(crate) fn spawn(program: &Path, arguments: &[&str], environment: &[(&str, &str)]) -> Self {
        let text = |bytes: &[u8]| CString::new(bytes).unwrap();
        let path = text(program.as_os_str().as_bytes());
        let words: Vec<CString> = iter::once(path.clone())
            .chain(arguments.iter().map(|argument| text(argument.as_bytes())))
            .collect();
        let entries: Vec<CString> = std::env::vars_os()
            .filter(|(name, _)| {
                environment
                    .iter()
                    .all(|(set, _)| name.as_bytes() != set.as_bytes())
            })
            .map(|(name, value)| {
                let mut entry = name.into_encoded_bytes();
                entry.push(b'=');
                entry.extend_from_slice(value.as_bytes());
                text(&entry)
            })
            .chain(
                environment
                    .iter()
                    .map(|(name, value)| text(format!("{name}={value}").as_bytes())),
            )
            .collect();
        let pointers = |strings: &[CString]| -> Vec<*mut libc::c_char> {
            strings
                .iter()
                .map(|string| string.as_ptr().cast_mut())
                .chain(iter::once(ptr::null_mut()))
                .collect()
        };
        let (argv, envp) = (pointers(&words), pointers(&entries));
        let (stdout, stdout_end) = std::io::pipe().unwrap();
        let (stderr, stderr_end) = std::io::pipe().unwrap();
        let mut actions: libc::posix_spawn_file_actions_t = ptr::null_mut();
        let mut attributes: libc::posix_spawnattr_t = ptr::null_mut();
        let mut pid = 0;
        // SAFETY: the actions and attributes are this call's own, set up
        // before the spawn reads them and destroyed after it; the path and
        // every string argv and envp point to outlive the spawn, and each
        // list ends in a null pointer; the pipes' ends are open.
        let spawned = unsafe {
            assert_eq!(libc::posix_spawn_file_actions_init(&mut actions), 0);
            assert_eq!(libc::posix_spawnattr_init(&mut attributes), 0);
            assert_eq!(
                libc::posix_spawn_file_actions_addopen(
                    &mut actions,
                    libc::STDIN_FILENO,
                    c"/dev/null".as_ptr(),
                    libc::O_RDONLY,
                    0,
                ),
                0
            );
            for (end, standard) in [
                (stdout_end.as_raw_fd(), libc::STDOUT_FILENO),
                (stderr_end.as_raw_fd(), libc::STDERR_FILENO),
            ] {
                assert_eq!(
                    libc::posix_spawn_file_actions_adddup2(&mut actions, end, standard),
                    0
                );
            }
            assert_eq!(
                libc::posix_spawnattr_setflags(
                    &mut attributes,
                    libc::POSIX_SPAWN_CLOEXEC_DEFAULT as c_short,
                ),
                0
            );
            let spawned = libc::posix_spawn(
                &mut pid,
                path.as_ptr(),
                &actions,
                &attributes,
                argv.as_ptr(),
                envp.as_ptr(),
            );
            libc::posix_spawn_file_actions_destroy(&mut actions);
            libc::posix_spawnattr_destroy(&mut attributes);
            spawned
        };
        assert_eq!(
            spawned,
            0,
            "{} did not start: {}",
            program.display(),
            std::io::Error::from_raw_os_error(spawned)
        );
        // Only the child writes to the pipes, so each reads its end of
        // stream once the child and whatever it started are done with it.
        drop((stdout_end, stderr_end));
        let drain = |mut pipe: PipeReader| {
            thread::spawn(move || {
                let mut bytes = Vec::new();
                pipe.read_to_end(&mut bytes).unwrap();
                bytes
            })
        };
        Self {
            pid: Pid::from_raw(pid).unwrap(),
            stdout: drain(stdout),
            stderr: drain(stderr),
        }
    }
    pub(crate) fn pid(&self) -> Pid {
        self.pid
    }
    /// The child's status once it ended, or None while it runs.
    pub(crate) fn ended(&self) -> Option<ExitStatus> {
        reaped(self.pid, WaitOptions::NOHANG)
    }
    /// Waits for the child to end, and for its standard output and error.
    pub(crate) fn wait(self) -> Output {
        let status = reaped(self.pid, WaitOptions::empty()).unwrap();
        Output {
            status,
            stdout: self.stdout.join().unwrap(),
            stderr: self.stderr.join().unwrap(),
        }
    }
}

/// The status of the child `pid`, reaped, once it ended; without NOHANG in
/// `options`, waits for that.
fn reaped(pid: Pid, options: WaitOptions) -> Option<ExitStatus> {
    loop {
        match rustix::process::waitpid(Some(pid), options) {
            Ok(status) => {
                return status.map(|(_, status)| ExitStatus::from_raw(status.as_raw()));
            }
            Err(Errno::INTR) => {}
            Err(error) => panic!("waitpid: {error}"),
        }
    }
}

/// Runs `program` as `Child::spawn` starts it, and returns what it wrote
/// and how it ended.
pub(crate) fn output(program: &Path, arguments: &[&str], environment: &[(&str, &str)]) -> Output {
    Child::spawn(program, arguments, environment).wait()
}

/// Waits until `end`, a socket or a pipe's read end that is sent nothing,
/// can read, which is its end of stream, and fails the test naming `what`
/// if a minute passes first.
pub(crate) fn await_end(end: impl AsFd, what: &str) {
    let guard = Timespec {
        tv_sec: GUARD_SECONDS,
        tv_nsec: 0,
    };
    let mut events = [PollFd::new(&end, PollFlags::IN)];
    loop {
        match rustix::event::poll(&mut events, Some(&guard)) {
            Ok(0) => panic!("{what} read no end of stream in {GUARD_SECONDS} s"),
            Ok(_) => return,
            Err(Errno::INTR) => {}
            Err(error) => panic!("poll of {what}: {error}"),
        }
    }
}

/// A child holds no descriptor of this process but its standard ones, even
/// one that is not close-on-exec: once this process closes its own copy of a
/// pipe's write end, the read end reads its end of stream while the child
/// still runs.
#[test]
fn a_child_holds_none_of_its_parents_descriptors() {
    /// Kills the child when the test ends, whether it passed or not.
    struct Killing(Pid);
    impl Drop for Killing {
        fn drop(&mut self) {
            let _ = rustix::process::kill_process(self.0, rustix::process::Signal::KILL);
        }
    }
    let (read, write) = std::io::pipe().unwrap();
    rustix::io::fcntl_setfd(&write, rustix::io::FdFlags::empty()).unwrap();
    let child = Child::spawn(Path::new("/bin/sleep"), &["3600"], &[]);
    let killing = Killing(child.pid());
    drop(write);
    await_end(&read, "the pipe the child was started beside");
    assert_eq!(child.ended(), None, "the child ended before its pipe did");
    drop(killing);
    let ended = child.wait();
    assert_eq!(ended.status.signal(), Some(libc::SIGKILL));
    assert!(ended.stdout.is_empty() && ended.stderr.is_empty());
}
