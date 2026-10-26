//! The mount resource's validation. The extension decomposes the resource's
//! URL with Foundation; Rust checks the whole shape, consults the extension's
//! broker socket check for a well-formed broker resource, and selects the
//! broker or the synthetic route.

use std::{ffi::c_void, ptr, slice, str};

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Text {
    bytes: *const u8,
    length: usize,
}
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Query {
    name: Text,
    value: Text,
}
#[repr(C)]
pub struct Input {
    scheme: Text,
    host: Text,
    first_path: Text,
    path_count: usize,
    query_count: usize,
    query: [Query; 2],
    connection: [u8; 16],
    generic: bool,
    user: bool,
    password: bool,
    port: bool,
    fragment: bool,
    valid_uuid: bool,
}
#[repr(C)]
pub struct Resource {
    socket: Text,
    connection: [u8; 16],
    broker: i32,
    synthetic: bool,
}

core_layout! {
    RotorFSMountText(Text): size 16, align 8 {
        bytes: 0,
        length: 8,
    }
    RotorFSMountQuery(Query): size 32, align 8 {
        name: 0,
        value: 16,
    }
    RotorFSMountResourceInput(Input): size 152, align 8 {
        scheme: 0,
        host: 16,
        firstPath = first_path: 32,
        pathCount = path_count: 48,
        queryCount = query_count: 56,
        query: 64,
        connection: 128,
        generic: 144,
        user: 145,
        password: 146,
        port: 147,
        fragment: 148,
        validUUID = valid_uuid: 149,
    }
    RotorFSMountResource(Resource): size 40, align 8 {
        socket: 0,
        connection: 16,
        broker: 32,
        synthetic: 36,
    }
}

unsafe fn text<'a>(value: Text) -> Option<&'a str> {
    if value.length == 0 {
        return Some("");
    }
    if value.bytes.is_null() || value.length > isize::MAX as usize {
        return None;
    }
    // SAFETY: caller lends the declared initialized immutable byte allocation.
    str::from_utf8(unsafe { slice::from_raw_parts(value.bytes, value.length) }).ok()
}
unsafe fn decode(input: &Input) -> Option<Resource> {
    // SAFETY: native input owns all borrowed UTF-8 ranges through Decode return.
    unsafe {
        if !input.generic
            || input.user
            || input.password
            || input.port
            || input.fragment
            || text(input.scheme)? != "rotorfs"
        {
            return None;
        }
        if text(input.host)? == "synthetic" {
            return Some(Resource {
                socket: Text {
                    bytes: ptr::null(),
                    length: 0,
                },
                connection: [
                    0x9b, 0x66, 0x07, 0x90, 0x62, 0xb5, 0x4f, 0x47, 0x82, 0xe3, 0x57, 0xfe, 0x02,
                    0x7c, 0x77, 0x07,
                ],
                broker: 0,
                synthetic: true,
            });
        }
        if text(input.host)? != "connection"
            || input.path_count != 2
            || text(input.first_path)? != "/"
            || !input.valid_uuid
            || input.query_count != 2
        {
            return None;
        }
        let (mut socket, mut pid) = (None, None);
        for query in input.query {
            let value = text(query.value)?;
            if value.is_empty() || value.contains('\0') {
                return None;
            }
            match text(query.name)? {
                "brokerSocket" if socket.is_none() => socket = Some(query.value),
                "brokerPID" if pid.is_none() => {
                    if value.starts_with('0') || !value.bytes().all(|b| b.is_ascii_digit()) {
                        return None;
                    }
                    let number = value.parse::<i32>().ok()?;
                    if number <= 0 {
                        return None;
                    }
                    pid = Some(number);
                }
                _ => return None,
            }
        }
        Some(Resource {
            socket: socket?,
            connection: input.connection,
            broker: pid?,
            synthetic: false,
        })
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSMountDecode(
    input: *const Input,
    context: *mut c_void,
    validate: unsafe extern "C" fn(*mut c_void, Text) -> bool,
    output: *mut Resource,
) -> bool {
    if input.is_null() || output.is_null() {
        return false;
    }
    // SAFETY: caller supplies readable input and disjoint writable output.
    let Some(resource) = (unsafe { decode(&*input) }) else {
        return false;
    };
    // SAFETY: synchronous validator borrows socket; all input leases remain live.
    if !resource.synthetic && !unsafe { validate(context, resource.socket) } {
        return false;
    }
    // SAFETY: successful validated output, with borrowed bytes unchanged.
    unsafe { *output = resource };
    true
}

#[cfg(test)]
#[path = "mount_tests.rs"]
mod tests;
