//! The broker client over real files and sockets: the socket-path check against
//! containers built in mkdtemp directories, every field of the response
//! decoder, and full exchanges with a listener in a container. Platform
//! faults, a peer in a forked child, the descriptor limit and paths read
//! against the working directory run in their own process
//! (tests/broker_faults.rs).
use super::*;
use proptest::prelude::*;
use std::{
    ffi::OsStr,
    fs,
    io::{Read, Write},
    mem::{MaybeUninit, offset_of},
    os::{
        fd::FromRawFd,
        unix::{
            ffi::OsStrExt,
            fs::{PermissionsExt, symlink},
            net::{UnixListener, UnixStream},
        },
    },
    path::PathBuf,
    sync::mpsc,
    thread,
};

const _: () = assert!(offset_of!(Paths, socket) == 0);
const _: () = assert!(offset_of!(Paths, socket_length) == 8);
const _: () = assert!(offset_of!(Paths, root) == 16);
const _: () = assert!(offset_of!(Paths, root_length) == 24);
const _: () = assert!(offset_of!(Credential, address) == 0);
const _: () = assert!(offset_of!(Credential, host) == 64);
const _: () = assert!(offset_of!(Credential, device) == 320);
const _: () = assert!(offset_of!(Credential, name) == 384);
const _: () = assert!(offset_of!(Credential, lanes) == 448);
const _: () = assert!(offset_of!(Credential, metadata_socket) == 760);
const _: () = assert!(offset_of!(Credential, trust) == 864);
const _: () = assert!(offset_of!(Credential, share) == 880);
const _: () = assert!(offset_of!(Credential, client) == 896);
const _: () = assert!(offset_of!(Credential, server) == 912);
const _: () = assert!(offset_of!(Credential, link) == 928);
const _: () = assert!(offset_of!(Credential, region_name) == 944);
const _: () = assert!(offset_of!(Credential, region_bytes) == 976);
const _: () = assert!(offset_of!(Credential, name_length) == 984);
const _: () = assert!(offset_of!(Credential, lane_count) == 988);
const _: () = assert!(offset_of!(Credential, address_length) == 992);
const _: () = assert!(offset_of!(Credential, host_length) == 994);
const _: () = assert!(offset_of!(Credential, device_length) == 996);
const _: () = assert!(offset_of!(Credential, lane_lengths) == 998);
const _: () = assert!(offset_of!(Credential, metadata_socket_length) == 1004);
const _: () = assert!(offset_of!(Credential, port) == 1006);
const _: () = assert!(offset_of!(Credential, writable) == 1008);
const _: () = assert!(offset_of!(Credential, tcp) == 1009);
const _: () = assert!(offset_of!(Credential, writer_count) == 1012);
const _: () = assert!(offset_of!(Credential, writer_lengths) == 1016);
const _: () = assert!(offset_of!(Credential, writers) == 1024);
const _: () = assert!(size_of::<Credential>() == 1440 && align_of::<Credential>() == 8);
// The response ends with the region's name, its length and the link's ID,
// then the count of the write lanes and four slots for their socket paths.
const _: () = assert!(RESPONSE == 964 + 32 + 8 + 16 + 4 + 4 * 104);
const _: () = assert!(REGION == 964 && REGION_BYTES == 996 && LINK == 1004);
const _: () = assert!(offset_of!(Outcome, descriptor) == 0);
const _: () = assert!(offset_of!(Outcome, error) == 4);
const _: () = assert!(offset_of!(Outcome, message) == 8);
const _: () = assert!(offset_of!(Outcome, success) == 16);

const TRUST: [u8; 16] = *b"trust-identifier";
const SHARE: [u8; 16] = *b"share-identifier";
const CONNECTION: [u8; 16] = *b"connection-ident";
const TCP: u32 = TLConnectionBrokerFlagInitialTCP as u32;
const WRITABLE: u32 = TLConnectionBrokerFlagReadWrite as u32;

/// A directory mkdtemp made under `base`, mode 0700, removed with its contents.
struct Temporary {
    /// The directory as realpath spells it.
    path: PathBuf,
}
impl Temporary {
    fn new(base: &str) -> Self {
        let mut template = format!("{base}/rotorfs-broker.XXXXXX\0").into_bytes();
        // SAFETY: a writable terminated template.
        assert!(!unsafe { libc::mkdtemp(template.as_mut_ptr().cast()) }.is_null());
        template.pop();
        let path = PathBuf::from(OsStr::from_bytes(&template));
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
        Self {
            path: fs::canonicalize(path).unwrap(),
        }
    }
    /// `relative` under the directory as realpath spells it.
    fn real(&self, relative: &str) -> Vec<u8> {
        self.path.join(relative).as_os_str().as_bytes().to_vec()
    }
    /// `relative` under the directory as Foundation standardizes it, without
    /// the leading /private.
    fn foundation(&self, relative: &str) -> Vec<u8> {
        self.real(relative)[b"/private".len()..].to_vec()
    }
    fn chmod(&self, relative: &str, mode: u32) {
        fs::set_permissions(self.path.join(relative), fs::Permissions::from_mode(mode)).unwrap();
    }
    fn directory(&self, relative: &str, mode: u32) {
        fs::create_dir(self.path.join(relative)).unwrap();
        self.chmod(relative, mode);
    }
    /// A socket bound at `relative`, through any symlinks on the way.
    fn socket(&self, relative: &str, mode: u32) -> UnixListener {
        let listener = UnixListener::bind(self.path.join(relative)).unwrap();
        self.chmod(relative, mode);
        listener
    }
    /// A symlink at `relative` to `target`, which is relative to the
    /// directory when `absolute`.
    fn link(&self, target: &str, relative: &str, absolute: bool) {
        let target = if absolute {
            self.path.join(target)
        } else {
            PathBuf::from(target)
        };
        symlink(target, self.path.join(relative)).unwrap();
    }
    /// `<relative>/b/<session>/s` for each session, every directory 0700 and
    /// each socket 0600.
    fn container(&self, relative: &str, sessions: &[&str]) {
        self.directory(relative, 0o700);
        self.directory(&format!("{relative}/b"), 0o700);
        for session in sessions {
            self.directory(&format!("{relative}/b/{session}"), 0o700);
            drop(self.socket(&format!("{relative}/b/{session}/s"), 0o600));
        }
    }
}
impl Drop for Temporary {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.path).unwrap();
    }
}
/// The per-user temporary directory, as confstr spells it under /var.
fn user_temporary() -> String {
    let mut buffer = [0 as c_char; libc::PATH_MAX as usize];
    let (name, output) = (libc::_CS_DARWIN_USER_TEMP_DIR, buffer.as_mut_ptr());
    // SAFETY: a writable buffer of the length given.
    let length = unsafe { libc::confstr(name, output, buffer.len()) };
    assert!(length > 0 && length <= buffer.len());
    // SAFETY: confstr terminated the value inside the buffer.
    let path = unsafe { CStr::from_ptr(buffer.as_ptr()) }.to_str().unwrap();
    path.trim_end_matches('/').to_string()
}

fn valid(socket: &[u8], root: &[u8]) -> bool {
    resolve(Some(socket), Some(root)).is_some()
}
fn message(outcome: &Outcome) -> &'static str {
    // SAFETY: failures carry a static terminated message.
    unsafe { CStr::from_ptr(outcome.message) }.to_str().unwrap()
}
fn credential(result: Result<Option<(Credential, OwnedFd)>, Outcome>) -> (Credential, OwnedFd) {
    match result {
        Ok(Some(value)) => value,
        Ok(None) => panic!("no credential"),
        Err(failure) => panic!("refused: {} ({})", message(&failure), failure.error),
    }
}
fn refused<T>(result: Result<T, Outcome>) -> (c_int, &'static str) {
    match result {
        Ok(_) => panic!("accepted"),
        Err(failure) => {
            assert!(!failure.success && failure.descriptor == -1);
            (failure.error, message(&failure))
        }
    }
}

/// The corpus the socket-path check runs over: a container `c` with valid
/// and malformed sessions, sessions of the wrong mode, kind or link, other
/// containers whose `b` is a link or has the wrong mode, containers named in
/// precomposed and decomposed Unicode, and sockets whose resolved paths are
/// 103 and 104 bytes long.
fn corpus(t: &Temporary) {
    let sessions = [
        "ABCDEF", "GHIJKL", "abc123", "ABCDE", "ABCDEFG", "ABC-EF", "ABC.EF",
    ];
    t.container("c", &sessions);
    for session in [
        "ABCDE\u{e9}",
        "ABC\u{feff}DEF",
        "MODE55",
        "MODE50",
        "SOCK70",
    ] {
        t.directory(&format!("c/b/{session}"), 0o700);
        drop(t.socket(&format!("c/b/{session}/s"), 0o600));
    }
    t.chmod("c/b/MODE55", 0o755);
    t.chmod("c/b/MODE50", 0o750);
    t.chmod("c/b/SOCK70/s", 0o700);
    for (session, mode) in [("SOCK44", 0o644), ("SOCK66", 0o666), ("SOCK00", 0o000)] {
        t.directory(&format!("c/b/{session}"), 0o700);
        drop(t.socket(&format!("c/b/{session}/s"), mode));
    }
    let others = [
        "FILE00", "DIRS00", "FIFO00", "SLINK1", "SLINK2", "SLINK3", "UPPERS", "SDOT00",
    ];
    for session in others.into_iter().chain(["DEEPER", "DEEPER/x"]) {
        t.directory(&format!("c/b/{session}"), 0o700);
    }
    fs::write(t.path.join("c/b/FILE00/s"), b"").unwrap();
    t.chmod("c/b/FILE00/s", 0o600);
    t.directory("c/b/DIRS00/s", 0o700);
    let fifo = CString::new(t.real("c/b/FIFO00/s")).unwrap();
    // SAFETY: a terminated path.
    assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o600) }, 0);
    fs::write(t.path.join("c/b/REGFIL"), b"").unwrap();
    for relative in ["else", "else/LINKD1", "else/sock"] {
        t.directory(relative, 0o700);
    }
    for socket in [
        "else/LINKD1/s",
        "else/sock/s",
        "c/b/SLINK3/t",
        "c/b/UPPERS/S",
        "c/b/SDOT00/s.",
        "c/b/DEEPER/x/s",
        "c/b/s",
    ] {
        drop(t.socket(socket, 0o600));
    }
    t.link("else/LINKD1", "c/b/LINKD1", true);
    t.link("GHIJKL", "c/b/LINKD2", false);
    t.link("../GHIJKL/s", "c/b/SLINK1/s", false);
    t.link("else/sock/s", "c/b/SLINK2/s", true);
    t.link("t", "c/b/SLINK3/s", false);
    t.link("c", "calias", true);
    for container in [
        "evil",
        "c5",
        "c6",
        "c7",
        "Mixed",
        "\u{feff}bom",
        "mid\u{feff}bom",
    ] {
        t.container(container, &["ABCDEF"]);
    }
    t.chmod("c5/b", 0o755);
    t.chmod("c6/b", 0o750);
    t.chmod("c7", 0o755);
    // c2/b and c4/b reach b2 through links; c3/b reaches b3, mode 0755.
    for relative in ["c2", "c3", "c4", "c8"] {
        t.directory(relative, 0o700);
    }
    for (relative, mode) in [("b2", 0o700), ("b3", 0o755)] {
        t.directory(relative, mode);
        t.directory(&format!("{relative}/ABCDEF"), 0o700);
        drop(t.socket(&format!("{relative}/ABCDEF/s"), 0o600));
    }
    t.link("b2", "c2/b", true);
    t.link("b3", "c3/b", true);
    t.link("b2", "b4", true);
    t.link("b4", "c4/b", true);
    fs::write(t.path.join("c8/b"), b"").unwrap();
    for (folder, name) in [
        ("n1", "Caf\u{e9}"),
        ("n2", "Cafe\u{301}"),
        ("n3", "\u{212a}"),
        ("n4", "\u{37e}"),
        ("n5", "\u{ac00}"),
        ("n6", "\u{1100}\u{1161}"),
    ] {
        t.directory(folder, 0o700);
        t.container(&format!("{folder}/{name}"), &["ABCDEF"]);
    }
    for (total, name, alias) in [(103, "L103", "a103"), (104, "L104", "a104")] {
        t.directory(name, 0o700);
        let pad = total - t.real(name).len() - "/".len() - "/b/ABCDEF/s".len();
        let long = format!("{name}/{}", "p".repeat(pad));
        t.directory(&long, 0o700);
        t.directory(&format!("{long}/b"), 0o700);
        t.directory(&format!("{long}/b/ABCDEF"), 0o700);
        t.link(&long, alias, true);
        drop(t.socket(&format!("{alias}/b/ABCDEF/s"), 0o600));
        assert_eq!(t.real(&format!("{long}/b/ABCDEF/s")).len(), total);
    }
}

