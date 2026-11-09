//! The journal and its poll, and each event's classification over folders
//! mkdtemp makes under /private/tmp, with paths spelled as an FSEvents
//! stream spells them. A directory journaled plainly, (inode, 0, []), gained
//! a name; as a subtree, (inode, SUBTREE, name), the directory of that name
//! in it moved away, went away or was replaced; as gone, (inode, GONE,
//! name), the other item of that name in it did.
use super::*;
use proptest::prelude::*;
use std::{
    collections::HashMap,
    ffi::OsStr,
    fs::{self, File},
    os::unix::{
        ffi::OsStrExt,
        fs::{MetadataExt, PermissionsExt, symlink},
    },
    path::PathBuf,
};

const ITEM_INODE_META_MOD: u32 = 0x400;
const ITEM_MODIFIED: u32 = 0x1000;
const ITEM_FINDER_INFO_MOD: u32 = 0x2000;
const ITEM_CHANGE_OWNER: u32 = 0x4000;
const ITEM_XATTR_MOD: u32 = 0x8000;
const ITEM_IS_FILE: u32 = 0x1_0000;
const ITEM_IS_SYMLINK: u32 = 0x4_0000;
const CREATED_FILE: u32 = ITEM_CREATED | ITEM_IS_FILE;
const ID: u64 = 7;

/// A plain entry: a name appeared in the directory `inode`.
fn plain(inode: u64) -> Entry {
    (inode, 0, Vec::new())
}
/// A SUBTREE entry: the directory `name` in the directory `inode` moved
/// away, went away or was replaced.
fn subtree(inode: u64, name: &str) -> Entry {
    (
        inode,
        protocol::TLShareChangeSubtree as u32,
        name.as_bytes().to_vec(),
    )
}
/// A GONE entry: the item other than a directory `name` in the directory
/// `inode` was removed, renamed away or replaced.
fn gone(inode: u64, name: &str) -> Entry {
    (
        inode,
        protocol::TLShareChangeGone as u32,
        name.as_bytes().to_vec(),
    )
}

/// A shared folder mkdtemp made under /private/tmp, removed with its
/// contents, and the journal's descriptor of it.
struct Share {
    path: PathBuf,
    root: File,
}
impl Share {
    fn new() -> Self {
        let mut template = b"/private/tmp/rotorfs-changes.XXXXXX\0".to_vec();
        // SAFETY: a writable terminated template.
        assert!(!unsafe { libc::mkdtemp(template.as_mut_ptr().cast()) }.is_null());
        template.pop();
        let path = PathBuf::from(OsStr::from_bytes(&template));
        fs::create_dir(path.join("sub")).unwrap();
        let root = File::open(&path).unwrap();
        Self { path, root }
    }
    fn fd(&self) -> RawFd {
        self.root.as_raw_fd()
    }
    /// The absolute path of `relative`, as F_GETPATH spells the folder.
    fn path(&self, relative: &str) -> Vec<u8> {
        self.path.join(relative).as_os_str().as_bytes().to_vec()
    }
    fn inode(&self, relative: &str) -> u64 {
        fs::symlink_metadata(self.path.join(relative))
            .unwrap()
            .ino()
    }
    /// A journal watching the folder, polled once at 0, and the cursor
    /// that poll answered.
    fn journal(&self) -> (Changes, u64) {
        let changes = Changes::new(ID);
        changes.started(self.fd());
        let Ok(Poll::Reset {
            journal: ID,
            cursor,
        }) = changes.poll(0, 0, 0.)
        else {
            panic!("a first poll resets");
        };
        (changes, cursor)
    }
    /// What one batch at 1 journals: the entries, or None when it reset.
    fn journaled(&self, events: &[(&[u8], u32)]) -> Option<Vec<Entry>> {
        let (changes, cursor) = self.journal();
        changes.note(self.fd(), events, 1.);
        match changes.poll(ID, cursor, 2.).unwrap() {
            Poll::Changes { entries, .. } => Some(entries),
            Poll::Reset { .. } => None,
        }
    }
}
impl Drop for Share {
    fn drop(&mut self) {
        // The folders a walk test closes are opened again for the removal.
        for name in ["closed", "searchable"] {
            let _ = fs::set_permissions(self.path.join(name), fs::Permissions::from_mode(0o700));
        }
        let _ = fs::remove_dir_all(&self.path);
    }
}

#[test]
fn a_poll_answers_each_directory_once_after_its_cursor() {
    let share = Share::new();
    let changes = Changes::new(ID);
    changes.started(share.fd());
    assert_eq!(
        changes.poll(0, 0, 0.),
        Ok(Poll::Reset {
            journal: ID,
            cursor: 1
        })
    );
    {
        let mut journal = changes.lock();
        journal.append(plain(10));
        journal.append(plain(11));
        // A directory journaled again moves to the newest sequence.
        journal.append(plain(10));
    }
    let answer = |cursor| changes.poll(ID, cursor, 1.).unwrap();
    let changed = |directories: &[u64]| Poll::Changes {
        journal: ID,
        cursor: 4,
        entries: directories.iter().map(|&inode| plain(inode)).collect(),
    };
    assert_eq!(answer(1), changed(&[11, 10]));
    assert_eq!(answer(2), changed(&[11, 10]));
    assert_eq!(answer(3), changed(&[10]));
    assert_eq!(answer(4), changed(&[]));
    let reset = Poll::Reset {
        journal: ID,
        cursor: 4,
    };
    // A cursor past the head, or another journal's, resets.
    assert_eq!(answer(5), reset);
    assert_eq!(changes.poll(ID + 1, 4, 1.), Ok(reset));
    assert_eq!(
        Changes::new(0).lock().id,
        1,
        "a journal's name is never the client's 0"
    );
}

