//! The folder-change decisions over clocks the tests pass in: arming and
//! when a tick is scheduled, the tick's interval and its end, what a poll's
//! reply queues, subtrees included, the ENOTSUP fallback and the poll SLOW
//! after it, the purge order, the completion rules, the failure bounds, the
//! top-level hold, an arm's expiry with each of those, a stop with a purge
//! being made, folder updates turned off and on again, a resume, the names
//! this volume makes taking misses out of an arm, up to NAMES, the
//! journal's purge held back a tick after a recent miss, the names it
//! checks first and the causes that replace it, and the removals switch:
//! its ticks STEADY apart with nothing armed, the checks a reply queues, and
//! the switch turned off. Which armed directories a subtree covers, and
//! which items the kernel holds where something went away, are the
//! namespace's walks (namespace_tests.rs); here the tests answer for them.
use super::*;

const MS: u64 = 1_000_000;
const SUB: u64 = 7;
const OTHER: u64 = 8;
const SUB_INODE: u64 = 700;
const OTHER_INODE: u64 = 800;

/// A state whose directory SUB missed at `now`, with the tick that miss
/// scheduled; returns that tick's generation.
fn armed(state: &mut State, now: u64) -> u64 {
    state
        .missed(SUB, SUB_INODE, "a/sub", "missing", now)
        .expect("a first miss schedules a tick")
}

fn changes(journal: u64, cursor: u64, directories: &[u64]) -> Reply {
    Reply::Changes {
        journal,
        cursor,
        reset: false,
        directories: directories.to_vec(),
        subtrees: Vec::new(),
        gone: Vec::new(),
    }
}

fn reset(journal: u64, cursor: u64) -> Reply {
    Reply::Changes {
        journal,
        cursor,
        reset: true,
        directories: Vec::new(),
        subtrees: Vec::new(),
        gone: Vec::new(),
    }
}

/// The namespace's search for the items held where something went away,
/// which a tick with removals off never asks for.
fn unheld(_: &[(u64, String)]) -> BTreeSet<u64> {
    unreachable!("removals are off")
}

/// The namespace's walk, which a reply with no subtree never asks for.
fn unwalked(_: Vec<u64>, _: &[(u64, String)]) -> BTreeSet<u64> {
    unreachable!("a reply with no subtree walks nothing")
}

/// Every purge queued, in order, taking each as the pump would and
/// completing it with success at `now`, issued at `now`, as if any check of
/// the journal's purge had found a name.
fn drain(state: &mut State, now: u64) -> Vec<(u64, Cause)> {
    let mut purged = Vec::new();
    while let Some((directory, cause)) = state.take() {
        state.issue(directory, cause, now);
        state.completed(0);
        purged.push((directory, cause));
    }
    purged
}

#[test]
fn a_miss_arms_its_directory_and_brings_a_tick_within_fast() {
    let mut state = State::default();
    let first = armed(&mut state, 1_000 * MS);
    assert_eq!(state.tick, Some((first, 2_000 * MS)));
    assert_eq!(state.path(SUB), "a/sub");
    // A later miss moves the latest miss and the path, and schedules nothing
    // while a tick is due within FAST.
    assert_eq!(
        state.missed(SUB, SUB_INODE, "b/sub", "missing", 1_500 * MS),
        None
    );
    assert_eq!(state.armed[&SUB].miss, 1_500 * MS);
    assert_eq!(state.path(SUB), "b/sub");
    assert_eq!(
        state.missed(OTHER, OTHER_INODE, "other", "missing", 1_900 * MS),
        None
    );
    assert_eq!(state.armed.len(), 2);
    // A slow tick is brought forward: the new tick's generation replaces it.
    let (slow, delay) = state.ticked(Reply::Unanswered, 30_000 * MS, false, unwalked, unheld);
    assert_eq!(delay, SLOW);
    let fast = state
        .missed(SUB, SUB_INODE, "a/sub", "missing", 31_000 * MS)
        .expect("a miss brings a slow tick forward");
    assert_ne!(fast, slow);
    assert_eq!(state.tick, Some((fast, 32_000 * MS)));
    assert_eq!(
        state.start(slow, 45_000 * MS, true, false),
        None,
        "the slow tick's generation is stale"
    );
    assert!(state.start(fast, 32_000 * MS, true, false).is_some());
}

#[test]
fn ticks_are_fast_after_a_miss_and_slow_once_quiet() {
    let mut state = State::default();
    let generation = armed(&mut state, 0);
    assert_eq!(
        state.start(generation, FAST, true, false),
        Some(Some((0, 0)))
    );
    for (now, expected) in [
        (FAST, FAST),
        (QUIET - 1, FAST),
        (QUIET, SLOW),
        (QUIET + SLOW, SLOW),
    ] {
        let (next, delay) = state.ticked(changes(5, 1, &[]), now, false, unwalked, unheld);
        assert_eq!(delay, expected, "at {now}");
        assert_eq!(state.tick, Some((next, now + delay)));
    }
    // Any recent miss keeps ticks fast.
    state.missed(OTHER, OTHER_INODE, "other", "missing", 100 * QUIET);
    assert_eq!(
        state
            .ticked(changes(5, 1, &[]), 100 * QUIET + 1, false, unwalked, unheld)
            .1,
        FAST
    );
}

#[test]
fn ticking_and_the_episode_end_when_nothing_is_armed() {
    let mut state = State::default();
    armed(&mut state, 0);
    state.ticked(Reply::Unsupported, FAST, false, unwalked, unheld);
    let generation = state.tick.unwrap().0;
    // A miss while something is armed stays in the episode.
    state.missed(OTHER, OTHER_INODE, "other", "missing", 2 * FAST);
    assert_eq!(state.start(generation, 2 * FAST, true, false), Some(None));
    state.disarm(SUB);
    state.disarm(OTHER);
    assert_eq!(state.start(generation, 2 * FAST, true, false), None);
    assert_eq!(state.tick, None);
    // The next miss starts an episode, which polls again.
    let generation = armed(&mut state, 3 * FAST);
    assert_eq!(
        state.start(generation, 4 * FAST, true, false),
        Some(Some((0, 0)))
    );
    // A directory the namespace no longer holds an item for is disarmed.
    state.retain(|directory| directory != SUB);
    assert_eq!(state.start(generation, 4 * FAST, true, false), None);
}

#[test]
fn a_reply_queues_the_named_directories_or_every_one_on_reset() {
    let mut state = State::default();
    let generation = armed(&mut state, 0);
    state.missed(OTHER, OTHER_INODE, "other", "missing", 0);
    assert_eq!(
        state.start(generation, FAST, true, false),
        Some(Some((0, 0)))
    );
    // The first poll has no journal: the reply is a reset.
    let (generation, _) = state.ticked(reset(5, 9), FAST, false, unwalked, unheld);
    assert_eq!((state.journal, state.cursor), (5, 9));
    assert_eq!(
        drain(&mut state, FAST),
        [(SUB, Cause::Reset), (OTHER, Cause::Reset)]
    );
    assert!(state.armed.is_empty());
    // Only the directory the journal names, by its identity on the share.
    state.missed(SUB, SUB_INODE, "a/sub", "missing", 2 * FAST);
    state.missed(OTHER, OTHER_INODE, "other", "missing", 2 * FAST);
    assert_eq!(
        state.start(generation, 2 * FAST, true, false),
        Some(Some((5, 9)))
    );
    let (generation, _) = state.ticked(
        changes(5, 12, &[OTHER_INODE, 1, 99]),
        3 * FAST,
        false,
        unwalked,
        unheld,
    );
    assert_eq!(state.cursor, 12);
    assert_eq!(drain(&mut state, 3 * FAST), [(OTHER, Cause::Changed)]);
    assert!(state.armed.contains_key(&SUB) && !state.armed.contains_key(&OTHER));
    // No answer keeps the cursor and queues nothing.
    assert_eq!(
        state.start(generation, 4 * FAST, true, false),
        Some(Some((5, 12)))
    );
    state.ticked(Reply::Unanswered, 4 * FAST, false, unwalked, unheld);
    assert_eq!((state.journal, state.cursor), (5, 12));
    assert_eq!(state.take(), None);
}