/// The socket-path check over real containers. A socket path is the bytes
/// Foundation's fileSystemRepresentation gives (decomposed), a root the
/// spelling Foundation gives the container's `b` resolved and standardized;
/// each decision matches what Foundation's path standardization gives for
/// the same files.
#[test]
fn socket_path_corpus() {
    let t = Temporary::new("/private/tmp");
    corpus(&t);
    let root = t.foundation("c/b");
    let socket = t.real("c/b/ABCDEF/s");
    // The container's sockets, however the path spells them: dot segments,
    // runs of slashes, trailing slashes, a symlinked container, any case.
    for path in [
        "c/b/ABCDEF/s",
        "c/b/GHIJKL/s",
        "c/b/abc123/s",
        "c/b/ABCDEF/s/",
        "c/b/ABCDEF/s//",
        "c/b/ABCDEF/../ABCDEF/s",
        "c/b/GHIJKL/../ABCDEF/s",
        "c/b/ABCDEF/../GHIJKL/s",
        "c/../c/b/ABCDEF/s",
        "c/./b/ABCDEF/s",
        "c/b/./ABCDEF/s",
        "c/b/ABCDEF//s",
        "c//b//ABCDEF//s",
        "calias/b/ABCDEF/s",
        "C/B/ABCDEF/s",
    ] {
        assert!(valid(&t.real(path), &root), "{path}");
    }
    for path in [
        t.foundation("c/b/ABCDEF/s"),
        [b"/".as_slice(), &socket].concat(),
    ] {
        assert!(valid(&path, &root));
    }
    assert!(valid(&[b"//".as_slice(), &socket].concat(), &root));
    let upper = [b"/PRIVATE/TMP".as_slice(), &socket[b"/private/tmp".len()..]].concat();
    assert!(valid(&upper, &root));
    // A session that is not six ASCII letters and digits, a last component
    // other than `s`, a dot segment as session or socket, a socket at another
    // depth, or one that is missing, linked away, of another mode or kind.
    for path in [
        "c/b/ABCDE/s",
        "c/b/ABCDEFG/s",
        "c/b/ABC-EF/s",
        "c/b/ABC.EF/s",
        "c/b/ABCDE\u{e9}/s",
        "c/b/ABCDEe\u{301}/s",
        "c/b/ABC\u{feff}DEF/s",
        "c/b/abcdef/s",
        "c/b/UPPERS/s",
        "c/b/UPPERS/S",
        "c/b/ABCDEF/S",
        "c/b/SDOT00/s.",
        "c/b/ABCDEF/s/.",
        "c/b/ABCDEF/s/..",
        "c/b/ABCDEF/s/../s",
        "c/b/ABCDEF/s\u{feff}",
        "c/b/ABCDEF/./s",
        "c/b/../../evil/b/ABCDEF/s",
        "c/b/s",
        "c/b/DEEPER/x/s",
        "c/b/ZZZZZZ/s",
        "c/b/REGFIL/s",
        "c/b/LINKD1/s",
        "c/b/LINKD2/s",
        "c/b/SLINK1/s",
        "c/b/SLINK2/s",
        "c/b/SLINK3/s",
        "c/b/MODE55/s",
        "c/b/MODE50/s",
        "c/b/SOCK70/s",
        "c/b/SOCK44/s",
        "c/b/SOCK66/s",
        "c/b/SOCK00/s",
        "c/b/FILE00/s",
        "c/b/DIRS00/s",
        "c/b/FIFO00/s",
        "c/b/ABC\0EF/s",
        "c/b/ABCDEF/s\0junk",
        "b2/ABCDEF/s",
    ] {
        assert!(!valid(&t.real(path), &root), "{path}");
    }
    // Relative paths, a lone tilde, or a tilde path where no `~` leads to
    // the container, and paths outside any container.
    for path in [
        "c/b/ABCDEF/s",
        "./c/b/ABCDEF/s",
        "b/ABCDEF/s",
        "~/b/ABCDEF/s",
        "~",
        "",
        "/",
        "s",
    ] {
        assert!(!valid(path.as_bytes(), &root), "{path}");
    }
    assert!(!valid(
        b"/private/tmp/rotorfs-broker-501.ABCDEF/broker.sock",
        &root
    ));
    for prefix in ["\u{feff}", "\u{feff}\u{feff}"] {
        assert!(!valid(&[prefix.as_bytes(), &socket].concat(), &root));
    }
    // The root of each container decides, as Foundation resolves it: through
    // links to b2 (accepted) and b3 (mode 0755), its own `b` of the wrong
    // mode, or a container whose `b` is no directory.
    let check = |container: &str, socket: &str| valid(&t.real(socket), &t.foundation(container));
    assert!(check("evil/b", "c/../evil/b/ABCDEF/s"));
    assert!(check("b2", "c2/b/ABCDEF/s") && check("b2", "b2/ABCDEF/s"));
    assert!(check("b2", "c4/b/ABCDEF/s") && !check("b3", "c3/b/ABCDEF/s"));
    assert!(!check("c5/b", "c5/b/ABCDEF/s") && !check("c6/b", "c6/b/ABCDEF/s"));
    assert!(check("c7/b", "c7/b/ABCDEF/s") && !check("c8/b", "c8/b/ABCDEF/s"));
    assert!(check("Mixed/b", "MIXED/b/ABCDEF/s") && check("Mixed/b", "Mixed/b/ABCDEF/s"));
    for container in ["missing/b", "c/b/b", "evil/b"] {
        assert!(!check(container, "c/b/ABCDEF/s"), "{container}");
    }
    // A root that is not Foundation's spelling names no socket.
    assert!(!valid(&socket, &t.real("c/b")));
    assert!(!valid(
        &socket,
        &[b"\xef\xbb\xbf".as_slice(), &root].concat()
    ));
    // A file URL decomposes the container's name, so a name stored
    // precomposed refuses every socket, whichever form the path spells; one
    // stored decomposed, or one that does not decompose, accepts them.
    let named = |container: &str, given: &str, root: &str| {
        let socket = t.real(&format!("{container}/{given}/b/ABCDEF/s"));
        valid(&socket, &t.foundation(&format!("{container}/{root}/b")))
    };
    assert!(!named("n1", "Cafe\u{301}", "Cafe\u{301}") && !named("n1", "Caf\u{e9}", "Cafe\u{301}"));
    assert!(named("n2", "Cafe\u{301}", "Cafe\u{301}") && named("n2", "Caf\u{e9}", "Cafe\u{301}"));
    assert!(named("n3", "\u{212a}", "\u{212a}") && named("n3", "K", "\u{212a}"));
    assert!(!named("n4", ";", ";"));
    assert!(!named("n5", "\u{1100}\u{1161}", "\u{1100}\u{1161}"));
    assert!(named("n6", "\u{1100}\u{1161}", "\u{1100}\u{1161}"));
    assert!(check("\u{feff}bom/b", "\u{feff}bom/b/ABCDEF/s"));
    assert!(check("mid\u{feff}bom/b", "mid\u{feff}bom/b/ABCDEF/s"));
    assert!(!check("\u{feff}bom/b", "bom/b/ABCDEF/s"));
    // Shorter than sun_path, as given and as resolved: 103 bytes, not 104.
    let given = |total: usize, dots: bool| {
        let mut path = t.real("c");
        let extra = total - path.len() - "/b/ABCDEF/s".len();
        let run = if dots {
            "/.".repeat(extra / 2) + &"/".repeat(extra % 2)
        } else {
            "/".repeat(extra)
        };
        path.extend_from_slice(run.as_bytes());
        path.extend_from_slice(b"/b/ABCDEF/s");
        assert_eq!(path.len(), total);
        path
    };
    assert!(valid(&given(103, false), &root) && !valid(&given(104, false), &root));
    assert!(valid(&given(103, true), &root) && !valid(&given(104, true), &root));
    for (alias, accepted) in [("a103", true), ("a104", false)] {
        let long = fs::canonicalize(t.path.join(alias)).unwrap();
        let root = long.join("b").as_os_str().as_bytes()[b"/private".len()..].to_vec();
        assert_eq!(
            valid(&t.real(&format!("{alias}/b/ABCDEF/s")), &root),
            accepted
        );
        let resolved = long.join("b/ABCDEF/s").as_os_str().as_bytes().to_vec();
        assert_eq!(valid(&resolved, &root), accepted);
    }
    // A socket path without a file-system representation, or a container
    // that is not a file URL, names no socket.
    assert!(resolve(None, Some(&root)).is_none());
    assert!(resolve(Some(&socket), None).is_none());
    // The export reads the same two paths.
    let paths = |socket: &[u8], root: &[u8]| Paths {
        socket: socket.as_ptr(),
        socket_length: socket.len(),
        root: root.as_ptr(),
        root_length: root.len(),
    };
    let short = t.real("c/b/ABCDE/s");
    let (null_root, null_socket) = (
        Paths {
            root: ptr::null(),
            ..paths(&socket, &root)
        },
        Paths {
            socket: ptr::null(),
            ..paths(&socket, &root)
        },
    );
    // SAFETY: both paths live through each call.
    unsafe {
        assert!(RotorFSBrokerValid(&paths(&socket, &root)));
        assert!(!RotorFSBrokerValid(&paths(&short, &root)));
        assert!(!RotorFSBrokerValid(&null_root) && !RotorFSBrokerValid(&null_socket));
    }
}