/// A plain entry is keyed by its directory and a SUBTREE entry by its
/// directory and name: an entry journaled again moves to the newest
/// sequence, while a directory's plain entry and its SUBTREE entries of
/// other names stay apart, each where it was last journaled.
#[test]
fn entries_are_keyed_by_directory_and_name() {
    let share = Share::new();
    let (changes, cursor) = share.journal();
    {
        let mut journal = changes.lock();
        journal.append(subtree(10, "a"));
        journal.append(plain(10));
        journal.append(subtree(10, "b"));
        journal.append(subtree(11, "a"));
        journal.append(subtree(10, "a"));
        journal.append(plain(11));
    }
    let answer = |from| changes.poll(ID, from, 1.).unwrap();
    let changed = |entries: &[Entry]| Poll::Changes {
        journal: ID,
        cursor: cursor + 6,
        entries: entries.to_vec(),
    };
    assert_eq!(
        answer(cursor),
        changed(&[
            plain(10),
            subtree(10, "b"),
            subtree(11, "a"),
            subtree(10, "a"),
            plain(11)
        ])
    );
    assert_eq!(answer(cursor + 4), changed(&[subtree(10, "a"), plain(11)]));
}

/// Capacity counts entries, not directories: a directory's plain entry and
/// its SUBTREE entry count twice.
#[test]
fn the_oldest_entry_leaves_at_capacity_and_raises_the_floor() {
    let share = Share::new();
    let changes = Changes::new(ID);
    changes.started(share.fd());
    // Each directory journaled plainly and as a subtree.
    let entry = |n: u64| match n % 2 {
        1 => subtree(n / 2, "gone"),
        _ => plain(n / 2),
    };
    {
        let mut journal = changes.lock();
        for n in 0..=CAPACITY as u64 {
            journal.append(entry(n));
        }
        // Sequences 2 through 1026; the first entry, at 2, left.
        assert_eq!((journal.head, journal.floor), (1026, 2));
    }
    assert_eq!(
        changes.poll(ID, 1, 0.),
        Ok(Poll::Reset {
            journal: ID,
            cursor: 1026
        })
    );
    assert_eq!(
        changes.poll(ID, 2, 0.),
        Ok(Poll::Changes {
            journal: ID,
            cursor: 1026,
            entries: (1..=CAPACITY as u64).map(entry).collect(),
        })
    );
}

#[test]
fn a_reset_a_stop_and_a_restart_each_cut_the_cursor_off() {
    let share = Share::new();
    let (changes, cursor) = share.journal();
    changes.lock().append(plain(10));
    changes.lock().reset();
    assert_eq!(
        changes.poll(ID, cursor, 0.),
        Ok(Poll::Reset {
            journal: ID,
            cursor: cursor + 2
        })
    );
    changes.stopped();
    assert_eq!(changes.poll(ID, cursor + 2, 0.), Err(libc::ENOTSUP));
    // A batch while no stream runs changes nothing.
    changes.note(share.fd(), &[(&share.path("sub/new"), CREATED_FILE)], 1.);
    changes.started(share.fd());
    assert_eq!(
        changes.poll(ID, cursor + 2, 0.),
        Ok(Poll::Reset {
            journal: ID,
            cursor: cursor + 3
        })
    );
}

/// A journal no stream feeds answers each poll with Reset, since nothing
/// watched the folder, and wants a stream from the first poll on; the
/// stream's start resets it again. Once IDLE_SECONDS pass without a poll it
/// wants none: it goes dormant and resets, and its next poll answers Reset
/// and wants a stream again. ENOTSUP is only for a wanted stream that failed
/// to start, and ends with the want.
#[test]
fn a_poll_wants_a_stream_until_the_journal_idles() {
    let share = Share::new();
    let new = share.path("sub/new");
    let sub = share.inode("sub");
    let changes = Changes::new(ID);
    let reset = |cursor| {
        Ok(Poll::Reset {
            journal: ID,
            cursor,
        })
    };
    assert!(!changes.wanted(0.), "nobody polled yet");
    assert_eq!(changes.poll(0, 0, 1.), reset(0));
    assert!(changes.wanted(1.));
    // Before the start, a batch is ignored and every poll resets.
    changes.note(share.fd(), &[(&new, CREATED_FILE)], 1.);
    assert_eq!(changes.poll(ID, 0, 1.), reset(0));
    changes.started(share.fd());
    assert_eq!(changes.poll(ID, 0, 2.), reset(1), "the start resets again");
    changes.note(share.fd(), &[(&new, CREATED_FILE)], 2.);
    assert_eq!(
        changes.poll(ID, 1, 10.),
        Ok(Poll::Changes {
            journal: ID,
            cursor: 2,
            entries: vec![plain(sub)]
        })
    );
    assert!(
        changes.wanted(10. + IDLE_SECONDS),
        "the want lasts IDLE_SECONDS"
    );
    assert!(!changes.wanted(11. + IDLE_SECONDS));
    // Dormant: reset, and deaf to what the stream delivers until it halts.
    changes.note(share.fd(), &[(&new, CREATED_FILE)], 11. + IDLE_SECONDS);
    let later = 20. + IDLE_SECONDS;
    assert_eq!(changes.poll(ID, 2, later), reset(3));
    assert!(changes.wanted(later));
    assert_eq!(
        changes.poll(ID, 3, later),
        reset(3),
        "until a stream starts"
    );
    // A wanted stream that failed to start refuses polls, which keep the
    // want, and the journal is dormant again once they stop.
    changes.stopped();
    assert_eq!(changes.poll(ID, 3, later), Err(libc::ENOTSUP));
    assert!(changes.wanted(later + IDLE_SECONDS));
    assert_eq!(
        changes.poll(ID, 3, later + IDLE_SECONDS),
        Err(libc::ENOTSUP)
    );
    assert!(
        changes.wanted(later + 2. * IDLE_SECONDS),
        "a refused poll keeps the want"
    );
    assert!(!changes.wanted(later + 2. * IDLE_SECONDS + 1.));
    assert_eq!(
        changes.poll(ID, 3, later + 2. * IDLE_SECONDS + 1.),
        reset(4)
    );
}

