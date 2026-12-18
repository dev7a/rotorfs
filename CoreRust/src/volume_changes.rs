//! The directories whose kernel name cache may hold a name that missed, and
//! the purges that clear it once the share says the name may exist. FSKit's
//! kernel keeps a negative entry for a lookup that missed and never asks the
//! module about that name again, so a file the serving Mac creates later stays
//! invisible by name (FB24419825).
//!
//! A lookup that misses arms its directory, unless that is the root, which
//! FSKit refuses to invalidate (FB25077250). While anything is armed, a tick
//! on the serial executor polls the share's change journal
//! (TLShareOperationChanges) and queues a purge of each armed directory the
//! journal names; for each subtree the journal names (TLShareChangeSubtree),
//! a directory P and the name N in it of a directory that moved away, went
//! away or was replaced, of P, whose kernel entry for N may be stale even
//! once the namespace no longer holds N there, and of each armed directory
//! at or below what the namespace holds at P/N; of each armed directory
//! whose place in the namespace cannot be told; of every armed directory
//! when the journal reset; and, in an episode where the share keeps no
//! journal (ENOTSUP), of each armed directory once QUIET has passed since
//! its latest miss, asking the share again SLOW after each such answer. N
//! matches a name held in P as the server compares names: byte for byte,
//! ignoring case on a case-insensitive share, and canonically equivalent
//! spellings on either kind of share (namespace::below). A P whose names
//! would take a tick past namespace::COMPARISONS comparisons by
//! CoreFoundation is purged with every armed directory below it instead. An
//! armed directory where no lookup missed for IDLE_ARM is purged once and
//! disarmed, so ticks, and with them polls, end soon after the misses have
//! stopped for that long, and the share's stream then idles out.
//! A purge is FSKit's invalidation of the directory's kernel cache, which
//! the cache-state callback makes one at a time on a read worker: never on
//! the executor, under the volume's condition or under a reader monitor. A
//! purge drops the directory's own name in its parent too, and the kernel
//! looks it up again, so a directory directly under the root is purged only
//! while its name resolves on the share: a miss there would pin the name at
//! the root. One that expires while the share answers that its name is not
//! there is disarmed with no purge. A check that fails any other way, as
//! while the session is down, says nothing about the name, so it stays armed
//! and is checked again.
//!
//! An armed directory keeps the names that missed there and that this
//! volume has not made there since, byte for byte, up to NAMES at once. Once
//! this volume's own create, new directory, symbolic link or rename into one
//! of them succeeds, the name leaves the arm: the operation's own lookup of
//! that name dropped the kernel's negative entry for exactly that name, as a
//! create-style lookup does, and the reply puts the item there. A directory
//! left with no name is disarmed with no purge, and a purge queued or due
//! for it goes with it, whatever its cause: only those names needed one. A
//! purge being made completes. A tick runs on the same executor as the
//! operations, so it can come between a create's lookup and the create: the
//! journal's purge of a directory whose latest miss is less than GRACE old
//! waits for the next tick, which queues it whatever misses meanwhile. So a
//! writer whose misses are its own creates, each made soon after its
//! lookup, neither purges the directories it writes into, when the share
//! journals its writes, nor keeps ticks running once it stops. One slow
//! between a lookup and its create, or with a name still to make in a
//! directory from one tick to the next, still has that directory checked,
//! as below, at most about once a tick. While a name stays, so does a
//! queued purge, and a directory where more than NAMES names missed and
//! were not yet made keeps none and is disarmed only by the other rules. A
//! create that fails, with EEXIST or any other error, leaves its name, and
//! a rename's source name counts for nothing. The volume makes no hard
//! links, so none reaches here. A name counts once, however many lookups
//! missed it: when another thread's lookup misses a name this volume is
//! creating, the negative entry may reach the kernel after the create, as
//! GRACE assumes one can after a purge, and with the arm gone the name
//! stays not found by name on this Mac until the directory is purged for
//! another reason, such as a name that missed there appearing, a subtree, a
//! reset or the expiry of an arm there, or an eject.
//!
//! The journal names a directory for any change in it, this volume's own
//! included, and a lookup here may miss a name there that nothing makes
//! afterwards, such as the old name of a file renamed away. So the
//! journal's purge of a directory that keeps its names first looks each
//! name up on the share, and is made only once one resolves, or a lookup
//! fails other than with ENOENT or ENOTDIR, which says nothing about the
//! name. While none resolves, the negative entries are right: the
//! directory stays armed with nothing due, and the journal's next change
//! there checks again. The check runs on the executor, as each lookup and
//! the miss it arms do, so a lookup it does not cover came after the poll,
//! and so after the change the journal named; it checks one directory per
//! turn, and the operations queued meanwhile run before the next. A purge
//! drops the names that missed GRACE or more before it was issued, whose
//! negative entries it cleared, so a name that appeared stops bringing a
//! purge at each later change there. A purge for a subtree, a
//! reset, a top-level directory's name or time is made with no check, and
//! takes the place of the journal's queued for the same directory, whose
//! path may have moved with it.
//!
//! All of this follows the user's folder-updates switch
//! (RotorFSFolderUpdatesPreference), which the followChanges callback reads,
//! at most once a second, at a miss and at each tick. Off, a miss arms
//! nothing, and whatever is armed or queued is dropped with no purge, so no
//! tick polls for it; the journal and cursor stay. On again, the next miss
//! arms as before.
//!
//! The kernel also keeps a name it holds an item for, and never asks the
//! module about it before a create there, so a name another Mac took away
//! fails a new directory or symbolic link with EEXIST, or a top-level
//! folder replaced there answers ESTALE, until an operation finds the item
//! gone (Core::lost) and revokes it (FB25243414). While the user's removals
//! switch (RotorFSRemovalsPreference) is on, which the followRemovals
//! callback reads at most once a second, at each tick and after an
//! operation while no tick is due, ticks run as long as the volume does,
//! from its first operation, STEADY apart once no miss is recent, armed or
//! not. Each subtree a poll names, and each name at which another item went
//! away (TLShareChangeGone), queues a check of the items the kernel holds
//! that the namespace names there, matched as above (namespace::held_at): a
//! refresh from the share, one per turn of the pump after the purges, and
//! for an item the share lost, the revocation an attribute read would make,
//! with no reply waiting. So the kernel forgets such a name within about
//! STEADY of the change. A reset says nothing about what went away, and the
//! operations' own revocations stay. Off, the checks queued are dropped, and
//! ticks run only while anything is armed; on again, the next operation
//! starts them. The share's stream then runs for as long as the volume
//! does.
//!
//! The decisions are `State`'s, over the times its caller reads, so its tests
//! pass the clock in; `Core` runs them on the raw monotonic clock, or on the
//! volume's own once a test holds it (RotorFSVolumeHoldChangesClock).
use super::*;
use crate::{
    protocol::Request,
    reader::metadata::{Input, Value},
};
use std::ffi::c_long;