/// The per-user temporary directory spells itself under /var, a symlink to
/// /private/var; a socket path in either spelling reaches the container whose
/// root Foundation spells under /var.
#[test]
fn socket_path_var_spellings() {
    let t = Temporary::new(&user_temporary());
    t.container("c", &["ABCDEF"]);
    let root = t.foundation("c/b");
    assert!(root.starts_with(b"/var/"));
    assert!(valid(&t.foundation("c/b/ABCDEF/s"), &root));
    assert!(valid(&t.real("c/b/ABCDEF/s"), &root));
    assert!(!valid(&t.real("c/b/ABCDEF/s"), &t.real("c/b")));
}

type Wire = [u8; RESPONSE];
/// A change to a valid response with the given flags.
type Change = (u32, fn(&mut Wire));
fn length16(wire: &mut Wire, at: usize, length: usize) {
    wire[at..at + 2].copy_from_slice(&(length as u16).to_be_bytes());
}
fn text(wire: &mut Wire, at: usize, size: usize, value: &[u8]) {
    wire[at..at + size].fill(0);
    wire[at..at + value.len()].copy_from_slice(value);
}
fn address(wire: &mut Wire, value: &[u8]) {
    text(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, address),
        ADDRESS,
        value,
    );
    length16(wire, 18, value.len());
}
fn host(wire: &mut Wire, value: &[u8]) {
    text(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, fallbackHost),
        HOST,
        value,
    );
    length16(wire, 20, value.len());
}
fn device(wire: &mut Wire, value: &[u8]) {
    text(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, deviceName),
        DEVICE,
        value,
    );
    length16(wire, 22, value.len());
}
fn name(wire: &mut Wire, value: &[u8]) {
    text(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, shareName),
        NAME,
        value,
    );
    put_u32(wire, 24, value.len() as u32);
}
fn lanes(wire: &mut Wire, count: u32) {
    put_u32(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, readLaneCount),
        count,
    );
}
const fn lane_offset(index: usize) -> usize {
    offset_of!(TLConnectionBrokerResponseWire, readLaneSockets) + index * SOCKET_PATH
}
const METADATA: usize = offset_of!(TLConnectionBrokerResponseWire, metadataSocket);
const FIRST_LANE: usize = lane_offset(0);
fn lane(wire: &mut Wire, index: usize, value: &[u8]) {
    text(wire, lane_offset(index), SOCKET_PATH, value);
}
fn metadata(wire: &mut Wire, value: &[u8]) {
    text(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, metadataSocket),
        SOCKET_PATH,
        value,
    );
}
fn identifier(wire: &mut Wire, at: usize, value: [u8; 16]) {
    wire[at..at + 16].copy_from_slice(&value);
}
const REGION: usize = offset_of!(TLConnectionBrokerResponseWire, regionName);
const REGION_BYTES: usize = offset_of!(TLConnectionBrokerResponseWire, regionBytes);
const LINK: usize = offset_of!(TLConnectionBrokerResponseWire, linkID);
/// The region `name` of `bytes` bytes on the link `link`.
fn shared(wire: &mut Wire, name: &[u8], bytes: u64, link: [u8; 16]) {
    text(wire, REGION, REGION_NAME, name);
    wire[REGION_BYTES..REGION_BYTES + 8].copy_from_slice(&bytes.to_be_bytes());
    identifier(wire, LINK, link);
}
fn no_route(wire: &mut Wire) {
    address(wire, b"");
    device(wire, b"");
}
fn route(wire: &mut Wire) {
    address(wire, b"127.0.0.1");
    device(wire, b"rdma_en3");
}
/// A valid response: RDMA with an address, a device and both GIDs, or with
/// the TCP flag a fallback host and no GIDs.
fn response(flags: u32) -> Wire {
    let mut wire = [0; RESPONSE];
    put_u32(&mut wire, 0, TLConnectionBrokerResponseMagic as u32);
    put_u32(&mut wire, 4, TLConnectionBrokerProtocolVersion as u32);
    put_u32(&mut wire, 12, flags);
    wire[16..18].copy_from_slice(&19820u16.to_be_bytes());
    name(&mut wire, b"Test");
    identifier(
        &mut wire,
        offset_of!(TLConnectionBrokerResponseWire, trustID),
        TRUST,
    );
    identifier(
        &mut wire,
        offset_of!(TLConnectionBrokerResponseWire, shareID),
        SHARE,
    );
    lanes(&mut wire, 1);
    if flags & TCP != 0 {
        host(&mut wire, b"peer.local");
    } else {
        route(&mut wire);
        identifier(
            &mut wire,
            offset_of!(TLConnectionBrokerResponseWire, clientGID),
            [0x11; 16],
        );
        identifier(
            &mut wire,
            offset_of!(TLConnectionBrokerResponseWire, serverGID),
            [0x22; 16],
        );
    }
    wire
}
fn decoded(wire: &Wire) -> Credential {
    match decode(wire) {
        Ok(value) => value,
        Err(failure) => panic!("refused: {}", message(&failure)),
    }
}
/// The refusal `change` makes of a valid response with `flags`.
fn refusal(flags: u32, change: impl Fn(&mut Wire)) -> (c_int, &'static str) {
    let mut wire = response(flags);
    change(&mut wire);
    refused(decode(&wire))
}
fn lane_paths(value: &Credential) -> Vec<&[u8]> {
    (0..value.lane_count as usize)
        .map(|index| &value.lanes[index][..value.lane_lengths[index] as usize])
        .collect()
}
fn string<const N: usize>(field: &[u8; N], length: impl Into<usize>) -> &[u8] {
    &field[..length.into()]
}

/// An RDMA credential carries its address, device, GIDs, identifiers, port
/// and access; a TCP credential its fallback host and no RDMA fields.
#[test]
fn decode_routes() {
    let direct = decoded(&response(0));
    assert_eq!(string(&direct.address, direct.address_length), b"127.0.0.1");
    assert_eq!(string(&direct.device, direct.device_length), b"rdma_en3");
    assert_eq!(string(&direct.name, direct.name_length as usize), b"Test");
    assert_eq!((direct.client, direct.server), ([0x11; 16], [0x22; 16]));
    assert_eq!(
        (direct.trust, direct.share, direct.port),
        (TRUST, SHARE, 19820)
    );
    assert!(!direct.writable && !direct.tcp && direct.host_length == 0);
    assert_eq!((direct.lane_count, direct.metadata_socket_length), (0, 0));
    let writable = decoded(&response(WRITABLE));
    assert!(writable.writable && !writable.tcp);
    let tcp = decoded(&response(TCP));
    assert!(tcp.tcp && !tcp.writable);
    assert_eq!(string(&tcp.host, tcp.host_length), b"peer.local");
    assert_eq!((tcp.address_length, tcp.device_length), (0, 0));
    assert_eq!((tcp.client, tcp.server), ([0; 16], [0; 16]));
    let scoped_address = b"fe80::1234:5678:abcd:ef01%en7";
    let mut scoped = response(0);
    address(&mut scoped, scoped_address);
    let scoped = decoded(&scoped);
    assert_eq!(
        string(&scoped.address, scoped.address_length),
        scoped_address
    );
}

/// A credential names a region by a length that is not zero, with a name
/// that is a terminated string in its zeroed field and the ID of a link; a
/// credential without a region carries zeros in all three, and a credential
/// for TCP never names one.
#[test]
fn decode_regions() {
    const NAMED: &[u8] = b"rotorfs.0123456789abcdef";
    let none = decoded(&response(0));
    assert!(!none.shared());
    assert_eq!(
        (none.region_name, none.region_bytes, none.link),
        ([0; REGION_NAME], 0, [0; 16])
    );
    assert!(!decoded(&response(TCP)).shared());
    for flags in [0, WRITABLE] {
        let mut wire = response(flags);
        shared(&mut wire, NAMED, 0x1_0203_0405, [0x4c; 16]);
        let value = decoded(&wire);
        assert!(value.shared());
        assert_eq!(
            (value.region_bytes, value.link),
            (0x1_0203_0405, [0x4c; 16])
        );
        assert_eq!(&value.region_name[..NAMED.len()], NAMED);
        assert!(value.region_name[NAMED.len()..].iter().all(|&b| b == 0));
    }
    // A name fills its field but its terminator, and a region is as long
    // as its length says, whatever that is.
    let longest = [b'r'; REGION_NAME - 1];
    let mut wire = response(0);
    shared(&mut wire, &longest, u64::MAX >> 1, [1; 16]);
    let value = decoded(&wire);
    assert_eq!(value.region_name[..REGION_NAME - 1], longest);
    assert_eq!(value.region_bytes, u64::MAX >> 1);
    // A lane's credential and a striped primary's name a region as an
    // unstriped one does.
    let mut striped = pair();
    shared(&mut striped, NAMED, 4096, [2; 16]);
    assert!(decoded(&striped).shared());
    let invalid = (libc::EPROTO, "invalid shared region");
    let with: [fn(&mut Wire); 7] = [
        // A region with no name, one that fills its field, one with a byte
        // after its terminator, and one with no link.
        |w| w[REGION..REGION + REGION_NAME].fill(0),
        |w| w[REGION..REGION + REGION_NAME].fill(b'r'),
        |w| w[REGION + REGION_NAME - 1] = b'r',
        |w| w[REGION + NAMED.len() + 1] = 1,
        |w| w[LINK..LINK + 16].fill(0),
        // No region, with a name or a link left behind.
        |w| w[REGION_BYTES..REGION_BYTES + 8].fill(0),
        |w| {
            w[REGION_BYTES..REGION_BYTES + 8].fill(0);
            w[REGION..REGION + REGION_NAME].fill(0);
        },
    ];
    for (index, change) in with.into_iter().enumerate() {
        let mut wire = response(0);
        shared(&mut wire, NAMED, 4096, [0x4c; 16]);
        change(&mut wire);
        assert_eq!(refused(decode(&wire)), invalid, "region change {index}");
    }
    let without: [fn(&mut Wire); 3] = [
        |w| w[REGION] = b'r',
        |w| w[REGION + REGION_NAME - 1] = 1,
        |w| w[LINK + 15] = 1,
    ];
    for (index, change) in without.into_iter().enumerate() {
        assert_eq!(refusal(0, change), invalid, "no region, change {index}");
    }
    // TCP shares no region with the Agent.
    let tcp = |w: &mut Wire| shared(w, NAMED, 4096, [0x4c; 16]);
    assert_eq!(refusal(TCP, tcp), invalid);
    // A rejected request reports its status, whatever its region says.
    let rejected = |w: &mut Wire| {
        put_u32(w, 8, libc::EACCES as u32);
        w[LINK] = 1;
    };
    assert_eq!(
        refusal(0, rejected),
        (libc::EACCES, "credential request was rejected")
    );
}