#[test]
fn a_name_that_appears_journals_its_directory() {
    let share = Share::new();
    fs::write(share.path.join("sub/new"), []).unwrap();
    fs::write(share.path.join("top"), []).unwrap();
    fs::create_dir(share.path.join("sub/folder")).unwrap();
    symlink("new", share.path.join("sub/link")).unwrap();
    let (sub, root) = (share.inode("sub"), share.inode(""));
    for (relative, flags, directory) in [
        ("sub/new", CREATED_FILE, sub),
        ("top", CREATED_FILE, root),
        ("sub/folder", ITEM_CREATED | ITEM_IS_DIR, sub),
        ("sub/link", ITEM_CREATED | ITEM_IS_SYMLINK, sub),
        (
            "sub/new",
            CREATED_FILE | ITEM_MODIFIED | ITEM_XATTR_MOD,
            sub,
        ),
    ] {
        assert_eq!(
            share.journaled(&[(&share.path(relative), flags)]),
            Some(vec![plain(directory)]),
            "{relative} {flags:#x}"
        );
    }
    let (new, top, folder) = (
        share.path("sub/new"),
        share.path("top"),
        share.path("sub/folder"),
    );
    assert_eq!(
        share.journaled(&[
            (&new, CREATED_FILE),
            (&top, CREATED_FILE),
            (&folder, ITEM_CREATED | ITEM_IS_DIR),
        ]),
        Some(vec![plain(root), plain(sub)]),
        "a batch journals each directory once, at its last name"
    );
}

/// A directory that moved or went away journals its parent with SUBTREE and
/// its name, the path's last component, and then its parent plainly, found
/// by the same walk, instead of resetting the journal: a replaced directory
/// too, whose events the stream coalesced, and each path of a move, with
/// its own name. A parent that went away is skipped. One batch journals each
/// (directory, name) once, at its last event, and a directory's plain entry
/// apart from its SUBTREE ones.
#[test]
fn a_directory_that_moves_or_goes_away_journals_its_parent_and_name_as_a_subtree() {
    let share = Share::new();
    fs::create_dir(share.path.join("other")).unwrap();
    fs::create_dir(share.path.join("sub/inner")).unwrap();
    let (sub, other, root) = (share.inode("sub"), share.inode("other"), share.inode(""));
    for (relative, flags, directory, name) in [
        ("sub/inner", ITEM_RENAMED | ITEM_IS_DIR, sub, "inner"),
        ("sub/gone", ITEM_REMOVED | ITEM_IS_DIR, sub, "gone"),
        (
            "sub/gone",
            ITEM_REMOVED | ITEM_CREATED | ITEM_IS_DIR,
            sub,
            "gone",
        ),
        (
            "sub/inner",
            ITEM_CREATED | ITEM_RENAMED | ITEM_IS_DIR,
            sub,
            "inner",
        ),
        ("sub", ITEM_RENAMED | ITEM_IS_DIR, root, "sub"),
        (
            "other",
            ITEM_REMOVED | ITEM_IS_DIR | ITEM_XATTR_MOD,
            root,
            "other",
        ),
    ] {
        assert_eq!(
            share.journaled(&[(&share.path(relative), flags)]),
            Some(vec![subtree(directory, name), plain(directory)]),
            "{relative} {flags:#x}"
        );
    }
    let moved = ITEM_RENAMED | ITEM_IS_DIR;
    assert_eq!(
        share.journaled(&[
            (&share.path("sub/away"), moved),
            (&share.path("other/here"), moved)
        ]),
        Some(vec![
            subtree(sub, "away"),
            plain(sub),
            subtree(other, "here"),
            plain(other)
        ]),
        "a move journals the parents of both its paths, each with its name"
    );
    assert_eq!(
        share.journaled(&[(&share.path("gone/inner"), ITEM_REMOVED | ITEM_IS_DIR)]),
        Some(vec![]),
        "a parent that went away has an event of its own"
    );
    let removed = ITEM_REMOVED | ITEM_IS_DIR;
    let (new, gone, left) = (
        share.path("sub/new"),
        share.path("sub/gone"),
        share.path("sub/left"),
    );
    assert_eq!(
        share.journaled(&[
            (&new, CREATED_FILE),
            (&gone, removed),
            (&left, removed),
            (&gone, removed),
            (&new, CREATED_FILE)
        ]),
        Some(vec![subtree(sub, "left"), subtree(sub, "gone"), plain(sub)]),
        "each (directory, name) once, and the plain entry apart"
    );
}