/// A reply with subtrees asks the walk about every armed directory, once,
/// with the subtrees, each a directory's identity on the share and a name
/// in it, and queues as Subtree each armed directory the walk says they
/// cover, ahead of a plain entry naming it too. A directory's own identity
/// at a subtree is no match: the walk alone decides, so SUB, named by a
/// subtree and plainly, is purged as Changed. A plain entry still queues
/// Changed, and a directory the walk does not cover nothing.
#[test]
fn a_subtree_queues_the_armed_directories_the_walk_covers() {
    const BELOW: u64 = 9;
    const UNPLACED: u64 = 10;
    const OUTSIDE: u64 = 11;
    let mut state = State::default();
    armed(&mut state, 0);
    state.missed(OTHER, OTHER_INODE, "other", "missing", 0);
    state.missed(BELOW, 900, "a/sub/below", "missing", 0);
    state.missed(UNPLACED, 1000, "gone/unplaced", "missing", 0);
    state.missed(OUTSIDE, 1100, "elsewhere", "missing", 0);
    let reply = |subtrees: &[(u64, &str)], directories: &[u64]| Reply::Changes {
        journal: 5,
        cursor: 9,
        reset: false,
        directories: directories.to_vec(),
        subtrees: subtrees
            .iter()
            .map(|&(inode, name)| (inode, name.to_owned()))
            .collect(),
        gone: Vec::new(),
    };
    let mut asked = Vec::new();
    state.ticked(
        reply(&[(SUB_INODE, "gone"), (42, "x")], &[OTHER_INODE, SUB_INODE]),
        FAST,
        false,
        |directories, subtrees| {
            asked.push((directories, subtrees.to_vec()));
            BTreeSet::from([OTHER, BELOW, UNPLACED])
        },
        unheld,
    );
    assert_eq!(
        asked,
        [(
            vec![SUB, OTHER, BELOW, UNPLACED, OUTSIDE],
            vec![(SUB_INODE, "gone".to_owned()), (42, "x".to_owned())]
        )]
    );
    assert_eq!(state.cursor, 9);
    assert_eq!(
        drain(&mut state, FAST),
        [
            (SUB, Cause::Changed),
            (OTHER, Cause::Subtree),
            (BELOW, Cause::Subtree),
            (UNPLACED, Cause::Subtree)
        ]
    );
    assert_eq!(state.armed.keys().copied().collect::<Vec<_>>(), [OUTSIDE]);
    // A subtree the walk finds no armed directory for purges nothing.
    state.ticked(
        reply(&[(42, "x")], &[]),
        2 * FAST,
        false,
        |_, _| BTreeSet::new(),
        unheld,
    );
    assert_eq!(state.take(), None);
}

#[test]
fn a_share_without_a_journal_purges_each_directory_quiet_after_its_miss() {
    let mut state = State::default();
    let generation = armed(&mut state, 0);
    state.missed(OTHER, OTHER_INODE, "other", "missing", 4 * FAST);
    assert_eq!(
        state.start(generation, FAST, true, false),
        Some(Some((0, 0)))
    );
    let (generation, _) = state.ticked(Reply::Unsupported, FAST, false, unwalked, unheld);
    assert_eq!(state.take(), None, "nothing is due before QUIET");
    // The episode polls no more until SLOW after the answer.
    assert_eq!(state.start(generation, 2 * FAST, true, false), Some(None));
    let (generation, delay) = state.ticked(Reply::Unanswered, QUIET - 1, false, unwalked, unheld);
    assert_eq!((state.take(), delay), (None, FAST));
    assert_eq!(state.start(generation, QUIET, true, false), Some(None));
    state.ticked(Reply::Unanswered, QUIET, false, unwalked, unheld);
    assert_eq!(drain(&mut state, QUIET), [(SUB, Cause::Due)]);
    // A due purge disarms.
    assert!(!state.armed.contains_key(&SUB));
    let generation = state.tick.unwrap().0;
    assert_eq!(
        state.start(generation, QUIET + FAST, true, false),
        Some(None)
    );
    state.ticked(Reply::Unanswered, 4 * FAST + QUIET, false, unwalked, unheld);
    assert_eq!(drain(&mut state, 4 * FAST + QUIET), [(OTHER, Cause::Due)]);
    assert!(state.armed.is_empty());
}

#[test]
fn a_share_without_a_journal_is_asked_again_slow_after_it_said_so() {
    let mut state = State::default();
    // A top-level directory whose name does not resolve stays armed, purge
    // after purge, so the episode goes on.
    let generation = state.missed(SUB, SUB_INODE, "top", "missing", 0).unwrap();
    assert_eq!(
        state.start(generation, FAST, true, false),
        Some(Some((0, 0)))
    );
    let (generation, _) = state.ticked(Reply::Unsupported, FAST, false, unwalked, unheld);
    assert_eq!(
        state.start(generation, FAST + SLOW - 1, true, false),
        Some(None)
    );
    let (generation, _) = state.ticked(Reply::Unanswered, FAST + SLOW - 1, false, unwalked, unheld);
    assert_eq!(state.take(), Some((SUB, Cause::Due)));
    state.hold(SUB, libc::ENOENT, FAST + SLOW - 1);
    // SLOW after each answer that it keeps none, the share is asked again.
    assert_eq!(
        state.start(generation, FAST + SLOW, true, false),
        Some(Some((0, 0)))
    );
    let (generation, _) = state.ticked(Reply::Unsupported, FAST + SLOW, false, unwalked, unheld);
    assert_eq!(state.take(), Some((SUB, Cause::TopLevel)));
    state.hold(SUB, libc::ENOENT, FAST + SLOW);
    assert_eq!(
        state.start(generation, FAST + 2 * SLOW - 1, true, false),
        Some(None)
    );
    assert_eq!(
        state.start(generation, FAST + 2 * SLOW, true, false),
        Some(Some((0, 0)))
    );
    // A share whose stream is back answers a reset, which queues the
    // directory, and is polled at every tick from then on.
    let (generation, _) = state.ticked(reset(5, 9), FAST + 2 * SLOW, false, unwalked, unheld);
    assert_eq!(state.take(), Some((SUB, Cause::Reset)));
    state.hold(SUB, libc::ENOENT, FAST + 2 * SLOW);
    assert_eq!(
        state.start(generation, FAST + 2 * SLOW + 1, true, false),
        Some(Some((5, 9)))
    );
}

#[test]
fn a_resumed_session_polls_the_same_journal_again() {
    let mut state = State::default();
    let generation = armed(&mut state, 0);
    state.start(generation, FAST, true, false);
    let (generation, _) = state.ticked(changes(5, 9, &[]), FAST, false, unwalked, unheld);
    state.start(generation, 2 * FAST, true, false);
    // The share kept no journal while the session was down.
    let (generation, _) = state.ticked(Reply::Unsupported, 2 * FAST, false, unwalked, unheld);
    assert_eq!(state.start(generation, 3 * FAST, true, false), Some(None));
    state.resumed();
    assert_eq!(
        state.start(generation, 3 * FAST, true, false),
        Some(Some((5, 9)))
    );
}

#[test]
fn one_purge_at_a_time_and_none_for_a_disarmed_directory() {
    let mut state = State::default();
    armed(&mut state, 0);
    state.missed(OTHER, OTHER_INODE, "other", "missing", 0);
    state.ticked(reset(5, 9), FAST, false, unwalked, unheld);
    let (directory, cause) = state.take().unwrap();
    assert_eq!((directory, cause), (SUB, Cause::Reset));
    state.issue(directory, cause, FAST);
    assert!(!state.idle());
    assert_eq!(state.take(), None, "a purge is being made");
    state.completed(0);
    assert!(state.idle());
    state.disarm(OTHER);
    assert_eq!(state.take(), None, "a disarmed directory is never purged");
}

/// A miss within GRACE before a purge was issued, after the tick queued it,
/// as while the purge waits behind another, may land its negative entry
/// after the purge: the purge is repeated at the next tick, which then
/// disarms.
#[test]
fn a_purge_right_after_a_miss_is_repeated_at_the_next_tick() {
    let mut state = State::default();
    armed(&mut state, 0);
    state.ticked(reset(5, 9), FAST, false, unwalked, unheld);
    let (directory, cause) = state.take().unwrap();
    state.missed(SUB, SUB_INODE, "a/sub", "missing", FAST + 1);
    state.issue(directory, cause, FAST + GRACE);
    state.completed(0);
    assert!(state.armed.contains_key(&SUB), "kept within GRACE");
    assert_eq!(state.take(), None, "until the next tick");
    state.ticked(changes(5, 9, &[]), 2 * FAST, false, unwalked, unheld);
    assert_eq!(drain(&mut state, 2 * FAST), [(SUB, Cause::Reset)]);
    assert!(state.armed.is_empty(), "the repeat disarms");
    // A miss exactly GRACE before the tick and the purge: the tick queues
    // it, and it disarms at once.
    state.missed(SUB, SUB_INODE, "a/sub", "missing", 10 * FAST);
    state.ticked(
        changes(5, 10, &[SUB_INODE]),
        10 * FAST + GRACE,
        false,
        unwalked,
        unheld,
    );
    assert_eq!(
        drain(&mut state, 10 * FAST + GRACE),
        [(SUB, Cause::Changed)]
    );
    assert!(state.armed.is_empty());
}

