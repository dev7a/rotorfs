//! A transaction's read advice: the physical ranges it asks for, over a
//! real file for the kernel to take them. The fills, the staging and the
//! preads are tested through the engine that sends them
//! (cells/server_read_tests.rs).
use super::*;
use std::{
    sync::{Mutex, OnceLock},
    time::Duration,
};

const P: usize = TLSharePayloadBytes as usize;
/// How long a test waits for work on libdispatch's global queue, the
/// advice worker's or a fill's helpers': only a guard against a hang, as
/// every test of the process shares that queue.
const STUCK: Duration = Duration::from_secs(60);
/// A device no other test's lane takes.
const DEVICE: u64 = (1 << 32) + 9;

#[test]
fn advice_covers_the_physical_ranges_a_pread_reads() {
    let stripe = TLShareReadStripeBytes as u64;
    for lanes in [0, 1] {
        assert_eq!(physical_ranges(5, 7, lanes, 0), Some([(5, 7), (0, 0)]));
    }
    // Lane 3 of 4: within one of its stripes, and across into its next.
    let physical = |logical| physical_offset(logical, 4, 3).unwrap();
    assert_eq!(
        physical_ranges(stripe + 9, 4096, 4, 3),
        Some([(physical(stripe + 9), 4096), (0, 0)])
    );
    assert_eq!(
        physical_ranges(stripe - 11, 4096, 4, 3),
        Some([(physical(stripe - 11), 11), (physical(stripe), 4085)])
    );
    assert_eq!(physical_ranges(i64::MAX as u64, 1, 4, 3), None);
}

#[test]
fn a_read_advises_each_message_of_its_lane_local_range() {
    // Each message of a striped lane's READ is one entry, at its physical
    // ranges in the file: the kernel takes all four, the first's, which
    // crosses into the lane's next stripe, and the last short one's included.
    // The file ends with the READ's last physical byte, and the kernel
    // refuses advice past the end (EFBIG). The transaction's end releases
    // them; a READ with no device has none.
    let stripe = TLShareReadStripeBytes as u64;
    let (offset, length) = (stripe - P as u64 / 2, 3 * P as u64 + 5);
    let end = physical_offset(offset + length - 1, 2, 1).unwrap() + 1;
    let path = std::env::temp_dir().join(format!(
        "rotorfs-read-advice-messages-{}",
        std::process::id()
    ));
    // A run killed before the remove below leaves the name, and a later
    // process may have its ID: such a file goes first.
    let _ = std::fs::remove_file(&path);
    let mut file = std::fs::File::options()
        .read(true)
        .write(true)
        .create_new(true)
        .open(&path)
        .unwrap();
    std::fs::remove_file(&path).unwrap();
    std::io::Write::write_all(&mut file, &vec![7; end as usize]).unwrap();
    // Nothing is read: the transaction takes only the lane's stripe from its
    // context.
    let c = ReadContext {
        stop: Stop::NONE,
        slab: ptr::null_mut(),
        slab_bytes: 0,
        staging: ptr::null_mut(),
        staging_bytes: 0,
        lanes: 2,
        lane: 1,
    };
    for device in [Some(DEVICE), None] {
        let tx = Tx {
            id: 99,
            descriptor: std::os::fd::AsRawFd::as_raw_fd(&file),
            offset,
            length,
            entries: Vec::new(),
            device,
            _fds: Vec::new(),
        };
        let t = Transfer::new(&c, tx, 0).ok().unwrap();
        let Some(advice) = t.advice.clone() else {
            assert!(device.is_none());
            continue;
        };
        let deadline = Instant::now() + STUCK;
        while advice.advised() < 4 {
            assert!(
                Instant::now() < deadline,
                "the messages were not advised within {STUCK:?}"
            );
            thread::sleep(Duration::from_millis(1));
        }
        assert_eq!(read_advice::device(device.unwrap()).held(), 4);
        drop(t);
        assert_eq!(read_advice::device(device.unwrap()).held(), 0);
        assert_eq!(advice.advised(), 4);
    }
}

/// Parts that need no file: a fill of them prepares nothing but its
/// results.
struct Bare(Transfer<'static>);
// SAFETY: a part writes nothing.
unsafe impl Prepare for Bare {
    type Part = ();
    fn fill_part(&self, _: &()) -> Result<(), c_int> {
        Ok(())
    }
    fn transfer(&self) -> &Transfer<'_> {
        &self.0
    }
}

/// A helper tells the lane thread of each part it prepared once the part's
/// result is published: one helper, which prepares the parts in turn,
/// finds one more published at each word. The parts the lane thread
/// prepares itself are not told of.
#[test]
fn a_helper_notifies_after_it_publishes_its_part() {
    // Nothing is read, and the helpers' words may come after the fill.
    let context: &'static ReadContext = Box::leak(Box::new(ReadContext {
        stop: Stop::NONE,
        slab: ptr::null_mut(),
        slab_bytes: 0,
        staging: ptr::null_mut(),
        staging_bytes: 0,
        lanes: 0,
        lane: 0,
    }));
    let count = DEPTH as u32;
    for helpers in [1, 0] {
        let tx = Tx {
            id: 1,
            descriptor: 3,
            offset: 0,
            length: u64::from(count) * P as u64,
            entries: Vec::new(),
            device: None,
            _fds: Vec::new(),
        };
        let parts = Rc::new(Bare(Transfer::new(context, tx, helpers).ok().unwrap()));
        // At each word, the parts published.
        let filled: Arc<OnceLock<Arc<Shared<Bare>>>> = Arc::default();
        let words = Arc::new(Mutex::new(Vec::new()));
        let notify: Arc<dyn Fn() + Send + Sync> = {
            let (filled, words) = (Arc::clone(&filled), Arc::clone(&words));
            Arc::new(move || {
                let shared = filled.wait();
                let published = (0..DEPTH).filter(|&part| shared.result(part).is_some());
                words.lock().unwrap().push(published.count());
            })
        };
        let fill = Fill::start(&parts, [(); DEPTH], count, Some(notify));
        assert!(filled.set(Arc::clone(&fill.shared)).is_ok());
        if helpers == 0 {
            while let Some(part) = fill.claim() {
                fill.prepare(part);
            }
        }
        let deadline = Instant::now() + STUCK;
        while (0..DEPTH).any(|part| fill.result(part).is_none()) {
            assert!(
                Instant::now() < deadline,
                "the parts were not prepared within {STUCK:?}"
            );
            thread::sleep(Duration::from_millis(1));
        }
        drop(fill);
        let expected: Vec<usize> = if helpers == 0 {
            Vec::new()
        } else {
            (1..=DEPTH).collect()
        };
        let deadline = Instant::now() + STUCK;
        while *words.lock().unwrap() != expected {
            assert!(
                Instant::now() < deadline,
                "the helpers' words were {:?}, not {expected:?}, after {STUCK:?}",
                words.lock().unwrap()
            );
            thread::sleep(Duration::from_millis(1));
        }
    }
}