#[test]
fn both_spellings_of_the_folder_map() {
    let share = Share::new();
    let sub = share.inode("sub");
    let mut nofirmlink = b"/System/Volumes/Data".to_vec();
    nofirmlink.extend_from_slice(&share.path("sub/new"));
    assert_eq!(
        share.journaled(&[(&nofirmlink, CREATED_FILE)]),
        Some(vec![plain(sub)])
    );
    let mut trailing = share.path("sub/folder");
    trailing.push(b'/');
    assert_eq!(
        share.journaled(&[(&trailing, ITEM_CREATED | ITEM_IS_DIR)]),
        Some(vec![plain(sub)])
    );
    // A subtree's name is the last component, without the trailing '/'.
    assert_eq!(
        share.journaled(&[(&trailing, ITEM_REMOVED | ITEM_IS_DIR)]),
        Some(vec![subtree(sub, "folder"), plain(sub)])
    );
    // The folder's own name is not one a client looks up in it.
    assert_eq!(
        share.journaled(&[(&share.path(""), ITEM_CREATED | ITEM_IS_DIR)]),
        Some(vec![])
    );
}

#[test]
fn events_the_journal_cannot_follow_reset_it() {
    let share = Share::new();
    fs::write(share.path.join("sub/new"), []).unwrap();
    let new = share.path("sub/new");
    let mut cases = Vec::new();
    for flag in [
        MUST_SCAN_SUB_DIRS,
        USER_DROPPED,
        KERNEL_DROPPED,
        EVENT_IDS_WRAPPED,
        ROOT_CHANGED,
        MOUNT,
        UNMOUNT,
    ] {
        cases.push((new.clone(), flag));
    }
    // The folder itself moving or going away, with or without a trailing
    // '/'.
    let folder = share.path.as_os_str().as_bytes();
    cases.push((folder.to_vec(), ITEM_RENAMED | ITEM_IS_DIR));
    cases.push((share.path(""), ITEM_REMOVED | ITEM_IS_DIR));
    // Paths outside the folder, one sharing its name's first bytes.
    cases.push((b"/private/tmp/elsewhere/new".to_vec(), CREATED_FILE));
    let mut sibling = share.path.as_os_str().as_bytes().to_vec();
    sibling.extend_from_slice(b"x/new");
    cases.push((sibling, CREATED_FILE));
    // A path long enough that the kernel may have cut it, as the kernel
    // spells it: without the firmlink, so from 20 bytes short of TRUNCATED
    // as the stream delivers it. A name renamed into a directory that long
    // arrives as the directory's own path.
    let firmlink = b"/System/Volumes/Data";
    let deep = ["a", "b", "c"].map(|letter| letter.repeat(200)).join("/");
    let mut cut = share.path(&format!("sub/{deep}/"));
    let mut short = cut.clone();
    cut.resize(TRUNCATED - firmlink.len(), b'd');
    short.resize(TRUNCATED - firmlink.len() - 1, b'n');
    fs::create_dir_all(OsStr::from_bytes(&cut)).unwrap();
    let mut spelled = firmlink.to_vec();
    spelled.extend_from_slice(&cut);
    cases.push((cut.clone(), CREATED_FILE));
    cases.push((cut.clone(), ITEM_RENAMED | ITEM_IS_FILE));
    cases.push((cut, ITEM_REMOVED | ITEM_IS_DIR));
    cases.push((spelled, CREATED_FILE));
    for (path, flags) in &cases {
        assert_eq!(
            share.journaled(&[(path, *flags)]),
            None,
            "{} {flags:#x}",
            String::from_utf8_lossy(path)
        );
    }
    assert_eq!(
        share.journaled(&[
            (&new, CREATED_FILE),
            (&share.path("sub"), ITEM_RENAMED | ITEM_IS_DIR),
            (&new, KERNEL_DROPPED)
        ]),
        None,
        "a batch that resets journals nothing"
    );
    assert_eq!(
        share.journaled(&[(&short, CREATED_FILE)]),
        Some(vec![plain(share.inode(&format!("sub/{deep}")))]),
        "a path one byte shorter as the kernel spells it is resolved"
    );
}