#[test]
fn a_miss_during_a_purge_keeps_the_directory_armed_with_nothing_due() {
    let mut state = State::default();
    armed(&mut state, 0);
    state.ticked(changes(5, 10, &[SUB_INODE]), FAST, false, unwalked, unheld);
    let (directory, cause) = state.take().unwrap();
    state.issue(directory, cause, FAST);
    state.missed(SUB, SUB_INODE, "a/sub", "missing", FAST + 1);
    state.completed(0);
    assert!(state.armed.contains_key(&SUB));
    state.ticked(changes(5, 10, &[]), 2 * FAST, false, unwalked, unheld);
    assert_eq!(state.take(), None, "no purge is due");
    // The journal naming it again queues its purge.
    state.ticked(
        changes(5, 11, &[SUB_INODE]),
        3 * FAST,
        false,
        unwalked,
        unheld,
    );
    assert_eq!(drain(&mut state, 3 * FAST), [(SUB, Cause::Changed)]);
    assert!(state.armed.is_empty());
}

#[test]
fn a_purge_right_after_a_miss_is_repeated_whatever_misses_during_it() {
    let mut state = State::default();
    armed(&mut state, 0);
    state.ticked(changes(5, 10, &[SUB_INODE]), FAST, false, unwalked, unheld);
    let (directory, cause) = state.take().unwrap();
    state.missed(SUB, SUB_INODE, "a/sub", "missing", FAST + 1);
    state.issue(directory, cause, FAST + GRACE);
    // Another name misses there while the purge is being made; the earlier
    // miss's negative entry may still land after the purge.
    state.missed(SUB, SUB_INODE, "a/sub", "missing", FAST + GRACE + 1);
    state.completed(0);
    assert_eq!(state.take(), None, "until the next tick");
    state.ticked(changes(5, 10, &[]), 2 * FAST, false, unwalked, unheld);
    assert_eq!(drain(&mut state, 2 * FAST), [(SUB, Cause::Changed)]);
    assert!(state.armed.is_empty(), "the repeat disarms");
}

/// A directory queued again while its purge is being made is purged again
/// for a name that missed since GRACE before that purge was issued. With no
/// such name, the purge cleared every negative entry there: the directory
/// is disarmed, and the purge queued meanwhile goes with it.
#[test]
fn a_directory_queued_again_during_its_purge_is_purged_again_for_a_newer_miss() {
    let mut state = State::default();
    armed(&mut state, 0);
    state.ticked(changes(5, 10, &[SUB_INODE]), FAST, false, unwalked, unheld);
    let (directory, cause) = state.take().unwrap();
    state.issue(directory, cause, FAST);
    // A miss and a tick while the purge is being made: the journal names it
    // again.
    state.missed(SUB, SUB_INODE, "a/sub", "later", FAST + 1);
    state.ticked(
        changes(5, 11, &[SUB_INODE]),
        2 * FAST,
        false,
        unwalked,
        unheld,
    );
    state.completed(0);
    assert_eq!(
        state.check(SUB, Cause::Changed),
        Some(vec!["later".to_owned()])
    );
    assert_eq!(drain(&mut state, 2 * FAST), [(SUB, Cause::Changed)]);
    assert!(state.armed.is_empty());
    state.missed(SUB, SUB_INODE, "a/sub", "missing", 3 * FAST);
    state.ticked(
        changes(5, 12, &[SUB_INODE]),
        4 * FAST,
        false,
        unwalked,
        unheld,
    );
    let (directory, cause) = state.take().unwrap();
    state.issue(directory, cause, 4 * FAST);
    state.ticked(reset(5, 13), 5 * FAST, false, unwalked, unheld);
    state.completed(0);
    assert!(state.armed.is_empty() && state.take().is_none());
}

#[test]
fn failed_purges_are_retried_until_three_in_a_row_or_a_bad_argument() {
    let mut state = State::default();
    armed(&mut state, 0);
    state.ticked(changes(5, 10, &[SUB_INODE]), FAST, false, unwalked, unheld);
    for attempt in 1..=FAILURES {
        let (directory, cause) = state.take().expect("each failure is purged again");
        assert_eq!((directory, cause), (SUB, Cause::Changed));
        state.issue(directory, cause, attempt as u64 * FAST);
        state.completed(-1);
        assert_eq!(state.armed.contains_key(&SUB), attempt < FAILURES);
        state.ticked(
            changes(5, 10, &[]),
            (attempt as u64 + 1) * FAST,
            false,
            unwalked,
            unheld,
        );
    }
    assert_eq!(state.take(), None);
    // A success between failures starts the count again.
    state.missed(SUB, SUB_INODE, "a/sub", "missing", 10 * QUIET);
    state.ticked(
        changes(5, 11, &[SUB_INODE]),
        11 * QUIET,
        false,
        unwalked,
        unheld,
    );
    for (code, at) in [(-1, 11), (-1, 12), (0, 13), (-1, 14), (-1, 15)] {
        let (directory, cause) = state.take().unwrap();
        state.issue(directory, cause, at * QUIET);
        if code == 0 {
            // A miss during the purge keeps it armed after the success.
            state.missed(SUB, SUB_INODE, "a/sub", "missing", at * QUIET + 1);
        }
        state.completed(code);
        state.ticked(
            changes(5, 11, &[SUB_INODE]),
            (at + 1) * QUIET,
            false,
            unwalked,
            unheld,
        );
    }
    assert!(
        state.armed.contains_key(&SUB),
        "two failures since the success"
    );
    // FSKit's refusal disarms at once.
    let mut state = State::default();
    armed(&mut state, 0);
    state.ticked(changes(5, 10, &[SUB_INODE]), FAST, false, unwalked, unheld);
    let (directory, cause) = state.take().unwrap();
    state.issue(directory, cause, FAST);
    state.completed(BAD_ARGUMENT);
    assert!(state.armed.is_empty());
    state.ticked(
        changes(5, 10, &[SUB_INODE]),
        2 * FAST,
        false,
        unwalked,
        unheld,
    );
    assert_eq!(state.take(), None);
    assert_eq!(BAD_ARGUMENT, -536_870_206);
}

#[test]
fn a_top_level_directory_waits_while_its_name_does_not_resolve() {
    let mut state = State::default();
    state.missed(SUB, SUB_INODE, "top", "missing", 0);
    state.ticked(changes(5, 10, &[SUB_INODE]), FAST, false, unwalked, unheld);
    let (directory, _) = state.take().unwrap();
    state.hold(directory, libc::ENOENT, FAST);
    assert!(state.armed.contains_key(&SUB) && state.idle());
    assert_eq!(state.take(), None);
    // Each tick checks it again, whatever the journal says.
    state.ticked(changes(5, 10, &[]), 2 * FAST, false, unwalked, unheld);
    assert_eq!(state.take(), Some((SUB, Cause::TopLevel)));
    state.hold(SUB, libc::ENOENT, 2 * FAST);
    state.ticked(changes(5, 10, &[]), 3 * FAST, false, unwalked, unheld);
    assert_eq!(drain(&mut state, 3 * FAST), [(SUB, Cause::TopLevel)]);
    assert!(state.armed.is_empty());
}

