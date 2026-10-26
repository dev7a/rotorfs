//! The lane admission decision over every way a lane credential can differ
//! from its primary or collide with a sibling, the metadata relay's alias
//! check over real paths and symlinks, and the endpoint failures' words.
use super::*;
use crate::reader::Share;
use std::{
    ffi::OsStr,
    fs,
    os::unix::{ffi::OsStrExt, fs::symlink},
    path::PathBuf,
};

const TRUST: [u8; 16] = *b"trust-identifier";
const SHARE: [u8; 16] = *b"share-identifier";

fn credential(lane: u8) -> Box<Credential> {
    // SAFETY: a plain record of integers and byte arrays, valid when zeroed.
    let mut value: Box<Credential> = Box::new(unsafe { std::mem::zeroed() });
    value.name[..4].copy_from_slice(b"Test");
    value.name_length = 4;
    value.trust = TRUST;
    value.share = SHARE;
    value.client = [0x30 + lane; 16];
    value.server = [0x40 + lane; 16];
    let device = format!("rdma_lane{lane}");
    value.device[..device.len()].copy_from_slice(device.as_bytes());
    value.device_length = device.len() as u16;
    value
}
fn primary() -> Route {
    let mut root = credential(0);
    let device = b"rdma_root";
    root.device = [0; 64];
    root.device[..device.len()].copy_from_slice(device);
    root.device_length = device.len() as u16;
    root.client = [0x11; 16];
    root.server = [0x22; 16];
    Route::of(&root)
}