/// An item other than a directory that was removed journals its parent
/// with GONE and its name, found by the same walk; one renamed, at either of
/// its paths, or made and removed within the latency window, journals its
/// parent plainly too, since a name appeared. A parent that went away is
/// skipped, and one batch journals each (directory, name) once, at its last
/// event.
#[test]
fn an_item_that_goes_away_journals_its_parent_and_name_as_gone() {
    let share = Share::new();
    fs::create_dir(share.path.join("other")).unwrap();
    let (sub, other, root) = (share.inode("sub"), share.inode("other"), share.inode(""));
    for (relative, flags, expected) in [
        (
            "sub/gone",
            ITEM_REMOVED | ITEM_IS_FILE,
            vec![gone(sub, "gone")],
        ),
        (
            "top",
            ITEM_REMOVED | ITEM_IS_SYMLINK,
            vec![gone(root, "top")],
        ),
        (
            "sub/gone",
            ITEM_REMOVED | ITEM_IS_FILE | ITEM_XATTR_MOD,
            vec![gone(sub, "gone")],
        ),
        (
            "sub/new",
            ITEM_RENAMED | ITEM_IS_FILE,
            vec![gone(sub, "new"), plain(sub)],
        ),
        (
            "sub/link",
            ITEM_RENAMED | ITEM_IS_SYMLINK,
            vec![gone(sub, "link"), plain(sub)],
        ),
        // A name that came and went still names its directory.
        (
            "sub/gone",
            CREATED_FILE | ITEM_REMOVED,
            vec![gone(sub, "gone"), plain(sub)],
        ),
    ] {
        assert_eq!(
            share.journaled(&[(&share.path(relative), flags)]),
            Some(expected),
            "{relative} {flags:#x}"
        );
    }
    let renamed = ITEM_RENAMED | ITEM_IS_FILE;
    assert_eq!(
        share.journaled(&[
            (&share.path("sub/away"), renamed),
            (&share.path("other/here"), renamed)
        ]),
        Some(vec![
            gone(sub, "away"),
            plain(sub),
            gone(other, "here"),
            plain(other)
        ]),
        "a rename journals the parents of both its paths, each with its name"
    );
    assert_eq!(
        share.journaled(&[(&share.path("gone/file"), ITEM_REMOVED | ITEM_IS_FILE)]),
        Some(vec![]),
        "a parent that went away has an event of its own"
    );
    let removed = ITEM_REMOVED | ITEM_IS_FILE;
    let (new, a, b) = (
        share.path("sub/new"),
        share.path("sub/a"),
        share.path("sub/b"),
    );
    assert_eq!(
        share.journaled(&[
            (&new, CREATED_FILE),
            (&a, removed),
            (&b, removed),
            (&a, removed),
            (&new, CREATED_FILE)
        ]),
        Some(vec![gone(sub, "b"), gone(sub, "a"), plain(sub)]),
        "each (directory, name) once, and the plain entry apart"
    );
}

/// A batch that takes more than GONE_NAMES names away from one directory
/// journals that directory once with GONE and no name, at the last of
/// them, instead of each name; another directory's names, and the
/// directory's SUBTREE and plain entries, stay as they are. GONE_NAMES names
/// stay named.
#[test]
fn a_batch_that_takes_many_names_from_one_directory_journals_it_once() {
    let share = Share::new();
    let (sub, root) = (share.inode("sub"), share.inode(""));
    let removed = ITEM_REMOVED | ITEM_IS_FILE;
    let paths: Vec<Vec<u8>> = (0..=GONE_NAMES)
        .map(|n| share.path(&format!("sub/f{n}")))
        .collect();
    let (top, folder) = (share.path("top"), share.path("sub/folder"));
    let mut batch: Vec<(&[u8], u32)> = paths
        .iter()
        .map(|path| (path.as_slice(), removed))
        .collect();
    batch.push((&top, removed));
    batch.push((&folder, ITEM_REMOVED | ITEM_IS_DIR));
    assert_eq!(
        share.journaled(&batch),
        Some(vec![
            (sub, protocol::TLShareChangeGone as u32, Vec::new()),
            gone(root, "top"),
            subtree(sub, "folder"),
            plain(sub)
        ])
    );
    let named: Vec<(&[u8], u32)> = paths[1..]
        .iter()
        .map(|path| (path.as_slice(), removed))
        .collect();
    assert_eq!(
        share.journaled(&named),
        Some(
            (1..=GONE_NAMES)
                .map(|n| gone(sub, &format!("f{n}")))
                .collect()
        ),
        "GONE_NAMES names stay named"
    );
}

#[test]
fn content_and_metadata_changes_are_skipped() {
    let share = Share::new();
    for flags in [
        ITEM_MODIFIED | ITEM_IS_FILE,
        ITEM_INODE_META_MOD | ITEM_IS_FILE,
        ITEM_XATTR_MOD | ITEM_IS_DIR,
        ITEM_CHANGE_OWNER | ITEM_IS_FILE,
        ITEM_FINDER_INFO_MOD | ITEM_IS_FILE,
    ] {
        assert_eq!(
            share.journaled(&[(&share.path("sub/new"), flags)]),
            Some(vec![]),
            "{flags:#x}"
        );
        // Before any path work: even a path outside the folder is skipped.
        assert_eq!(
            share.journaled(&[(b"/private/tmp/elsewhere/new", flags)]),
            Some(vec![]),
            "{flags:#x}"
        );
    }
}

#[test]
fn a_walk_that_cannot_reach_the_directory_skips_the_event() {
    let share = Share::new();
    fs::write(share.path.join("file"), []).unwrap();
    symlink("sub", share.path.join("link")).unwrap();
    let closed = share.path.join("closed");
    fs::create_dir(&closed).unwrap();
    let searchable = share.path.join("searchable");
    fs::create_dir_all(searchable.join("inner")).unwrap();
    let inner = share.inode("searchable/inner");
    fs::set_permissions(&closed, fs::Permissions::from_mode(0o000)).unwrap();
    fs::set_permissions(&searchable, fs::Permissions::from_mode(0o311)).unwrap();
    for relative in [
        // The directory is gone (ENOENT), or a file (ENOTDIR).
        "gone/new",
        "file/new",
        // A symlink is never followed.
        "link/new",
        // No right to search it (EACCES).
        "closed/new",
    ] {
        assert_eq!(
            share.journaled(&[(&share.path(relative), CREATED_FILE)]),
            Some(vec![]),
            "{relative}"
        );
    }
    assert_eq!(
        share.journaled(&[(&share.path("searchable/inner/new"), CREATED_FILE)]),
        Some(vec![plain(inner)]),
        "a directory the server may only search is walked through"
    );
}

