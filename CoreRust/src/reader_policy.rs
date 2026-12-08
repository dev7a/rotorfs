//! Bounded physical-file demand history. This lock never spans transport I/O.
const MIB: u64 = 1024 * 1024;
const ENTRIES: usize = 64;
/// Concurrent sequential readers (asynchronous I/O, several threads) deliver
/// adjacent requests slightly out of order. Only a larger jump starts a run.
const REORDER: u64 = 16 * MIB;
/// A run speculates only after this span with at least 15/16 of it actually
/// requested: strided or sparse forward reads never qualify.
const THRESHOLD: u64 = 64 * MIB;
#[derive(Clone, Copy, Default)]
pub(crate) struct Policy {
    pub(crate) run: u64,
    pub(crate) ahead: u64,
}
#[derive(Clone, Copy, Default)]
struct Entry {
    handle: u64,
    /// Lowest offset of the run; start..end is its span.
    start: u64,
    end: u64,
    bytes: u64,
    consumed: u64,
    used: u64,
    run: u64,
}
pub(crate) struct History {
    entries: [Entry; ENTRIES],
    clock: u64,
}
impl Default for History {
    fn default() -> Self {
        Self {
            entries: [Entry::default(); ENTRIES],
            clock: 0,
        }
    }
}
impl History {
    pub(crate) fn observe(&mut self, handle: u64, offset: u64, length: usize) -> Policy {
        if length == 0 {
            return Policy::default();
        }
        self.clock = self.clock.wrapping_add(1).max(1);
        let index = self
            .entries
            .iter()
            .position(|e| e.used != 0 && e.handle == handle)
            .unwrap_or_else(|| {
                self.entries
                    .iter()
                    .enumerate()
                    .min_by_key(|(_, e)| e.used)
                    .unwrap()
                    .0
            });
        let e = &mut self.entries[index];
        let end = offset.saturating_add(length as u64);
        if e.used == 0
            || e.handle != handle
            || offset < e.end.saturating_sub(REORDER)
            || offset > e.end.saturating_add(REORDER)
        {
            *e = Entry {
                handle,
                start: offset,
                end: offset,
                run: self.clock,
                ..Entry::default()
            };
        }
        e.start = e.start.min(offset);
        e.end = e.end.max(end);
        e.bytes = e.bytes.saturating_add(length as u64);
        e.used = self.clock;
        let span = e.end - e.start;
        let ahead = if span < THRESHOLD || e.bytes < span - span / 16 {
            0
        } else if e.consumed < MIB {
            MIB
        } else if e.consumed < 4 * MIB {
            3 * MIB
        } else if e.consumed < 10 * MIB {
            6 * MIB
        } else if e.consumed < 22 * MIB {
            12 * MIB
        } else if e.consumed < 46 * MIB {
            24 * MIB
        } else if e.consumed < 94 * MIB {
            48 * MIB
        } else {
            72 * MIB
        };
        Policy { run: e.run, ahead }
    }
    pub(crate) fn consumed(&mut self, handle: u64, run: u64, bytes: u64) {
        if let Some(e) = self
            .entries
            .iter_mut()
            .find(|e| e.used != 0 && e.handle == handle && e.run == run)
        {
            e.consumed = e.consumed.saturating_add(bytes);
        }
    }
    pub(crate) fn forget(&mut self, handle: u64) {
        for e in &mut self.entries {
            if e.handle == handle {
                *e = Entry::default();
            }
        }
    }
    pub(crate) fn reset(&mut self) {
        self.entries.fill(Entry::default());
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn scattered_one_mib_callbacks_and_interleaved_files_do_not_speculate() {
        let mut h = History::default();
        for run in 0..4 {
            for part in 0..18 {
                for file in 1..=42 {
                    assert_eq!(
                        h.observe(file, (run * 128 + part) * MIB, MIB as usize)
                            .ahead,
                        0
                    );
                }
            }
        }
        assert!(size_of::<History>() <= 4096);
    }
    #[test]
    fn reordered_sequential_windows_keep_one_run_and_larger_jumps_reset_it() {
        let mut h = History::default();
        let mut last = Policy::default();
        for window in 0..6u64 {
            // Sixteen outstanding 1 MiB requests arriving in a shuffled order.
            for part in [3, 0, 7, 1, 2, 5, 4, 6, 11, 8, 15, 9, 10, 13, 12, 14] {
                last = h.observe(1, (window * 16 + part) * MIB, MIB as usize);
            }
            assert_eq!(last.ahead, if window < 3 { 0 } else { MIB });
        }
        h.consumed(1, last.run, 4 * MIB);
        assert_eq!(h.observe(1, 96 * MIB, MIB as usize).ahead, 6 * MIB);
        // A jump beyond the reorder window starts a new run.
        assert_eq!(h.observe(1, 114 * MIB, MIB as usize).ahead, 0);
        for part in 0..70 {
            assert_eq!(h.observe(1, 114 * MIB, MIB as usize).ahead, 0, "{part}");
        }
    }
    #[test]
    fn in_flight_holes_fit_the_density_slack_once_a_run_spans_256_mib() {
        // Sixteen outstanding requests leave holes of up to 15 MiB. Before the
        // run spans 16 times that, a request can see a momentary zero window.
        let mut h = History::default();
        for window in 0..20u64 {
            for part in [3, 0, 7, 1, 2, 5, 4, 6, 11, 8, 15, 9, 10, 13, 12, 14] {
                let ahead = h.observe(1, (window * 16 + part) * MIB, MIB as usize).ahead;
                if window >= 16 {
                    assert_eq!(ahead, MIB, "window {window} part {part}");
                }
            }
        }
    }
    #[test]
    fn strided_and_sparse_forward_reads_never_speculate() {
        for (length, stride) in [(4096, MIB), (MIB, 8 * MIB), (MIB, 2 * MIB), (MIB, 16 * MIB)] {
            let mut h = History::default();
            for index in 0..4096u64 {
                let p = h.observe(1, index * stride, length as usize);
                assert_eq!(p.ahead, 0, "{length} every {stride}, read {index}");
                h.consumed(1, p.run, length);
            }
        }
        // Nearly dense strides (7 of 8 MiB, 8 MiB records with 1 MiB gaps,
        // 1 MiB with 128 KiB gaps) would still over-read by 12-14%.
        for (read, gap) in [
            (7 * MIB, MIB),
            (8 * MIB, MIB),
            (MIB, MIB / 8),
            (14 * MIB, 2 * MIB),
        ] {
            let mut h = History::default();
            let mut offset = 0;
            while offset < 4096 * MIB {
                for part in (0..read).step_by(MIB as usize) {
                    let length = (read - part).min(MIB);
                    let p = h.observe(1, offset + part, length as usize);
                    assert_eq!(p.ahead, 0, "{read} with {gap} gaps at {offset}");
                    h.consumed(1, p.run, length);
                }
                offset += read + gap;
            }
        }
        // Forward jumps just beyond the reorder window start new runs.
        let mut h = History::default();
        for index in 0..256u64 {
            assert_eq!(h.observe(1, index * 17 * MIB, MIB as usize).ahead, 0);
        }
    }
    #[test]
    fn a_dense_run_starting_deep_in_a_file_measures_its_own_span() {
        let mut h = History::default();
        let base = 1000 * MIB;
        for part in 0..63 {
            assert_eq!(h.observe(1, base + part * MIB, MIB as usize).ahead, 0);
        }
        assert_eq!(h.observe(1, base + 63 * MIB, MIB as usize).ahead, MIB);
    }
    #[test]
    fn only_distinct_forward_demand_and_consumed_speculation_grow_the_window() {
        let mut h = History::default();
        for part in 0..63 {
            assert_eq!(h.observe(1, part * MIB, MIB as usize).ahead, 0);
        }
        let p = h.observe(1, 63 * MIB, MIB as usize);
        assert_eq!(p.ahead, MIB);
        for part in 64..128 {
            assert_eq!(h.observe(1, part * MIB, MIB as usize).ahead, MIB);
        }
        h.consumed(1, p.run, MIB);
        assert_eq!(h.observe(1, 128 * MIB, MIB as usize).ahead, 3 * MIB);
        h.consumed(1, p.run, 21 * MIB);
        assert_eq!(h.observe(1, 129 * MIB, MIB as usize).ahead, 24 * MIB);
        h.consumed(1, p.run, 24 * MIB);
        assert_eq!(h.observe(1, 130 * MIB, MIB as usize).ahead, 48 * MIB);
        h.consumed(1, p.run, 48 * MIB - 1);
        assert_eq!(h.observe(1, 131 * MIB, MIB as usize).ahead, 48 * MIB);
        h.consumed(1, p.run, 1);
        assert_eq!(h.observe(1, 132 * MIB, MIB as usize).ahead, 72 * MIB);
        assert_eq!(h.observe(1, 0, MIB as usize).ahead, 0);
        h.consumed(1, p.run, u64::MAX); // delayed completion belongs to an older run
        for _ in 0..100 {
            assert_eq!(h.observe(1, 0, MIB as usize).ahead, 0);
        }
        h.forget(1);
        assert_eq!(h.observe(1, MIB, MIB as usize).ahead, 0);
    }

    #[test]
    fn seventy_two_mib_tier_requires_94_mib_consumed_and_preserves_rejections() {
        let mut h = History::default();
        let mut p = Policy::default();
        for part in 0..64u64 {
            p = h.observe(1, part * MIB, MIB as usize);
        }
        assert_eq!(p.ahead, MIB);
        // Step through every tier boundary up to 94 MiB consumed.
        let mut offset = 64 * MIB;
        for (delta, expected) in [
            (MIB - 1, MIB),
            (1, 3 * MIB),
            (3 * MIB - 1, 3 * MIB),
            (1, 6 * MIB),
            (6 * MIB - 1, 6 * MIB),
            (1, 12 * MIB),
            (12 * MIB - 1, 12 * MIB),
            (1, 24 * MIB),
            (24 * MIB - 1, 24 * MIB),
            (1, 48 * MIB),
            (48 * MIB - 1, 48 * MIB),
            (1, 72 * MIB),
            (256 * MIB, 72 * MIB),
        ] {
            h.consumed(1, p.run, delta);
            let got = h.observe(1, offset, MIB as usize);
            assert_eq!(got.run, p.run);
            assert_eq!(got.ahead, expected, "after delta {delta}");
            offset += MIB;
        }
        // A jump beyond REORDER resets the run and drops back to 0 even after
        // reaching the 72 MiB tier.
        let jumped = h.observe(1, 512 * MIB, MIB as usize);
        assert_ne!(jumped.run, p.run);
        assert_eq!(jumped.ahead, 0);
        // Reordered 16 MiB windows keep one run and also reach 72 MiB only at
        // 94 MiB consumed.
        let mut reordered = History::default();
        let mut rp = Policy::default();
        for window in 0..20u64 {
            for part in [3, 0, 7, 1, 2, 5, 4, 6, 11, 8, 15, 9, 10, 13, 12, 14] {
                rp = reordered.observe(3, (window * 16 + part) * MIB, MIB as usize);
            }
        }
        assert_eq!(rp.ahead, MIB);
        reordered.consumed(3, rp.run, 94 * MIB - 1);
        assert_eq!(
            reordered.observe(3, 320 * MIB, MIB as usize).ahead,
            48 * MIB
        );
        reordered.consumed(3, rp.run, 1);
        assert_eq!(
            reordered.observe(3, 321 * MIB, MIB as usize).ahead,
            72 * MIB
        );
        // Sparse/strided runs still never speculate even with large consumed
        // credit.
        let mut sparse = History::default();
        for index in 0..512u64 {
            let s = sparse.observe(2, index * 2 * MIB, MIB as usize);
            assert_eq!(s.ahead, 0);
            sparse.consumed(2, s.run, 256 * MIB);
        }
    }
}