/// The first tick IDLE_ARM or more after a directory's latest miss purges it
/// as Expired, with no check, the journal naming it then included, and the
/// success disarms it. The tick after that finds nothing armed: it polls nothing and
/// schedules no other.
#[test]
fn an_armed_directory_with_no_miss_for_idle_arm_is_purged_once_and_disarmed() {
    let mut state = State::default();
    let generation = armed(&mut state, 0);
    state.missed(OTHER, OTHER_INODE, "other", "missing", 0);
    assert_eq!(
        state.start(generation, FAST, true, false),
        Some(Some((0, 0)))
    );
    let (generation, _) = state.ticked(changes(5, 9, &[]), IDLE_ARM - 1, false, unwalked, unheld);
    assert_eq!(state.take(), None, "nothing expires before IDLE_ARM");
    assert_eq!(
        state.start(generation, IDLE_ARM, true, false),
        Some(Some((5, 9)))
    );
    let (generation, delay) = state.ticked(
        changes(5, 10, &[OTHER_INODE]),
        IDLE_ARM,
        false,
        unwalked,
        unheld,
    );
    assert_eq!(delay, SLOW);
    assert_eq!(
        drain(&mut state, IDLE_ARM),
        [(SUB, Cause::Expired), (OTHER, Cause::Expired)]
    );
    assert!(state.armed.is_empty());
    assert_eq!(state.start(generation, IDLE_ARM + SLOW, true, false), None);
    assert_eq!(state.tick, None, "ticking ended");
    // The next miss arms the directory again, with a tick within FAST.
    let generation = armed(&mut state, 2 * IDLE_ARM);
    assert_eq!(
        state.start(generation, 2 * IDLE_ARM + FAST, true, false),
        Some(Some((5, 10)))
    );
}

/// IDLE_ARM counts from the latest miss, a miss during the expired purge
/// included: that miss keeps the directory armed with nothing due.
#[test]
fn a_newer_miss_keeps_an_armed_directory_from_expiring() {
    let mut state = State::default();
    armed(&mut state, 0);
    let latest = IDLE_ARM / 2;
    assert_eq!(
        state.missed(SUB, SUB_INODE, "a/sub", "missing", latest),
        None
    );
    state.ticked(changes(5, 9, &[]), IDLE_ARM, false, unwalked, unheld);
    assert_eq!(state.take(), None, "the latest miss is recent");
    state.ticked(
        changes(5, 9, &[]),
        latest + IDLE_ARM - 1,
        false,
        unwalked,
        unheld,
    );
    assert_eq!(state.take(), None);
    state.ticked(
        changes(5, 9, &[]),
        latest + IDLE_ARM,
        false,
        unwalked,
        unheld,
    );
    let (directory, cause) = state.take().unwrap();
    assert_eq!((directory, cause), (SUB, Cause::Expired));
    state.issue(directory, cause, latest + IDLE_ARM);
    let during = latest + IDLE_ARM + 1;
    state.missed(SUB, SUB_INODE, "a/sub", "missing", during);
    state.completed(0);
    assert!(state.armed.contains_key(&SUB));
    state.ticked(
        changes(5, 9, &[]),
        during + IDLE_ARM - 1,
        false,
        unwalked,
        unheld,
    );
    assert_eq!(state.take(), None, "no purge is due");
    state.ticked(
        changes(5, 9, &[]),
        during + IDLE_ARM,
        false,
        unwalked,
        unheld,
    );
    assert_eq!(
        drain(&mut state, during + IDLE_ARM),
        [(SUB, Cause::Expired)]
    );
    assert!(state.armed.is_empty());
}

/// A miss within GRACE before the expired purge was issued, after the tick
/// queued it, may land its negative entry after the purge: the purge is
/// repeated at the next tick, which then disarms.
#[test]
fn an_expired_purge_right_after_a_miss_is_repeated_at_the_next_tick() {
    let mut state = State::default();
    armed(&mut state, 0);
    state.ticked(changes(5, 9, &[]), IDLE_ARM, false, unwalked, unheld);
    let (directory, cause) = state.take().unwrap();
    assert_eq!((directory, cause), (SUB, Cause::Expired));
    state.missed(SUB, SUB_INODE, "a/sub", "missing", IDLE_ARM + 1);
    state.issue(directory, cause, IDLE_ARM + GRACE);
    state.completed(0);
    assert!(state.armed.contains_key(&SUB), "kept within GRACE");
    assert_eq!(state.take(), None, "until the next tick");
    state.ticked(changes(5, 9, &[]), IDLE_ARM + FAST, false, unwalked, unheld);
    assert_eq!(drain(&mut state, IDLE_ARM + FAST), [(SUB, Cause::Expired)]);
    assert!(state.armed.is_empty(), "the repeat disarms");
}

/// An expired purge that fails is purged again at the next tick, up to
/// FAILURES in a row, and never again after FSKit refused the item outright;
/// either way the directory ends disarmed and ticking ends.
#[test]
fn a_failed_expired_purge_is_retried_until_three_in_a_row_or_a_bad_argument() {
    let mut state = State::default();
    armed(&mut state, 0);
    let (mut generation, _) = state.ticked(changes(5, 9, &[]), IDLE_ARM, false, unwalked, unheld);
    for attempt in 1..=u64::from(FAILURES) {
        let (directory, cause) = state.take().expect("each failure is purged again");
        assert_eq!((directory, cause), (SUB, Cause::Expired));
        state.issue(directory, cause, IDLE_ARM + (attempt - 1) * SLOW);
        state.completed(-1);
        assert_eq!(
            state.armed.contains_key(&SUB),
            attempt < u64::from(FAILURES)
        );
        let now = IDLE_ARM + attempt * SLOW;
        if state.start(generation, now, true, false).is_some() {
            (generation, _) = state.ticked(changes(5, 9, &[]), now, false, unwalked, unheld);
        }
    }
    assert_eq!(state.take(), None);
    assert_eq!(state.tick, None, "ticking ended");
    let mut state = State::default();
    armed(&mut state, 0);
    state.ticked(changes(5, 9, &[]), IDLE_ARM, false, unwalked, unheld);
    let (directory, cause) = state.take().unwrap();
    state.issue(directory, cause, IDLE_ARM);
    state.completed(BAD_ARGUMENT);
    assert!(state.armed.is_empty());
}

/// A top-level directory that expires is purged as Expired while its name
/// resolves, and disarmed with no purge while the share answers that it is
/// not there. One held for its name is checked at every tick until it
/// expires, and then dropped the same way.
#[test]
fn a_top_level_directory_that_expires_is_dropped_while_its_name_does_not_resolve() {
    let mut state = State::default();
    state.missed(SUB, SUB_INODE, "top", "missing", 0);
    state.ticked(changes(5, 10, &[SUB_INODE]), FAST, false, unwalked, unheld);
    let (directory, _) = state.take().unwrap();
    state.hold(directory, libc::ENOENT, FAST);
    state.ticked(changes(5, 10, &[]), IDLE_ARM - 1, false, unwalked, unheld);
    assert_eq!(state.take(), Some((SUB, Cause::TopLevel)));
    state.hold(SUB, libc::ENOENT, IDLE_ARM - 1);
    assert!(state.armed.contains_key(&SUB), "held until IDLE_ARM");
    state.ticked(changes(5, 10, &[]), IDLE_ARM, false, unwalked, unheld);
    assert_eq!(state.take(), Some((SUB, Cause::TopLevel)));
    state.hold(SUB, libc::ENOENT, IDLE_ARM);
    assert!(
        state.armed.is_empty() && state.idle(),
        "dropped with no purge"
    );
    assert_eq!(state.take(), None);
    // One that was never held: its expired purge waits for its name too.
    state.missed(OTHER, OTHER_INODE, "other", "missing", 2 * IDLE_ARM);
    state.ticked(changes(5, 10, &[]), 3 * IDLE_ARM, false, unwalked, unheld);
    assert_eq!(state.take(), Some((OTHER, Cause::Expired)));
    state.hold(OTHER, libc::ENOENT, 3 * IDLE_ARM);
    assert!(state.armed.is_empty(), "dropped with no purge");
    state.missed(OTHER, OTHER_INODE, "other", "missing", 4 * IDLE_ARM);
    state.ticked(changes(5, 10, &[]), 5 * IDLE_ARM, false, unwalked, unheld);
    assert_eq!(drain(&mut state, 5 * IDLE_ARM), [(OTHER, Cause::Expired)]);
    assert!(state.armed.is_empty());
}