#[test]
fn an_idle_journal_resets_instead_of_resolving() {
    let share = Share::new();
    let new = share.path("sub/new");
    let sub = share.inode("sub");
    let changes = Changes::new(ID);
    changes.started(share.fd());
    // Nobody polled yet.
    changes.note(share.fd(), &[(&new, CREATED_FILE)], 0.);
    assert_eq!(
        changes.poll(ID, 1, 0.),
        Ok(Poll::Reset {
            journal: ID,
            cursor: 2
        })
    );
    changes.note(share.fd(), &[(&new, CREATED_FILE)], IDLE_SECONDS);
    assert_eq!(
        changes.poll(ID, 2, IDLE_SECONDS),
        Ok(Poll::Changes {
            journal: ID,
            cursor: 3,
            entries: vec![plain(sub)]
        }),
        "a journal polled within the idle period resolves"
    );
    changes.note(share.fd(), &[(&new, CREATED_FILE)], 2. * IDLE_SECONDS + 1.);
    assert_eq!(
        changes.poll(ID, 3, 2. * IDLE_SECONDS + 1.),
        Ok(Poll::Reset {
            journal: ID,
            cursor: 4
        })
    );
}

#[test]
fn a_restarted_stream_maps_the_moved_folder() {
    let mut share = Share::new();
    let sub = share.inode("sub");
    let (changes, cursor) = share.journal();
    let mut moved = share.path.clone().into_os_string();
    moved.push("-moved");
    fs::rename(&share.path, &moved).unwrap();
    let old = share.path("sub/new");
    share.path = PathBuf::from(moved);
    changes.started(share.fd());
    let Ok(Poll::Reset { cursor, .. }) = changes.poll(ID, cursor, 0.) else {
        panic!("a restart resets");
    };
    changes.note(share.fd(), &[(&share.path("sub/new"), CREATED_FILE)], 1.);
    assert_eq!(
        changes.poll(ID, cursor, 1.),
        Ok(Poll::Changes {
            journal: ID,
            cursor: cursor + 1,
            entries: vec![plain(sub)]
        })
    );
    changes.note(share.fd(), &[(&old, CREATED_FILE)], 1.);
    assert_eq!(
        changes.poll(ID, cursor + 1, 1.),
        Ok(Poll::Reset {
            journal: ID,
            cursor: cursor + 2
        }),
        "the old path no longer maps"
    );
}

/// The journal as its contract states it, with no queue and no floor: the
/// last sequence of each entry journaled since the last reset, the head, and
/// the head that reset left. A cursor still reaches back far enough exactly
/// when at most CAPACITY distinct entries were journaled after it, since an
/// entry leaves only once CAPACITY newer distinct entries are held.
struct Model {
    stream: Stream,
    polled: Option<f64>,
    head: u64,
    reset_head: u64,
    last: HashMap<Entry, u64>,
}
impl Model {
    fn new() -> Self {
        Self {
            stream: Stream::Dormant,
            polled: None,
            head: 0,
            reset_head: 0,
            last: HashMap::new(),
        }
    }
    fn reset(&mut self) {
        self.head += 1;
        self.reset_head = self.head;
        self.last.clear();
    }
    fn append(&mut self, entry: Entry) {
        self.head += 1;
        self.last.insert(entry, self.head);
    }
    fn idle(&self, now: f64) -> bool {
        self.polled.is_none_or(|polled| now - polled > IDLE_SECONDS)
    }
    fn started(&mut self) {
        self.stream = Stream::Watching;
        self.reset();
    }
    fn wanted(&mut self, now: f64) -> bool {
        if !self.idle(now) {
            return true;
        }
        if self.stream != Stream::Dormant {
            self.stream = Stream::Dormant;
            self.reset();
        }
        false
    }
    /// A batch whose events mean `classes`, in order.
    fn note(&mut self, classes: impl IntoIterator<Item = Class>, now: f64) {
        if self.stream != Stream::Watching {
            return;
        }
        if self.idle(now) {
            self.reset();
            return;
        }
        let mut entries = Vec::new();
        for class in classes {
            match class {
                Class::Skip => {}
                Class::Reset => {
                    self.reset();
                    return;
                }
                Class::Entries(classified) => entries.extend(classified),
            }
        }
        for entry in entries {
            self.append(entry);
        }
    }
    fn poll(&mut self, journal: u64, cursor: u64, now: f64) -> Result<Poll, c_int> {
        self.polled = Some(now);
        let reset = Poll::Reset {
            journal: ID,
            cursor: self.head,
        };
        match self.stream {
            Stream::Refused => return Err(libc::ENOTSUP),
            Stream::Dormant => return Ok(reset),
            Stream::Watching => {}
        }
        let mut newer: Vec<(u64, &Entry)> = self
            .last
            .iter()
            .filter(|&(_, &sequence)| sequence > cursor)
            .map(|(entry, &sequence)| (sequence, entry))
            .collect();
        if journal != ID || cursor < self.reset_head || cursor > self.head || newer.len() > CAPACITY
        {
            return Ok(reset);
        }
        newer.sort_unstable();
        Ok(Poll::Changes {
            journal: ID,
            cursor: self.head,
            entries: newer.into_iter().map(|(_, entry)| entry.clone()).collect(),
        })
    }
    /// The oldest cursor a reply still reaches back from: the sequence of the
    /// newest entry that CAPACITY newer distinct entries pushed out, or the
    /// reset's head.
    fn edge(&self) -> u64 {
        let mut sequences: Vec<u64> = self.last.values().copied().collect();
        sequences.sort_unstable_by(|a, b| b.cmp(a));
        sequences.get(CAPACITY).copied().unwrap_or(self.reset_head)
    }
}