/// The time between ticks while some directory missed a name within QUIET.
const FAST: u64 = 1_000_000_000;
/// The time between ticks once every armed directory has been quiet that long.
const SLOW: u64 = 15_000_000_000;
/// The time between ticks while no miss is recent and the user's removals
/// switch is on: about how long a name the share took away stays in the
/// kernel's cache.
const STEADY: u64 = 5_000_000_000;
/// How long a miss keeps ticks fast, and how long after a directory's latest
/// miss a share that keeps no journal has it purged.
const QUIET: u64 = 10_000_000_000;
/// A miss this soon before a purge was issued may have its negative entry
/// land after the purge, so the directory is purged again at the next tick.
/// A miss this recent at a tick holds the journal's purge back to the next.
const GRACE: u64 = 250_000_000;
/// How long an armed directory goes with no miss before it is purged once and
/// disarmed, so that ticking ends: the one purge by time while the share keeps
/// a journal.
const IDLE_ARM: u64 = 600_000_000_000;
/// The failed purges in a row that disarm a directory.
const FAILURES: u32 = 3;
/// The names that missed in a directory and that this volume has not made
/// there since, which its arm keeps: one more at once, and it keeps none, and
/// this volume's creates no longer disarm it.
const NAMES: usize = 16;
/// kIOReturnBadArgument, with which FSKit refuses an item it never
/// invalidates, as it refuses the root: the directory is disarmed at once.
const BAD_ARGUMENT: c_long = 0xe000_02c2_u32 as i32 as c_long;

/// Why a directory is purged, which the cache-state callback's action names.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Cause {
    /// The journal named the directory: purged once a name that missed
    /// there resolves on the share, or at once when its names overflowed or
    /// a lookup of one fails other than with ENOENT or ENOTDIR.
    Changed,
    /// The journal named a subtree, a name in a directory at which a
    /// directory moved away, went away or was replaced, that covers the
    /// directory (namespace::below): the directory is the one that held the
    /// name, whatever the namespace holds there now, it is what the
    /// namespace holds at that name or sits below it, it is the one that
    /// held the name or sits below it where its names would take more than
    /// namespace::COMPARISONS comparisons, or its place cannot be told.
    Subtree,
    /// The journal reset: any directory may have gained a name.
    Reset,
    /// The share keeps no journal, and QUIET passed since the latest miss.
    Due,
    /// A top-level directory whose name did not resolve when its purge came
    /// resolves now.
    TopLevel,
    /// No lookup missed in the directory for IDLE_ARM.
    Expired,
}
impl Cause {
    fn action(self) -> u32 {
        (match self {
            Self::Changed => crate::volume::RotorFSVolumeDirectoryChanged as u64,
            Self::Subtree => crate::volume::RotorFSVolumeDirectorySubtree as u64,
            Self::Reset => crate::volume::RotorFSVolumeDirectoryReset as u64,
            Self::Due => crate::volume::RotorFSVolumeDirectoryDue as u64,
            Self::TopLevel => crate::volume::RotorFSVolumeDirectoryTopLevel as u64,
            Self::Expired => crate::volume::RotorFSVolumeDirectoryExpired as u64,
        }) as u32
    }
}

/// An armed directory.
struct Arm {
    /// Its identity on the share, which the journal names.
    inode: u64,
    /// Its share path at its latest miss, for a directory the namespace no
    /// longer names.
    path: String,
    /// When a lookup in it last missed.
    miss: u64,
    /// Its purges that failed in a row.
    failures: u32,
    /// The purge the next tick queues: a purge to repeat after a grace or a
    /// failure, the journal's purge held back a tick after a recent miss, or
    /// a top-level directory's that waits for its name.
    again: Option<Cause>,
    /// The names that missed in it and that neither this volume made there
    /// since nor a purge cleared, none twice, each with when it last
    /// missed, until a miss would make them more than NAMES: None from then
    /// on.
    names: Option<Vec<(String, u64)>>,
}

/// The purge the cache-state callback is making.
struct Pending {
    directory: u64,
    cause: Cause,
    /// When it was issued, and the directory's latest miss then.
    issued: u64,
    miss: u64,
}

/// What a tick's poll of the journal met.
enum Reply {
    /// The directories journaled after the cursor, the subtrees and the
    /// names at which another item went away, each a directory and a name in
    /// it, or a reset.
    Changes {
        journal: u64,
        cursor: u64,
        reset: bool,
        directories: Vec<u64>,
        subtrees: Vec<(u64, String)>,
        gone: Vec<(u64, String)>,
    },
    /// The share keeps no journal (ENOTSUP).
    Unsupported,
    /// No answer: the session failed, or the poll did, and the cursor stays.
    Unanswered,
}

/// The purge for `cause` where one for `held` is already queued or due: the
/// one held, unless that is the journal's, which checks the names first and
/// which any other replaces.
fn merged(held: Option<Cause>, cause: Cause) -> Cause {
    match held {
        Some(held) if held != Cause::Changed => held,
        _ => cause,
    }
}

