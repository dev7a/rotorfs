//! A link's slab as shared memory: what the Agent's mapping and a mapping
//! of its read-only descriptor see of each other, and what the host may
//! name as the process's App Group.
use super::*;
use std::os::fd::AsRawFd;

/// Maps `bytes` of the object behind `descriptor`, with `protection`.
fn map(descriptor: BorrowedFd<'_>, bytes: usize, protection: c_int) -> *mut c_void {
    // SAFETY: a live descriptor; the kernel picks the address of a new
    // mapping, which the test unmaps or leaves to the process's end.
    unsafe {
        libc::mmap(
            ptr::null_mut(),
            bytes,
            protection,
            libc::MAP_SHARED,
            descriptor.as_raw_fd(),
            0,
        )
    }
}

/// A new slab is zeros. What the Agent writes through its mapping is read
/// through a mapping of the descriptor, which is the same object and as
/// long. The descriptor gives no mapping that can be written, and a
/// mapping it gave cannot be made one.
#[test]
fn a_slab_is_zeros_and_its_descriptor_maps_it_for_reading_alone() {
    const BYTES: usize = 3 * 16 * 1024;
    let slab = Slab::create(BYTES).unwrap();
    assert_eq!(slab.bytes(), BYTES);
    // SAFETY: the slab's own mapping, which nothing else writes.
    let own = unsafe { std::slice::from_raw_parts_mut(slab.base().cast::<u8>(), BYTES) };
    assert!(own.iter().all(|&byte| byte == 0));

    let mut metadata = std::mem::MaybeUninit::<libc::stat>::uninit();
    // SAFETY: a live descriptor and a writable stat record, which a fstat
    // that succeeds initializes.
    let length = unsafe {
        assert_eq!(
            libc::fstat(slab.descriptor().as_raw_fd(), metadata.as_mut_ptr()),
            0
        );
        metadata.assume_init().st_size
    };
    assert_eq!(length as usize, BYTES);

    let view = map(slab.descriptor(), BYTES, libc::PROT_READ);
    assert_ne!(view, libc::MAP_FAILED);
    own[BYTES - 7] = 0xa7;
    // SAFETY: within the read-only mapping of the same object.
    assert_eq!(unsafe { *view.cast::<u8>().add(BYTES - 7) }, 0xa7);
    // The mapping cannot be made one that writes.
    // SAFETY: the test's own mapping, whose protection the call leaves.
    let changed = unsafe { libc::mprotect(view, BYTES, libc::PROT_READ | libc::PROT_WRITE) };
    assert_eq!((changed, errno().0), (-1, libc::EACCES));
    // SAFETY: the test's own mapping.
    unsafe { libc::munmap(view, BYTES) };

    let writable = map(slab.descriptor(), BYTES, libc::PROT_READ | libc::PROT_WRITE);
    assert_eq!(writable, libc::MAP_FAILED);
    assert_eq!(errno().0, libc::EPERM);
}

/// A slab of no bytes, or of more than a mapping may be, is not created.
#[test]
fn a_slab_has_a_length_a_mapping_can_have() {
    for bytes in [0, isize::MAX as usize + 1] {
        assert_eq!(Slab::create(bytes).err(), Some(libc::EINVAL));
    }
}

/// Two slabs are two objects: each has a name of its own while it is
/// created, and neither maps the other.
#[test]
fn slabs_do_not_share_memory() {
    const BYTES: usize = 16 * 1024;
    let (a, b) = (Slab::create(BYTES).unwrap(), Slab::create(BYTES).unwrap());
    assert_ne!(a.base(), b.base());
    // SAFETY: a byte of each slab's own mapping.
    unsafe {
        *a.base().cast::<u8>() = 1;
        assert_eq!(*b.base().cast::<u8>(), 0);
    }
}

/// A group that is none, empty, or so long that a name under it has fewer
/// than eight characters of its own is refused, and names nothing.
#[test]
fn a_group_leaves_room_for_a_name() {
    // SAFETY: null, or a terminated string.
    unsafe {
        assert_eq!(RotorFSSetSharedMemoryGroup(ptr::null()), libc::EINVAL);
        assert_eq!(RotorFSSetSharedMemoryGroup(c"".as_ptr()), libc::EINVAL);
        // 23 bytes and a slash leave seven.
        let long = c"ABCDEFGHIJ.rotorfs.long";
        assert_eq!(long.to_bytes().len() + 1 + RANDOM, NAME + 1);
        assert_eq!(RotorFSSetSharedMemoryGroup(long.as_ptr()), libc::EINVAL);
    }
    // No group was named: a name is the one of a process outside the
    // sandbox, to the longest a name may be.
    let name = name();
    let bytes = name.to_bytes();
    assert!(bytes.starts_with(UNSANDBOXED.to_bytes()) && bytes.len() == NAME);
    assert!(
        bytes[UNSANDBOXED.to_bytes().len()..]
            .iter()
            .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit())
    );
}