/// A top-level directory's check that fails any other way than the share
/// answering that the name is not there, as while the session is down, says
/// nothing about the name: held or expiring, the directory stays armed past
/// IDLE_ARM and is checked at each tick. Once the session is back, a name
/// that resolves has it purged, and one the share answers is not there
/// drops it with no purge.
#[test]
fn a_top_level_directory_stays_armed_while_its_check_fails_otherwise() {
    let mut state = State::default();
    state.missed(SUB, SUB_INODE, "top", "missing", 0);
    state.missed(OTHER, OTHER_INODE, "other", "missing", 0);
    // OTHER is held for its name before the session goes down.
    state.ticked(changes(5, 9, &[OTHER_INODE]), FAST, false, unwalked, unheld);
    assert_eq!(state.take(), Some((OTHER, Cause::Changed)));
    state.hold(OTHER, libc::ENOENT, FAST);
    // The session is down at IDLE_ARM, so no poll answers, and neither check
    // reaches the share.
    let (generation, _) = state.ticked(Reply::Unanswered, IDLE_ARM, false, unwalked, unheld);
    assert_eq!(state.take(), Some((SUB, Cause::Expired)));
    state.hold(SUB, libc::EIO, IDLE_ARM);
    assert_eq!(state.take(), Some((OTHER, Cause::TopLevel)));
    state.hold(OTHER, libc::EIO, IDLE_ARM);
    assert_eq!(state.armed.len(), 2, "both stay armed past IDLE_ARM");
    assert_eq!(state.take(), None);
    assert_eq!(
        state.start(generation, IDLE_ARM + SLOW, true, false),
        Some(Some((5, 9)))
    );
    let (generation, _) = state.ticked(Reply::Unanswered, IDLE_ARM + SLOW, false, unwalked, unheld);
    assert_eq!(state.take(), Some((SUB, Cause::TopLevel)));
    state.hold(SUB, libc::EIO, IDLE_ARM + SLOW);
    assert_eq!(state.take(), Some((OTHER, Cause::TopLevel)));
    state.hold(OTHER, libc::EIO, IDLE_ARM + SLOW);
    // The session is back.
    let now = IDLE_ARM + 2 * SLOW;
    state.resumed();
    assert_eq!(
        state.start(generation, now, true, false),
        Some(Some((5, 9)))
    );
    state.ticked(changes(5, 9, &[]), now, false, unwalked, unheld);
    assert_eq!(state.take(), Some((SUB, Cause::TopLevel)));
    state.issue(SUB, Cause::TopLevel, now);
    state.completed(0);
    assert!(!state.armed.contains_key(&SUB), "the purge disarms");
    assert_eq!(state.take(), Some((OTHER, Cause::TopLevel)));
    state.hold(OTHER, libc::ENOTDIR, now);
    assert!(
        state.armed.is_empty() && state.idle(),
        "dropped with no purge"
    );
}

/// While the share keeps no journal, a directory quiet for IDLE_ARM is
/// purged by the fallback, as Due, not as Expired.
#[test]
fn a_share_without_a_journal_purges_as_due_past_idle_arm() {
    let mut state = State::default();
    armed(&mut state, 0);
    state.ticked(Reply::Unsupported, FAST, false, unwalked, unheld);
    assert_eq!(state.take(), None);
    state.ticked(Reply::Unanswered, IDLE_ARM, false, unwalked, unheld);
    assert_eq!(drain(&mut state, IDLE_ARM), [(SUB, Cause::Due)]);
    assert!(state.armed.is_empty());
}

#[test]
fn a_stop_leaves_nothing_armed_and_waits_for_the_purge_being_made() {
    let mut state = State::default();
    armed(&mut state, 0);
    state.missed(OTHER, OTHER_INODE, "other", "missing", 0);
    state.ticked(reset(5, 9), FAST, false, unwalked, unheld);
    let (directory, cause) = state.take().unwrap();
    state.issue(directory, cause, FAST);
    state.clear();
    assert!(!state.idle(), "the stop waits for the purge");
    assert_eq!(state.tick, None);
    assert_eq!(state.take(), None, "the purge being made is the last");
    state.completed(0);
    assert!(state.idle() && state.armed.is_empty() && state.take().is_none());
}

/// With the removals switch on, an operation with no tick scheduled starts
/// ticking FAST from it, and ticks run STEADY apart with nothing armed, FAST
/// while a miss is recent or after a reset, polling the journal each time.
/// Off, the next tick ends ticking once nothing is armed.
#[test]
fn removals_keep_ticks_steady_while_nothing_is_armed() {
    let mut state = State::default();
    let generation = state.wake(0).expect("no tick is scheduled");
    assert_eq!(state.tick, Some((generation, FAST)));
    assert_eq!(state.wake(1), None, "a tick is scheduled");
    assert_eq!(
        state.start(generation, FAST, true, true),
        Some(Some((0, 0)))
    );
    // A reset brings the next tick FAST, and the ticks after it STEADY.
    let (generation, delay) = state.ticked(reset(5, 9), FAST, true, unwalked, unheld);
    assert_eq!(delay, FAST);
    assert_eq!(
        state.start(generation, 2 * FAST, true, true),
        Some(Some((5, 9)))
    );
    let (generation, delay) = state.ticked(changes(5, 9, &[]), 2 * FAST, true, unwalked, unheld);
    assert_eq!(delay, STEADY);
    assert_eq!(
        state.start(generation, FAST + STEADY, true, true),
        Some(Some((5, 9)))
    );
    // A miss keeps ticks fast while it is recent, and steady once quiet.
    state.missed(SUB, SUB_INODE, "a/sub", "missing", FAST + STEADY);
    for (now, expected) in [(2 * FAST + STEADY, FAST), (FAST + STEADY + QUIET, STEADY)] {
        let (_, delay) = state.ticked(changes(5, 9, &[]), now, true, unwalked, unheld);
        assert_eq!(delay, expected, "at {now}");
    }
    // Folder updates off drop the arm, and the ticks go on for removals.
    let generation = state.tick.unwrap().0;
    assert!(
        state
            .start(generation, 2 * FAST + STEADY + QUIET, false, true)
            .is_some()
    );
    assert!(state.armed.is_empty());
    // Removals off too: the next tick ends ticking.
    assert_eq!(
        state.start(generation, 2 * FAST + STEADY + QUIET, false, false),
        None
    );
    assert_eq!(state.tick, None);
}

/// A reply that did not reset asks the namespace, with removals on, for
/// the items the kernel holds at the names where another item went away and
/// at its subtrees' names, and queues their checks, each once; a reset asks
/// nothing, since it says nothing about what went away. Removals off drop
/// the checks queued, and a stop clears them.
#[test]
fn a_reply_queues_checks_of_the_items_held_where_something_went_away() {
    let mut state = State::default();
    let generation = state.wake(0).unwrap();
    state.start(generation, FAST, true, true);
    let reply = |gone: &[(u64, &str)], subtrees: &[(u64, &str)]| {
        let named = |names: &[(u64, &str)]| -> Vec<(u64, String)> {
            names
                .iter()
                .map(|&(inode, name)| (inode, name.to_owned()))
                .collect()
        };
        Reply::Changes {
            journal: 5,
            cursor: 9,
            reset: false,
            directories: Vec::new(),
            subtrees: named(subtrees),
            gone: named(gone),
        }
    };
    let mut asked = Vec::new();
    state.ticked(
        reply(&[(1, "file"), (2, "link")], &[(1, "folder")]),
        FAST,
        true,
        |directories, _| {
            assert!(directories.is_empty(), "nothing is armed");
            BTreeSet::new()
        },
        |names| {
            asked.push(names.to_vec());
            BTreeSet::from([20, 10])
        },
    );
    assert_eq!(
        asked,
        [vec![
            (1, "file".to_owned()),
            (2, "link".to_owned()),
            (1, "folder".to_owned())
        ]]
    );
    // The namespace's answer joins what is queued, each item once.
    state.ticked(reply(&[(1, "file")], &[]), 2 * FAST, true, unwalked, |_| {
        BTreeSet::from([10, 30])
    });
    assert_eq!(
        [
            state.take_removed(),
            state.take_removed(),
            state.take_removed(),
            state.take_removed()
        ],
        [Some(10), Some(20), Some(30), None]
    );
    // A reset, or removals off, asks nothing.
    let mut reset_reply = reply(&[(1, "file")], &[(1, "folder")]);
    if let Reply::Changes { reset, .. } = &mut reset_reply {
        *reset = true;
    }
    state.ticked(reset_reply, 3 * FAST, true, |_, _| BTreeSet::new(), unheld);
    state.ticked(
        reply(&[(1, "file")], &[]),
        4 * FAST,
        false,
        unwalked,
        unheld,
    );
    assert_eq!(state.take_removed(), None);
    // Off, the next tick drops what is queued; a stop clears it too.
    state.ticked(reply(&[(1, "file")], &[]), 5 * FAST, true, unwalked, |_| {
        BTreeSet::from([10])
    });
    let generation = state.tick.unwrap().0;
    assert_eq!(state.start(generation, 6 * FAST, true, false), None);
    assert_eq!(state.take_removed(), None);
    let generation = state.wake(7 * FAST).unwrap();
    state.start(generation, 8 * FAST, true, true);
    state.ticked(reply(&[(1, "file")], &[]), 8 * FAST, true, unwalked, |_| {
        BTreeSet::from([10])
    });
    state.clear();
    assert_eq!((state.take_removed(), state.tick), (None, None));
}

