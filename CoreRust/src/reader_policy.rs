//! Bounded physical-file demand history. This lock never spans transport I/O.
const MIB: u64 = 1024 * 1024;
const ENTRIES: usize = 64;
/// Concurrent sequential readers (asynchronous I/O, several threads) deliver
/// adjacent requests slightly out of order. Only a larger jump starts a run.
const REORDER: u64 = 16 * MIB;
/// A contiguous window needs at least this span and 15/16 density.
const THRESHOLD: u64 = 64 * MIB;
/// A broken stride can waste a page on each lane. Wait for a sustained
/// pattern before predicting, including after each interruption.
const REVISIT_STEPS: u8 = 32;

#[derive(Clone, Copy, Default)]
pub(crate) struct Policy {
    pub(crate) run: u64,
    pub(crate) ahead: u64,
    /// Physical stride and exclusive end of a remembered scan extent.
    revisit: Option<(u64, u64)>,
}
impl Policy {
    /// A stride dividing the stripe repeats unchanged in lane coordinates,
    /// including when the next stripe of this lane skips other lanes' bytes.
    pub(crate) fn next_page(
        self,
        offset: u64,
        length: usize,
        lanes: u32,
        lane: u32,
    ) -> Option<u64> {
        let (stride, end) = self.revisit?;
        let next = offset.checked_add(stride)?;
        (next.checked_add(length as u64)? <= crate::lanes::lane_size(end, lanes, lane))
            .then_some(next)
    }
}