#[test]
fn a_lane_must_name_the_share_with_the_primary_s_access_and_a_route_of_its_own() {
    let share = Share {
        name: b"Test",
        trust: Some(TRUST),
        share: Some(SHARE),
    };
    let route = primary();
    let first = credential(1);
    let admitted = [first.clone_box()];
    assert!(lane_admissible(&share, &route, false, &[], &first));
    assert!(lane_admissible(
        &share,
        &route,
        false,
        &admitted,
        &credential(2)
    ));
    type Fault = (&'static str, fn(&mut Credential));
    let faults: [Fault; 12] = [
        ("the primary's client GID", |c| c.client = [0x11; 16]),
        ("the primary's server GID", |c| c.server = [0x22; 16]),
        ("the primary's device", |c| {
            c.device = [0; 64];
            c.device[..9].copy_from_slice(b"rdma_root");
            c.device_length = 9;
        }),
        ("the first lane's client GID", |c| c.client = [0x31; 16]),
        ("the first lane's server GID", |c| c.server = [0x41; 16]),
        ("the first lane's device", |c| {
            c.device = [0; 64];
            c.device[..10].copy_from_slice(b"rdma_lane1");
            c.device_length = 10;
        }),
        ("another share", |c| c.share = *b"another-share-id"),
        ("another trust", |c| c.trust = *b"another-trust-id"),
        ("another name", |c| c.name[0] = b'B'),
        ("write access", |c| c.writable = true),
        ("authenticated TCP", |c| c.tcp = true),
        ("lanes of its own", |c| c.lane_count = 1),
    ];
    for (fault, apply) in faults {
        let mut second = credential(2);
        apply(&mut second);
        assert!(
            !lane_admissible(&share, &route, false, &admitted, &second),
            "a lane with {fault} is refused"
        );
    }
    // A primary that asked for no route shares none with any lane.
    let tcp = Route::of(&{
        let mut value = credential(0);
        value.tcp = true;
        value.device_length = 0;
        *value
    });
    assert!(lane_admissible(&share, &tcp, false, &[], &first));
}

impl Credential {
    fn clone_box(&self) -> Box<Credential> {
        // SAFETY: a plain record; a bitwise copy is a valid value.
        Box::new(unsafe { std::ptr::read(self) })
    }
}

/// A directory mkdtemp made under /private/tmp, removed with its contents.
struct Temporary(PathBuf);
impl Temporary {
    fn new() -> Self {
        let mut template = b"/private/tmp/rotorfs-alias.XXXXXX\0".to_vec();
        // SAFETY: a writable terminated template.
        assert!(!unsafe { libc::mkdtemp(template.as_mut_ptr().cast()) }.is_null());
        template.pop();
        Self(PathBuf::from(OsStr::from_bytes(&template)))
    }
    fn path(&self, relative: &str) -> Vec<u8> {
        self.0.join(relative).as_os_str().as_bytes().to_vec()
    }
}
impl Drop for Temporary {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[test]
fn a_metadata_relay_aliasing_a_data_relay_is_the_same_socket() {
    let directory = Temporary::new();
    fs::create_dir_all(directory.0.join("b/ABC123")).unwrap();
    fs::write(directory.0.join("b/ABC123/s"), []).unwrap();
    symlink(directory.0.join("b"), directory.0.join("alias")).unwrap();
    let relay = directory.path("b/ABC123/s");
    for alias in ["b/./ABC123/s", "alias/ABC123/s", "b/ABC123/../ABC123/s"] {
        assert!(
            broker::same_socket(&directory.path(alias), &relay),
            "{alias} names the relay"
        );
    }
    // Foundation's standardized spelling drops /private.
    assert!(broker::same_socket(&relay["/private".len()..], &relay));
    assert!(!broker::same_socket(&directory.path("b/ABC123/t"), &relay));
    assert!(!broker::same_socket(
        b"/private/tmp/rotorfs-missing/s",
        &relay
    ));
    // Paths that resolve nowhere compare as given.
    assert!(broker::same_socket(
        b"/private/tmp/rotorfs-missing/s",
        b"/private/tmp/rotorfs-missing/s"
    ));
}

#[test]
fn endpoint_failures_name_the_step_that_failed() {
    let failed = |stage: u32, created: u32| {
        let mut setup = crate::endpoint::Setup {
            error: libc::EIO,
            stage,
            ..Default::default()
        };
        setup.created.stage = created;
        setup_failure(&setup, None)
    };
    assert_eq!(
        failed(1, 0),
        Failure::new(
            c"prior RDMA resources have not completed teardown",
            libc::EIO
        )
    );
    assert_eq!(failed(2, 0).message, Some(c"ibv_get_device_list failed"));
    assert_eq!(
        failed(5, 7).message,
        Some(c"RDMA allocation failed at stage 7")
    );
    assert_eq!(failed(5, 12).message, Some(c"RDMA allocation failed"));
    assert_eq!(failed(4, 0).message, Some(c"invalid RDMA buffer geometry"));
}

#[test]
fn a_selected_device_that_cannot_serve_is_named() {
    let selected = |device: Option<&CStr>| {
        let setup = crate::endpoint::Setup {
            error: libc::ENODEV,
            stage: 3,
            ..Default::default()
        };
        setup_failure(&setup, device)
    };
    let named = selected(Some(c"rdma_en7"));
    assert_eq!(
        named,
        Failure::new(
            c"Selected RDMA device 'rdma_en7' is inactive, inaccessible, or its GID is changed or ambiguous",
            libc::ENODEV
        )
    );
    // The words for a name are made once.
    assert!(std::ptr::eq(
        named.message.unwrap(),
        selected(Some(c"rdma_en7")).message.unwrap()
    ));
    let unnamed =
        c"Selected RDMA device is inactive, inaccessible, or its GID is changed or ambiguous";
    assert_eq!(selected(None).message, Some(unnamed));
    // Past a bounded number of names, the words name none.
    for index in 0..40 {
        let name = CString::new(format!("rdma_many{index}")).unwrap();
        selected(Some(&name));
    }
    let late = CString::new("rdma_late").unwrap();
    assert_eq!(selected(Some(&late)).message, Some(unnamed));
    assert_eq!(selected(Some(c"rdma_en7")), named);
}