#[test]
fn folder_updates_off_drop_the_armed_set_with_no_purge_and_end_ticking() {
    let mut state = State::default();
    let generation = armed(&mut state, 0);
    state.missed(OTHER, OTHER_INODE, "other", "missing", 0);
    assert_eq!(
        state.start(generation, FAST, true, false),
        Some(Some((0, 0)))
    );
    let (next, _) = state.ticked(reset(5, 9), FAST, false, unwalked, unheld);
    // One purge is being made and the other is queued.
    let (directory, cause) = state.take().unwrap();
    state.issue(directory, cause, FAST);
    // Off: the scheduled tick drops whatever is armed or queued, polls
    // nothing and ends ticking.
    assert_eq!(state.start(next, 2 * FAST, false, false), None);
    assert!(state.armed.is_empty() && state.queue.is_empty());
    assert_eq!(state.tick, None);
    state.completed(0);
    assert_eq!(state.take(), None, "no purge after the one being made");
    assert!(
        state.armed.is_empty(),
        "the purge being made arms nothing again"
    );
    // On again: the next miss arms and brings a tick, which polls the same
    // journal from its cursor.
    let generation = armed(&mut state, 3 * FAST);
    assert_eq!(
        state.start(generation, 4 * FAST, true, false),
        Some(Some((5, 9)))
    );
}

/// A directory where every name that missed is one this volume then made
/// there is disarmed with no purge. The journal naming it afterwards, as the
/// share's stream does for the volume's own create, queues nothing for it,
/// and a tick with nothing else armed polls nothing and ends ticking.
#[test]
fn a_name_this_volume_makes_where_it_missed_disarms_with_no_purge() {
    let mut state = State::default();
    let generation = state.missed(SUB, SUB_INODE, "a/sub", "made", 0).unwrap();
    state.missed(OTHER, OTHER_INODE, "other", "never", 0);
    state.created(SUB, "made");
    assert!(!state.armed.contains_key(&SUB));
    assert_eq!(
        state.start(generation, FAST, true, false),
        Some(Some((0, 0)))
    );
    let (generation, _) = state.ticked(
        changes(5, 9, &[SUB_INODE, OTHER_INODE]),
        FAST,
        false,
        unwalked,
        unheld,
    );
    assert_eq!(drain(&mut state, FAST), [(OTHER, Cause::Changed)]);
    assert!(state.armed.is_empty());
    assert_eq!(state.start(generation, 2 * FAST, true, false), None);
    // Alone, the directory's miss and create leave the tick they brought
    // nothing to poll.
    let generation = state
        .missed(SUB, SUB_INODE, "a/sub", "made", 3 * FAST)
        .unwrap();
    state.created(SUB, "made");
    assert_eq!(state.start(generation, 4 * FAST, true, false), None);
    assert_eq!(state.tick, None, "ticking ended");
}

/// Each name that missed must be made before the arm goes, a name that
/// missed twice counting once. While one is left, the directory stays armed
/// and a purge queued for it stays queued; the make of the last drops the
/// arm and the purge queued for it, whatever its cause.
#[test]
fn a_directory_stays_armed_while_a_name_that_missed_is_not_made() {
    let mut state = State::default();
    state.missed(SUB, SUB_INODE, "a/sub", "one", 0);
    state.missed(SUB, SUB_INODE, "a/sub", "two", 0);
    state.missed(SUB, SUB_INODE, "a/sub", "one", 0);
    state.created(SUB, "one");
    assert!(state.armed.contains_key(&SUB), "two is not made");
    state.ticked(changes(5, 9, &[SUB_INODE]), FAST, false, unwalked, unheld);
    assert_eq!(drain(&mut state, FAST), [(SUB, Cause::Changed)]);
    assert!(state.armed.is_empty());
    // A reset queues both; one name made leaves SUB's purge queued.
    for name in ["one", "two"] {
        state.missed(SUB, SUB_INODE, "a/sub", name, 2 * FAST);
    }
    state.missed(OTHER, OTHER_INODE, "other", "never", 2 * FAST);
    state.ticked(reset(5, 10), 3 * FAST, false, unwalked, unheld);
    state.created(SUB, "one");
    assert_eq!(
        drain(&mut state, 3 * FAST),
        [(SUB, Cause::Reset), (OTHER, Cause::Reset)]
    );
    // The last name made drops the arm and the journal's purge for it.
    for name in ["one", "two"] {
        state.missed(SUB, SUB_INODE, "a/sub", name, 4 * FAST);
    }
    state.missed(OTHER, OTHER_INODE, "other", "never", 4 * FAST);
    state.ticked(
        changes(5, 11, &[SUB_INODE, OTHER_INODE]),
        5 * FAST,
        false,
        unwalked,
        unheld,
    );
    state.created(SUB, "two");
    state.created(SUB, "one");
    assert_eq!(drain(&mut state, 5 * FAST), [(OTHER, Cause::Changed)]);
    assert!(state.armed.is_empty());
}

/// The purge the last name made drops stays dropped when a lookup misses in
/// the directory again before the purge would have been taken: the journal
/// entry that queued it came before that miss, and the miss arms the
/// directory with nothing queued.
#[test]
fn a_purge_dropped_with_the_last_name_stays_dropped_when_a_miss_arms_again() {
    let mut state = State::default();
    state.missed(SUB, SUB_INODE, "a/sub", "never", 0);
    state.missed(OTHER, OTHER_INODE, "other", "x1", 0);
    state.ticked(
        changes(5, 9, &[SUB_INODE, OTHER_INODE]),
        FAST,
        false,
        unwalked,
        unheld,
    );
    // SUB's purge is made first, and OTHER's waits behind it.
    let (directory, cause) = state.take().unwrap();
    assert_eq!(directory, SUB);
    state.issue(directory, cause, FAST);
    state.created(OTHER, "x1");
    state.missed(OTHER, OTHER_INODE, "other", "x2", FAST + 1);
    state.completed(0);
    assert!(state.armed.contains_key(&OTHER));
    assert_eq!(state.take(), None, "OTHER's queued purge went with x1");
}

/// The last name made also drops a purge due at the next tick: a repeat
/// after a grace or a failure, or a top-level directory's check for its
/// name. A purge being made then completes as for any disarmed directory,
/// and nothing repeats.
#[test]
fn the_last_name_made_drops_a_repeat_and_leaves_the_purge_being_made() {
    let mut state = State::default();
    state.missed(SUB, SUB_INODE, "a/sub", "made", 0);
    state.ticked(changes(5, 9, &[SUB_INODE]), FAST, false, unwalked, unheld);
    let (directory, cause) = state.take().unwrap();
    state.missed(SUB, SUB_INODE, "a/sub", "made", FAST + 1);
    state.issue(directory, cause, FAST + GRACE);
    state.completed(0);
    assert!(state.armed.contains_key(&SUB), "kept within GRACE");
    state.created(SUB, "made");
    state.ticked(changes(5, 9, &[]), 2 * FAST, false, unwalked, unheld);
    assert_eq!(state.take(), None, "the repeat went with the arm");
    // A failure's repeat.
    state.missed(SUB, SUB_INODE, "a/sub", "made", 3 * FAST);
    state.ticked(
        changes(5, 10, &[SUB_INODE]),
        4 * FAST,
        false,
        unwalked,
        unheld,
    );
    let (directory, cause) = state.take().unwrap();
    state.issue(directory, cause, 4 * FAST);
    state.completed(-1);
    state.created(SUB, "made");
    state.ticked(changes(5, 10, &[]), 5 * FAST, false, unwalked, unheld);
    assert_eq!(state.take(), None, "the retry went with the arm");
    // A top-level directory held for its name.
    state.missed(OTHER, OTHER_INODE, "top", "made", 6 * FAST);
    state.ticked(
        changes(5, 11, &[OTHER_INODE]),
        7 * FAST,
        false,
        unwalked,
        unheld,
    );
    let (directory, _) = state.take().unwrap();
    state.hold(directory, libc::ENOENT, 7 * FAST);
    state.created(OTHER, "made");
    state.ticked(changes(5, 11, &[]), 8 * FAST, false, unwalked, unheld);
    assert_eq!(state.take(), None, "the check went with the arm");
    // A purge being made as the last name is made.
    state.missed(SUB, SUB_INODE, "a/sub", "made", 9 * FAST);
    state.ticked(
        changes(5, 12, &[SUB_INODE]),
        10 * FAST,
        false,
        unwalked,
        unheld,
    );
    let (directory, cause) = state.take().unwrap();
    state.issue(directory, cause, 10 * FAST);
    state.created(SUB, "made");
    assert!(!state.idle(), "the purge being made completes");
    state.completed(0);
    assert!(state.idle() && state.armed.is_empty() && state.take().is_none());
}