/// Queues `directory`'s purge for `cause`, merged with any queued for it.
fn enqueue(queue: &mut BTreeMap<u64, Cause>, directory: u64, cause: Cause) {
    let queued = queue.get(&directory).copied();
    queue.insert(directory, merged(queued, cause));
}

/// The armed directories and their purges, under the volume's condition.
/// Times are the monotonic clock's nanoseconds.
#[derive(Default)]
pub(super) struct State {
    /// By FSKit item identifier.
    armed: BTreeMap<u64, Arm>,
    /// The journal last seen, 0 for none, and the cursor to poll it from.
    /// Both outlive a session: the journal is the share's, so a resumed
    /// session's poll gets the changes it missed, and another share's journal
    /// answers a reset.
    journal: u64,
    cursor: u64,
    /// When the share last answered that it keeps no journal, in this
    /// episode, which lasts from a miss with nothing armed until nothing is.
    /// While it is set, ticks purge by time and poll again only SLOW after
    /// it: a stream that failed on the share may be back.
    unsupported: Option<u64>,
    /// The scheduled tick's generation and when it is due. A tick of another
    /// generation does nothing.
    tick: Option<(u64, u64)>,
    generation: u64,
    /// The purges to make, by item identifier.
    queue: BTreeMap<u64, Cause>,
    pending: Option<Pending>,
    /// The items, by identifier, the kernel held at a name where the share
    /// says something went away, to check while the removals switch is on.
    removed: BTreeSet<u64>,
    /// Whether the pump's next turn is submitted: until it runs, no other
    /// pump starts, so one chain of turns works through the queue.
    turning: bool,
}
impl State {
    /// A lookup of `name` in `directory`, whose identity on the share is
    /// `inode` and whose path is `path`, missed at `now`; a miss with nothing
    /// armed starts an episode. The generation of a tick to schedule FAST
    /// from now, unless one is due by then.
    fn missed(
        &mut self,
        directory: u64,
        inode: u64,
        path: &str,
        name: &str,
        now: u64,
    ) -> Option<u64> {
        if self.armed.is_empty() {
            self.unsupported = None;
        }
        let arm = self.armed.entry(directory).or_insert_with(|| Arm {
            inode,
            path: String::new(),
            miss: now,
            failures: 0,
            again: None,
            names: Some(Vec::new()),
        });
        arm.inode = inode;
        arm.path.clear();
        arm.path.push_str(path);
        arm.miss = now;
        if let Some(names) = &mut arm.names {
            if let Some((_, at)) = names.iter_mut().find(|(missed, _)| missed == name) {
                *at = now;
            } else if names.len() < NAMES {
                names.push((name.to_owned(), now));
            } else {
                arm.names = None;
            }
        }
        if self.tick.is_some_and(|(_, due)| due <= now + FAST) {
            return None;
        }
        Some(self.schedule(now + FAST))
    }
    fn schedule(&mut self, due: u64) -> u64 {
        self.generation += 1;
        self.tick = Some((self.generation, due));
        self.generation
    }
    /// Whether a tick is scheduled.
    pub(super) fn ticking(&self) -> bool {
        self.tick.is_some()
    }
    /// The generation of a tick to schedule FAST from `now`, for the
    /// removals switch, unless one is scheduled.
    fn wake(&mut self, now: u64) -> Option<u64> {
        (!self.ticking()).then(|| self.schedule(now + FAST))
    }
    /// This volume's create, new directory, symbolic link or rename made
    /// `name` in `directory`, and replies that it did. The name leaves the
    /// directory's arm; an arm left with no name goes, with no purge, and
    /// with it the purge queued or due for it, whatever its cause, since
    /// only those names needed one. The purge being made, if any, completes
    /// as for any disarmed directory. While a name stays, a queued purge
    /// stays, and an arm whose names overflowed is left as it is.
    fn created(&mut self, directory: u64, name: &str) {
        let Some(arm) = self.armed.get_mut(&directory) else {
            return;
        };
        let Some(names) = &mut arm.names else {
            return;
        };
        names.retain(|(missed, _)| missed != name);
        if names.is_empty() {
            self.armed.remove(&directory);
            self.queue.remove(&directory);
        }
    }
    /// Disarms every directory `held` says the namespace no longer holds an
    /// item for: the kernel reclaimed it, and its names with it.
    fn retain(&mut self, held: impl Fn(u64) -> bool) {
        self.armed.retain(|directory, _| held(*directory));
    }
    /// The tick of `generation` starts at `now`, with the folder-updates
    /// switch `follows` and the removals switch `removals`: off, the first
    /// drops whatever is armed or queued with no purge, and the second the
    /// checks queued. None when it is not the scheduled tick, or when
    /// nothing is armed and removals are off, which ends ticking; otherwise
    /// the journal and cursor to poll, or None while the share answered less
    /// than SLOW ago that it keeps no journal.
    fn start(
        &mut self,
        generation: u64,
        now: u64,
        follows: bool,
        removals: bool,
    ) -> Option<Option<(u64, u64)>> {
        if self
            .tick
            .is_none_or(|(scheduled, _)| scheduled != generation)
        {
            return None;
        }
        if !follows {
            self.unfollow();
        }
        if !removals {
            self.removed.clear();
        }
        if self.armed.is_empty() && !removals {
            self.tick = None;
            return None;
        }
        let poll = self
            .unsupported
            .is_none_or(|answered| now.saturating_sub(answered) >= SLOW);
        Some(poll.then_some((self.journal, self.cursor)))
    }
    /// The tick that met `reply` ends at `now`: it queues the purges that are
    /// due, and returns the next tick's generation and delay. A reply with
    /// subtrees, each a directory's identity on the share and a name in it,
    /// asks `below` which armed directories, by item identifier, the
    /// subtrees cover: the directory that held one, at or below what the
    /// namespace holds at one, at or below the directory that held one
    /// whose names would take too many comparisons, or one that cannot be
    /// placed. With `removals` on, a reply that did not reset asks `held`
    /// for the items the kernel holds at its subtrees' names and at the
    /// names where another item went away, and queues their checks. The
    /// reply's purge of a directory whose latest miss is less than GRACE old
    /// waits for the next tick, which queues it whatever misses meanwhile,
    /// unless a purge is queued or due for it now. A directory the reply does
    /// not queue is queued for its repeat, its held purge or its top-level
    /// check, if one waits, or else once QUIET has passed since its latest
    /// miss while the share keeps no journal, or once IDLE_ARM has. A purge
    /// for any other cause replaces the journal's queued for a directory.
    /// The next tick comes FAST while some directory missed a name within
    /// QUIET, or with removals on after a reset, so the entries after it
    /// come soon after a connect; else STEADY with removals on, else SLOW.
    fn ticked(
        &mut self,
        reply: Reply,
        now: u64,
        removals: bool,
        below: impl FnOnce(Vec<u64>, &[(u64, String)]) -> BTreeSet<u64>,
        held: impl FnOnce(&[(u64, String)]) -> BTreeSet<u64>,
    ) -> (u64, u64) {
        let mut journaled = BTreeMap::new();
        let mut restarted = false;
        match reply {
            Reply::Changes {
                journal,
                cursor,
                reset,
                directories,
                subtrees,
                mut gone,
            } => {
                self.unsupported = None;
                self.journal = journal;
                self.cursor = cursor;
                restarted = reset;
                let named: BTreeSet<u64> = directories.into_iter().collect();
                let below = if subtrees.is_empty() {
                    BTreeSet::new()
                } else {
                    below(self.armed.keys().copied().collect(), &subtrees)
                };
                gone.extend(subtrees);
                if removals && !reset && !gone.is_empty() {
                    self.removed.extend(held(&gone));
                }
                for (directory, arm) in &self.armed {
                    let cause = if reset {
                        Cause::Reset
                    } else if below.contains(directory) {
                        Cause::Subtree
                    } else if named.contains(&arm.inode) {
                        Cause::Changed
                    } else {
                        continue;
                    };
                    journaled.insert(*directory, cause);
                }
            }
            Reply::Unsupported => self.unsupported = Some(now),
            Reply::Unanswered => {}
        }
        for (directory, arm) in &mut self.armed {
            let quiet = now.saturating_sub(arm.miss);
            let again = arm.again.take();
            if let Some(&cause) = journaled.get(directory) {
                // A miss this recent is most often a create's own lookup, and
                // this tick, on the same executor, may have come between it
                // and the create. The purge waits a tick: a create that
                // leaves the arm with no name takes it with the arm, and a
                // purge issued within GRACE of a miss is made again at the
                // next tick anyway.
                if quiet < GRACE && again.is_none() && !self.queue.contains_key(directory) {
                    arm.again = Some(cause);
                    continue;
                }
                enqueue(&mut self.queue, *directory, cause);
            }
            let due = if self.unsupported.is_some() && quiet >= QUIET {
                Some(Cause::Due)
            } else {
                (quiet >= IDLE_ARM).then_some(Cause::Expired)
            };
            for cause in [again, due].into_iter().flatten() {
                enqueue(&mut self.queue, *directory, cause);
            }
        }
        let delay = if (removals && restarted)
            || self
                .armed
                .values()
                .any(|arm| now.saturating_sub(arm.miss) < QUIET)
        {
            FAST
        } else if removals {
            STEADY
        } else {
            SLOW
        };
        (self.schedule(now + delay), delay)
    }
    /// The next purge to make and why, unless one is being made. Queued
    /// directories no longer armed are dropped.
    fn take(&mut self) -> Option<(u64, Cause)> {
        if self.pending.is_some() {
            return None;
        }
        while let Some((directory, cause)) = self.queue.pop_first() {
            if self.armed.contains_key(&directory) {
                return Some((directory, cause));
            }
        }
        None
    }
    /// The names to look up on the share before `directory`'s purge for
    /// `cause`: only the journal's purge of a directory that keeps its
    /// names checks them.
    fn check(&self, directory: u64, cause: Cause) -> Option<Vec<String>> {
        if cause != Cause::Changed {
            return None;
        }
        let names = self.armed.get(&directory)?.names.as_ref()?;
        Some(names.iter().map(|(name, _)| name.clone()).collect())
    }
    /// The next item to check for the removals switch.
    fn take_removed(&mut self) -> Option<u64> {
        self.removed.pop_first()
    }
    /// The armed directory's path at its latest miss.
    fn path(&self, directory: u64) -> String {
        self.armed
            .get(&directory)
            .map_or_else(String::new, |arm| arm.path.clone())
    }
    fn disarm(&mut self, directory: u64) {
        self.armed.remove(&directory);
    }
    /// A top-level directory's name did not resolve at `now`, its check
    /// failing with `code`: it stays armed, and each tick checks it again.
    /// Once IDLE_ARM has passed since its latest miss, a check the share
    /// answers with ENOENT or ENOTDIR, that the name is not there, disarms
    /// it with no purge; any other failure, as while the session is down,
    /// says nothing about the name and keeps it checked.
    fn hold(&mut self, directory: u64, code: c_int, now: u64) {
        let absent = matches!(code, libc::ENOENT | libc::ENOTDIR);
        match self.armed.get_mut(&directory) {
            Some(arm) if !absent || now.saturating_sub(arm.miss) < IDLE_ARM => {
                arm.again = Some(Cause::TopLevel);
            }
            Some(_) => self.disarm(directory),
            None => {}
        }
    }
    /// The purge of `directory` for `cause` is issued at `now`.
    fn issue(&mut self, directory: u64, cause: Cause, now: u64) {
        let miss = self.armed.get(&directory).map_or(0, |arm| arm.miss);
        self.pending = Some(Pending {
            directory,
            cause,
            issued: now,
            miss,
        });
    }
    /// The purge being made finished with `code`, 0 for success. A failure
    /// is purged again at the next tick, up to FAILURES in a row, and never
    /// again once FSKit refused the item outright. A success drops the names
    /// that missed GRACE or more before it was issued, whose negative
    /// entries it cleared, and a directory left with no name is disarmed
    /// with its queued purge, as by this volume's creates. Otherwise it
    /// disarms the directory, unless a miss came within GRACE before the
    /// purge was issued, whose negative entry may land after it: that
    /// directory is purged again at the next tick, whatever came during the
    /// purge, the journal's purge checking the names left. Otherwise a miss
    /// during the purge, whose lookup came after the poll and is right,
    /// keeps it armed with nothing due, and a directory queued again
    /// meanwhile is purged again.
    fn completed(&mut self, code: c_long) {
        let Some(pending) = self.pending.take() else {
            return;
        };
        let Some(arm) = self.armed.get_mut(&pending.directory) else {
            return;
        };
        if code != 0 {
            arm.failures += 1;
            if arm.failures >= FAILURES || code == BAD_ARGUMENT {
                self.armed.remove(&pending.directory);
                self.queue.remove(&pending.directory);
            } else {
                arm.again = Some(merged(arm.again, pending.cause));
            }
            return;
        }
        arm.failures = 0;
        if let Some(names) = &mut arm.names {
            names.retain(|(_, at)| pending.issued.saturating_sub(*at) < GRACE);
            if names.is_empty() {
                self.armed.remove(&pending.directory);
                self.queue.remove(&pending.directory);
                return;
            }
        }
        if pending.issued.saturating_sub(pending.miss) < GRACE {
            arm.again = Some(merged(arm.again, pending.cause));
        } else if arm.miss == pending.miss && !self.queue.contains_key(&pending.directory) {
            self.armed.remove(&pending.directory);
        }
    }
    /// Whether no purge is being made, which a stop waits for.
    pub(super) fn idle(&self) -> bool {
        self.pending.is_none()
    }
    /// Whether nothing is under way until the next tick: no purge being
    /// made or queued, no check queued and no turn of the pump waiting.
    fn settled(&self) -> bool {
        self.pending.is_none() && self.queue.is_empty() && self.removed.is_empty() && !self.turning
    }
    /// Folder updates are off: nothing stays armed or queued, with no purge.
    /// A purge being made completes, and its directory stays disarmed.
    fn unfollow(&mut self) {
        self.armed.clear();
        self.queue.clear();
    }
    /// The volume stops: nothing stays armed or queued, no check waits and
    /// no tick runs, with no purge. The journal and cursor stay.
    pub(super) fn clear(&mut self) {
        self.unfollow();
        self.removed.clear();
        self.tick = None;
    }
    /// A session resumed: its share may keep a journal now. The journal and
    /// cursor stay.
    pub(super) fn resumed(&mut self) {
        self.unsupported = None;
    }
}

