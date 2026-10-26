//! A record's failure: the record holds the very value the volume's ledger
//! holds until it is replaced, cleared or the record goes, and native code
//! reads its errno.
use super::*;

#[test]
fn a_record_holds_its_failure_until_replaced_cleared_or_destroyed() {
    let first = Arc::new(Failure::new(libc::ENOSPC));
    let second = Arc::new(Failure::new(libc::EIO));
    let r = RotorFSFileRecordCreate();
    // SAFETY: the test is the record's only owner and destroys it once.
    unsafe {
        assert_eq!(RotorFSFileRecordFailure(r), 0);
        (*r).set_failure(Some(Arc::clone(&first)));
        assert!((*r).failure().is_some_and(|f| Arc::ptr_eq(&f, &first)));
        assert_eq!(RotorFSFileRecordFailure(r), libc::ENOSPC);
        (*r).set_failure(Some(Arc::clone(&second)));
        assert_eq!(
            (Arc::strong_count(&first), Arc::strong_count(&second)),
            (1, 2)
        );
        (*r).set_failure(None);
        assert_eq!(RotorFSFileRecordFailure(r), 0);
        assert_eq!(Arc::strong_count(&second), 1);
        (*r).set_failure(Some(Arc::clone(&second)));
        RotorFSFileRecordDestroy(r);
        RotorFSFileRecordDestroy(std::ptr::null_mut());
    }
    assert_eq!(Arc::strong_count(&second), 1);
}
