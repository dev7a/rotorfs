//! The share's change journal: the directories where names appeared, as the
//! host's FSEvents stream reports them (RotorFSServerNoteChanges). A client's
//! lookup that missed leaves a negative name entry in its kernel until the
//! directory's cache is purged (FB24419825); the journal tells it which
//! directories to purge. A directory that moved or went away journals its
//! parent and its name with SUBTREE (TLShareChangeSubtree), and its parent
//! plainly: the client purges the parent, whose entry for the name may be
//! stale, the armed directories at or below what it holds at that name, and
//! the directories it cannot place, as volume_changes.rs describes,
//! matching the name as names_match does. Any other item that went away
//! journals its parent and its name with GONE (TLShareChangeGone): a client
//! whose kernel holds an item at that name checks it, as a SUBTREE's, and
//! has the kernel forget it once the share lost it. A batch that takes
//! more than GONE_NAMES names away from one directory journals that
//! directory once with GONE and no name instead, so a mass removal fills the
//! journal no faster than the directories it touches: the client checks
//! every item its kernel holds in that directory. The server cannot name
//! the item itself, whose inode is gone and which FSEvents does not
//! identify, and the client knows what it holds at the name. One journal
//! serves the whole share and keeps nothing per client: a poll names the
//! journal and a cursor, and gets the entries journaled after that cursor,
//! or Reset when the cursor belongs to another journal or to entries the
//! journal no longer holds. Share protocol 24 serves the poll as opcode 16
//! (TLShareOperationChanges), and protocol 28 journals GONE.
//!
//! The stream runs only while clients poll: a poll that finds none running
//! answers Reset and wants one, the host's maintain pass starts it
//! (RotorFSServerChangesWanted), and stops it once IDLE_SECONDS pass without
//! a poll. A server no client polls watches nothing.
use crate::{filesystem, protocol};
use std::{
    collections::{HashMap, VecDeque},
    ffi::c_int,
    os::fd::{AsRawFd, RawFd},
    sync::{Mutex, MutexGuard},
};

// FSEvents.h's kFSEventStreamEventFlag values, fixed by the macOS ABI.
const MUST_SCAN_SUB_DIRS: u32 = 0x1;
const USER_DROPPED: u32 = 0x2;
const KERNEL_DROPPED: u32 = 0x4;
const EVENT_IDS_WRAPPED: u32 = 0x8;
const ROOT_CHANGED: u32 = 0x20;
const MOUNT: u32 = 0x40;
const UNMOUNT: u32 = 0x80;
const ITEM_CREATED: u32 = 0x100;
const ITEM_REMOVED: u32 = 0x200;
const ITEM_RENAMED: u32 = 0x800;
const ITEM_IS_DIR: u32 = 0x2_0000;
/// The flags of an event that stands for changes the stream did not report
/// one by one.
const LOST: u32 = MUST_SCAN_SUB_DIRS
    | USER_DROPPED
    | KERNEL_DROPPED
    | EVENT_IDS_WRAPPED
    | ROOT_CHANGED
    | MOUNT
    | UNMOUNT;
/// The entries the journal holds, which is also the most one poll answers.
const CAPACITY: usize = protocol::TLShareMaximumChanges as usize;
/// The GONE names one batch journals for one directory: past them, the
/// directory's GONE entry with no name stands for them all.
const GONE_NAMES: usize = 16;
/// A journal nobody polled for this long wants no stream: the host stops
/// it, and until then a batch resets instead of resolving its events.
const IDLE_SECONDS: f64 = 600.;
/// From this length on, an absolute path may be one the kernel cut back to
/// an ancestor: MAXPATHLEN - NAME_MAX - 1. The kernel cuts a path as it
/// spells it, without firmlinks, F_GETPATH_NOFIRMLINK's way, which on the
/// Data volume is longer than the /Users or /private spelling the stream
/// delivers; a path is measured under the root's longest spelling.
const TRUNCATED: usize = libc::MAXPATHLEN as usize - protocol::NAME_MAX as usize - 1;
/// How the parent walk opens each directory: searching it needs no right to
/// read it.
const SEARCH: c_int = libc::O_SEARCH | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;