/// A tick waiting for its time, which holds the native volume only weakly: a
/// volume that goes first takes its core, and the tick, with it.
struct Tick {
    core: *const Core,
    owner: native::Weak,
    generation: u64,
}
unsafe extern "C" fn run_tick(context: *mut c_void) {
    let _pool = native::Pool::push();
    // SAFETY: schedule_tick leaked exactly this box for exactly one call.
    let Tick {
        core,
        owner,
        generation,
    } = *unsafe { Box::from_raw(context.cast::<Tick>()) };
    let Some(owner) = owner.load() else {
        return;
    };
    // SAFETY: the loaded owner keeps the core alive through this call.
    unsafe { execute(&*core, Kind::Changes(generation)) };
    // The native owner goes last.
    drop(owner);
}

/// The pump's next turn, after one that looked anything up on the share
/// and issued no purge.
struct Turn {
    core: *const Core,
    owner: native::Weak,
}
unsafe extern "C" fn run_turn(context: *mut c_void) {
    let _pool = native::Pool::push();
    // SAFETY: next_turn leaked exactly this box for exactly one call.
    let Turn { core, owner } = *unsafe { Box::from_raw(context.cast::<Turn>()) };
    let Some(owner) = owner.load() else {
        return;
    };
    // SAFETY: the loaded owner keeps the core alive through this call; on
    // the serial executor, the state read under the condition, and no lock
    // or state borrow held across the pump.
    unsafe {
        let core = &*core;
        let held = core.lock();
        core.state(|s| s.changes.turning = false);
        drop(held);
        reads::dispatch_armed(core, true);
        core.pump();
    }
    // The native owner goes last.
    drop(owner);
}