/// Every header field the decoder checks, with the error each failure takes:
/// a rejection status passes through, anything else malformed is EPROTO.
#[test]
fn decode_header_matrix() {
    let invalid = (libc::EPROTO, "invalid credential response");
    let rejected = |code| (code, "credential request was rejected");
    assert_eq!(refusal(0, |w| put_u32(w, 8, 13)), rejected(13));
    let rejected_without_magic = |w: &mut Wire| {
        put_u32(w, 8, 7);
        put_u32(w, 0, 0);
    };
    assert_eq!(refusal(0, rejected_without_magic), rejected(7));
    let changes: [Change; 24] = [
        (0, |w| put_u32(w, 0, 0)),
        (0, |w| put_u32(w, 4, 13)),
        (0, |w| put_u32(w, 12, 1 << 31)),
        (0, |w| w[16..18].fill(0)),
        (0, |w| put_u32(w, 28, 1)),
        (0, |w| length16(w, 18, ADDRESS)),
        (TCP, |w| length16(w, 20, HOST)),
        (0, |w| length16(w, 22, DEVICE)),
        (0, |w| put_u32(w, 24, 0)),
        (0, |w| put_u32(w, 24, NAME as u32 + 1)),
        (0, |w| device(w, b"")),
        (0, |w| address(w, b"")),
        (0, no_route),
        (0, |w| host(w, b"peer.local")),
        (0, |w| {
            identifier(
                w,
                offset_of!(TLConnectionBrokerResponseWire, clientGID),
                [0; 16],
            )
        }),
        (0, |w| {
            identifier(
                w,
                offset_of!(TLConnectionBrokerResponseWire, serverGID),
                [0; 16],
            )
        }),
        (TCP, |w| host(w, b"")),
        (TCP, route),
        (TCP, |w| device(w, b"rdma_en3")),
        (TCP, |w| address(w, b"127.0.0.1")),
        (TCP, |w| {
            w[offset_of!(TLConnectionBrokerResponseWire, clientGID)] = 1
        }),
        (TCP, |w| {
            w[offset_of!(TLConnectionBrokerResponseWire, serverGID)] = 1
        }),
        // The version before this one, and the one after.
        (0, |w| put_u32(w, 4, 16)),
        (WRITABLE | TCP, |w| put_u32(w, 4, 18)),
    ];
    for (index, (flags, change)) in changes.into_iter().enumerate() {
        assert_eq!(refusal(flags, change), invalid, "header change {index}");
    }
    // A name is strict UTF-8: a lone 0xA9 byte, which Foundation decodes to
    // U+FFFD, is refused like any other malformed byte.
    let unsafe_response = (libc::EPROTO, "unsafe credential response");
    let changes: [Change; 15] = [
        (0, |w| address(w, b"not-an-ip")),
        (0, |w| address(w, b"10.0.0.1\0junk")),
        (0, |w| address(w, b"10.0.0.1\xe9")),
        (0, |w| device(w, b"rdma-en3")),
        (0, |w| device(w, b"rdma\0en3")),
        (0, |w| device(w, b"rdma\xc3\xa9")),
        (0, |w| name(w, b"Te\xffst")),
        (0, |w| name(w, b"\xed\xa0\x80")),
        (0, |w| name(w, b"\xc0\xaf")),
        (0, |w| name(w, b"T\xa9st")),
        (0, |w| name(w, b"\xef\xbb\xbf\xa9")),
        (0, |w| {
            identifier(
                w,
                offset_of!(TLConnectionBrokerResponseWire, trustID),
                [0; 16],
            )
        }),
        (0, |w| {
            identifier(
                w,
                offset_of!(TLConnectionBrokerResponseWire, shareID),
                [0; 16],
            )
        }),
        (TCP, |w| host(w, b"peer\0local")),
        (TCP, |w| host(w, b"peer.l\xc3\xa9cal")),
    ];
    for (index, (flags, change)) in changes.into_iter().enumerate() {
        assert_eq!(
            refusal(flags, change),
            unsafe_response,
            "field change {index}"
        );
    }
    let count = (libc::EPROTO, "invalid read lane count");
    assert_eq!(refusal(0, |w| lanes(w, 0)), count);
    assert_eq!(refusal(0, |w| lanes(w, 5)), count);
    let tcp_lanes = |w: &mut Wire| {
        lanes(w, 2);
        lane(w, 0, b"/private/tmp/lane/s");
    };
    assert_eq!(refusal(TCP, tcp_lanes), count);
    // A name fills its field, holds any UTF-8, NULs among it, and keeps a
    // leading byte-order mark as text.
    for value in [
        [b'n'; NAME].as_slice(),
        b"Te\0st",
        "\u{ffff}\u{fdd0}\u{10ffff}".as_bytes(),
        b"\xef\xbb\xbfHi",
        b"\xef\xbb\xbf",
        b"\xef\xbb\xbf\xef\xbb\xbfHi",
        b"H\xef\xbb\xbfi",
    ] {
        let mut wire = response(0);
        name(&mut wire, value);
        let decoded = decoded(&wire);
        assert_eq!(string(&decoded.name, decoded.name_length as usize), value);
    }
}

/// Addresses are IPv4 literals or link-local IPv6 literals scoped to an
/// interface name; hosts are lowercase DNS names or such a scoped literal.
#[test]
fn decode_addresses_and_hosts() {
    let addresses = [
        (
            "0000000000000000000000000000000000000000000000001.2.3.4",
            true,
        ),
        ("127.0.0.1", true),
        ("01.2.3.4", true),
        ("255.255.255.255", true),
        ("fe80::1%a12345678901234", true),
        ("fe80::1%a123456789012345", false),
        ("febf::1%en_7", true),
        ("fec0::1%en7", false),
        ("fe80::1%en7\n", false),
        ("fe80::abcd%bridge0", true),
        ("fe80::1%", false),
        ("10.0.0.1%en7", false),
        ("host.local", false),
        ("fe80::1", false),
        ("fe80::1%7", false),
        ("fe80::1%en7%en8", false),
        ("::1%lo0", false),
        ("2001:db8::1%en7", false),
        ("fe80::1%En7", false),
    ];
    for (value, accepted) in addresses {
        let mut wire = response(0);
        address(&mut wire, value.as_bytes());
        assert_eq!(decode(&wire).is_ok(), accepted, "address {value}");
    }
    let longest = "a".repeat(253);
    let overlong = format!("{longest}a");
    let hosts = [
        ("fe80::1%en7", true),
        ("FE80::1%en7", true),
        ("peer.local", true),
        ("a", true),
        (longest.as_str(), true),
        (overlong.as_str(), false),
        ("peer..local", false),
        ("Peer.local", false),
        ("peer.local\n", false),
        ("-peer.local", false),
        ("peer.local.", false),
        ("peer_local", false),
        ("10.0.0.1%en7", false),
    ];
    for (value, accepted) in hosts {
        let mut wire = response(TCP);
        host(&mut wire, value.as_bytes());
        assert_eq!(decode(&wire).is_ok(), accepted, "host {value}");
    }
}

const PATHS: [&[u8]; 3] = [
    b"/private/tmp/rotorfs-lane-1/s",
    b"/private/tmp/rotorfs-lane-2/s",
    b"/private/tmp/rotorfs-lane-3/s",
];
/// A valid response with one sibling lane.
fn pair() -> Wire {
    let mut wire = response(0);
    lanes(&mut wire, 2);
    lane(&mut wire, 0, PATHS[0]);
    wire
}
fn with_metadata() -> Wire {
    let mut wire = pair();
    metadata(&mut wire, b"/private/tmp/rotorfs-metadata/s");
    wire
}