/// One journal entry: a directory's inode, the entry's flags, and a name
/// in it as the stream spells it. With flags 0 and no name, a name appeared
/// in the directory. A SUBTREE entry (TLShareChangeSubtree) names a
/// directory that moved away, went away or was replaced, and a GONE entry
/// (TLShareChangeGone) any other item that did, or with no name, more of
/// them than GONE_NAMES in one batch.
pub(crate) type Entry = (u64, u32, Vec<u8>);

/// What a poll answers.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Poll {
    /// The entries journaled after the cursor, oldest first, each once, and
    /// the cursor to send next.
    Changes {
        journal: u64,
        cursor: u64,
        entries: Vec<Entry>,
    },
    /// The cursor is another journal's, older than the oldest entry or past
    /// the head, or no stream watches the folder: any directory may have
    /// gained a name.
    Reset { journal: u64, cursor: u64 },
}

/// What feeds the journal.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Stream {
    /// No stream runs, and none is wanted or the host has yet to start the
    /// one a poll wants: a poll answers Reset and wants one.
    Dormant,
    /// A stream runs, and the journal follows it.
    Watching,
    /// A wanted stream failed to start, or the host stopped watching for
    /// good: a poll answers ENOTSUP and keeps the want, until a stream
    /// starts or IDLE_SECONDS pass without a poll and the journal goes
    /// dormant. After the host's final stop nothing asks whether a stream is
    /// wanted, so the refusal lasts.
    Refused,
}

/// What one event means for the journal.
enum Class {
    Skip,
    Reset,
    /// The entries to journal, in order.
    Entries(Vec<Entry>),
}

struct Journal {
    id: u64,
    head: u64,
    /// A cursor below it asks for entries the journal no longer holds.
    floor: u64,
    /// (sequence, entry), oldest first, each entry once: a plain entry by
    /// its inode, a SUBTREE or GONE entry by its inode, flag and name.
    entries: VecDeque<(u64, Entry)>,
    stream: Stream,
    /// When the last poll arrived, on the server's clock.
    polled: Option<f64>,
    /// The root's spellings an event's path starts with, F_GETPATH's and
    /// F_GETPATH_NOFIRMLINK's, without a trailing '/'.
    prefixes: Vec<Vec<u8>>,
    /// The root's device, which the parent walk stays on.
    device: u64,
}
impl Journal {
    /// Whether no poll arrived in the IDLE_SECONDS before `now`.
    fn idle(&self, now: f64) -> bool {
        self.polled.is_none_or(|polled| now - polled > IDLE_SECONDS)
    }
    fn reset(&mut self) {
        self.head += 1;
        self.floor = self.head;
        self.entries.clear();
    }
    /// Journals `entry` at the next sequence, moving it there when it is
    /// already held; at capacity the oldest entry leaves and raises the
    /// floor.
    fn append(&mut self, entry: Entry) {
        self.head += 1;
        if let Some(at) = self.entries.iter().position(|(_, held)| *held == entry) {
            self.entries.remove(at);
        } else if self.entries.len() == CAPACITY {
            self.floor = self.entries.pop_front().unwrap().0;
        }
        self.entries.push_back((self.head, entry));
    }
}