/// A purge on its way through the cache-state callback and back to the
/// serial executor, which holds the native volume and the directory's item.
struct Purge {
    core: *const Core,
    owner: native::Strong,
    item: Object,
    cause: Cause,
    code: c_long,
}
unsafe extern "C" fn start_purge(context: *mut c_void) {
    let _pool = native::Pool::push();
    // SAFETY: pump leaked exactly this job.
    let mut purge = unsafe { Box::from_raw(context.cast::<Purge>()) };
    // SAFETY: the job's owner keeps the core alive.
    let core = unsafe { &*purge.core };
    // SAFETY: the platform call borrows the retained owner and item.
    purge.code =
        unsafe { (core.io.cache_state)(core.native, purge.item.pointer, purge.cause.action()) };
    // SAFETY: finish_purge consumes the completion exactly once.
    unsafe { core.submit_job(Box::into_raw(purge).cast(), finish_purge) };
}
unsafe extern "C" fn finish_purge(context: *mut c_void) {
    let _pool = native::Pool::push();
    // SAFETY: start_purge leaked exactly this completion.
    let Purge {
        core,
        owner,
        item,
        code,
        ..
    } = *unsafe { Box::from_raw(context.cast::<Purge>()) };
    // SAFETY: the job's owner keeps the core alive through this call.
    let core = unsafe { &*core };
    let held = core.lock();
    // As a revocation's completion, this one may run ahead of operations
    // admitted before a stop, so only the Stop job, or a completion after it,
    // finalizes the stop: the Stop job leaves its replies queued while a
    // purge is being made.
    // SAFETY: condition held; no callback inside this borrow.
    let stop_waits = unsafe {
        core.state(|s| {
            s.changes.completed(code);
            !s.stop_replies.is_empty()
        })
    };
    drop(held);
    // SAFETY: on the serial executor; no lock or state borrow held.
    unsafe {
        if stop_waits {
            core.finish_stop();
        } else {
            reads::dispatch_armed(core, true);
            core.pump();
        }
    }
    drop(item);
    // The native owner goes last.
    drop(owner);
}