/// Up to three sibling lane paths and one metadata path, each a rooted path
/// in strict UTF-8 (a lone 0xA9 byte, which Foundation decodes to U+FFFD, is
/// refused), NUL-terminated in its zeroed field and distinct from the others.
#[test]
fn decode_lanes_and_metadata() {
    for count in 2..=4u32 {
        for flags in [0, WRITABLE] {
            let mut wire = response(flags);
            lanes(&mut wire, count);
            for (index, path) in PATHS.iter().take(count as usize - 1).enumerate() {
                lane(&mut wire, index, path);
            }
            let value = decoded(&wire);
            assert_eq!(lane_paths(&value), PATHS[..count as usize - 1]);
            assert_eq!(value.writable, flags == WRITABLE);
            assert!(!value.tcp && value.trust == TRUST && value.share == SHARE);
            assert_eq!((value.client, value.server), ([0x11; 16], [0x22; 16]));
        }
    }
    // A path fills its field but its terminator.
    let longest = format!("/{}", "\u{e9}".repeat(51));
    assert_eq!(longest.len(), SOCKET_PATH - 1);
    let mut boundary = pair();
    lane(&mut boundary, 0, longest.as_bytes());
    assert_eq!(lane_paths(&decoded(&boundary)), [longest.as_bytes()]);
    // The metadata sibling is no data lane.
    let value = decoded(&with_metadata());
    assert_eq!(value.lane_count, 1);
    let path = string(&value.metadata_socket, value.metadata_socket_length);
    assert_eq!(path, b"/private/tmp/rotorfs-metadata/s");
    assert_eq!(decoded(&pair()).metadata_socket_length, 0);
    let mut long_metadata = pair();
    metadata(&mut long_metadata, longest.as_bytes());
    let value = decoded(&long_metadata);
    let path = string(&value.metadata_socket, value.metadata_socket_length);
    assert_eq!(path, longest.as_bytes());
    let invalid = (libc::EPROTO, "invalid metadata control path");
    let unsafe_metadata = (libc::EPROTO, "unsafe metadata control path");
    let tcp_metadata = |w: &mut Wire| metadata(w, b"/private/tmp/metadata/s");
    assert_eq!(refusal(TCP, tcp_metadata), invalid);
    let cases: [(fn(&mut Wire), _); 9] = [
        (|w| w[METADATA..METADATA + SOCKET_PATH].fill(b'x'), invalid),
        (|w| w[METADATA + SOCKET_PATH - 1] = b'x', invalid),
        (
            |w| w[METADATA..METADATA + 2].copy_from_slice(b"\0x"),
            invalid,
        ),
        (|w| w[METADATA + 1] = 0xff, unsafe_metadata),
        (|w| metadata(w, b"/tmp/m\xa9/s"), unsafe_metadata),
        (|w| metadata(w, b"relative/path"), unsafe_metadata),
        (|w| metadata(w, b"~/metadata/s"), unsafe_metadata),
        (
            |w| metadata(w, b"\xef\xbb\xbf/private/tmp/m/s"),
            unsafe_metadata,
        ),
        (|w| metadata(w, PATHS[0]), unsafe_metadata),
    ];
    for (index, (change, expected)) in cases.into_iter().enumerate() {
        let mut wire = with_metadata();
        change(&mut wire);
        assert_eq!(refused(decode(&wire)), expected, "metadata change {index}");
    }
    let invalid_lane = (libc::EPROTO, "invalid read lane path");
    let unsafe_lane = (libc::EPROTO, "unsafe read lane path");
    let padding = (libc::EPROTO, "nonzero read lane padding");
    let cases: [(fn(&mut Wire), _); 11] = [
        (|w| lane(w, 0, b""), invalid_lane),
        (
            |w| w[FIRST_LANE..FIRST_LANE + SOCKET_PATH].fill(b'x'),
            invalid_lane,
        ),
        (|w| lane(w, 1, PATHS[1]), invalid_lane),
        (|w| w[lane_offset(2)] = b'/', invalid_lane),
        (|w| w[FIRST_LANE + PATHS[0].len() + 1] = b'x', padding),
        (|w| w[lane_offset(2) + 1] = b'x', padding),
        (|w| lane(w, 0, b"relative/path"), unsafe_lane),
        (|w| lane(w, 0, b"~/lane/s"), unsafe_lane),
        (|w| lane(w, 0, b"\xef\xbb\xbf/tmp/s"), unsafe_lane),
        (|w| w[FIRST_LANE + 1] = 0xff, unsafe_lane),
        (|w| lane(w, 0, b"/tmp/l\xa9/s"), unsafe_lane),
    ];
    for (index, (change, expected)) in cases.into_iter().enumerate() {
        let mut wire = pair();
        change(&mut wire);
        assert_eq!(refused(decode(&wire)), expected, "lane change {index}");
    }
    let mut duplicate = pair();
    lanes(&mut duplicate, 3);
    lane(&mut duplicate, 1, PATHS[0]);
    assert_eq!(refused(decode(&duplicate)), unsafe_lane);
    // A byte-order mark in front of a path that another lane spells without
    // it is refused for the mark, not taken for the other lane; after the
    // path it is part of the path.
    let mut marked = pair();
    lanes(&mut marked, 3);
    lane(&mut marked, 0, b"\xef\xbb\xbf/tmp/s");
    lane(&mut marked, 1, b"/tmp/s");
    assert_eq!(refused(decode(&marked)), unsafe_lane);
    lane(&mut marked, 0, b"/tmp/s\xef\xbb\xbf");
    let paths = [b"/tmp/s\xef\xbb\xbf".as_slice(), b"/tmp/s"];
    assert_eq!(lane_paths(&decoded(&marked)), paths);
}

const WRITER_COUNT: usize = offset_of!(TLConnectionBrokerResponseWire, writeLaneCount);
const fn writer_offset(index: usize) -> usize {
    offset_of!(TLConnectionBrokerResponseWire, writeLaneSockets) + index * SOCKET_PATH
}
const WRITER_PATHS: [&[u8]; 4] = [
    b"/private/tmp/rotorfs-writer-0/s",
    b"/private/tmp/rotorfs-writer-1/s",
    b"/private/tmp/rotorfs-writer-2/s",
    b"/private/tmp/rotorfs-writer-3/s",
];
fn writer(wire: &mut Wire, index: usize, value: &[u8]) {
    text(wire, writer_offset(index), SOCKET_PATH, value);
}
/// A valid response with `flags` for a session of `readers` read lanes that
/// lists `writers` write lanes.
fn listing(flags: u32, readers: u32, writers: u32) -> Wire {
    let mut wire = response(flags);
    lanes(&mut wire, readers);
    for (index, path) in PATHS.iter().take(readers as usize - 1).enumerate() {
        lane(&mut wire, index, path);
    }
    put_u32(&mut wire, WRITER_COUNT, writers);
    for (index, path) in WRITER_PATHS.iter().take(writers as usize).enumerate() {
        writer(&mut wire, index, path);
    }
    wire
}

/// A session that writes over RDMA lists a write lane for each of its read
/// lanes, the primary among them, or none: rooted paths in strict UTF-8,
/// each terminated in its zeroed field and no other member's path. A session
/// that does not write, or that runs over TCP, lists none.
#[test]
fn decode_write_lanes() {
    for readers in 1..=4u32 {
        let value = decoded(&listing(WRITABLE, readers, readers));
        let paths: Vec<&[u8]> = value.writers().collect();
        assert_eq!(paths, WRITER_PATHS[..readers as usize]);
        assert_eq!(lane_paths(&value), PATHS[..readers as usize - 1]);
        assert!(value.writable && !value.tcp);
        // None listed, as for a session that reads only.
        for flags in [0, WRITABLE] {
            let value = decoded(&listing(flags, readers, 0));
            assert_eq!((value.writer_count, value.writers().count()), (0, 0));
        }
    }
    let count = (libc::EPROTO, "invalid write lane count");
    // Fewer or more than the read lanes, a session that does not write, and
    // one over TCP.
    assert_eq!(refused(decode(&listing(WRITABLE, 2, 1))), count);
    assert_eq!(refused(decode(&listing(WRITABLE, 1, 2))), count);
    assert_eq!(refused(decode(&listing(WRITABLE, 4, 5))), count);
    assert_eq!(refused(decode(&listing(0, 2, 2))), count);
    assert_eq!(refused(decode(&listing(TCP | WRITABLE, 1, 1))), count);

    // A path fills its field but its terminator.
    let longest = format!("/{}", "\u{e9}".repeat(51));
    let mut boundary = listing(WRITABLE, 1, 1);
    writer(&mut boundary, 0, longest.as_bytes());
    let value = decoded(&boundary);
    assert_eq!(value.writers().collect::<Vec<_>>(), [longest.as_bytes()]);

    let invalid = (libc::EPROTO, "invalid write lane path");
    let unsafe_path = (libc::EPROTO, "unsafe write lane path");
    let padding = (libc::EPROTO, "nonzero write lane padding");
    let first = writer_offset(0);
    /// A change to a valid response and the refusal it earns.
    type Case<'a> = (&'a dyn Fn(&mut Wire), (c_int, &'static str));
    let cases: [Case; 14] = [
        (&|w| writer(w, 0, b""), invalid),
        (&|w| w[first..first + SOCKET_PATH].fill(b'x'), invalid),
        // A path where the count lists none.
        (&|w| writer(w, 2, WRITER_PATHS[2]), invalid),
        (&|w| w[writer_offset(3)] = b'/', invalid),
        (&|w| w[first + WRITER_PATHS[0].len() + 1] = b'x', padding),
        (&|w| w[writer_offset(3) + 1] = b'x', padding),
        (&|w| writer(w, 0, b"relative/path"), unsafe_path),
        (&|w| writer(w, 0, b"~/writer/s"), unsafe_path),
        (&|w| writer(w, 0, b"\xef\xbb\xbf/tmp/s"), unsafe_path),
        (&|w| w[first + 1] = 0xff, unsafe_path),
        (&|w| writer(w, 0, b"/tmp/w\xa9/s"), unsafe_path),
        // Another write lane's path, a read lane's, and the metadata path.
        (&|w| writer(w, 1, WRITER_PATHS[0]), unsafe_path),
        (&|w| writer(w, 1, PATHS[0]), unsafe_path),
        (
            &|w| {
                metadata(w, b"/private/tmp/rotorfs-metadata/s");
                writer(w, 0, b"/private/tmp/rotorfs-metadata/s");
            },
            unsafe_path,
        ),
    ];
    for (index, (change, expected)) in cases.into_iter().enumerate() {
        let mut wire = listing(WRITABLE, 2, 2);
        change(&mut wire);
        assert_eq!(refused(decode(&wire)), expected, "writer change {index}");
    }
}

/// A broker of this user in a container: a listener at `c/b/ABCDEF/s`.
struct Broker {
    temporary: Temporary,
    listener: UnixListener,
    socket: Vec<u8>,
    root: Vec<u8>,
}
impl Broker {
    fn new() -> Self {
        let temporary = Temporary::new("/private/tmp");
        temporary.container("c", &[]);
        temporary.directory("c/b/ABCDEF", 0o700);
        let listener = temporary.socket("c/b/ABCDEF/s", 0o600);
        Self {
            socket: temporary.real("c/b/ABCDEF/s"),
            root: temporary.foundation("c/b"),
            temporary,
            listener,
        }
    }
    /// Answers the next connection with `serve` on another thread, which
    /// sends what `serve` returns.
    fn serve(
        &self,
        serve: impl FnOnce(UnixStream) -> (Vec<u8>, bool) + Send + 'static,
    ) -> (thread::JoinHandle<()>, mpsc::Receiver<(Vec<u8>, bool)>) {
        let listener = self.listener.try_clone().unwrap();
        let (sender, receiver) = mpsc::channel();
        let handle = thread::spawn(move || {
            let stream = listener.accept().unwrap().0;
            sender.send(serve(stream)).unwrap();
        });
        (handle, receiver)
    }
    fn exchange(
        &self,
        pid: c_int,
        operation: u32,
        argument: u32,
    ) -> Result<Option<(Credential, OwnedFd)>, Outcome> {
        let (socket, root) = (Some(self.socket.as_slice()), Some(self.root.as_slice()));
        exchange(socket, root, pid, &CONNECTION, operation, argument)
    }
}
/// Reads a request of `length` bytes and answers it with `response`, then
/// reports what it read and whether the client closed its end.
fn answer(
    length: usize,
    response: Option<Wire>,
) -> impl FnOnce(UnixStream) -> (Vec<u8>, bool) + Send + 'static {
    move |mut stream| {
        let mut request = vec![0; length];
        stream.read_exact(&mut request).unwrap();
        if let Some(response) = response {
            stream.write_all(&response).unwrap();
        }
        (request, peer_closed(&mut stream))
    }
}
/// Whether the peer of `stream` has closed its end.
fn peer_closed(stream: &mut UnixStream) -> bool {
    let mut byte = [0; 1];
    stream.read(&mut byte).unwrap() == 0
}
fn magic(request: &[u8]) -> u64 {
    u32_at(request, 0) as u64
}
fn pid() -> c_int {
    // SAFETY: getpid only reads this process's identity.
    unsafe { libc::getpid() }
}
/// A socket option of plain data.
fn option<T>(fd: c_int, level: c_int, name: c_int) -> T {
    let mut value = MaybeUninit::<T>::zeroed();
    let mut length = size_of::<T>() as libc::socklen_t;
    let output = value.as_mut_ptr().cast();
    // SAFETY: a live descriptor and writable storage of the length given.
    let status = unsafe { libc::getsockopt(fd, level, name, output, &mut length) };
    assert_eq!((status, length as usize), (0, size_of::<T>()));
    // SAFETY: getsockopt filled the whole value, and the options read here
    // are plain data.
    unsafe { value.assume_init() }
}