/// The journal, behind a lock of its own: a batch walks the share outside
/// it, and a poll never waits on the server's registry.
pub(crate) struct Changes(Mutex<Journal>);
impl Changes {
    /// A dormant journal named `id`, nonzero.
    pub(crate) fn new(id: u64) -> Self {
        Self(Mutex::new(Journal {
            id: id.max(1),
            head: 0,
            floor: 0,
            entries: VecDeque::new(),
            stream: Stream::Dormant,
            polled: None,
            prefixes: Vec::new(),
            device: 0,
        }))
    }
    fn lock(&self) -> MutexGuard<'_, Journal> {
        self.0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }
    /// A stream started over the folder `root` opens: the journal reads the
    /// folder's spellings and device now, so a moved folder maps under its
    /// new path, and resets, since events before the start were not seen.
    pub(crate) fn started(&self, root: RawFd) {
        let prefixes = [libc::F_GETPATH, libc::F_GETPATH_NOFIRMLINK]
            .into_iter()
            .filter_map(|command| spelling(root, command))
            .collect();
        let device = filesystem::identity(root).map_or(0, |(device, _)| device);
        let mut journal = self.lock();
        journal.prefixes = prefixes;
        journal.device = device;
        journal.stream = Stream::Watching;
        journal.reset();
    }
    /// A wanted stream failed to start, or the host stopped watching for
    /// good: polls are refused until one starts, or until IDLE_SECONDS pass
    /// without a poll and the journal goes dormant.
    pub(crate) fn stopped(&self) {
        self.lock().stream = Stream::Refused;
    }
    /// Whether the host should run a stream at `now` on the server's clock:
    /// from a poll until IDLE_SECONDS pass without one. A journal no poll
    /// wants any more goes dormant as it answers: it resets, ignores what a
    /// stream still delivers, and answers its next poll with Reset, which
    /// wants a stream again.
    pub(crate) fn wanted(&self, now: f64) -> bool {
        let mut journal = self.lock();
        if !journal.idle(now) {
            return true;
        }
        if journal.stream != Stream::Dormant {
            journal.stream = Stream::Dormant;
            journal.reset();
        }
        false
    }
    /// One batch of the stream's events, (path, flags) in delivery order, at
    /// `now` on the server's clock. A batch that resets journals nothing,
    /// since the reset covers it whole. A directory the batch gives more
    /// than GONE_NAMES GONE names has each of them journaled as its GONE
    /// entry with no name, which the journal holds once, at the last.
    pub(crate) fn note(&self, root: RawFd, events: &[(&[u8], u32)], now: f64) {
        let (prefixes, device) = {
            let mut journal = self.lock();
            if journal.stream != Stream::Watching {
                return;
            }
            if journal.idle(now) {
                journal.reset();
                return;
            }
            (journal.prefixes.clone(), journal.device)
        };
        let mut entries = Vec::with_capacity(events.len());
        for &(path, flags) in events {
            match classify(root, &prefixes, device, path, flags) {
                Class::Skip => {}
                Class::Reset => {
                    self.lock().reset();
                    return;
                }
                Class::Entries(classified) => entries.extend(classified),
            }
        }
        let mut counts: HashMap<u64, usize> = HashMap::new();
        for (inode, flags, _) in &entries {
            if *flags == protocol::TLShareChangeGone as u32 {
                *counts.entry(*inode).or_default() += 1;
            }
        }
        let mut journal = self.lock();
        for (inode, flags, name) in entries {
            let crowded =
                flags == protocol::TLShareChangeGone as u32 && counts[&inode] > GONE_NAMES;
            journal.append((inode, flags, if crowded { Vec::new() } else { name }));
        }
    }
    /// The entries journaled after `cursor` in the journal `journal`, at
    /// `now` on the server's clock. While no stream runs a poll answers
    /// Reset, since nothing watched the folder, and wants one; once a wanted
    /// stream failed to start, ENOTSUP.
    pub(crate) fn poll(&self, journal: u64, cursor: u64, now: f64) -> Result<Poll, c_int> {
        let mut state = self.lock();
        state.polled = Some(now);
        if state.stream == Stream::Refused {
            return Err(libc::ENOTSUP);
        }
        if state.stream == Stream::Dormant
            || journal != state.id
            || cursor < state.floor
            || cursor > state.head
        {
            return Ok(Poll::Reset {
                journal: state.id,
                cursor: state.head,
            });
        }
        Ok(Poll::Changes {
            journal: state.id,
            cursor: state.head,
            entries: state
                .entries
                .iter()
                .filter(|(sequence, _)| *sequence > cursor)
                .map(|(_, entry)| entry.clone())
                .collect(),
        })
    }
}

/// A Changes reply's payload: each entry a TLShareChangeWire, the inode, the
/// flags and the name's length, and then the name.
pub(crate) fn payload(entries: &[Entry]) -> Vec<u8> {
    let mut bytes = Vec::new();
    for (inode, flags, name) in entries {
        bytes.extend_from_slice(&inode.to_be_bytes());
        bytes.extend_from_slice(&flags.to_be_bytes());
        bytes.extend_from_slice(&(name.len() as u32).to_be_bytes());
        bytes.extend_from_slice(name);
    }
    bytes
}

