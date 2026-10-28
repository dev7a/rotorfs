//! The mount resource grammar and its ABI bounds, through the native decoder
//! export: rotorfs://connection/<UUID> with its broker query, and
//! rotorfs://synthetic, which needs no broker. Foundation's URL decomposition
//! (case folding, percent-decoding and query items) and the broker socket
//! check are Tests/RotorFSFileSystemTests.swift's.
use super::*;
use std::mem::offset_of;

// Native code fills RotorFSMountResourceInput and reads RotorFSMountResource
// by field name, so each Rust field sits at its field's offset in the header.
const _: () = assert!(offset_of!(Input, scheme) == 0);
const _: () = assert!(offset_of!(Input, host) == 16);
const _: () = assert!(offset_of!(Input, first_path) == 32);
const _: () = assert!(offset_of!(Input, path_count) == 48);
const _: () = assert!(offset_of!(Input, query_count) == 56);
const _: () = assert!(offset_of!(Input, query) == 64);
const _: () = assert!(offset_of!(Input, connection) == 128);
const _: () = assert!(offset_of!(Input, generic) == 144);
const _: () = assert!(offset_of!(Input, user) == 145);
const _: () = assert!(offset_of!(Input, password) == 146);
const _: () = assert!(offset_of!(Input, port) == 147);
const _: () = assert!(offset_of!(Input, fragment) == 148);
const _: () = assert!(offset_of!(Input, valid_uuid) == 149);
const _: () = assert!(offset_of!(Resource, socket) == 0);
const _: () = assert!(offset_of!(Resource, connection) == 16);
const _: () = assert!(offset_of!(Resource, broker) == 32);
const _: () = assert!(offset_of!(Resource, synthetic) == 36);

fn lend(bytes: &[u8]) -> Text {
    Text {
        bytes: bytes.as_ptr(),
        length: bytes.len(),
    }
}
fn query(name: &'static [u8], value: &'static [u8]) -> Query {
    Query {
        name: lend(name),
        value: lend(value),
    }
}
/// What Foundation makes of rotorfs://connection/<UUID>?brokerPID=42&brokerSocket=/tmp/s
fn resource() -> Input {
    let mut connection = [0; 16];
    connection[15] = 7;
    Input {
        scheme: lend(b"rotorfs"),
        host: lend(b"connection"),
        first_path: lend(b"/"),
        path_count: 2,
        query_count: 2,
        query: [
            query(b"brokerPID", b"42"),
            query(b"brokerSocket", b"/tmp/s"),
        ],
        connection,
        generic: true,
        user: false,
        password: false,
        port: false,
        fragment: false,
        valid_uuid: true,
    }
}

/// The broker socket validator: counts its calls and accepts or refuses.
struct Validator {
    calls: u32,
    accept: bool,
    socket: Vec<u8>,
}
unsafe extern "C" fn validate(context: *mut c_void, socket: Text) -> bool {
    // SAFETY: decode passes the test's live validator and lends the socket
    // bytes, borrowed from the input, for this call.
    let (validator, socket) = unsafe {
        (
            &mut *context.cast::<Validator>(),
            slice::from_raw_parts(socket.bytes, socket.length),
        )
    };
    validator.calls += 1;
    validator.socket = socket.to_vec();
    validator.accept
}
/// Output storage the decoder must leave untouched when it refuses.
#[repr(C, align(8))]
struct Output([u8; size_of::<Resource>()]);
const UNTOUCHED: u8 = 0xa5;

/// Decodes with a validator that accepts, and returns the resource with the
/// number of validator calls.
fn decode_resource(input: *const Input) -> (Option<Resource>, u32) {
    decode_into(input, true, &mut Output([UNTOUCHED; size_of::<Resource>()]))
}
fn decode_into(input: *const Input, accept: bool, output: *mut Output) -> (Option<Resource>, u32) {
    let mut validator = Validator {
        calls: 0,
        accept,
        socket: Vec::new(),
    };
    let context = ptr::from_mut(&mut validator).cast();
    // SAFETY: input is null or a live input whose text the caller owns;
    // output is null or live, aligned storage for one resource.
    let decoded = unsafe { RotorFSMountDecode(input, context, validate, output.cast()) };
    if !decoded {
        if !output.is_null() {
            // SAFETY: as above.
            let bytes = unsafe { &(*output).0 };
            assert!(
                bytes.iter().all(|&b| b == UNTOUCHED),
                "a refused decode wrote its output"
            );
        }
        return (None, validator.calls);
    }
    assert_eq!(validator.socket, b"/tmp/s");
    // SAFETY: a successful decode initialized the output.
    (
        Some(unsafe { ptr::read(output.cast::<Resource>()) }),
        validator.calls,
    )
}
/// Refused before broker socket validation, with the output untouched.
fn refused(input: *const Input) -> bool {
    matches!(decode_resource(input), (None, 0))
}