/// The handover notice request carries its magic, the protocol version and
/// the connection, and comes back open: the broker's notice arrives on it
/// later, and the volume answers on the same connection before closing it.
#[test]
fn a_handover_notice_request_stays_open() {
    let broker = Broker::new();
    let (handle, requests) = broker.serve(|mut stream| {
        let mut request = vec![0; 24];
        stream.read_exact(&mut request).unwrap();
        let notice = TLConnectionBrokerHandoverNotice as u32;
        stream.write_all(&notice.to_be_bytes()).unwrap();
        let mut answer = [0; 4];
        stream.read_exact(&mut answer).unwrap();
        request.extend_from_slice(&answer);
        (request, peer_closed(&mut stream))
    });
    let paths = (Some(broker.socket.as_slice()), Some(broker.root.as_slice()));
    let Ok(socket) = notice(paths.0, paths.1, pid(), &CONNECTION) else {
        panic!("the notice request is refused");
    };
    let mut stream = UnixStream::from(socket);
    stream.set_nonblocking(false).unwrap();
    let mut word = [0; 4];
    stream.read_exact(&mut word).unwrap();
    assert_eq!(
        u32::from_be_bytes(word),
        TLConnectionBrokerHandoverNotice as u32
    );
    let drained = TLConnectionBrokerHandoverDrained as u32;
    stream.write_all(&drained.to_be_bytes()).unwrap();
    drop(stream);
    handle.join().unwrap();
    let (request, closed) = requests.recv().unwrap();
    assert!(closed && magic(&request) == TLConnectionBrokerHandoverNoticeMagic as u64);
    assert_eq!(
        u32_at(&request, 4) as u64,
        TLConnectionBrokerProtocolVersion as u64
    );
    assert_eq!(request[8..24], CONNECTION);
    assert_eq!(u32_at(&request, 24), drained);
}

/// Each request carries its magic, the protocol version and the connection,
/// and a resume report its outcome; a credential arrives with its connection,
/// close-on-exec, non-blocking, without SIGPIPE, with ten-second timeouts,
/// which a non-blocking call never waits for, and with the larger send and
/// receive buffers (`control::SOCKET_BUFFER_BYTES`). An access
/// intent or operation the protocol does not have is refused before any
/// connection, as is a broker PID that is no process or a path that is no
/// broker socket; a peer that is another process is refused before any byte
/// is sent.
#[test]
fn exchanges_with_a_broker() {
    let broker = Broker::new();
    for (intent, expected) in [
        (0, TLConnectionBrokerRequestMagic),
        (1, TLConnectionBrokerReadOnlyIntentMagic),
        (2, TLConnectionBrokerReadWriteIntentMagic),
    ] {
        let (handle, requests) = broker.serve(answer(24, Some(response(0))));
        let (value, socket) = credential(broker.exchange(pid(), 0, intent));
        assert_eq!(string(&value.address, value.address_length), b"127.0.0.1");
        assert_eq!(string(&value.device, value.device_length), b"rdma_en3");
        assert!(value.host_length == 0 && !value.tcp);
        let fd = socket.as_raw_fd();
        // SAFETY: a live descriptor; F_GETFD reads its flags.
        let flags = unsafe { libc::fcntl(fd, libc::F_GETFD) };
        assert_ne!(flags & libc::FD_CLOEXEC, 0);
        // SAFETY: as above; F_GETFL reads its status flags.
        let status = unsafe { libc::fcntl(fd, libc::F_GETFL) };
        assert!(status >= 0 && status & libc::O_NONBLOCK != 0);
        assert_eq!(option::<c_int>(fd, libc::SOL_SOCKET, libc::SO_NOSIGPIPE), 1);
        for name in [libc::SO_RCVTIMEO, libc::SO_SNDTIMEO] {
            let timeout = option::<libc::timeval>(fd, libc::SOL_SOCKET, name);
            assert_eq!((timeout.tv_sec, timeout.tv_usec), (10, 0));
        }
        // Asked for before the socket connected, and kept through it.
        for name in [libc::SO_SNDBUF, libc::SO_RCVBUF] {
            let size = option::<c_int>(fd, libc::SOL_SOCKET, name);
            assert_eq!(size as usize, crate::control::SOCKET_BUFFER_BYTES);
        }
        drop(socket);
        handle.join().unwrap();
        let (request, closed) = requests.recv().unwrap();
        assert!(closed && request.len() == 24 && magic(&request) == expected as u64);
        assert_eq!(
            u32_at(&request, 4) as u64,
            TLConnectionBrokerProtocolVersion as u64
        );
        assert_eq!(request[8..24], CONNECTION);
    }
    let outcome = TLConnectionBrokerResumeOutcomeReadOnlyDowngrade as u32;
    for (operation, argument, length, expected) in [
        (1, 3, 24, TLConnectionBrokerTerminalMagic),
        (3, outcome, 28, TLConnectionBrokerResumeReportMagic),
    ] {
        let (handle, requests) = broker.serve(answer(length, None));
        assert!(matches!(
            broker.exchange(pid(), operation, argument),
            Ok(None)
        ));
        handle.join().unwrap();
        let (request, closed) = requests.recv().unwrap();
        assert!(closed && magic(&request) == expected as u64 && request[8..24] == CONNECTION);
        assert_eq!(
            u32_at(&request, 4) as u64,
            TLConnectionBrokerProtocolVersion as u64
        );
        if operation == 3 {
            assert_eq!(u32_at(&request, 24), outcome);
        }
    }
    for (operation, argument, expected) in [
        (0, 3, "invalid mounted access intent"),
        (0, 99, "invalid mounted access intent"),
        (2, 0, "invalid broker operation"),
        (4, 0, "invalid broker operation"),
    ] {
        let failure = refused(broker.exchange(pid(), operation, argument));
        assert_eq!(failure, (libc::EINVAL, expected));
    }
    let invalid = (libc::EINVAL, "invalid broker resource");
    assert_eq!(refused(broker.exchange(0, 0, 0)), invalid);
    assert_eq!(refused(broker.exchange(-1, 0, 0)), invalid);
    for (socket, root) in [
        (b"/invalid".as_slice(), broker.root.as_slice()),
        (broker.socket.as_slice(), b"/invalid".as_slice()),
    ] {
        let failure = refused(exchange(Some(socket), Some(root), pid(), &CONNECTION, 0, 0));
        assert_eq!(failure, invalid);
    }
    // Nothing connected for those: the next connection is the next request.
    let (handle, requests) = broker.serve(|mut stream| {
        let mut rest = Vec::new();
        stream.read_to_end(&mut rest).unwrap();
        (rest, true)
    });
    let mismatch = (
        libc::EPERM,
        "foreground credential broker identity mismatch",
    );
    assert_eq!(refused(broker.exchange(pid() + 1, 3, 0)), mismatch);
    handle.join().unwrap();
    assert!(requests.recv().unwrap().0.is_empty());
}

/// A failed exchange closes its connection: a response that does not
/// decode, a broker that closes before answering, or one that answers short.
#[test]
fn failed_exchanges_close_the_connection() {
    let broker = Broker::new();
    let mut wrong = response(0);
    put_u32(&mut wrong, 0, 0);
    let (handle, requests) = broker.serve(answer(24, Some(wrong)));
    let invalid = (libc::EPROTO, "invalid credential response");
    assert_eq!(refused(broker.exchange(pid(), 0, 0)), invalid);
    handle.join().unwrap();
    assert!(requests.recv().unwrap().1);
    let reset = (libc::ECONNRESET, "credential exchange failed");
    for length in [0, RESPONSE - 1] {
        let (handle, _requests) = broker.serve(move |mut stream| {
            let mut request = [0; 24];
            stream.read_exact(&mut request).unwrap();
            stream.write_all(&response(0)[..length]).unwrap();
            (request.to_vec(), true)
        });
        assert_eq!(refused(broker.exchange(pid(), 0, 0)), reset);
        handle.join().unwrap();
    }
}

/// A socket no broker listens on any longer refuses the connection.
#[test]
fn refused_connection() {
    let Broker {
        temporary,
        listener,
        socket,
        root,
    } = Broker::new();
    drop(listener);
    assert!(valid(&socket, &root));
    let failure = refused(exchange(
        Some(&socket),
        Some(&root),
        pid(),
        &CONNECTION,
        0,
        0,
    ));
    let unavailable = "foreground credential broker is unavailable";
    assert_eq!(failure, (libc::ECONNREFUSED, unavailable));
    drop(temporary);
}