/// One event of a batch over the share's folder, and what it means.
#[derive(Clone, Copy, Debug)]
enum Event {
    /// A name appeared in sub, or in the folder itself.
    Created { in_sub: bool },
    /// The directory `name` in sub, or in the folder itself, moved away or
    /// went away.
    Moved {
        in_sub: bool,
        name: &'static str,
        removed: bool,
    },
    /// The file `name` in sub, or in the folder itself, was renamed or
    /// removed.
    Gone {
        in_sub: bool,
        name: &'static str,
        removed: bool,
    },
    /// A file's contents changed.
    Content,
    /// The stream lost events, with the flag that says so.
    Lost(u32),
    /// A name appeared outside the folder.
    Outside,
    /// A name appeared in a directory that is not there.
    Missing,
}
impl Event {
    fn wire(self, share: &Share) -> (Vec<u8>, u32) {
        let place = |in_sub: bool, name: &str| match in_sub {
            true => share.path(&format!("sub/{name}")),
            false => share.path(name),
        };
        match self {
            Event::Created { in_sub } => (place(in_sub, "new"), CREATED_FILE),
            Event::Moved {
                in_sub,
                name,
                removed,
            } => (
                place(in_sub, name),
                ITEM_IS_DIR | if removed { ITEM_REMOVED } else { ITEM_RENAMED },
            ),
            Event::Gone {
                in_sub,
                name,
                removed,
            } => (
                place(in_sub, name),
                ITEM_IS_FILE | if removed { ITEM_REMOVED } else { ITEM_RENAMED },
            ),
            Event::Content => (share.path("sub/new"), ITEM_MODIFIED | ITEM_IS_FILE),
            Event::Lost(flag) => (share.path("sub/new"), flag | CREATED_FILE),
            Event::Outside => (b"/private/tmp/elsewhere/new".to_vec(), CREATED_FILE),
            Event::Missing => (share.path("gone/new"), CREATED_FILE),
        }
    }
    /// What the event means for a journal of the share whose sub and root
    /// directories are the inodes `sub` and `root`.
    fn class(self, sub: u64, root: u64) -> Class {
        let parent = |in_sub| if in_sub { sub } else { root };
        match self {
            Event::Created { in_sub } => Class::Entries(vec![plain(parent(in_sub))]),
            Event::Moved { in_sub, name, .. } => {
                Class::Entries(vec![subtree(parent(in_sub), name), plain(parent(in_sub))])
            }
            Event::Gone {
                in_sub,
                name,
                removed: true,
            } => Class::Entries(vec![gone(parent(in_sub), name)]),
            Event::Gone { in_sub, name, .. } => {
                Class::Entries(vec![gone(parent(in_sub), name), plain(parent(in_sub))])
            }
            Event::Content | Event::Missing => Class::Skip,
            Event::Lost(_) | Event::Outside => Class::Reset,
        }
    }
}

/// How a poll picks its cursor from what the journal holds.
#[derive(Clone, Copy, Debug)]
enum Cursor {
    /// This many sequences behind the head.
    Behind(u64),
    /// This many past the head.
    Past(u64),
    /// Next to the last reset's head.
    Reset(i64),
    /// Next to the oldest cursor a reply reaches back from.
    Edge(i64),
    Zero,
}
impl Cursor {
    fn of(self, model: &Model) -> u64 {
        match self {
            Cursor::Behind(back) => model.head.saturating_sub(back),
            Cursor::Past(ahead) => model.head + ahead,
            Cursor::Reset(step) => model.reset_head.saturating_add_signed(step),
            Cursor::Edge(step) => model.edge().saturating_add_signed(step),
            Cursor::Zero => 0,
        }
    }
}

/// One step of a journal's life.
#[derive(Clone, Debug)]
enum Op {
    /// The journal's own append of one of a few entries, so that entries
    /// come back and move to the newest sequence.
    Append(Entry),
    /// `count` distinct plain entries from `first` on: enough, once or
    /// twice, to fill the journal and push its oldest entries out.
    Burst {
        first: u64,
        count: u64,
    },
    /// A batch of the stream's events, `advance` seconds later.
    Note {
        advance: f64,
        events: Vec<Event>,
    },
    Poll {
        advance: f64,
        journal: u64,
        cursor: Cursor,
    },
    Wanted {
        advance: f64,
    },
    Started,
    Stopped,
}