/// After a large sequential scan the VM can revisit one page per cluster.
/// Remember only the extents, never the payload. A first sparse pass, or
/// random faults inside the extent, must not start a contiguous stream.
#[derive(Clone, Copy, Default)]
struct Scan {
    handle: u64,
    start: u64,
    end: u64,
    last: u64,
    stride: u64,
    page: usize,
    steps: u8,
}
impl Scan {
    fn revisit(&mut self, offset: u64, length: usize) -> Option<(u64, u64)> {
        let step = offset.saturating_sub(self.last);
        self.last = offset;
        if self.page != length {
            self.page = length;
            self.steps = 0;
            self.stride = 0;
            return None;
        }
        if step != self.stride {
            self.steps = 0;
            self.stride = step;
        }
        if step <= length as u64
            || !(crate::protocol::TLShareReadStripeBytes as u64).is_multiple_of(step)
        {
            return None;
        }
        self.steps = self.steps.saturating_add(1);
        (self.steps >= REVISIT_STEPS).then_some((step, self.end))
    }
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
impl Entry {
    fn dense(&self) -> bool {
        let span = self.end - self.start;
        span >= THRESHOLD && self.bytes >= span - span / 16
    }
}
pub(crate) struct History {
    entries: [Entry; ENTRIES],
    // A scan can skip a large hole before coming back to its first extent.
    // Share the slots across handles to stay within the 4 KiB history.
    scans: [Scan; 8],
    clock: u64,
}
impl Default for History {
    fn default() -> Self {
        Self {
            entries: [Entry::default(); ENTRIES],
            scans: [Scan::default(); 8],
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
        let previous = self.entries[index];
        if previous.used != 0 && previous.handle != handle {
            self.forget(previous.handle);
        }
        let e = &mut self.entries[index];
        let end = offset.saturating_add(length as u64);
        if e.used == 0
            || e.handle != handle
            || offset < e.end.saturating_sub(REORDER)
            || offset > e.end.saturating_add(REORDER)
        {
            // Retain a dense extent only if its owner used read-ahead.
            if e.dense() && e.consumed >= MIB {
                let (slot, start, end) = if let Some(slot) = self
                    .scans
                    .iter()
                    .position(|s| s.handle == handle && s.start < e.end && e.start < s.end)
                {
                    let existing = self.scans[slot];
                    (slot, e.start.min(existing.start), e.end.max(existing.end))
                } else {
                    let slot = self
                        .scans
                        .iter()
                        .position(|s| s.handle == 0)
                        .unwrap_or(self.scans.len() - 1);
                    (slot, e.start, e.end)
                };
                self.scans[..=slot].rotate_right(1);
                self.scans[0] = Scan {
                    handle,
                    start,
                    end,
                    ..Scan::default()
                };
            }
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
        let ahead = if !e.dense() {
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
        let page =
            ahead == 0 && matches!(length, 4096 | 16384) && offset.is_multiple_of(length as u64);
        let mut revisit = None;
        // Reset on every interruption, even for older, overlapping extents.
        // Prefer the most recent matching scan.
        let mut matched = false;
        for scan in self.scans.iter_mut().filter(|s| s.handle == handle) {
            if page && !matched && offset >= scan.start && end <= scan.end {
                matched = true;
                revisit = scan.revisit(offset, length);
            } else {
                scan.page = 0;
            }
        }
        Policy {
            run: e.run,
            ahead,
            revisit,
        }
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
        for scan in &mut self.scans {
            if scan.handle == handle {
                *scan = Scan::default();
            }
        }
        for e in &mut self.entries {
            if e.handle == handle {
                *e = Entry::default();
            }
        }
    }
    pub(crate) fn reset(&mut self) {
        self.entries.fill(Entry::default());
        self.scans.fill(Scan::default());
    }
}
#[cfg(test)]
mod tests {
    use super::*;

    const PAGE: usize = 16 * 1024;

    fn scan(h: &mut History, start: u64, consumed: u64) {
        for i in 0..128 {
            let p = h.observe(7, start + i * MIB, MIB as usize);
            if i == 127 {
                h.consumed(7, p.run, consumed);
            }
        }
    }

    #[test]
    fn only_sustained_revisits_of_consumed_extents_predict_one_page_per_lane() {
        for lanes in [1, 2, 4] {
            let mut h = History::default();
            scan(&mut h, 0, MIB);
            scan(&mut h, 256 * MIB, MIB);
            // Rewind through two dense runs separated by a gap. A lane's
            // last page never predicts into the gap or beyond the scan.
            for i in 0..384 {
                let offset = i * MIB;
                let p = h.observe(7, offset, PAGE);
                assert_eq!(p.ahead, 0);
                let (lane, local, _) = crate::lanes::read_part(offset, PAGE, lanes);
                let next = (i / 4 + u64::from(lanes)) * 4;
                let expected = if (32..128).contains(&i) || (288..384).contains(&i) {
                    let physical = if i % 4 == 3 { next } else { i + 1 };
                    (physical < if i < 128 { 128 } else { 384 }).then_some(local + MIB)
                } else {
                    None
                };
                assert_eq!(
                    p.next_page(local, PAGE, lanes, lane as u32),
                    expected,
                    "{lanes} lanes, {i} MiB"
                );
            }
        }
    }

    #[test]
    fn four_kib_pages_at_64_kib_stride_and_four_mib_stride_across_lanes() {
        const STRIPE: u64 = crate::protocol::TLShareReadStripeBytes as u64;
        for lanes in [1, 2, 4] {
            let mut h = History::default();
            scan(&mut h, 0, MIB);
            // 4 KiB pages at a 64 KiB stride (divides 4 MiB stripe).
            // 320 steps = 20 MiB, crossing all 4 stripes/lanes and wrapping back to lane 0.
            let step = 64 * 1024;
            for i in 0..320u64 {
                let offset = i * step;
                let p = h.observe(7, offset, 4096);
                let (lane, local, _) = crate::lanes::read_part(offset, 4096, lanes);
                let expected = (i >= 32).then_some(local + step);
                assert_eq!(
                    p.next_page(local, 4096, lanes, lane as u32),
                    expected,
                    "4 KiB @ 64 KiB stride, {lanes} lanes, step {i}"
                );
            }
        }
        // 16 KiB pages at a 4 MiB stride (= STRIPE) on 2 and 4 lanes.
        for lanes in [2, 4] {
            let mut h = History::default();
            // 256 MiB dense scan so 4 MiB stride has 64 steps (>= REVISIT_STEPS).
            for i in 0..256u64 {
                let p = h.observe(7, i * MIB, MIB as usize);
                if i == 255 {
                    h.consumed(7, p.run, MIB);
                }
            }
            for i in 0..64u64 {
                let offset = i * STRIPE;
                let p = h.observe(7, offset, PAGE);
                let (lane, local, _) = crate::lanes::read_part(offset, PAGE, lanes);
                let next_phys = (i + u64::from(lanes)) * STRIPE;
                let expected = if i >= 32 && next_phys + PAGE as u64 <= 256 * MIB {
                    Some(local + STRIPE)
                } else {
                    None
                };
                assert_eq!(
                    p.next_page(local, PAGE, lanes, lane as u32),
                    expected,
                    "16 KiB @ 4 MiB stride, {lanes} lanes, step {i}"
                );
            }
        }
    }

    #[test]
    fn remembered_scans_reuse_empty_and_overlapping_slots_before_evicting() {
        let mut h = History::default();
        // Fill 4 extents for handle 7, then 4 extents for handle 8.
        for extent in 0..4u64 {
            scan(&mut h, extent * 256 * MIB, MIB);
        }
        for extent in 0..4u64 {
            for i in 0..128u64 {
                let p = h.observe(8, (extent * 256 + i) * MIB, MIB as usize);
                if i == 127 {
                    h.consumed(8, p.run, MIB);
                }
            }
        }
        // Force handle 8's 4th extent to be retained too.
        h.observe(8, 2000 * MIB, PAGE);
        // Close handle 8, leaving empty slots ahead of handle 7's extents.
        h.forget(8);
        // Add a 5th extent for handle 7: empty slots must be reused so extent 0 survives.
        scan(&mut h, 4 * 256 * MIB, MIB);
        h.observe(7, 3000 * MIB, PAGE);
        assert!(
            h.scans
                .iter()
                .any(|s| s.handle == 7 && s.start == 0 && s.end == 128 * MIB),
            "oldest extent of handle 7 was evicted despite empty slots"
        );
        // Repeated passes over the same two extents do not create duplicate slots.
        let mut h2 = History::default();
        for _ in 0..4 {
            scan(&mut h2, 0, MIB);
            scan(&mut h2, 256 * MIB, MIB);
        }
        h2.observe(7, 1024 * MIB, PAGE);
        let live = h2.scans.iter().filter(|s| s.handle == 7).count();
        assert_eq!(live, 2, "overlapping extents must reuse their slot");
    }

    #[test]
    fn sparse_first_pass_unconsumed_scans_and_interrupted_strides_do_not_predict() {
        let mut h = History::default();
        scan(&mut h, 0, 0);
        for i in 0..128 {
            assert!(h.observe(7, i * MIB, PAGE).revisit.is_none());
        }
        scan(&mut h, 0, MIB);
        for i in 0..64 {
            assert!(h.observe(8, i * MIB, PAGE).revisit.is_none());
        }
        for (step, length, base) in [(MIB, PAGE, 1), (3 * MIB, PAGE, 0), (4096, 4096, 0)] {
            for i in 0..40 {
                assert!(h.observe(7, base + i * step, length).revisit.is_none());
            }
        }
        for i in 0..100 {
            // Six adjacent cluster heads, then a jump, repeatedly.
            let at = ((i / 6 * 17 + i % 6) % 120) * MIB;
            assert!(h.observe(7, at, PAGE).revisit.is_none());
        }
        for i in 0..40 {
            h.observe(7, i * MIB, PAGE);
        }
        assert!(h.observe(7, 40 * MIB, PAGE).revisit.is_some());
        assert!(h.observe(7, 41 * MIB, 4096).revisit.is_none());
        assert!(h.observe(7, 42 * MIB, PAGE).revisit.is_none());
    }

    #[test]
    fn close_invalidation_and_eviction_forget_scan_and_stride_together() {
        for reset in 0..3 {
            let mut h = History::default();
            scan(&mut h, 0, MIB);
            for i in 0..40 {
                h.observe(7, i * MIB, PAGE);
            }
            assert!(h.observe(7, 40 * MIB, PAGE).revisit.is_some());
            match reset {
                0 => h.forget(7),
                1 => h.reset(),
                _ => {
                    for handle in 10..10 + ENTRIES as u64 {
                        h.observe(handle, 0, PAGE);
                    }
                }
            }
            for i in 41..100 {
                assert!(h.observe(7, i * MIB, PAGE).revisit.is_none());
            }
        }
    }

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