impl Core {
    /// The time the folder changes read: the raw monotonic clock, or the
    /// time a test holds (RotorFSVolumeHoldChangesClock).
    fn changes_now(&self) -> u64 {
        match self.changes_clock.load(Ordering::Acquire) {
            0 => monotonic(),
            held => held,
        }
    }
    /// The user's folder-updates switch at `now`, as followChanges answers
    /// it, at most once a second. Serial executor, no condition held.
    unsafe fn follows_changes(&self, now: u64) -> bool {
        // SAFETY: only the serial executor reads the switch, and the read
        // borrows nothing of the volume's.
        unsafe { (*self.follow_changes.get()).get(now as f64 / 1e9) }
    }
    /// The user's removals switch at `now`, as followRemovals answers it, at
    /// most once a second. Serial executor, no condition held.
    unsafe fn follows_removals(&self, now: u64) -> bool {
        // SAFETY: only the serial executor reads the switch, and the read
        // borrows nothing of the volume's.
        unsafe { (*self.follow_removals.get()).get(now as f64 / 1e9) }
    }
    /// An operation ended while no tick was scheduled: with the removals
    /// switch on, ticking starts, its first tick FAST from now, unless the
    /// volume is stopping. So it starts from the volume's first operation,
    /// and from the first after the switch turned on. Serial executor, no
    /// condition held.
    pub(super) unsafe fn follow_removals(&self) {
        let now = self.changes_now();
        // SAFETY: serial executor, no condition held.
        if !unsafe { self.follows_removals(now) } {
            return;
        }
        let held = self.lock();
        // SAFETY: condition held for the state; the tick job holds the native
        // volume weakly.
        unsafe {
            if let Some(generation) = self.state(|s| {
                (!s.stopping && !s.invalidated)
                    .then(|| s.changes.wake(now))
                    .flatten()
            }) {
                self.schedule_tick(generation, FAST);
            }
        }
        drop(held);
    }
    /// A lookup of the name that ends `path`, in `directory`, missed on the
    /// share. Unless the directory is the root or the volume is stopping, it
    /// is armed under its identity on the share, `inode`, with that name, and
    /// a tick comes within FAST; with folder updates off, nothing is armed,
    /// and whatever was is dropped with no purge, while a tick the removals
    /// switch keeps stays. Serial executor, before the
    /// lookup replies, so no negative entry exists that the armed set does
    /// not cover while the switch is on.
    pub(super) unsafe fn missed(&self, directory: FileRef, inode: u64, path: &str) {
        let (parent, name) = path.rsplit_once('/').unwrap_or(("", path));
        let now = self.changes_now();
        // SAFETY: serial executor, no condition held.
        let follows = unsafe { self.follows_changes(now) };
        let held = self.lock();
        // SAFETY: condition held for the namespace and the state; the tick
        // job holds the native volume weakly.
        unsafe {
            if !follows {
                self.state(|s| s.changes.unfollow());
            } else if !crate::namespace::is_root(self.ns(), directory)
                && !self.stopping()
                && let Some(generation) = self.state(|s| {
                    s.changes
                        .missed(directory.identifier, inode, parent, name, now)
                })
            {
                self.schedule_tick(generation, FAST);
            }
        }
        drop(held);
    }
    /// This volume's create, new directory, symbolic link or rename put the
    /// name that ends `path` in `directory`, and is about to reply that it
    /// did: the name leaves the directory's arm, and an arm left with none
    /// goes with no purge. Serial executor, after the operation's last step
    /// that can fail, before it replies, as a miss arms, with no native call.
    pub(super) unsafe fn created(&self, directory: FileRef, path: &str) {
        let name = path.rsplit_once('/').map_or(path, |(_, name)| name);
        let held = self.lock();
        // SAFETY: condition held for the state.
        unsafe { self.state(|s| s.changes.created(directory.identifier, name)) };
        drop(held);
    }
    /// Submits the tick of `generation` to the serial executor after `delay`
    /// nanoseconds, with the native volume held weakly until it runs.
    unsafe fn schedule_tick(&self, generation: u64, delay: u64) {
        let tick = Box::into_raw(Box::new(Tick {
            core: ptr::from_ref(self),
            // SAFETY: the native volume is live and allows weak references.
            owner: unsafe { native::Weak::new(self.native) },
            generation,
        }));
        // SAFETY: run_tick consumes the tick exactly once.
        unsafe { self.executor.submit_after(delay, tick.cast(), run_tick) };
    }
    /// Submits the pump's next turn to the serial executor, with the native
    /// volume held weakly until it runs; until then no other pump starts.
    unsafe fn next_turn(&self) {
        let held = self.lock();
        // SAFETY: condition held.
        unsafe { self.state(|s| s.changes.turning = true) };
        drop(held);
        let turn = Box::into_raw(Box::new(Turn {
            core: ptr::from_ref(self),
            // SAFETY: the native volume is live and allows weak references.
            owner: unsafe { native::Weak::new(self.native) },
        }));
        // SAFETY: run_turn consumes the turn exactly once.
        unsafe { self.submit_job(turn.cast(), run_turn) };
    }
    /// The tick of `generation`, on the serial executor behind no read: it
    /// polls the journal, unless the session failed, a hold holds the
    /// volume (a handover's or a lost link's, whose end is a job on this
    /// executor that a poll waiting on the session's monitor would keep
    /// back), or the share answered less than SLOW ago that it keeps none,
    /// queues the purges and the
    /// checks that are due and starts the next. A reply with subtrees finds
    /// each subtree's name in the namespace, by the share's case rule as
    /// StatFS reported it, and walks the armed directories' names up the
    /// namespace under the condition, each ancestor once; with removals on,
    /// it finds the items the kernel holds at those names and at the names
    /// where another item went away, with no request and no call into the
    /// native volume. With folder updates off, it drops whatever is armed or
    /// queued, with no purge, and with removals off too, ends ticking.
    pub(super) unsafe fn tick(&self, generation: u64) {
        let started = self.changes_now();
        // SAFETY: serial executor, no condition held.
        let (follows, removals) = unsafe {
            (
                self.follows_changes(started),
                self.follows_removals(started),
            )
        };
        let held = self.lock();
        let namespace = self.ns();
        // SAFETY: condition held for the state and the namespace, whose
        // lookup never makes an item.
        let poll = unsafe {
            self.state(|s| {
                if s.stopping || s.invalidated {
                    s.changes.clear();
                    return None;
                }
                s.changes
                    .retain(|directory| !crate::namespace::held(namespace, directory).is_null());
                s.changes
                    .start(generation, started, follows, removals)
                    .map(|poll| (poll, s.holding))
            })
        };
        drop(held);
        let Some((poll, holding)) = poll else {
            return;
        };
        let reply = match poll {
            // SAFETY: serial executor, no condition held.
            Some((journal, cursor)) if !holding && !self.failed() => unsafe {
                self.poll(journal, cursor)
            },
            _ => Reply::Unanswered,
        };
        // StatFS reports the share's case rule before the volume is made; a
        // rule never reported counts as insensitive, which purges more.
        // SAFETY: the core's live reader, read atomically.
        let insensitive = unsafe { crate::reader::RotorFSReaderCaseFormat(self.reader) }
            != protocol::TLShareCaseSensitive as u32;
        let now = self.changes_now();
        let held = self.lock();
        let namespace = self.ns();
        // SAFETY: condition held for the state and the namespace, whose walks
        // read only its own maps and compare names through CoreFoundation at
        // most namespace::COMPARISONS times each, with no call into the
        // native volume; the next tick holds the native volume weakly.
        unsafe {
            if let Some((generation, delay)) = self.state(|s| {
                (!s.stopping).then(|| {
                    s.changes.ticked(
                        reply,
                        now,
                        removals,
                        |directories, subtrees| {
                            crate::namespace::below(namespace, directories, subtrees, insensitive)
                        },
                        |names| crate::namespace::held_at(namespace, names, insensitive),
                    )
                })
            }) {
                self.schedule_tick(generation, delay);
            }
        }
        drop(held);
        // SAFETY: serial executor, no condition held.
        unsafe { self.pump() };
    }
    /// The journal's entries after `cursor` in `journal`. A scoped request:
    /// it never waits for reads.
    unsafe fn poll(&self, journal: u64, cursor: u64) -> Reply {
        let input = Input::new(
            Request {
                operation: protocol::TLShareOperationChanges,
                handle: journal,
                generation: cursor,
                ..Default::default()
            },
            &[],
            &[],
        );
        // SAFETY: serial executor, no condition held.
        let result = unsafe { self.metadata(input) };
        match result.value {
            Some(Value::Changes {
                journal,
                cursor,
                reset,
                directories,
                subtrees,
                gone,
            }) if result.success => Reply::Changes {
                journal,
                cursor,
                reset,
                directories,
                subtrees,
                gone,
            },
            _ if result
                .error
                .is_some_and(|error| error.code() == libc::ENOTSUP) =>
            {
                Reply::Unsupported
            }
            _ => Reply::Unanswered,
        }
    }
    /// Starts the next queued purge, unless one is being made, a hold holds
    /// the volume or the volume is stopping. A directory whose item the kernel reclaimed is disarmed;
    /// the journal's purge of one whose names the share all answers are not
    /// there is dropped, the directory staying armed; and a top-level one
    /// waits while its name does not resolve, until it expires while the
    /// share answers that the name is not there. With no purge to start, it
    /// makes the next check the removals switch queued. A turn that looks
    /// anything up on the share and starts no purge ends with the next turn
    /// submitted behind the operations queued meanwhile, and while that turn
    /// waits, a pump from a tick or a purge's completion starts nothing.
    /// Serial executor, no condition held.
    unsafe fn pump(&self) {
        loop {
            let held = self.lock();
            // SAFETY: condition held.
            let next = unsafe {
                self.state(|s| {
                    if s.stopping || s.holding || s.changes.turning {
                        None
                    } else {
                        s.changes.take()
                    }
                })
            };
            let Some((directory, cause)) = next else {
                drop(held);
                // SAFETY: serial executor, no condition held.
                unsafe { self.check_removed() };
                return;
            };
            // SAFETY: condition held; the namespace's lookup never makes an
            // item, so one the kernel reclaimed stays gone.
            let item = unsafe { crate::namespace::held(self.ns(), directory) };
            if item.is_null() {
                // SAFETY: condition held.
                unsafe { self.state(|s| s.changes.disarm(directory)) };
                drop(held);
                continue;
            }
            // SAFETY: condition held for the namespace and the state; the
            // lease outlives it.
            let (item, path, names) = unsafe {
                let path = (&*self.ns())
                    .paths(self.file_for_item(item))
                    .into_iter()
                    .next()
                    .unwrap_or_else(|| self.state(|s| s.changes.path(directory)));
                let names = self.state(|s| s.changes.check(directory, cause));
                (self.keep(item), path, names)
            };
            drop(held);
            // The journal's purge waits until a name that missed resolves:
            // only the share answers ENOENT or ENOTDIR. A turn that looked
            // anything up on the share ends there, and the next comes after
            // the operations queued meanwhile.
            if let Some(names) = names
                && names.iter().all(|name| {
                    // SAFETY: serial executor, no condition held.
                    let (_, failure) = unsafe { self.stat(0, &format!("{path}/{name}")) };
                    failure.is_some_and(|failure| {
                        matches!(failure.code(), libc::ENOENT | libc::ENOTDIR)
                    })
                })
            {
                // SAFETY: the turn job holds the native volume weakly.
                unsafe { self.next_turn() };
                return;
            }
            if !path.contains('/')
                // SAFETY: serial executor, no condition held.
                && let (None, failure) = unsafe { self.stat(0, &path) }
            {
                // Only the share answers ENOENT or ENOTDIR: a session that is
                // down, or a request that failed, answers otherwise.
                let code = failure.map_or(libc::EIO, |failure| failure.code());
                let now = self.changes_now();
                let held = self.lock();
                // SAFETY: condition held.
                unsafe { self.state(|s| s.changes.hold(directory, code, now)) };
                drop(held);
                // SAFETY: the turn job holds the native volume weakly.
                unsafe { self.next_turn() };
                return;
            }
            let now = self.changes_now();
            let held = self.lock();
            // SAFETY: condition held; a stop that came meanwhile issues
            // nothing.
            let issued = unsafe {
                self.state(|s| {
                    if !s.stopping {
                        s.changes.issue(directory, cause, now);
                    }
                    !s.stopping
                })
            };
            drop(held);
            if issued {
                let purge = Box::new(Purge {
                    core: ptr::from_ref(self),
                    // SAFETY: the native owner is live while it calls into
                    // its core.
                    owner: unsafe { native::Strong::retain(self.native) },
                    item,
                    cause,
                    code: 0,
                });
                // SAFETY: start_purge consumes the job exactly once.
                unsafe {
                    dispatch::submit_global(
                        USER_INITIATED,
                        Box::into_raw(purge).cast(),
                        start_purge,
                    )
                };
            }
            return;
        }
    }
    /// Checks the next item queued for the removals switch, unless the
    /// volume is stopping, a hold holds it or the next turn waits: one the
    /// kernel reclaimed,
    /// whose revocation already began, or that could not be revoked (open,
    /// or holding a stored failure or an unsent write), needs none, and is
    /// never refreshed outside an operation's fences. The item is refreshed
    /// from the share, and once the share lost it (Core::lost), revoked with
    /// no reply waiting, as an attribute read would revoke it: the kernel
    /// then forgets its name. The check ends the turn, and the next turn
    /// comes behind the operations queued meanwhile. Serial executor, no
    /// condition held.
    unsafe fn check_removed(&self) {
        loop {
            let held = self.lock();
            // SAFETY: condition held for the state, the namespace, whose
            // lookup never makes an item, and the record; the leases outlive
            // it.
            let next = unsafe {
                let Some(identifier) = self.state(|s| {
                    if s.stopping || s.holding || s.changes.turning {
                        None
                    } else {
                        s.changes.take_removed()
                    }
                }) else {
                    drop(held);
                    return;
                };
                let item = crate::namespace::held(self.ns(), identifier);
                let file = if item.is_null() {
                    ptr::null_mut()
                } else {
                    self.file_for_item(item).object
                };
                (!file.is_null()
                    && self.record_locked(file).revocation
                        == crate::volume::RotorFSFileRevocationNone as u64
                    && self.revocable(file))
                .then(|| (self.keep(item), self.keep(file)))
            };
            drop(held);
            let Some((item, file)) = next else {
                continue;
            };
            // SAFETY: serial executor, no condition held but for the look at
            // the stop; the leases keep the item and its file through the
            // revocation's start.
            unsafe {
                if let Err(error) = self.refresh(file.pointer, true) {
                    let held = self.lock();
                    let stopping = self.state(|s| s.stopping);
                    drop(held);
                    if !stopping && self.lost(file.pointer, &error) {
                        self.revoke(item.pointer, file.pointer, None);
                    }
                }
                self.next_turn();
            }
            return;
        }
    }
}