/// The folder's path as `command` (F_GETPATH or F_GETPATH_NOFIRMLINK) spells
/// it, without a trailing '/', so the volume root is empty.
fn spelling(root: RawFd, command: c_int) -> Option<Vec<u8>> {
    let mut path = [0u8; libc::MAXPATHLEN as usize];
    // SAFETY: a borrowed descriptor and the MAXPATHLEN bytes F_GETPATH and
    // F_GETPATH_NOFIRMLINK write a terminated path into.
    if unsafe { libc::fcntl(root, command, path.as_mut_ptr()) } != 0 {
        return None;
    }
    let path = &path[..path.iter().position(|&b| b == 0)?];
    Some(path.strip_suffix(b"/").unwrap_or(path).to_vec())
}
/// `path` relative to the root, empty for the root itself, when it starts
/// with one of the root's spellings followed by a '/'.
fn relative<'a>(prefixes: &[Vec<u8>], path: &'a [u8]) -> Option<&'a [u8]> {
    let path = path.strip_suffix(b"/").unwrap_or(path);
    prefixes
        .iter()
        .find_map(|prefix| match path.strip_prefix(prefix.as_slice())? {
            [] => Some(&[][..]),
            [b'/', rest @ ..] => Some(rest),
            _ => None,
        })
}
/// What one event means. Content and metadata changes neither make a missed
/// name exist nor take an item away, so they are skipped before any path
/// work. A name that appeared journals its parent directory, found by a walk
/// from the root that only searches each directory. A directory that moved
/// or went away, even one replaced within the latency window, journals its
/// parent with SUBTREE and its name, the path's last component as the stream
/// spells it: any name below what a client held there may now resolve
/// elsewhere, or a client may still hold the old directory there. It also
/// journals the parent plainly, since a name may have appeared there, as one
/// does at a move's destination. Any other item that was removed or renamed,
/// even one replaced or renamed onto, journals its parent with GONE and its
/// name, since a client may still hold the old item there, and its parent
/// plainly when it was renamed or made, since a name appeared. A move reports
/// both of its paths, so both parents are journaled both ways, each with its
/// own name. A walk that finds the parent gone, or one this process may not
/// search, skips the event, since no client can hold a name there that now
/// resolves; a parent that went away has an event of its own one level up.
/// The journal resets for events the stream lost, a path outside the root,
/// the root itself moving or going away, or a path the kernel may have cut
/// short, measured as the kernel spells it.
fn classify(root: RawFd, prefixes: &[Vec<u8>], device: u64, path: &[u8], flags: u32) -> Class {
    if flags & LOST != 0 {
        return Class::Reset;
    }
    let left = flags & (ITEM_RENAMED | ITEM_REMOVED) != 0;
    let moved = left && flags & ITEM_IS_DIR != 0;
    let appeared = flags & (ITEM_CREATED | ITEM_RENAMED) != 0;
    if !left && !appeared {
        return Class::Skip;
    }
    let Some(relative) = relative(prefixes, path) else {
        return Class::Reset;
    };
    // The path's length as the kernel spells it.
    let longest = prefixes.iter().map(Vec::len).max().unwrap_or(0);
    let spelled = match relative.len() {
        0 => longest,
        length => longest + 1 + length,
    };
    if spelled >= TRUNCATED {
        return Class::Reset;
    }
    // The folder's own name is not one a client looks up in it; the folder
    // moving or going away changes the root.
    if relative.is_empty() {
        return if left { Class::Reset } else { Class::Skip };
    }
    // The walk checks every component of the path, its last one, the name,
    // included, as a client checks a SUBTREE or GONE entry's.
    match filesystem::parent(root, device, relative, SEARCH).and_then(|(parent, name)| {
        filesystem::identity(parent.as_raw_fd()).map(|(_, inode)| (inode, name))
    }) {
        Ok((inode, name)) => {
            let flag = if moved {
                protocol::TLShareChangeSubtree
            } else {
                protocol::TLShareChangeGone
            };
            let mut entries = Vec::with_capacity(2);
            if left {
                entries.push((inode, flag as u32, name.into_bytes()));
            }
            if moved || appeared {
                entries.push((inode, 0, Vec::new()));
            }
            Class::Entries(entries)
        }
        Err(libc::ENOENT | libc::ENOTDIR | libc::EACCES | libc::EPERM) => Class::Skip,
        Err(_) => Class::Reset,
    }
}

#[cfg(test)]
#[path = "changes_tests.rs"]
mod tests;