/// An arm keeps NAMES names missed and not yet made at once, a repeated one
/// counting once, and once all of them are made it goes. One more distinct
/// name and it keeps none: the volume's creates then leave it armed, and the
/// journal purges it. The next arm keeps names again, and a name made frees
/// its place: a writer that makes each name before the next misses never
/// overflows it, whatever the names it makes in all.
#[test]
fn a_directory_where_more_than_names_names_missed_keeps_none() {
    let mut state = State::default();
    let names: Vec<String> = (0..=NAMES).map(|n| format!("name-{n}")).collect();
    for name in names[..NAMES].iter().chain(&names[..1]) {
        state.missed(SUB, SUB_INODE, "a/sub", name, 0);
    }
    assert_eq!(state.armed[&SUB].names.as_ref().map(Vec::len), Some(NAMES));
    for name in &names[..NAMES] {
        state.created(SUB, name);
    }
    assert!(state.armed.is_empty(), "NAMES names, all made, disarm");
    for name in &names {
        state.missed(SUB, SUB_INODE, "a/sub", name, FAST);
    }
    assert!(state.armed[&SUB].names.is_none(), "one more overflows");
    for name in &names {
        state.created(SUB, name);
    }
    state.missed(SUB, SUB_INODE, "a/sub", "later", FAST);
    state.created(SUB, "later");
    assert!(state.armed[&SUB].names.is_none(), "an overflowed arm stays");
    state.ticked(
        changes(5, 9, &[SUB_INODE]),
        2 * FAST,
        false,
        unwalked,
        unheld,
    );
    assert_eq!(drain(&mut state, 2 * FAST), [(SUB, Cause::Changed)]);
    assert!(state.armed.is_empty());
    state.missed(SUB, SUB_INODE, "a/sub", "made", 3 * FAST);
    state.created(SUB, "made");
    assert!(state.armed.is_empty(), "the next arm keeps names");
    state.missed(SUB, SUB_INODE, "a/sub", "kept", 4 * FAST);
    for name in &names {
        state.missed(SUB, SUB_INODE, "a/sub", name, 4 * FAST);
        state.created(SUB, name);
    }
    assert_eq!(
        state.check(SUB, Cause::Changed),
        Some(vec!["kept".to_owned()])
    );
    state.created(SUB, "kept");
    assert!(state.armed.is_empty());
}

/// Only this volume's make of exactly the name that missed, byte for byte,
/// in that directory, takes it out of the arm: a case variant, another
/// normalization of it, or the name in another directory leaves it. The
/// journal naming the directories then purges both. A create that fails,
/// with EEXIST or any other error, reports nothing, since volume_names.rs
/// reports a create only once it replies success: folderChangeOwnCreateTests
/// in RotorFSVolumeTests covers that on the volume.
#[test]
fn only_the_exact_name_made_in_its_directory_leaves_the_arm() {
    let mut state = State::default();
    state.missed(SUB, SUB_INODE, "a/sub", "R\u{e9}sum\u{e9}", 0);
    state.missed(OTHER, OTHER_INODE, "other", "Name", 0);
    state.created(SUB, "r\u{e9}sum\u{e9}");
    state.created(SUB, "Re\u{301}sume\u{301}");
    state.created(SUB, "Name");
    state.created(OTHER, "R\u{e9}sum\u{e9}");
    state.created(OTHER, "name");
    state.created(9, "Name");
    assert_eq!(
        state.armed.keys().copied().collect::<Vec<_>>(),
        [SUB, OTHER]
    );
    state.ticked(
        changes(5, 9, &[SUB_INODE, OTHER_INODE]),
        FAST,
        false,
        unwalked,
        unheld,
    );
    assert_eq!(
        drain(&mut state, FAST),
        [(SUB, Cause::Changed), (OTHER, Cause::Changed)]
    );
}

/// A rename counts by its destination, which is all the volume reports: a
/// git-objects-style writer looks for its target, creates a temporary file
/// beside it and renames that onto the target, and the directory is
/// disarmed once the rename lands, with no purge. A rename into another
/// directory takes the name out of that directory's arm alone.
#[test]
fn a_rename_counts_by_its_destination() {
    let mut state = State::default();
    state.missed(SUB, SUB_INODE, "a/sub", "ab12", 0);
    state.missed(SUB, SUB_INODE, "a/sub", "tmp_obj_1", 0);
    state.created(SUB, "tmp_obj_1");
    assert!(state.armed.contains_key(&SUB), "the target still missed");
    state.created(SUB, "ab12");
    assert!(state.armed.is_empty());
    state.missed(SUB, SUB_INODE, "a/sub", "kept", FAST);
    state.missed(OTHER, OTHER_INODE, "other", "moved", FAST);
    state.created(OTHER, "moved");
    assert_eq!(state.armed.keys().copied().collect::<Vec<_>>(), [SUB]);
    state.ticked(
        changes(5, 9, &[SUB_INODE, OTHER_INODE]),
        2 * FAST,
        false,
        unwalked,
        unheld,
    );
    assert_eq!(drain(&mut state, 2 * FAST), [(SUB, Cause::Changed)]);
}

/// A tick can come between a create's own lookup, which missed, and the
/// create. The journal's purge of a directory whose latest miss is less
/// than GRACE old waits for the next tick, and the create that leaves the
/// arm with no name takes it with the arm: an untar's next lookup misses
/// just before the tick whose poll names the directory for the file made
/// before it. The tick after that finds nothing armed and ends ticking. A
/// miss GRACE or more before the tick has the purge queued at once, and the
/// create cannot stop it once it is being made.
#[test]
fn a_purge_after_a_recent_miss_waits_a_tick_for_the_create() {
    let mut state = State::default();
    let generation = state.missed(SUB, SUB_INODE, "a/sub", "f1", 0).unwrap();
    state.created(SUB, "f1");
    assert_eq!(
        state.missed(SUB, SUB_INODE, "a/sub", "f2", FAST - GRACE + 1),
        None
    );
    assert_eq!(
        state.start(generation, FAST, true, false),
        Some(Some((0, 0)))
    );
    let (generation, delay) =
        state.ticked(changes(5, 9, &[SUB_INODE]), FAST, false, unwalked, unheld);
    assert_eq!((state.take(), delay), (None, FAST), "held for a tick");
    state.created(SUB, "f2");
    assert!(state.armed.is_empty());
    assert_eq!(state.start(generation, 2 * FAST, true, false), None);
    assert_eq!(state.tick, None, "ticking ended");
    // At GRACE, the tick queues the purge.
    let generation = state
        .missed(SUB, SUB_INODE, "a/sub", "f3", 3 * FAST)
        .unwrap();
    assert!(
        state
            .start(generation, 3 * FAST + GRACE, true, false)
            .is_some()
    );
    state.ticked(
        changes(5, 10, &[SUB_INODE]),
        3 * FAST + GRACE,
        false,
        unwalked,
        unheld,
    );
    let (directory, cause) = state.take().unwrap();
    assert_eq!((directory, cause), (SUB, Cause::Changed));
    state.issue(directory, cause, 3 * FAST + GRACE);
    state.created(SUB, "f3");
    assert!(!state.idle(), "the purge being made completes");
    state.completed(0);
    assert!(state.idle() && state.armed.is_empty() && state.take().is_none());
}