#[test]
fn a_valid_resource_lends_its_socket_and_names_the_broker() {
    let input = resource();
    let (decoded, calls) = decode_resource(&input);
    let decoded = decoded.unwrap();
    assert_eq!(calls, 1);
    assert!(!decoded.synthetic);
    assert_eq!((decoded.broker, decoded.connection[15]), (42, 7));
    // The socket borrows the input's bytes; nothing is copied.
    assert_eq!(decoded.socket.bytes, input.query[1].value.bytes);
    assert_eq!(decoded.socket.length, 6);
    // The query names may come in either order, and the PID reaches i32::MAX.
    let mut input = resource();
    input.query = [
        query(b"brokerSocket", b"/tmp/s"),
        query(b"brokerPID", b"2147483647"),
    ];
    assert_eq!(decode_resource(&input).0.unwrap().broker, i32::MAX);
}

#[test]
fn null_input_or_output_is_refused() {
    assert!(refused(ptr::null()));
    let input = resource();
    let (resource, calls) = decode_into(&input, true, ptr::null_mut());
    assert!(resource.is_none() && calls == 0);
}

#[test]
fn foreign_text_must_be_bounded_utf8() {
    let mut input = resource();
    input.host = Text {
        bytes: ptr::null(),
        length: 1,
    };
    assert!(refused(&input));
    input.host = lend(&[0xc0, 0x80]);
    assert!(refused(&input));
    let mut input = resource();
    input.scheme = Text {
        bytes: ptr::null(),
        length: usize::MAX,
    };
    assert!(refused(&input));
    // Empty text is never read, so any pointer stands for "".
    input.scheme = Text {
        bytes: ptr::null(),
        length: 0,
    };
    assert!(refused(&input));
}

#[test]
fn scheme_and_authority_are_exact() {
    let refuse = |change: fn(&mut Input)| {
        let mut input = resource();
        change(&mut input);
        refused(&input)
    };
    assert!(refuse(|i| i.generic = false));
    assert!(refuse(|i| i.scheme = lend(b"https")));
    // The scheme is rotorfs exactly, not one that starts with it.
    assert!(refuse(|i| i.scheme = lend(b"rotorfs-other")));
    // Foundation folds case before the decoder compares bytes.
    assert!(refuse(|i| i.scheme = lend(b"ROTORFS")));
    assert!(refuse(|i| i.host = lend(b"CONNECTION")));
    assert!(refuse(|i| i.user = true));
    assert!(refuse(|i| i.password = true));
    assert!(refuse(|i| i.port = true));
    assert!(refuse(|i| i.fragment = true));
    assert!(refuse(|i| i.host = lend(b"other")));
    assert!(refuse(|i| i.host = lend(b"SYNTHETIC")));
    assert!(refuse(|i| i.host = lend(b"")));
}

/// Decodes rotorfs://synthetic with a validator that would refuse any socket.
fn decode_synthetic(change: fn(&mut Input)) -> (Option<Resource>, u32) {
    let mut input = resource();
    input.host = lend(b"synthetic");
    change(&mut input);
    let mut validator = Validator {
        calls: 0,
        accept: false,
        socket: Vec::new(),
    };
    let mut output = Output([UNTOUCHED; size_of::<Resource>()]);
    let context = ptr::from_mut(&mut validator).cast();
    // SAFETY: the input's text is borrowed from statics and the output is
    // live, aligned storage for one resource.
    let decoded =
        unsafe { RotorFSMountDecode(&input, context, validate, ptr::from_mut(&mut output).cast()) };
    if !decoded {
        assert!(
            output.0.iter().all(|&b| b == UNTOUCHED),
            "a refused decode wrote its output"
        );
        return (None, validator.calls);
    }
    // SAFETY: a successful decode initialized the output.
    (
        Some(unsafe { ptr::read(ptr::from_ref(&output).cast::<Resource>()) }),
        validator.calls,
    )
}

