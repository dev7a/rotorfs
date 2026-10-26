//! Immutable directory snapshots. Membership and token allocation belong to the
//! volume. The serial executor retains a snapshot across reentrant FSKit packing;
//! invalidation/eviction never changes an already borrowed list.
use crate::{file_state::Object, namespace::Facts, protocol};
use std::{collections::VecDeque, rc::Rc};
/// One listed name: the bytes the server spelled it with, which FSKit is
/// handed, its facts as listed, and the identity the namespace chose for it,
/// which the entry keeps alive.
pub(super) struct Entry {
    pub(super) name: Box<[u8]>,
    pub(super) facts: Facts,
    pub(super) identifier: u64,
    pub(super) _identity: Object,
}
pub(super) struct View {
    pub(super) token: u64,
    directory: u64,
    pub(super) entries: Vec<Entry>,
}
#[derive(Default)]
pub(super) struct Views {
    views: VecDeque<Rc<View>>,
    last: u64,
    entries: usize,
}
impl Views {
    pub(super) fn remember(&mut self, directory: u64, entries: Vec<Entry>) -> Option<Rc<View>> {
        let token = self.last.checked_add(1)?;
        let count = entries.len();
        if count as u64
            > protocol::TLShareMaximumDirectoryBytes as u64
                / size_of::<protocol::TLShareDirectoryEntryWire>() as u64
        {
            return None;
        }
        while !self.views.is_empty() && (self.views.len() >= 16 || self.entries + count > 65536) {
            self.entries -= self.views.pop_front().unwrap().entries.len();
        }
        let view = Rc::new(View {
            token,
            directory,
            entries,
        });
        self.views.push_back(Rc::clone(&view));
        self.entries += count;
        self.last = token;
        Some(view)
    }
    pub(super) fn find(&self, token: u64, directory: u64) -> Option<Rc<View>> {
        self.views
            .iter()
            .find(|v| v.token == token && v.directory == directory)
            .map(Rc::clone)
    }
    pub(super) fn invalidate(&mut self) {
        self.views.clear();
        self.entries = 0;
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use std::{cell::Cell, ffi::c_void, ptr};
    #[derive(Default)]
    struct Counts(Cell<usize>);
    impl Counts {
        fn entries(&self, count: usize) -> Vec<Entry> {
            self.0.set(self.0.get() + count);
            (0..count)
                .map(|index| Entry {
                    name: Box::from(&b"name"[..]),
                    facts: Facts::default(),
                    identifier: index as u64,
                    _identity: Object {
                        pointer: ptr::from_ref(self).cast_mut().cast(),
                        release,
                    },
                })
                .collect()
        }
    }
    unsafe extern "C" fn release(object: *mut c_void) {
        // SAFETY: fixture counters outlive all views and native-object leases.
        let count = unsafe { &*object.cast::<Counts>() };
        assert!(count.0.get() > 0);
        count.0.set(count.0.get() - 1);
    }
    #[test]
    fn limits_rejection_tokens_and_borrowed_view_lifetime() {
        let objects = Counts::default();
        let mut views = Views::default();
        let maximum = protocol::TLShareMaximumDirectoryBytes as usize
            / size_of::<protocol::TLShareDirectoryEntryWire>();
        let large = views.remember(10, objects.entries(maximum)).unwrap();
        assert_eq!(large.token, 1);
        assert_eq!(objects.0.get(), maximum);
        assert!(views.remember(10, objects.entries(maximum + 1)).is_none());
        assert_eq!(objects.0.get(), maximum);
        assert!(Rc::ptr_eq(&views.find(1, 10).unwrap(), &large));
        assert!(views.find(1, 11).is_none());
        let small = views.remember(10, objects.entries(1)).unwrap();
        assert_eq!(small.token, 2);
        assert!(views.find(1, 10).is_none());
        assert_eq!(large.entries.len(), maximum);
        drop(large);
        assert_eq!(objects.0.get(), 1);
        for i in 0..16 {
            views.remember(100 + i, objects.entries(1)).unwrap();
        }
        assert!(views.find(2, 10).is_none());
        assert_eq!(views.views.len(), 16);
        views.invalidate();
        assert_eq!(objects.0.get(), 1); // escaped small snapshot still owns its entry
        drop(small);
        assert_eq!(objects.0.get(), 0);
        let next = views.remember(10, Vec::new()).unwrap().token;
        assert!(next > 2);
        views.last = u64::MAX - 1;
        let last = views.remember(10, objects.entries(1)).unwrap();
        assert_eq!(last.token, u64::MAX);
        assert!(views.remember(10, objects.entries(1)).is_none());
        assert!(views.find(next, 10).is_some());
        assert_eq!(objects.0.get(), 1);
        views.invalidate();
        assert!(views.remember(10, Vec::new()).is_none());
        drop(views);
        assert_eq!(last.entries.len(), 1);
        drop(last);
        assert_eq!(objects.0.get(), 0);
    }
}