/// A connection keeps its session directory across an interruption, and the
/// session that resumes it binds the very same path; each request resolves
/// the path afresh and reaches whichever socket is bound there now.
#[test]
fn rebound_socket() {
    let mut broker = Broker::new();
    fs::remove_file(broker.temporary.path.join("c/b/ABCDEF/s")).unwrap();
    broker.listener = broker.temporary.socket("c/b/ABCDEF/s", 0o600);
    let (handle, requests) = broker.serve(answer(24, Some(response(TCP))));
    let (value, socket) = credential(broker.exchange(pid(), 0, 2));
    drop(socket);
    handle.join().unwrap();
    let request = requests.recv().unwrap().0;
    assert_eq!(
        magic(&request),
        TLConnectionBrokerReadWriteIntentMagic as u64
    );
    assert!(value.tcp);
    assert_eq!(string(&value.host, value.host_length), b"peer.local");
}

/// The export writes the credential and hands over the connection only when
/// a credential exchange succeeds.
#[test]
fn exchange_export() {
    let broker = Broker::new();
    let paths = Paths {
        socket: broker.socket.as_ptr(),
        socket_length: broker.socket.len(),
        root: broker.root.as_ptr(),
        root_length: broker.root.len(),
    };
    let call = |pid: c_int, operation: u32, output: *mut Credential| {
        // SAFETY: live paths and connection identifier; a credential request
        // gets writable storage for one credential.
        unsafe { RotorFSBrokerExchange(&paths, pid, CONNECTION.as_ptr(), operation, 1, output) }
    };
    let mut wire = response(WRITABLE);
    name(&mut wire, b"\xef\xbb\xbfShare");
    let (handle, requests) = broker.serve(answer(24, Some(wire)));
    let mut value = MaybeUninit::<Credential>::uninit();
    let outcome = call(pid(), 0, value.as_mut_ptr());
    assert!(outcome.success && outcome.error == 0 && outcome.message.is_null());
    assert!(outcome.descriptor >= 0);
    // SAFETY: a successful credential exchange wrote the credential.
    let value = unsafe { value.assume_init() };
    assert!(value.writable);
    let name = string(&value.name, value.name_length as usize);
    assert_eq!(name, b"\xef\xbb\xbfShare");
    // SAFETY: the export handed this descriptor over.
    drop(unsafe { OwnedFd::from_raw_fd(outcome.descriptor) });
    handle.join().unwrap();
    assert!(requests.recv().unwrap().1);
    let (handle, _requests) = broker.serve(answer(24, None));
    let outcome = call(pid(), 1, ptr::null_mut());
    handle.join().unwrap();
    assert!(outcome.success && outcome.descriptor == -1 && outcome.message.is_null());
    let outcome = call(0, 1, ptr::null_mut());
    assert!(!outcome.success && outcome.descriptor == -1 && outcome.error == libc::EINVAL);
    assert_eq!(message(&outcome), "invalid broker resource");
}