#[test]
fn the_synthetic_host_needs_no_broker() {
    // Path and query are ignored: the synthetic volume has one fixed identity,
    // no broker and no socket, and the socket validator is never consulted.
    let changes: [fn(&mut Input); 3] = [
        |_| {},
        |i| {
            i.path_count = 0;
            i.query_count = 0;
            i.valid_uuid = false;
        },
        |i| i.first_path = lend(b"/ignored"),
    ];
    for change in changes {
        let (resource, calls) = decode_synthetic(change);
        let resource = resource.unwrap();
        assert_eq!(calls, 0);
        assert!(resource.synthetic);
        assert_eq!(resource.broker, 0);
        assert!(resource.socket.bytes.is_null() && resource.socket.length == 0);
        assert_eq!(
            resource.connection,
            [
                0x9b, 0x66, 0x07, 0x90, 0x62, 0xb5, 0x4f, 0x47, 0x82, 0xe3, 0x57, 0xfe, 0x02, 0x7c,
                0x77, 0x07,
            ]
        );
    }
    // The scheme and authority rules hold for the synthetic host too.
    let refusals: [fn(&mut Input); 6] = [
        |i| i.generic = false,
        |i| i.scheme = lend(b"https"),
        |i| i.user = true,
        |i| i.password = true,
        |i| i.port = true,
        |i| i.fragment = true,
    ];
    for change in refusals {
        assert!(matches!(decode_synthetic(change), (None, 0)));
    }
}

#[test]
fn the_path_names_one_connection() {
    let refuse = |change: fn(&mut Input)| {
        let mut input = resource();
        change(&mut input);
        refused(&input)
    };
    // rotorfs://connection, rotorfs://connection/ and a deeper path.
    assert!(refuse(|i| i.path_count = 0));
    assert!(refuse(|i| i.path_count = 1));
    assert!(refuse(|i| i.path_count = 3));
    assert!(refuse(|i| i.first_path = lend(b"connection")));
    assert!(refuse(|i| i.valid_uuid = false));
}

#[test]
fn the_query_holds_exactly_one_pid_and_one_socket() {
    for count in [0, 1, 3] {
        let mut input = resource();
        input.query_count = count;
        assert!(refused(&input), "{count} query items");
    }
    for pid in [
        &b"0"[..],
        b"01",
        b"+2",
        b"-1",
        b"2x",
        b" 2",
        b"2147483648",
        // 2^32 + 42: a wider parse cut down to 32 bits would read 42.
        b"4294967338",
        b"",
    ] {
        let mut input = resource();
        input.query[0] = query(b"brokerPID", pid);
        assert!(refused(&input), "brokerPID={}", pid.escape_ascii());
    }
    for socket in [&b""[..], b"/tmp/s\0suffix"] {
        let mut input = resource();
        input.query[1] = query(b"brokerSocket", socket);
        assert!(refused(&input), "brokerSocket={}", socket.escape_ascii());
    }
    for items in [
        [(&b"brokerPID"[..], &b"2"[..]), (b"brokerPID", b"3")],
        [(b"brokerSocket", b"/tmp/s"), (b"brokerSocket", b"/tmp/s")],
        [(b"brokerPID", b"2"), (b"other", b"x")],
        [(b"BrokerPID", b"2"), (b"brokerSocket", b"/tmp/s")],
    ] {
        let mut input = resource();
        input.query = items.map(|(name, value)| query(name, value));
        assert!(refused(&input), "{}", items[0].0.escape_ascii());
    }
}

#[test]
fn a_refused_socket_refuses_the_resource() {
    let input = resource();
    let mut output = Output([UNTOUCHED; size_of::<Resource>()]);
    let (resource, calls) = decode_into(&input, false, &mut output);
    assert!(resource.is_none() && calls == 1);
}
