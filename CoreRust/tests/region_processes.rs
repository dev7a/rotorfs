//! The shared region across two processes: this one creates a region as the
//! Agent does, and a child maps it by its name as a folder's extension does.
//! The child sleeps on a seat and the parent's signal wakes it; what each
//! writes, in the head and in the slab, the other reads; and the child's
//! descriptors reach the parent through the ring. Every wait has a limit,
//! which only guards against a hang. The binary forks, so it runs alone in
//! its own single-threaded process. The region module is compiled in from
//! its source, so the library carries no test entry point.
use std::{
    ffi::CString,
    mem::offset_of,
    sync::atomic::{AtomicU32, Ordering},
    time::{Duration, Instant},
};

#[macro_use]
#[path = "../src/header.rs"]
mod header;
#[macro_use]
#[path = "../src/layout.rs"]
mod layout;
use rotorfs_core::{cell, protocol};
// The cases use the part of the module that the two processes share.
#[allow(dead_code, unused_imports)]
#[path = "../src/region.rs"]
mod region;
use region::{Descriptor, Region, TLRegionHead, TLRegionSeat, Word};

const HEAD: usize = region::TLRegionHeadBytes as usize;
const SLOTS: u16 = 8;
const SLOT: usize = 256;
/// Longer than either process waits for what must happen at once. A sleep
/// on the seat with this slice that lasts half of it lost its wake, as
/// region::wait sleeps for 60 s at most.
const LONG: Duration = Duration::from_secs(60);
/// The seat the child sleeps on.
const SEAT: usize = 1;

/// A name that is unlinked when the case lets it go, however it ends.
struct Name(CString);
impl Drop for Name {
    fn drop(&mut self) {
        let _ = region::unlink(&self.0);
    }
}

/// The status an ended child exited with, or -1 for one a signal ended.
fn exited(status: libc::c_int) -> i32 {
    if libc::WIFEXITED(status) {
        libc::WEXITSTATUS(status)
    } else {
        -1
    }
}
/// Waits for a child and returns the status it exited with, or -1.
fn exit_status(child: libc::pid_t) -> i32 {
    let mut status = 0;
    // SAFETY: our own child and a writable status.
    assert_eq!(unsafe { libc::waitpid(child, &mut status, 0) }, child);
    exited(status)
}

/// Whether the extension says it sleeps on the seat, as the Agent's mapping
/// shows it.
fn sleeping(agent: &Region) -> bool {
    let at = offset_of!(TLRegionHead, seats)
        + SEAT * size_of::<TLRegionSeat>()
        + offset_of!(TLRegionSeat, sleeping);
    // SAFETY: an aligned word of the head, which starts HEAD before the
    // slab, in a live mapping.
    let word = unsafe { &*agent.slab().sub(HEAD).add(at).cast::<AtomicU32>() };
    word.load(Ordering::SeqCst) != 0
}

/// Polls `ready` until it holds, as the Agent's thread polls a ring. A
/// child that ends first fails the poll with the step that failed in it.
/// The poll lasts twice LONG at most, longer than any of the child's
/// sleeps, so a child whose wake was lost ends first and names its step.
fn poll<T>(what: &str, child: libc::pid_t, mut ready: impl FnMut() -> Option<T>) -> T {
    let start = Instant::now();
    loop {
        if let Some(value) = ready() {
            return value;
        }
        let mut status = 0;
        // SAFETY: our own child and a writable status; WNOHANG returns at
        // once.
        let ended = unsafe { libc::waitpid(child, &mut status, libc::WNOHANG) };
        assert!(ended == 0 || ended == child, "waitpid failed: {ended}");
        assert!(
            ended == 0,
            "{what} never came: the child ended first, at step {} (-1 for a signal)",
            exited(status)
        );
        assert!(start.elapsed() < 2 * LONG, "{what} never came");
        std::hint::spin_loop();
    }
}

/// The child's sleep on the seat until its count differs from `seen`: the
/// count, or the step that failed, `step` for a refused wait and `step + 1`
/// for a lost wake. A sleep may end early with the count unchanged, and then
/// sleeps again; sleeps that keep ending early for LONG in all count as a
/// lost wake too.
fn awoken(region: &Region, seen: u32, step: i32) -> Result<u32, i32> {
    let start = Instant::now();
    loop {
        let began = Instant::now();
        let event = region.await_event(SEAT, seen, LONG).map_err(|_| step)?;
        if began.elapsed() >= LONG / 2 {
            return Err(step + 1);
        }
        if event != seen {
            return Ok(event);
        }
        if start.elapsed() >= LONG {
            return Err(step + 1);
        }
    }
}