/// Holds the volume's folder-change clock at `nanoseconds`, a time no
/// earlier than any the volume read on the raw monotonic clock: from then on
/// the folder changes read that time, which only the next call moves. No
/// product code calls it: only the volume suite holds it, and runs each tick
/// it keeps from the executor once it moved the clock to the tick
/// (Tests/RotorFSVolumeHooks.swift).
///
/// # Safety
/// The caller lends a live volume core.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeHoldChangesClock(core: *const Core, nanoseconds: u64) {
    // SAFETY: caller lends a live volume core; the clock is atomic.
    unsafe { &*core }
        .changes_clock
        .store(nanoseconds.max(1), Ordering::Release);
}

/// When the volume's scheduled folder-change tick is due, on the time the
/// folder changes read, or 0 while none is scheduled. Only the volume suite
/// reads it.
///
/// # Safety
/// The caller lends a live volume core.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeChangesTickDue(core: *const Core) -> u64 {
    // SAFETY: caller lends a live volume core.
    let core = unsafe { &*core };
    let held = core.lock();
    // SAFETY: condition held; only a copy leaves the state.
    let due = unsafe { core.state(|s| s.changes.tick.map_or(0, |(_, due)| due)) };
    drop(held);
    due
}

/// Whether the volume's folder changes have nothing under way until the
/// next tick: no purge being made or queued, no check queued and no turn of
/// the pump waiting. Only the volume suite reads it.
///
/// # Safety
/// The caller lends a live volume core.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeChangesSettled(core: *const Core) -> bool {
    // SAFETY: caller lends a live volume core.
    let core = unsafe { &*core };
    let held = core.lock();
    // SAFETY: condition held; only a copy leaves the state.
    let settled = unsafe { core.state(|s| s.changes.settled()) };
    drop(held);
    settled
}

#[cfg(test)]
#[path = "volume_changes_tests.rs"]
mod tests;