/// How a credential reaches the share: over RDMA, with the address, the
/// device and both GIDs, the sibling read lanes and the metadata sibling's
/// socket; or over TCP to the fallback host.
#[derive(Clone, Debug)]
enum Route {
    Rdma {
        address: Vec<u8>,
        device: Vec<u8>,
        client: [u8; 16],
        server: [u8; 16],
        lanes: Vec<Vec<u8>>,
        metadata: Option<Vec<u8>>,
        /// The region the lane shares with the Agent: its name, its length
        /// and its link's ID.
        region: Option<(Vec<u8>, u64, [u8; 16])>,
    },
    Tcp {
        host: Vec<u8>,
    },
}
/// A credential the broker sends.
#[derive(Clone, Debug)]
struct Sent {
    writable: bool,
    port: u16,
    name: Vec<u8>,
    trust: [u8; 16],
    share: [u8; 16],
    route: Route,
}
impl Sent {
    fn wire(&self) -> Wire {
        let tcp = matches!(self.route, Route::Tcp { .. });
        let mut wire =
            response(if self.writable { WRITABLE } else { 0 } | if tcp { TCP } else { 0 });
        wire[16..18].copy_from_slice(&self.port.to_be_bytes());
        name(&mut wire, &self.name);
        for (at, value) in [
            (
                offset_of!(TLConnectionBrokerResponseWire, trustID),
                self.trust,
            ),
            (
                offset_of!(TLConnectionBrokerResponseWire, shareID),
                self.share,
            ),
        ] {
            identifier(&mut wire, at, value);
        }
        match &self.route {
            Route::Rdma {
                address: literal,
                device: interface,
                client,
                server,
                lanes: paths,
                metadata: socket,
                region,
            } => {
                if let Some((name, bytes, link)) = region {
                    shared(&mut wire, name, *bytes, *link);
                }
                address(&mut wire, literal);
                device(&mut wire, interface);
                for (at, value) in [
                    (
                        offset_of!(TLConnectionBrokerResponseWire, clientGID),
                        *client,
                    ),
                    (
                        offset_of!(TLConnectionBrokerResponseWire, serverGID),
                        *server,
                    ),
                ] {
                    identifier(&mut wire, at, value);
                }
                lanes(&mut wire, paths.len() as u32 + 1);
                for (index, path) in paths.iter().enumerate() {
                    lane(&mut wire, index, path);
                }
                metadata(&mut wire, socket.as_deref().unwrap_or_default());
            }
            Route::Tcp { host: name } => host(&mut wire, name),
        }
        wire
    }
}
fn nonzero16() -> impl Strategy<Value = [u8; 16]> {
    any::<[u8; 16]>().prop_map(|mut value| {
        value[15] |= 1;
        value
    })
}
/// An interface name: a lowercase letter, then lowercase letters, digits
/// and underscores, shorter than IFNAMSIZ.
fn scope() -> impl Strategy<Value = String> {
    (
        prop::sample::select(vec!['e', 'b', 'u']),
        prop::collection::vec(prop::sample::select(vec!['n', '0', '7', '_', 'r']), 0..14),
    )
        .prop_map(|(first, rest)| std::iter::once(first).chain(rest).collect())
}
/// A link-local IPv6 literal scoped to an interface.
fn scoped() -> impl Strategy<Value = Vec<u8>> {
    (0x80..=0xbf_u8, any::<u16>(), any::<u16>(), scope()).prop_map(|(second, a, b, scope)| {
        format!("fe{second:02x}::{a:x}:{b:x}%{scope}").into_bytes()
    })
}
fn sent() -> impl Strategy<Value = Sent> {
    let ipv4 = any::<[u8; 4]>().prop_map(|[a, b, c, d]| format!("{a}.{b}.{c}.{d}").into_bytes());
    let device = prop::collection::vec(prop::sample::select(b"aZ09_".to_vec()), 1..DEVICE);
    // Distinct lanes, in an order the test's generator shuffles: a set
    // ordered by the process's hash seed would draw another order each run.
    let lanes = prop::collection::btree_set(any::<u16>(), 0..=LANES)
        .prop_map(|numbers| {
            numbers
                .into_iter()
                .map(|n| format!("/private/tmp/rotorfs-lane-{n}/s").into_bytes())
                .collect::<Vec<_>>()
        })
        .prop_shuffle();
    let metadata = prop::option::of(
        any::<u16>().prop_map(|n| format!("/private/tmp/rotorfs-metadata-{n}/s").into_bytes()),
    );
    let region = prop::option::of((
        prop::collection::vec(prop::sample::select(b"az09._-".to_vec()), 1..REGION_NAME),
        1..=u64::MAX >> 1,
        nonzero16(),
    ));
    let rdma = (
        prop_oneof![ipv4, scoped()],
        device,
        nonzero16(),
        nonzero16(),
        lanes,
        metadata,
        region,
    )
        .prop_map(
            |(address, device, client, server, lanes, metadata, region)| Route::Rdma {
                address,
                device,
                client,
                server,
                lanes,
                metadata,
                region,
            },
        );
    let label = prop::collection::vec(prop::sample::select(b"az09".to_vec()), 1..8);
    let tcp = prop_oneof![
        prop::collection::vec(label, 1..5).prop_map(|labels| labels.join(&b'.')),
        scoped(),
    ]
    .prop_map(|host| Route::Tcp { host });
    // A name of UTF-8 characters of one to four bytes, NUL among them, of
    // at most NAME bytes.
    let name = prop::collection::vec(
        prop::sample::select(vec![
            "a",
            "Z",
            " ",
            "\0",
            "\u{e9}",
            "\u{ffff}",
            "\u{10ffff}",
        ]),
        1..=NAME / 4,
    )
    .prop_map(|characters| characters.concat().into_bytes());
    (
        any::<bool>(),
        1..=u16::MAX,
        name,
        nonzero16(),
        nonzero16(),
        prop_oneof![rdma, tcp],
    )
        .prop_map(|(writable, port, name, trust, share, route)| Sent {
            writable,
            port,
            name,
            trust,
            share,
            route,
        })
}
/// A rule of the decoder that a change to a credential breaks.
#[derive(Clone, Copy, Debug)]
enum Rule {
    /// The magic or the version is another.
    Header,
    /// The port is zero.
    Port,
    /// A flag besides ReadWrite and InitialTCP is set.
    Flags,
    /// The word after the name's length is not zero.
    Reserved,
    /// A length runs past its field, or the name's is zero.
    Lengths,
    /// An RDMA credential lacks its address or its device; a TCP one has
    /// one of them.
    Pairing,
    /// An RDMA credential has a zero GID; a TCP one has a GID byte that is
    /// not zero.
    Gids,
    /// An RDMA credential has a fallback host; a TCP one has none.
    Host,
    /// The trust ID or the share ID is zero.
    Identity,
    /// The name is not UTF-8, or the address, host or device holds a byte
    /// none of their forms allows.
    Text,
    /// The read lane count is zero or more than the broker's maximum, or
    /// more than one over TCP.
    LaneCount,
    /// A lane repeats the one before it or the metadata path repeats a lane,
    /// a lane is not rooted, an unused lane holds a path, or a lane, the
    /// metadata path or an unused lane holds a byte after its terminator.
    Lanes,
    /// A region has no name, a name with no terminator or with a byte after
    /// it, or no link; a credential with no region, and every one for TCP,
    /// has a byte of a region's name or of a link's ID.
    Region,
}
const RULES: [Rule; 13] = [
    Rule::Header,
    Rule::Port,
    Rule::Flags,
    Rule::Reserved,
    Rule::Lengths,
    Rule::Pairing,
    Rule::Gids,
    Rule::Host,
    Rule::Identity,
    Rule::Text,
    Rule::LaneCount,
    Rule::Lanes,
    Rule::Region,
];
/// Breaks `rule` in the wire of `sent`, at the place `at` picks, with
/// `value` where the rule needs a number.
fn breach(sent: &Sent, wire: &mut Wire, rule: Rule, at: prop::sample::Index, value: u32) {
    const GIDS: usize = offset_of!(TLConnectionBrokerResponseWire, clientGID);
    let byte = (value % 255 + 1) as u8;
    let (paths, metadata_path, tcp) = match &sent.route {
        Route::Rdma {
            lanes, metadata, ..
        } => (lanes.as_slice(), metadata.as_deref(), false),
        Route::Tcp { .. } => (&[][..], None, true),
    };
    let region = match &sent.route {
        Route::Rdma { region, .. } => region.as_ref(),
        Route::Tcp { .. } => None,
    };
    match rule {
        Rule::Header => {
            let word = 4 * at.index(2);
            let changed = u32_at(wire, word) ^ value.max(1);
            put_u32(wire, word, changed);
        }
        Rule::Port => wire[16..18].fill(0),
        Rule::Flags => {
            let flags = u32_at(wire, 12) | 1 << (2 + value % 30);
            put_u32(wire, 12, flags);
        }
        Rule::Reserved => put_u32(wire, 28, value.max(1)),
        Rule::Lengths => {
            let past = |size: usize| size + value as usize % (0x1_0000 - size);
            match at.index(5) {
                0 => length16(wire, 18, past(ADDRESS)),
                1 => length16(wire, 20, past(HOST)),
                2 => length16(wire, 22, past(DEVICE)),
                3 => put_u32(wire, 24, 0),
                _ => put_u32(wire, 24, value.max(NAME as u32 + 1)),
            }
        }
        Rule::Pairing if tcp => {
            if at.index(2) == 0 {
                address(wire, b"127.0.0.1");
            } else {
                device(wire, b"rdma_en3");
            }
        }
        Rule::Pairing => length16(wire, [18, 22][at.index(2)], 0),
        Rule::Gids if tcp => wire[GIDS + at.index(32)] = byte,
        Rule::Gids => {
            let gid = GIDS + 16 * at.index(2);
            wire[gid..gid + 16].fill(0);
        }
        Rule::Host if tcp => length16(wire, 20, 0),
        Rule::Host => host(wire, b"peer.local"),
        Rule::Identity => {
            let identifier = [
                offset_of!(TLConnectionBrokerResponseWire, trustID),
                offset_of!(TLConnectionBrokerResponseWire, shareID),
            ][at.index(2)];
            wire[identifier..identifier + 16].fill(0);
        }
        Rule::Text => {
            let (field, text, bad) = match (value % 3, &sent.route) {
                (0, _) => (
                    offset_of!(TLConnectionBrokerResponseWire, shareName),
                    &sent.name,
                    0xff,
                ),
                (1, Route::Rdma { address, .. }) => (
                    offset_of!(TLConnectionBrokerResponseWire, address),
                    address,
                    b'!',
                ),
                (_, Route::Rdma { device, .. }) => (
                    offset_of!(TLConnectionBrokerResponseWire, deviceName),
                    device,
                    b'!',
                ),
                (_, Route::Tcp { host }) => (
                    offset_of!(TLConnectionBrokerResponseWire, fallbackHost),
                    host,
                    b'!',
                ),
            };
            wire[field + at.index(text.len())] = bad;
        }
        Rule::LaneCount if tcp => {
            // None, or sibling lanes with their paths, which TCP never has.
            let count = [0, 2, TLConnectionBrokerMaximumReadLanes as u32][at.index(3)];
            lanes(wire, count);
            for index in 0..count.saturating_sub(1) as usize {
                lane(
                    wire,
                    index,
                    format!("/private/tmp/rotorfs-lane-{index}/s").as_bytes(),
                );
            }
        }
        Rule::LaneCount => {
            let past = value.max(TLConnectionBrokerMaximumReadLanes as u32 + 1);
            lanes(wire, if at.index(2) == 0 { 0 } else { past });
        }
        Rule::Lanes if paths.is_empty() => {
            // An unused lane holds a path, or a byte after its first.
            let unused = at.index(LANES);
            if value.is_multiple_of(2) {
                lane(wire, unused, b"/private/tmp/rotorfs-lane-0/s");
            } else {
                wire[lane_offset(unused) + 1 + value as usize % (SOCKET_PATH - 1)] = byte;
            }
        }
        Rule::Lanes => {
            let index = at.index(paths.len());
            let path = &paths[index];
            // A byte after the terminator of a path of `length` bytes.
            let after = |length: usize| length + 1 + value as usize % (SOCKET_PATH - length - 1);
            match value % 4 {
                0 if paths.len() > 1 => {
                    let later = index.max(1);
                    lane(wire, later, &paths[later - 1]);
                }
                0 => metadata(wire, path),
                1 => wire[lane_offset(index)] = b'x',
                2 => wire[lane_offset(index) + after(path.len())] = byte,
                _ => wire[METADATA + after(metadata_path.map_or(0, <[u8]>::len))] = byte,
            }
        }
        Rule::Region => match region {
            Some((name, ..)) => match value % 4 {
                0 => wire[REGION..REGION + REGION_NAME].fill(0),
                1 => wire[REGION..REGION + REGION_NAME].fill(byte),
                2 if name.len() + 1 < REGION_NAME => {
                    let after = name.len() + 1 + at.index(REGION_NAME - name.len() - 1);
                    wire[REGION + after] = byte;
                }
                _ => wire[LINK..LINK + 16].fill(0),
            },
            // Any byte of the name or of the link's ID, with no length.
            None => {
                let places = REGION_NAME + 16;
                let place = at.index(places);
                let field = if place < REGION_NAME {
                    REGION + place
                } else {
                    LINK + place - REGION_NAME
                };
                wire[field] = byte;
            }
        },
    }
}
crate::property::properties! {
    cases = 256;

    /// A credential decodes to the fields the broker sent: the share's name
    /// and identifiers, the port and access, and the route's address,
    /// device, GIDs, lanes and metadata socket, or its host.
    #[test]
    fn credentials_decode_to_what_was_sent(sent in sent()) {
        let decoded = decode(&sent.wire()).map_err(|failure| message(&failure));
        prop_assert!(decoded.is_ok(), "{:?}", decoded.err());
        let value = decoded.unwrap();
        prop_assert_eq!(string(&value.name, value.name_length as usize), &sent.name[..]);
        prop_assert_eq!((value.trust, value.share), (sent.trust, sent.share));
        prop_assert_eq!((value.port, value.writable), (sent.port, sent.writable));
        match &sent.route {
            Route::Rdma { address, device, client, server, lanes, metadata, region } => {
                prop_assert!(!value.tcp && value.host_length == 0);
                let (name, bytes, link) = region.clone().unwrap_or_default();
                prop_assert_eq!(value.shared(), region.is_some());
                prop_assert_eq!((value.region_bytes, value.link), (bytes, link));
                prop_assert_eq!(&value.region_name[..name.len()], &name[..]);
                prop_assert!(value.region_name[name.len()..].iter().all(|&b| b == 0));
                prop_assert_eq!(string(&value.address, value.address_length), &address[..]);
                prop_assert_eq!(string(&value.device, value.device_length), &device[..]);
                prop_assert_eq!((value.client, value.server), (*client, *server));
                prop_assert_eq!(
                    lane_paths(&value),
                    lanes.iter().map(Vec::as_slice).collect::<Vec<_>>()
                );
                prop_assert_eq!(
                    string(&value.metadata_socket, value.metadata_socket_length),
                    metadata.as_deref().unwrap_or_default()
                );
            }
            Route::Tcp { host } => {
                prop_assert!(value.tcp);
                prop_assert_eq!(string(&value.host, value.host_length), &host[..]);
                prop_assert_eq!((value.address_length, value.device_length), (0, 0));
                prop_assert_eq!((value.client, value.server), ([0; 16], [0; 16]));
                prop_assert_eq!((value.lane_count, value.metadata_socket_length), (0, 0));
                prop_assert!(!value.shared() && value.link == [0; 16]);
            }
        }
    }

    /// Bytes written anywhere in a credential never make the decoder
    /// panic; a rejection status comes back as the error, and anything else
    /// it refuses is EPROTO. What it takes has every length inside its
    /// field.
    #[test]
    fn changed_credentials_refuse_with_their_status_or_eproto(
        sent in sent(),
        writes in prop::collection::vec(
            (
                any::<prop::sample::Index>(),
                prop_oneof![Just(0_u8), Just(1), Just(b'/'), Just(0xff), any::<u8>()],
            ),
            1..4,
        ),
        status in prop_oneof![4 => Just(None), 1 => any::<u32>().prop_map(Some)],
    ) {
        let mut wire = sent.wire();
        for (at, value) in writes {
            wire[at.index(RESPONSE)] = value;
        }
        if let Some(status) = status {
            put_u32(&mut wire, 8, status);
        }
        let status = u32::from_be_bytes(wire[8..12].try_into().unwrap());
        match decode(&wire) {
            Err(failure) => prop_assert_eq!(
                failure.error,
                if status == 0 { libc::EPROTO } else { status as c_int }
            ),
            Ok(value) => {
                prop_assert_eq!(status, 0);
                prop_assert!(usize::from(value.address_length) < ADDRESS);
                prop_assert!(usize::from(value.host_length) < HOST);
                prop_assert!(usize::from(value.device_length) < DEVICE);
                prop_assert!((1..=NAME).contains(&(value.name_length as usize)));
                prop_assert!(value.lane_count as usize <= LANES);
                prop_assert!(
                    value.lane_lengths.iter().all(|&length| usize::from(length) < SOCKET_PATH)
                );
                prop_assert!(usize::from(value.metadata_socket_length) < SOCKET_PATH);
                // A region has a terminated name and a link; no region has
                // neither.
                prop_assert_eq!(value.shared(), value.region_name[0] != 0);
                prop_assert_eq!(value.shared(), value.link != [0; 16]);
                prop_assert_eq!(value.region_name[REGION_NAME - 1], 0);
                prop_assert!(!(value.shared() && value.tcp));
            }
        }
    }

    /// A credential with any one of the decoder's rules broken is refused
    /// with EPROTO, whatever route, lanes and fields it has otherwise.
    #[test]
    fn credentials_breaking_a_rule_refuse_with_eproto(
        sent in sent(),
        rule in prop::sample::select(RULES.to_vec()),
        at in any::<prop::sample::Index>(),
        value in any::<u32>(),
    ) {
        let mut wire = sent.wire();
        breach(&sent, &mut wire, rule, at, value);
        prop_assert_eq!(
            decode(&wire).map(|_| ()).map_err(|failure| failure.error),
            Err(libc::EPROTO)
        );
    }
}