/// The extension's end, in the child. It returns the step that failed, or 0.
fn extension(name: &CString, bytes: usize) -> i32 {
    let Ok(region) = Region::open(name, bytes) else {
        return 1;
    };
    if (region.slots(), region.slot_bytes()) != (SLOTS, SLOT) {
        return 2;
    }
    // Tells the Agent the region is mapped.
    let open = Descriptor {
        operation: region::TLRegionOperationOpen,
        seat: SEAT as u32,
        id: 1,
        ..Default::default()
    };
    if region.push(open).is_err() {
        return 3;
    }
    // Sleeps until the Agent's first signal.
    let event = match awoken(&region, 0, 4) {
        Ok(event) => event,
        Err(step) => return step,
    };
    let ready = region.get(SEAT, Word::Ready);
    // SAFETY: the first byte of the slab's second slot, in this process's
    // live mapping; the Agent wrote it before its signal.
    let landed = unsafe { region.slab().add(SLOT).read() };
    if (event, ready, landed) != (1, 3, 0x5a) {
        return 6;
    }
    // Answers through the slab and the ring.
    // SAFETY: the last byte of the slab, in this process's live mapping.
    unsafe { region.slab().add(SLOTS as usize * SLOT - 1).write(0xa5) };
    let feed = Descriptor {
        operation: region::TLRegionOperationFeed,
        seat: SEAT as u32,
        id: 1,
        a: u64::from(ready),
        b: u64::from(landed),
    };
    if region.push(feed).is_err() {
        return 7;
    }
    // Sleeps until the region's last state.
    let event = match awoken(&region, 1, 8) {
        Ok(event) => event,
        Err(step) => return step,
    };
    if (event, region.state(), region.error()) != (2, region::TLRegionStateLost, 57) {
        return 10;
    }
    0
}

/// A signal through the Agent's mapping wakes a thread of another process
/// that sleeps on the seat through its own mapping, and each process reads
/// what the other wrote.
fn wake_across_processes() {
    let name = Name(CString::new(format!("/rfs-p{}", std::process::id())).unwrap());
    // A run that was killed leaves its name, and a later process may have
    // its ID: such a name goes before the region is made.
    let _ = region::unlink(&name.0);
    let agent = Region::create(&name.0, SLOTS, SLOT).unwrap();
    // SAFETY: this process is single-threaded; the child runs the
    // extension's end over its own mapping and exits.
    let child = unsafe { libc::fork() };
    assert!(child >= 0);
    if child == 0 {
        // SAFETY: a plain timer for this child; its default action ends a
        // child that is stuck.
        unsafe { libc::alarm(120) };
        let status = extension(&name.0, agent.bytes());
        // SAFETY: leave the child without running the parent's destructors.
        unsafe { libc::_exit(status) };
    }
    let open = poll("the child's OPEN", child, || agent.pop().unwrap());
    assert_eq!(
        (open.operation, open.seat, open.id),
        (region::TLRegionOperationOpen, SEAT as u32, 1)
    );
    // The child has mapped the region: its name can go.
    assert_eq!(region::unlink(&name.0), Ok(()));

    // The child says it sleeps: it is in the kernel or about to be.
    poll("the child's first sleep", child, || {
        sleeping(&agent).then_some(())
    });
    // SAFETY: the first byte of the slab's second slot, in this process's
    // live mapping; the child reads it after the signal below.
    unsafe { agent.slab().add(SLOT).write(0x5a) };
    agent.set(SEAT, Word::Ready, 3);
    agent.signal(SEAT);

    let feed = poll("the child's FEED", child, || agent.pop().unwrap());
    assert_eq!(
        (feed.operation, feed.seat, feed.a, feed.b),
        (region::TLRegionOperationFeed, SEAT as u32, 3, 0x5a)
    );
    // SAFETY: the last byte of the slab, in this process's live mapping; the
    // child wrote it before its FEED.
    let answered = unsafe { agent.slab().add(SLOTS as usize * SLOT - 1).read() };
    assert_eq!(answered, 0xa5);

    poll("the child's second sleep", child, || {
        sleeping(&agent).then_some(())
    });
    agent.set_state(region::TLRegionStateLost, 57);
    // Each of the child's sleeps ended by its wake, not by its slice, or
    // its status names the step that failed.
    assert_eq!(exit_status(child), 0, "the step of the child that failed");
    assert_eq!(agent.pop(), Ok(None));
}

fn main() {
    wake_across_processes();
    println!("region processes: wake_across_processes ... ok");
}
