//! Pending filesystem writes. The volume condition serializes admission and
//! membership; its serial executor, or the flusher job the executor hands a
//! batch to, borrows immutable batches through I/O.
//! Admission reserves a write's place and storage in the order FSKit sends
//! writes, and its copier fills the storage outside the condition: a batch
//! takes only filled writes. A batch is one file's writes in admission order,
//! wherever they lie in the file, which one write transaction sends as a
//! table of ranges; none of them overlaps another. A batch retains its files
//! and payloads even if membership is removed. Whichever sent the batch
//! takes its settled writes out of their counts under the condition and
//! frees their payloads once it is released, so nothing that waits for the
//! condition waits for a batch's megabytes to be freed.
use crate::{file_state::Object, protocol};
use std::{
    cell::{Cell, UnsafeCell},
    collections::BTreeMap,
    ffi::c_void,
    mem::MaybeUninit,
    rc::Rc,
};

pub(super) struct Write {
    pub(super) file: Object,
    /// The bytes admission reserved. Only the write's copier writes them,
    /// before it marks the write filled; they are immutable from then on.
    data: UnsafeCell<Box<[MaybeUninit<u8>]>>,
    pub(super) offset: u64,
    pub(super) length: u64,
    sequence: u64,
    /// Whether the copier filled `data`, under the volume's condition.
    filled: Cell<bool>,
}
impl Write {
    /// The storage the write's copier fills, before the write is filled.
    pub(super) fn storage(&self) -> *mut u8 {
        // SAFETY: the box's address only; no reference to its bytes.
        unsafe { (*self.data.get()).as_mut_ptr().cast() }
    }
    /// The copier filled the storage; the caller holds the condition.
    pub(super) fn fill(&self) {
        self.filled.set(true);
    }
    /// The bytes of a filled write, which a batch holds.
    pub(super) fn bytes(&self) -> &[u8] {
        // SAFETY: a batch takes only filled writes, whose copier initialized
        // all of their storage before it filled them under the condition the
        // batch was taken under; nothing writes them again.
        unsafe {
            let data = &*self.data.get();
            std::slice::from_raw_parts(data.as_ptr().cast(), data.len())
        }
    }
}
/// The file ranges a batch fills: its writes in order, each joined to the
/// one before it when it starts where that one ends.
pub(super) fn extents(batch: &[Rc<Write>]) -> Vec<protocol::WriteExtent> {
    let mut extents: Vec<protocol::WriteExtent> = Vec::new();
    for write in batch {
        match extents.last_mut() {
            Some(last) if last.offset + last.length == write.offset => last.length += write.length,
            _ => extents.push(protocol::WriteExtent {
                offset: write.offset,
                length: write.length,
            }),
        }
    }
    extents
}
#[derive(Default)]
pub(super) struct Buffer {
    writes: Vec<Rc<Write>>,
    pub(super) last: u64,
    pub(super) bytes: u64,
    /// The bytes of the batch being sent, part of `bytes` until it
    /// settles.
    pub(super) sending: u64,
}
impl Buffer {
    pub(super) fn count(&self) -> usize {
        self.writes.len()
    }
    pub(super) fn accepts(&self, offset: u64, length: usize) -> bool {
        self.last.checked_add(1).is_some()
            && self.bytes.checked_add(length as u64).is_some()
            && offset
                .checked_add(length as u64)
                .is_some_and(|end| end <= i64::MAX as u64)
    }
    /// Owned storage for the payload and file lease; the copier fills the
    /// storage through the returned write. Caller checks accepts before
    /// creating either; no mutation or callback can intervene while locked.
    pub(super) fn append(
        &mut self,
        file: Object,
        data: Box<[MaybeUninit<u8>]>,
        offset: u64,
        length: usize,
    ) -> Rc<Write> {
        assert!(self.accepts(offset, length));
        self.last += 1;
        self.bytes += length as u64;
        let write = Rc::new(Write {
            file,
            data: UnsafeCell::new(data),
            offset,
            length: length as u64,
            sequence: self.last,
            filled: Cell::new(false),
        });
        self.writes.push(Rc::clone(&write));
        write
    }
    /// Whether a write admitted up to sequence `through` is still buffered.
    pub(super) fn pending(&self, through: u64) -> bool {
        self.writes
            .first()
            .is_some_and(|write| write.sequence <= through)
    }
    pub(super) fn has_file(&self, file: *mut c_void) -> bool {
        self.writes.iter().any(|w| w.file.pointer == file)
    }
    /// Whether a read of `length` bytes at `offset` of `file`, whose size on
    /// the server is `size`, must wait for the file's buffered writes: one of
    /// them overlaps the read, or the read reaches past `size` while the file
    /// has one. Any other read finds its bytes on the server.
    pub(super) fn holds(&self, file: *mut c_void, offset: u64, length: u64, size: u64) -> bool {
        let end = offset.saturating_add(length);
        self.writes.iter().any(|w| {
            w.file.pointer == file
                && (end > size || (offset < w.offset + w.length && w.offset < end))
        })
    }
    pub(super) fn visible_size(&self, file: *mut c_void, size: u64) -> u64 {
        self.writes
            .iter()
            .filter(|w| w.file.pointer == file)
            .fold(size, |size, w| size.max(w.offset + w.length))
    }
    /// The next batch: filled writes of one file in admission order, through
    /// sequence `through`, empty when none remains, or None while its first
    /// write is still being copied. It ends before a write still being
    /// copied, one that overlaps a write already in it, and one that would
    /// take it past `TLShareMaximumCoalescedWriteBytes` or past
    /// `TLShareMaximumWriteExtents` ranges (`extents`).
    pub(super) fn batch(&self, mut file: *mut c_void, through: u64) -> Option<Vec<Rc<Write>>> {
        let maximum = protocol::TLShareMaximumCoalescedWriteBytes as u64;
        let mut batch: Vec<Rc<Write>> = Vec::new();
        let (mut length, mut ranges) = (0_u64, 0);
        // The batch's writes by offset, to their ends: none overlaps another.
        let mut covered = BTreeMap::new();
        for write in &self.writes {
            if write.sequence > through {
                break;
            }
            if file.is_null() {
                file = write.file.pointer;
            }
            if write.file.pointer != file {
                continue;
            }
            if !write.filled.get() {
                if batch.is_empty() {
                    return None;
                }
                break;
            }
            let end = write.offset + write.length;
            let joins = batch
                .last()
                .is_some_and(|last| last.offset + last.length == write.offset);
            if !batch.is_empty()
                && (length > maximum
                    || write.length > maximum - length
                    || (!joins && ranges == protocol::TLShareMaximumWriteExtents as usize)
                    || covered
                        .range(..end)
                        .next_back()
                        .is_some_and(|(_, &last_end)| last_end > write.offset))
            {
                break;
            }
            batch.push(Rc::clone(write));
            length += write.length;
            if !joins {
                ranges += 1;
            }
            covered.insert(write.offset, end);
        }
        Some(batch)
    }
    fn remove(&mut self, predicate: impl Fn(&Rc<Write>) -> bool) {
        self.writes.retain(|write| {
            if !predicate(write) {
                return true;
            }
            self.bytes -= write.length;
            false
        });
    }
    pub(super) fn settle(&mut self, batch: &[Rc<Write>]) {
        self.remove(|write| batch.iter().any(|request| Rc::ptr_eq(write, request)));
    }
    pub(super) fn discard(&mut self, file: *mut c_void) {
        self.remove(|write| write.file.pointer == file);
    }
    pub(super) fn take_all(&mut self) -> Vec<Rc<Write>> {
        self.bytes = 0;
        std::mem::take(&mut self.writes)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{cell::Cell, ptr};
    #[derive(Default)]
    struct Counts {
        live: Cell<usize>,
    }
    impl Counts {
        fn pointer(&self) -> *mut c_void {
            ptr::from_ref(self).cast_mut().cast()
        }
        fn lease(&self) -> Object {
            self.live.set(self.live.get() + 1);
            Object {
                pointer: self.pointer(),
                release,
            }
        }
    }
    unsafe extern "C" fn release(object: *mut c_void) {
        // SAFETY: each fixture keeps Counts alive through all buffer/batch drops.
        let counts = unsafe { &*object.cast::<Counts>() };
        assert!(counts.live.get() > 0);
        counts.live.set(counts.live.get() - 1);
    }
    /// A payload; the buffer accounts for the length its write names.
    fn payload() -> Box<[MaybeUninit<u8>]> {
        Box::default()
    }
    /// Appends a write its copier has filled.
    fn add(writes: &mut Buffer, file: Object, offset: u64, length: usize) {
        writes.append(file, payload(), offset, length).fill();
    }
    #[test]
    fn rejection_is_atomic_and_retains_no_payload() {
        let mut writes = Buffer::default();
        assert!(!writes.accepts(u64::MAX, 1));
        assert!(!writes.accepts(i64::MAX as u64, 1));
        let object = Counts::default();
        writes.last = u64::MAX - 1;
        add(&mut writes, object.lease(), 0, 1);
        assert!(!writes.accepts(1, 1));
        assert_eq!(
            (writes.last, writes.bytes, writes.count(), object.live.get()),
            (u64::MAX, 1, 1, 1)
        );
        let batch = writes.batch(ptr::null_mut(), u64::MAX).unwrap();
        writes.settle(&[Rc::clone(&batch[0]), Rc::clone(&batch[0])]);
        writes.settle(&batch);
        assert_eq!((writes.bytes, writes.count()), (0, 0));
        drop(batch);
        assert_eq!(object.live.get(), 0);
        writes.last = 0;
        writes.bytes = u64::MAX;
        assert!(!writes.accepts(0, 1));
        assert_eq!((writes.last, writes.count()), (0, 0));
    }
    #[test]
    fn batches_preserve_file_order_cutoff_overlap_and_size_limit() {
        let a = Counts::default();
        let b = Counts::default();
        let mut writes = Buffer::default();
        let maximum = protocol::TLShareMaximumCoalescedWriteBytes as usize;
        add(&mut writes, a.lease(), 0, maximum - 1);
        add(&mut writes, b.lease(), 0, 10);
        add(&mut writes, a.lease(), maximum as u64 - 1, 1);
        assert_eq!(writes.batch(ptr::null_mut(), 2).unwrap().len(), 1);
        let batch = writes.batch(ptr::null_mut(), 3).unwrap();
        assert_eq!(batch.len(), 2);
        add(&mut writes, a.lease(), maximum as u64, 1);
        assert_eq!(writes.batch(ptr::null_mut(), 4).unwrap().len(), 2);
        assert_eq!(writes.visible_size(a.pointer(), 0), maximum as u64 + 1);
        let mut foreign = Buffer::default();
        add(&mut foreign, a.lease(), 0, maximum - 1);
        writes.settle(&foreign.batch(ptr::null_mut(), 1).unwrap());
        assert_eq!(writes.count(), 4);
        writes.settle(&batch);
        drop(batch);
        assert_eq!((writes.count(), writes.bytes), (2, 11));
        assert!(writes.batch(a.pointer(), 3).unwrap().is_empty());
        writes.discard(a.pointer());
        assert!(!writes.has_file(a.pointer()));
        assert_eq!(writes.bytes, 10);
        let remaining = writes.take_all();
        assert_eq!((remaining.len(), writes.bytes, writes.count()), (1, 0, 0));
        drop(remaining);
        drop(foreign);
        add(&mut writes, a.lease(), 0, 1);
        add(&mut writes, a.lease(), 0, 1);
        add(&mut writes, a.lease(), 1, 1);
        assert_eq!(writes.batch(a.pointer(), writes.last).unwrap().len(), 1);
        let escaped = writes.batch(a.pointer(), writes.last).unwrap();
        drop(writes);
        assert_eq!(a.live.get(), 1);
        assert_eq!((escaped[0].offset, escaped[0].length), (0, 1));
        drop(escaped);
        assert_eq!((a.live.get(), b.live.get()), (0, 0));
    }
    #[test]
    fn batches_gather_a_files_scattered_writes_until_one_overlaps() {
        let (a, b) = (Counts::default(), Counts::default());
        let mut writes = Buffer::default();
        add(&mut writes, a.lease(), 0, 10);
        add(&mut writes, b.lease(), 0, 5);
        add(&mut writes, a.lease(), 100, 10);
        add(&mut writes, a.lease(), 10, 10);
        add(&mut writes, a.lease(), 50, 10);
        // Touching ranges do not overlap; a write over one in the batch ends it.
        add(&mut writes, a.lease(), 110, 1);
        add(&mut writes, a.lease(), 105, 1);
        let batch = writes.batch(ptr::null_mut(), writes.last).unwrap();
        let ranges: Vec<_> = extents(&batch)
            .iter()
            .map(|e| (e.offset, e.length))
            .collect();
        // Only a write that starts where the one before it in the batch ends
        // joins it.
        assert_eq!(ranges, [(0, 10), (100, 10), (10, 10), (50, 10), (110, 1)]);
        writes.settle(&batch);
        drop(batch);
        // The other file's write leads what is left; the overlapping one
        // goes in the file's next batch.
        let rest = writes.batch(ptr::null_mut(), writes.last).unwrap();
        assert_eq!(rest[0].file.pointer, b.pointer());
        let next = writes.batch(a.pointer(), writes.last).unwrap();
        assert_eq!((next.len(), next[0].offset), (1, 105));
        drop((rest, next));
        drop(writes);
        assert_eq!((a.live.get(), b.live.get()), (0, 0));
    }
    #[test]
    fn a_batch_holds_at_most_a_tables_ranges() {
        let a = Counts::default();
        let most = protocol::TLShareMaximumWriteExtents as u64;
        let mut writes = Buffer::default();
        for index in 0..most {
            add(&mut writes, a.lease(), index * 4096, 1);
        }
        // A write that joins the last range still fits; a new range does not.
        add(&mut writes, a.lease(), (most - 1) * 4096 + 1, 1);
        add(&mut writes, a.lease(), most * 4096, 1);
        let batch = writes.batch(a.pointer(), writes.last).unwrap();
        assert_eq!(
            (batch.len() as u64, extents(&batch).len() as u64),
            (most + 1, most)
        );
        drop(batch);
        drop(writes);
        assert_eq!(a.live.get(), 0);
    }
    #[test]
    fn a_read_waits_only_for_writes_it_would_see() {
        let a = Counts::default();
        let b = Counts::default();
        let mut writes = Buffer::default();
        assert!(!writes.holds(a.pointer(), 0, 16384, 1 << 20));
        add(&mut writes, a.lease(), 16384, 16384);
        // Disjoint ranges below the server's size go to the server as they are.
        assert!(!writes.holds(a.pointer(), 0, 16384, 1 << 20));
        assert!(!writes.holds(a.pointer(), 32768, 16384, 1 << 20));
        assert!(!writes.holds(b.pointer(), 16384, 16384, 1 << 20));
        // A read that overlaps the write by a byte waits for it.
        assert!(writes.holds(a.pointer(), 16383, 2, 1 << 20));
        assert!(writes.holds(a.pointer(), 32767, 2, 1 << 20));
        assert!(writes.holds(a.pointer(), 0, 1 << 20, 1 << 20));
        // So does one past the server's size while the file has a write.
        assert!(writes.holds(a.pointer(), 0, 16384, 8192));
        assert!(!writes.holds(b.pointer(), 0, 16384, 8192));
        drop(writes.take_all());
        assert_eq!(a.live.get(), 0);
    }
    #[test]
    fn batches_wait_for_their_copies_in_admission_order() {
        let (a, b) = (Counts::default(), Counts::default());
        let mut writes = Buffer::default();
        let first = writes.append(a.lease(), payload(), 0, 1);
        add(&mut writes, a.lease(), 1, 1);
        add(&mut writes, b.lease(), 0, 1);
        // The file's first write is still being copied: no batch for it, nor
        // for the volume, whose next batch is that file's.
        assert!(writes.batch(a.pointer(), writes.last).is_none());
        assert!(writes.batch(ptr::null_mut(), writes.last).is_none());
        // Another file's batch does not wait for it.
        assert_eq!(writes.batch(b.pointer(), writes.last).unwrap().len(), 1);
        first.fill();
        assert_eq!(writes.batch(a.pointer(), writes.last).unwrap().len(), 2);
        // A batch stops before a write still being copied.
        let third = writes.append(a.lease(), payload(), 2, 1);
        assert_eq!(writes.batch(a.pointer(), writes.last).unwrap().len(), 2);
        third.fill();
        assert_eq!(writes.batch(a.pointer(), writes.last).unwrap().len(), 3);
        drop((first, third));
        drop(writes);
        assert_eq!((a.live.get(), b.live.get()), (0, 0));
    }
}
