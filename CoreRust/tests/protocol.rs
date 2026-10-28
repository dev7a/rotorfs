use rotorfs_core::protocol::*;

fn request_bytes() -> [u8; 72] {
    let mut b = [0; 72];
    b[0..4].copy_from_slice(&0x544c5351_u32.to_be_bytes());
    // Independent wire fixture at protocol version 26; an ordinary Read is
    // opcode 9.
    b[4..8].copy_from_slice(&26_u32.to_be_bytes());
    b[8..12].copy_from_slice(&9_u32.to_be_bytes());
    b[16..24].copy_from_slice(&1_u64.to_be_bytes());
    b
}

#[test]
fn request_fields_come_from_their_own_bytes() {
    let mut b = request_bytes();
    b[24..32].copy_from_slice(&0x2424_u64.to_be_bytes());
    b[32..40].copy_from_slice(&0x3232_u64.to_be_bytes());
    b[40..48].copy_from_slice(&0x4040_u64.to_be_bytes());
    b[48..56].copy_from_slice(&0x4848_u64.to_be_bytes());
    b[56..60].copy_from_slice(&0x5656_u32.to_be_bytes());
    b[60..64].copy_from_slice(&7_u32.to_be_bytes());
    b[64..68].copy_from_slice(&9_u32.to_be_bytes());
    let r = request(&b, false).unwrap();
    assert_eq!(
        (r.request_id, r.handle, r.generation, r.offset, r.length),
        (1, 0x2424, 0x3232, 0x4040, 0x4848)
    );
    assert_eq!(
        (r.mode, r.path_length, r.second_path_length),
        (0x5656, 7, 9)
    );
}

#[test]
fn request_bounds_and_auxiliary_authority() {
    let b = request_bytes();
    for size in 0..72 {
        assert!(request(&b[..size], false).is_none());
    }
    assert!(request(&[0; 73], false).is_none());
    assert_eq!(request(&b, false).unwrap().operation, 9);
    for version in [25_u32, 27] {
        let mut incompatible = b;
        incompatible[4..8].copy_from_slice(&version.to_be_bytes());
        assert!(request(&incompatible, false).is_none());
        assert!(request(&incompatible, true).is_none());
    }
    // Auxiliary lanes accept only a field-free doorbell (19); the primary
    // lane takes it too, and every other operation but ReadBatch (18), which
    // TLS does not carry.
    for op in 0_u32..=20 {
        for flags in [0_u32, 1, 16, 17, u32::MAX] {
            let mut b = b;
            b[8..12].copy_from_slice(&op.to_be_bytes());
            b[12..16].copy_from_slice(&flags.to_be_bytes());
            assert_eq!(request(&b, true).is_some(), op == 19 && flags == 0);
            assert_eq!(
                request(&b, false).is_some(),
                (1..=17).contains(&op) || (op == 19 && flags == 0),
                "op {op} flags {flags}"
            );
        }
    }
    for offset in [60, 64] {
        for n in [0_u32, 1, 4096, 4097, u32::MAX] {
            let mut b = b;
            b[offset..offset + 4].copy_from_slice(&n.to_be_bytes());
            assert_eq!(request(&b, false).is_some(), n <= 4096);
            assert!(request(&b, true).is_none());
        }
    }
    for offset in [0, 4, 16, 20] {
        let mut b = b;
        b[offset..offset + 4].fill(0);
        if offset != 16 {
            assert!(request(&b, false).is_none());
        }
    }
}

#[test]
fn byte_paths_preserve_posix_names_and_reject_traversal() {
    for path in [
        b"a".as_slice(),
        b"a/b",
        &[0xff, 0xfe],
        b".hidden",
        b"...",
        b"a\\b",
    ] {
        assert!(relative_path(path, false));
    }
    for path in [
        b"".as_slice(),
        b".",
        b"..",
        b"a/../b",
        b"a//b",
        b"/a",
        b"a/",
        b"a\0b",
    ] {
        assert!(!relative_path(path, false));
    }
    assert!(relative_path(b"", true));
    assert!(relative_path(&[b'a'; 255], false));
    assert!(!relative_path(&[b'a'; 256], false));
    assert!(!relative_path(&[b'a'; 4097], false));
}

#[test]
fn directory_names_are_bounded_utf8_components() {
    fn entry(name: &[u8]) -> Vec<u8> {
        let mut b = vec![0; 80];
        b[..4].copy_from_slice(&0x544c5345_u32.to_be_bytes());
        b[12..16].copy_from_slice(&(name.len() as u32).to_be_bytes());
        b.extend_from_slice(name);
        b
    }
    for name in [
        b"file".as_slice(),
        "café".as_bytes(),
        &[b'x'; 255],
        &[b'x'; 256],
    ] {
        let b = entry(name);
        assert_eq!(directory_entry(&b), Some(b.len()));
        for len in 0..b.len() {
            assert_eq!(directory_entry(&b[..len]), None);
        }
    }
    for name in [b"".as_slice(), b".", b"..", b"a/b", b"a\0b", &[0xff]] {
        assert_eq!(directory_entry(&entry(name)), None);
    }
    let mut b = entry(b"file");
    b[12..16].copy_from_slice(&u32::MAX.to_be_bytes());
    assert_eq!(directory_entry(&b), None);
    // A listing holds at most 16 MiB from the record it starts at.
    let mut b = entry(b"file");
    b.resize(16 << 20, 0);
    assert_eq!(directory_entry(&b), Some(84));
    b.push(0);
    assert_eq!(directory_entry(&b), None);
}