/// A purge held back keeps its cause and is queued at the next tick, whatever
/// misses there meanwhile, so a stream of misses cannot hold it back for
/// good; issued within GRACE of the latest miss, it is repeated as any. None
/// is held back while a purge is due for the directory anyway: a retry after
/// a failure, or a purge queued at an earlier tick that waits behind another.
#[test]
fn a_held_purge_is_queued_at_the_next_tick_whatever_misses_meanwhile() {
    let mut state = State::default();
    armed(&mut state, 0);
    state.missed(SUB, SUB_INODE, "a/sub", "another", FAST - 1);
    state.ticked(reset(5, 9), FAST, false, unwalked, unheld);
    assert_eq!(state.take(), None, "held for a tick");
    state.missed(SUB, SUB_INODE, "a/sub", "third", 2 * FAST - 1);
    state.ticked(changes(5, 10, &[]), 2 * FAST, false, unwalked, unheld);
    let (directory, cause) = state.take().unwrap();
    assert_eq!((directory, cause), (SUB, Cause::Reset));
    state.issue(directory, cause, 2 * FAST);
    state.completed(0);
    assert!(state.armed.contains_key(&SUB), "kept within GRACE");
    state.ticked(changes(5, 10, &[]), 3 * FAST, false, unwalked, unheld);
    assert_eq!(drain(&mut state, 3 * FAST), [(SUB, Cause::Reset)]);
    assert!(state.armed.is_empty(), "the repeat disarms");
    // A retry after a failure is due: the journal's purge is queued too.
    state.missed(SUB, SUB_INODE, "a/sub", "missing", 10 * FAST);
    state.ticked(
        changes(5, 11, &[SUB_INODE]),
        11 * FAST,
        false,
        unwalked,
        unheld,
    );
    let (directory, cause) = state.take().unwrap();
    state.issue(directory, cause, 11 * FAST);
    state.completed(-1);
    state.missed(SUB, SUB_INODE, "a/sub", "missing", 12 * FAST - 1);
    state.ticked(reset(5, 12), 12 * FAST, false, unwalked, unheld);
    assert_eq!(state.take(), Some((SUB, Cause::Reset)), "a retry is due");
    // A purge queued at an earlier tick waits behind OTHER's, and a miss
    // while it is made then keeps SUB armed with nothing due.
    let mut state = State::default();
    armed(&mut state, 0);
    state.missed(OTHER, OTHER_INODE, "other", "missing", 0);
    state.ticked(changes(5, 9, &[OTHER_INODE]), FAST, false, unwalked, unheld);
    let (directory, cause) = state.take().unwrap();
    state.issue(directory, cause, FAST);
    state.ticked(
        changes(5, 10, &[SUB_INODE]),
        2 * FAST,
        false,
        unwalked,
        unheld,
    );
    state.missed(SUB, SUB_INODE, "a/sub", "missing", 3 * FAST - 1);
    state.ticked(
        changes(5, 11, &[SUB_INODE]),
        3 * FAST,
        false,
        unwalked,
        unheld,
    );
    state.completed(0);
    assert_eq!(state.take(), Some((SUB, Cause::Changed)));
    state.issue(SUB, Cause::Changed, 3 * FAST + GRACE);
    state.missed(SUB, SUB_INODE, "a/sub", "missing", 3 * FAST + GRACE + 1);
    state.completed(0);
    assert!(state.armed.contains_key(&SUB));
    state.ticked(changes(5, 11, &[]), 4 * FAST, false, unwalked, unheld);
    assert_eq!(state.take(), None, "nothing was held back for SUB");
}

/// The journal's purge of a directory that keeps its names checks those
/// names on the share first, as the pump does. No other purge checks, nor
/// the journal's of a directory whose names overflowed or that is no
/// longer armed.
#[test]
fn only_the_journals_purge_of_a_directory_with_its_names_checks_them() {
    let mut state = State::default();
    state.missed(SUB, SUB_INODE, "a/sub", "one", 0);
    state.missed(SUB, SUB_INODE, "a/sub", "two", 0);
    assert_eq!(
        state.check(SUB, Cause::Changed),
        Some(vec!["one".to_owned(), "two".to_owned()])
    );
    for cause in [
        Cause::Subtree,
        Cause::Reset,
        Cause::Due,
        Cause::TopLevel,
        Cause::Expired,
    ] {
        assert_eq!(state.check(SUB, cause), None, "{cause:?}");
    }
    assert_eq!(state.check(OTHER, Cause::Changed), None, "not armed");
    for n in 0..NAMES {
        state.missed(SUB, SUB_INODE, "a/sub", &format!("name-{n}"), 0);
    }
    assert_eq!(state.check(SUB, Cause::Changed), None, "overflowed");
}

/// A purge for any other cause takes the place of the journal's queued for
/// the same directory, which would look its names up at a path that may
/// have moved; the journal's never takes the place of another's.
#[test]
fn another_cause_replaces_the_journals_queued_purge() {
    let mut state = State::default();
    state.missed(SUB, SUB_INODE, "a/sub", "missing", 0);
    state.missed(OTHER, OTHER_INODE, "other", "missing", 0);
    state.ticked(
        changes(5, 9, &[SUB_INODE, OTHER_INODE]),
        FAST,
        false,
        unwalked,
        unheld,
    );
    // SUB's purge is being made, and OTHER's waits behind it.
    let (directory, cause) = state.take().unwrap();
    assert_eq!((directory, cause), (SUB, Cause::Changed));
    state.issue(directory, cause, FAST);
    state.ticked(reset(5, 10), 2 * FAST, false, unwalked, unheld);
    state.ticked(
        changes(5, 11, &[SUB_INODE, OTHER_INODE]),
        3 * FAST,
        false,
        unwalked,
        unheld,
    );
    // SUB's purge cleared its only name, and its Reset goes with it, so a
    // miss before the pump runs arms SUB with nothing queued.
    state.completed(0);
    state.missed(SUB, SUB_INODE, "a/sub", "new", 3 * FAST);
    assert_eq!(drain(&mut state, 3 * FAST), [(OTHER, Cause::Reset)]);
    assert!(state.armed.contains_key(&SUB) && state.queue.is_empty());
}

/// A purge drops the names that missed GRACE or more before it was issued,
/// whose negative entries it cleared, a name counting from its latest miss.
/// So the repeat after a recent miss, as the journal's purge, checks only
/// the names that missed since, and a name another Mac made, which always
/// resolves, stops bringing a purge at each change there.
#[test]
fn a_purge_drops_the_names_it_cleared() {
    let mut state = State::default();
    for name in ["appeared", "again"] {
        state.missed(SUB, SUB_INODE, "a/sub", name, 0);
    }
    state.ticked(changes(5, 9, &[SUB_INODE]), FAST, false, unwalked, unheld);
    let (directory, cause) = state.take().unwrap();
    state.missed(SUB, SUB_INODE, "a/sub", "again", FAST - GRACE + 1);
    state.issue(directory, cause, FAST);
    state.completed(0);
    assert_eq!(
        state.check(SUB, Cause::Changed),
        Some(vec!["again".to_owned()])
    );
    state.ticked(changes(5, 9, &[]), 2 * FAST, false, unwalked, unheld);
    assert_eq!(state.take(), Some((SUB, Cause::Changed)), "the repeat");
}

/// A purge that makes no check, held back or due for a directory, is kept
/// when the journal's purge being made is repeated after a recent miss or a
/// failure: the repeat would check names at a path that may have moved.
#[test]
fn a_repeat_keeps_a_held_purge_that_makes_no_check() {
    for code in [0, -1] {
        let mut state = State::default();
        state.missed(SUB, SUB_INODE, "a/sub", "first", 0);
        state.ticked(changes(5, 9, &[SUB_INODE]), FAST, false, unwalked, unheld);
        let (directory, cause) = state.take().unwrap();
        assert_eq!(cause, Cause::Changed);
        state.missed(SUB, SUB_INODE, "a/sub", "recent", FAST + 1);
        state.issue(directory, cause, FAST + 2);
        // A tick while the purge is being made holds back the reset, the
        // latest miss being less than GRACE old.
        state.ticked(reset(5, 10), FAST + 100 * MS, false, unwalked, unheld);
        state.completed(code);
        state.ticked(changes(5, 10, &[]), 2 * FAST, false, unwalked, unheld);
        assert_eq!(state.take(), Some((SUB, Cause::Reset)), "code {code}");
    }
}

/// A repeat of the journal's purge, which checks names, gives way to a
/// purge due on the same tick, which makes none: an armed directory still
/// expires IDLE_ARM after its latest miss.
#[test]
fn a_purge_due_replaces_a_repeat_of_the_journals() {
    let mut state = State::default();
    armed(&mut state, 0);
    state.ticked(changes(5, 9, &[SUB_INODE]), FAST, false, unwalked, unheld);
    let (directory, cause) = state.take().unwrap();
    state.issue(directory, cause, FAST);
    state.completed(-1);
    state.ticked(changes(5, 9, &[]), IDLE_ARM, false, unwalked, unheld);
    assert_eq!(state.take(), Some((SUB, Cause::Expired)));
}