fn op() -> impl Strategy<Value = Op> {
    // Steps of the clock, mostly short, some on either side of IDLE_SECONDS.
    let advance = || {
        prop_oneof![
            4 => Just(0.),
            4 => Just(1.),
            1 => prop::sample::select(vec![599., 600., 601., 10_000.]),
        ]
    };
    let name = || prop::sample::select(vec!["a", "b"]);
    let event = prop_oneof![
        3 => any::<bool>().prop_map(|in_sub| Event::Created { in_sub }),
        3 => (any::<bool>(), name(), any::<bool>())
            .prop_map(|(in_sub, name, removed)| Event::Moved { in_sub, name, removed }),
        2 => (any::<bool>(), name(), any::<bool>())
            .prop_map(|(in_sub, name, removed)| Event::Gone { in_sub, name, removed }),
        1 => Just(Event::Content),
        1 => prop::sample::select(vec![
            MUST_SCAN_SUB_DIRS,
            USER_DROPPED,
            KERNEL_DROPPED,
            EVENT_IDS_WRAPPED,
            ROOT_CHANGED,
            MOUNT,
            UNMOUNT,
        ])
        .prop_map(Event::Lost),
        1 => Just(Event::Outside),
        1 => Just(Event::Missing),
    ];
    let journal = prop_oneof![6 => Just(ID), 1 => Just(ID + 1), 1 => Just(0)];
    let cursor = prop_oneof![
        4 => (0..4_u64).prop_map(Cursor::Behind),
        1 => (1..3_u64).prop_map(Cursor::Past),
        2 => (-1..=1_i64).prop_map(Cursor::Reset),
        3 => (-1..=1_i64).prop_map(Cursor::Edge),
        1 => Just(Cursor::Zero),
    ];
    prop_oneof![
        6 => (0..6_u64, prop::option::of((name(), any::<bool>()))).prop_map(|(inode, name)| {
            Op::Append(match name {
                None => plain(inode),
                Some((name, true)) => subtree(inode, name),
                Some((name, false)) => gone(inode, name),
            })
        }),
        2 => (
            prop::sample::select(vec![0_u64, 400, 2000]),
            prop::sample::select(vec![300_u64, 700, 1100]),
        )
            .prop_map(|(first, count)| Op::Burst { first, count }),
        4 => (advance(), prop::collection::vec(event, 1..4))
            .prop_map(|(advance, events)| Op::Note { advance, events }),
        8 => (advance(), journal, cursor).prop_map(
            |(advance, journal, cursor)| Op::Poll {
                advance,
                journal,
                cursor
            }
        ),
        2 => advance().prop_map(|advance| Op::Wanted { advance }),
        2 => Just(Op::Started),
        1 => Just(Op::Stopped),
    ]
}

/// Every poll answers what the model answers, through appends that move
/// entries, bursts that push the oldest out, batches that journal, skip or
/// reset, starts, stops and idle periods: the entries after the cursor, each
/// once, oldest first, or Reset exactly when the cursor is another
/// journal's, past the head, older than the last reset or more than CAPACITY
/// distinct entries back. A poll repeated at once answers the same.
#[test]
fn polls_answer_what_the_journal_model_answers() {
    // One folder serves every case: a journal only reads its spellings and
    // walks it, and no case changes it.
    let share = Share::new();
    let (sub, root) = (share.inode("sub"), share.inode(""));
    crate::property::check(256, prop::collection::vec(op(), 1..80), |ops| {
        // A journal watching the folder, as the first poll and the start it
        // wants leave it.
        let changes = Changes::new(ID);
        let mut model = Model::new();
        prop_assert_eq!(changes.poll(0, 0, 0.), model.poll(0, 0, 0.));
        changes.started(share.fd());
        model.started();
        let mut now = 0.;
        for op in ops {
            match op {
                Op::Append(entry) => {
                    changes.lock().append(entry.clone());
                    model.append(entry);
                }
                Op::Burst { first, count } => {
                    let mut journal = changes.lock();
                    for inode in (1 << 40) + first..(1 << 40) + first + count {
                        journal.append(plain(inode));
                        model.append(plain(inode));
                    }
                }
                Op::Note { advance, events } => {
                    now += advance;
                    let wire: Vec<(Vec<u8>, u32)> =
                        events.iter().map(|event| event.wire(&share)).collect();
                    let batch: Vec<(&[u8], u32)> = wire
                        .iter()
                        .map(|(path, flags)| (path.as_slice(), *flags))
                        .collect();
                    changes.note(share.fd(), &batch, now);
                    model.note(events.iter().map(|event| event.class(sub, root)), now);
                }
                Op::Poll {
                    advance,
                    journal,
                    cursor,
                } => {
                    now += advance;
                    let cursor = cursor.of(&model);
                    let answer = changes.poll(journal, cursor, now);
                    prop_assert_eq!(&answer, &model.poll(journal, cursor, now));
                    prop_assert_eq!(&changes.poll(journal, cursor, now), &answer);
                }
                Op::Wanted { advance } => {
                    now += advance;
                    prop_assert_eq!(changes.wanted(now), model.wanted(now));
                }
                Op::Started => {
                    changes.started(share.fd());
                    model.started();
                }
                Op::Stopped => {
                    changes.stopped();
                    model.stream = Stream::Refused;
                }
            }
            let journal = changes.lock();
            prop_assert_eq!(journal.head, model.head);
            prop_assert!(journal.entries.len() <= CAPACITY);
        }
        Ok(())
    });
}
