//! The macOS SDK's verbs (`<infiniband/verbs.h>`) as RotorFS calls them:
//! functions librdma exports, and hand-written mirrors of the records and enum
//! values those calls take. The SDK's inline functions and macros are not
//! symbols: `poll_cq`, `post_send` and `post_recv` below do what its inline
//! `ibv_poll_cq`, `ibv_post_send` and `ibv_post_recv` do, and `query_port`
//! what its `ibv_query_port` macro does.
//! Every size, alignment, offset, member width and value a mirror relies on
//! is in `LAYOUT`, checked against its literal when the crate compiles, and
//! Tests/RotorFSVerbsLayoutTests.swift checks the SDK's own declarations
//! against the same literals on every gate run. The module is public so the
//! test binaries that define these functions build their fakes from the same
//! checked mirrors.
#![allow(non_camel_case_types)]
use std::{
    ffi::{c_char, c_int, c_uint, c_void},
    mem::offset_of,
};

/// `struct ibv_device`.
#[repr(C)]
pub struct ibv_device {
    /// `struct _ibv_device_ops`: two obsolete function pointers.
    pub _ops: [*mut c_void; 2],
    pub node_type: u32,
    pub transport_type: u32,
    pub name: [c_char; 64],
    pub dev_name: [c_char; 64],
    pub dev_path: [c_char; 256],
    pub ibdev_path: [c_char; 256],
}

/// `struct ibv_context_ops`: the provider's 32 calls, of which RotorFS
/// makes the three the SDK's inline posts and polls reach.
#[repr(C)]
pub struct ibv_context_ops {
    /// `_compat_query_device` through `_compat_create_cq`: 11 members.
    pub _before_poll_cq: [*mut c_void; 11],
    pub poll_cq: Option<unsafe extern "C" fn(*mut ibv_cq, c_int, *mut ibv_wc) -> c_int>,
    /// `req_notify_cq` through `_compat_destroy_qp`: 13 members.
    pub _before_post_send: [*mut c_void; 13],
    pub post_send:
        Option<unsafe extern "C" fn(*mut ibv_qp, *mut ibv_send_wr, *mut *mut ibv_send_wr) -> c_int>,
    pub post_recv:
        Option<unsafe extern "C" fn(*mut ibv_qp, *mut ibv_recv_wr, *mut *mut ibv_recv_wr) -> c_int>,
    /// `_compat_create_ah` through `_compat_async_event`: 5 members.
    pub _after_post_recv: [*mut c_void; 5],
}

/// `struct ibv_context`.
#[repr(C)]
pub struct ibv_context {
    pub device: *mut ibv_device,
    pub ops: ibv_context_ops,
    pub cmd_fd: c_int,
    pub async_fd: c_int,
    pub num_comp_vectors: c_int,
    pub mutex: libc::pthread_mutex_t,
    /// `VERBS_ABI_IS_EXTENDED` when this context is the last member of a
    /// `struct verbs_context`.
    pub abi_compat: *mut c_void,
}
/// `__VERBS_ABI_IS_EXTENDED`, `UINTPTR_MAX` as an address: the `abi_compat`
/// of a context that is the last member of a `struct verbs_context`.
pub const VERBS_ABI_IS_EXTENDED: usize = usize::MAX;

/// `struct verbs_context`, which ends in the `ibv_context` that verbs hands
/// out when that context's `abi_compat` says so.
#[repr(C)]
pub struct verbs_context {
    pub query_port:
        Option<unsafe extern "C" fn(*mut ibv_context, u8, *mut ibv_port_attr, usize) -> c_int>,
    /// `advise_mr` through `close_xrcd`: 37 members RotorFS never reads.
    pub extended: [*mut c_void; 37],
    pub abi_placeholder: u64,
    pub sz: usize,
    pub context: ibv_context,
}

/// `struct ibv_port_attr`.
#[repr(C)]
pub struct ibv_port_attr {
    pub state: u32,
    pub max_mtu: u32,
    pub active_mtu: u32,
    pub gid_tbl_len: c_int,
    pub port_cap_flags: u32,
    pub max_msg_sz: u32,
    pub bad_pkey_cntr: u32,
    pub qkey_viol_cntr: u32,
    pub pkey_tbl_len: u16,
    pub lid: u16,
    pub sm_lid: u16,
    pub lmc: u8,
    pub max_vl_num: u8,
    pub sm_sl: u8,
    pub subnet_timeout: u8,
    pub init_type_reply: u8,
    pub active_width: u8,
    pub active_speed: u8,
    pub phys_state: u8,
    pub link_layer: u8,
    pub flags: u8,
    pub port_cap_flags2: u16,
}

/// `union ibv_gid` through its `raw` member. The other member is two `u64`
/// words, which give the union its alignment.
#[repr(C, align(8))]
pub struct ibv_gid {
    pub raw: [u8; 16],
}

/// `struct ibv_pd`, whose members RotorFS never reads.
#[repr(C)]
pub struct ibv_pd {
    _opaque: [u8; 0],
}

/// `struct ibv_mr`.
#[repr(C)]
pub struct ibv_mr {
    pub context: *mut ibv_context,
    pub pd: *mut ibv_pd,
    pub addr: *mut c_void,
    pub length: usize,
    pub handle: u32,
    pub lkey: u32,
    pub rkey: u32,
}

/// `struct ibv_cq`.
#[repr(C)]
pub struct ibv_cq {
    pub context: *mut ibv_context,
    /// `struct ibv_comp_channel *`.
    pub channel: *mut c_void,
    pub cq_context: *mut c_void,
    pub handle: u32,
    pub cqe: c_int,
    pub mutex: libc::pthread_mutex_t,
    pub cond: libc::pthread_cond_t,
    pub comp_events_completed: u32,
    pub async_events_completed: u32,
}

/// `struct ibv_qp_cap`.
#[repr(C)]
pub struct ibv_qp_cap {
    pub max_send_wr: u32,
    pub max_recv_wr: u32,
    pub max_send_sge: u32,
    pub max_recv_sge: u32,
    pub max_inline_data: u32,
}

/// `struct ibv_qp_init_attr`.
#[repr(C)]
pub struct ibv_qp_init_attr {
    pub qp_context: *mut c_void,
    pub send_cq: *mut ibv_cq,
    pub recv_cq: *mut ibv_cq,
    /// `struct ibv_srq *`.
    pub srq: *mut c_void,
    pub cap: ibv_qp_cap,
    pub qp_type: u32,
    pub sq_sig_all: c_int,
}

/// `struct ibv_global_route`.
#[repr(C)]
pub struct ibv_global_route {
    pub dgid: ibv_gid,
    pub flow_label: u32,
    pub sgid_index: u8,
    pub hop_limit: u8,
    pub traffic_class: u8,
}

/// `struct ibv_ah_attr`.
#[repr(C)]
pub struct ibv_ah_attr {
    pub grh: ibv_global_route,
    pub dlid: u16,
    pub sl: u8,
    pub src_path_bits: u8,
    pub static_rate: u8,
    pub is_global: u8,
    pub port_num: u8,
}

/// `struct ibv_qp_attr`.
#[repr(C)]
pub struct ibv_qp_attr {
    pub qp_state: u32,
    pub cur_qp_state: u32,
    pub path_mtu: u32,
    pub path_mig_state: u32,
    pub qkey: u32,
    pub rq_psn: u32,
    pub sq_psn: u32,
    pub dest_qp_num: u32,
    pub qp_access_flags: c_uint,
    pub cap: ibv_qp_cap,
    pub ah_attr: ibv_ah_attr,
    pub alt_ah_attr: ibv_ah_attr,
    pub pkey_index: u16,
    pub alt_pkey_index: u16,
    pub en_sqd_async_notify: u8,
    pub sq_draining: u8,
    pub max_rd_atomic: u8,
    pub max_dest_rd_atomic: u8,
    pub min_rnr_timer: u8,
    pub port_num: u8,
    pub timeout: u8,
    pub retry_cnt: u8,
    pub rnr_retry: u8,
    pub alt_port_num: u8,
    pub alt_timeout: u8,
    pub rate_limit: u32,
}

/// `struct ibv_qp`.
#[repr(C)]
pub struct ibv_qp {
    pub context: *mut ibv_context,
    pub qp_context: *mut c_void,
    pub pd: *mut ibv_pd,
    pub send_cq: *mut ibv_cq,
    pub recv_cq: *mut ibv_cq,
    /// `struct ibv_srq *`.
    pub srq: *mut c_void,
    pub handle: u32,
    pub qp_num: u32,
    pub state: u32,
    pub qp_type: u32,
    pub mutex: libc::pthread_mutex_t,
    pub cond: libc::pthread_cond_t,
    pub events_completed: u32,
}

/// `struct ibv_wc`.
#[repr(C)]
pub struct ibv_wc {
    pub wr_id: u64,
    pub status: u32,
    pub opcode: u32,
    pub vendor_err: u32,
    pub byte_len: u32,
    /// The anonymous union of `imm_data` and `invalidated_rkey`.
    pub imm_data: u32,
    pub qp_num: u32,
    pub src_qp: u32,
    pub wc_flags: c_uint,
    pub pkey_index: u16,
    pub slid: u16,
    pub sl: u8,
    pub dlid_path_bits: u8,
}

/// `struct ibv_sge`.
#[repr(C)]
pub struct ibv_sge {
    pub addr: u64,
    pub length: u32,
    pub lkey: u32,
}

/// `struct ibv_send_wr`. RotorFS sends with none of its unions, which a
/// request leaves zero.
#[repr(C)]
pub struct ibv_send_wr {
    pub wr_id: u64,
    pub next: *mut ibv_send_wr,
    pub sg_list: *mut ibv_sge,
    pub num_sge: c_int,
    pub opcode: u32,
    pub send_flags: c_uint,
    /// The anonymous union of `imm_data` and `invalidate_rkey`.
    pub imm_data: u32,
    /// `wr`: the union of `rdma`, `atomic` and `ud`, of which `atomic`, 32
    /// bytes, is the largest.
    pub wr: [u64; 4],
    /// `qp_type`: the union whose one member, `xrc`, holds `remote_srqn`.
    pub qp_type: u32,
    /// The anonymous union of `bind_mw` and `tso`, of which `bind_mw`, 48
    /// bytes, is the larger.
    pub bind_mw: [u64; 6],
}
impl ibv_send_wr {
    /// A request with every member zero, as a C initializer leaves the
    /// members it does not name.
    pub const ZERO: Self = Self {
        wr_id: 0,
        next: std::ptr::null_mut(),
        sg_list: std::ptr::null_mut(),
        num_sge: 0,
        opcode: 0,
        send_flags: 0,
        imm_data: 0,
        wr: [0; 4],
        qp_type: 0,
        bind_mw: [0; 6],
    };
}

/// `struct ibv_recv_wr`.
#[repr(C)]
pub struct ibv_recv_wr {
    pub wr_id: u64,
    pub next: *mut ibv_recv_wr,
    pub sg_list: *mut ibv_sge,
    pub num_sge: c_int,
}

// The SDK's enum values RotorFS passes or compares, as the u32 its records hold.
pub const IBV_TRANSPORT_THUNDERBOLT: u32 = 100;
pub const IBV_PORT_ACTIVE: u32 = 4;
pub const IBV_MTU_4096: u32 = 5;
pub const IBV_QPT_UC: u32 = 3;
pub const IBV_QPS_INIT: u32 = 1;
pub const IBV_QPS_RTR: u32 = 2;
pub const IBV_QPS_RTS: u32 = 3;
/// The state the provider's poll leaves in `ibv_qp.state` once it returns
/// the error the kernel marked; RotorFS never moves a queue pair there.
pub const IBV_QPS_ERR: u32 = 6;
pub const IBV_QP_STATE: u32 = 1 << 0;
pub const IBV_QP_ACCESS_FLAGS: u32 = 1 << 3;
pub const IBV_QP_PKEY_INDEX: u32 = 1 << 4;
pub const IBV_QP_PORT: u32 = 1 << 5;
pub const IBV_QP_AV: u32 = 1 << 7;
pub const IBV_QP_PATH_MTU: u32 = 1 << 8;
pub const IBV_QP_RQ_PSN: u32 = 1 << 12;
pub const IBV_QP_SQ_PSN: u32 = 1 << 16;
pub const IBV_QP_CAP: u32 = 1 << 19;
pub const IBV_QP_DEST_QPN: u32 = 1 << 20;
pub const IBV_ACCESS_LOCAL_WRITE: u32 = 1;
pub const IBV_WC_SUCCESS: u32 = 0;
/// The status of a receive whose message was not of the receive's own
/// length, which moves its queue pair to ERR. RotorFS compares no status with
/// it: the made-up device of the library's tests (ibv_fake.rs) completes
/// such a receive with it, as the Thunderbolt device does.
pub const IBV_WC_LOC_LEN_ERR: u32 = 1;
pub const IBV_WC_WR_FLUSH_ERR: u32 = 5;
pub const IBV_WC_SEND: u32 = 0;
pub const IBV_WC_RECV: u32 = 1 << 7;
pub const IBV_WR_SEND: u32 = 2;
pub const IBV_SEND_SIGNALED: c_uint = 1 << 1;

// The librdma umbrella re-exports libibverbs, which defines these.
#[link(name = "rdma")]
unsafe extern "C" {
    pub fn ibv_get_device_list(num_devices: *mut c_int) -> *mut *mut ibv_device;
    pub fn ibv_free_device_list(list: *mut *mut ibv_device);
    pub fn ibv_get_device_name(device: *mut ibv_device) -> *const c_char;
    pub fn ibv_open_device(device: *mut ibv_device) -> *mut ibv_context;
    pub fn ibv_close_device(context: *mut ibv_context) -> c_int;
    /// The exported compatibility entry, which the SDK declares with
    /// `struct _compat_ibv_port_attr *` and `query_port` reaches.
    pub fn ibv_query_port(
        context: *mut ibv_context,
        port_num: u8,
        port_attr: *mut ibv_port_attr,
    ) -> c_int;
    pub fn ibv_query_gid(
        context: *mut ibv_context,
        port_num: u8,
        index: c_int,
        gid: *mut ibv_gid,
    ) -> c_int;
    pub fn ibv_query_qp(
        qp: *mut ibv_qp,
        attr: *mut ibv_qp_attr,
        attr_mask: c_int,
        init_attr: *mut ibv_qp_init_attr,
    ) -> c_int;
    pub fn ibv_alloc_pd(context: *mut ibv_context) -> *mut ibv_pd;
    pub fn ibv_dealloc_pd(pd: *mut ibv_pd) -> c_int;
    /// The exported entry the SDK's `ibv_reg_mr` macro calls for access
    /// flags outside `IBV_ACCESS_OPTIONAL_RANGE`, such as
    /// `IBV_ACCESS_LOCAL_WRITE`.
    pub fn ibv_reg_mr(
        pd: *mut ibv_pd,
        addr: *mut c_void,
        length: usize,
        access: c_int,
    ) -> *mut ibv_mr;
    pub fn ibv_dereg_mr(mr: *mut ibv_mr) -> c_int;
    /// `channel` is a `struct ibv_comp_channel *`.
    pub fn ibv_create_cq(
        context: *mut ibv_context,
        cqe: c_int,
        cq_context: *mut c_void,
        channel: *mut c_void,
        comp_vector: c_int,
    ) -> *mut ibv_cq;
    pub fn ibv_destroy_cq(cq: *mut ibv_cq) -> c_int;
    pub fn ibv_create_qp(pd: *mut ibv_pd, qp_init_attr: *mut ibv_qp_init_attr) -> *mut ibv_qp;
    pub fn ibv_destroy_qp(qp: *mut ibv_qp) -> c_int;
    pub fn ibv_modify_qp(qp: *mut ibv_qp, attr: *mut ibv_qp_attr, attr_mask: c_int) -> c_int;
    pub fn ibv_wc_status_str(status: u32) -> *const c_char;
}

/// What the SDK's `ibv_query_port` macro does: a context that is the last
/// member of a `verbs_context` whose `sz` covers the whole record answers
/// through its own `query_port`, given the size of `ibv_port_attr`; any
/// other context gets a zeroed record from the exported compatibility entry.
///
/// # Safety
/// `context` is a live context from `ibv_open_device`, and `attributes` is
/// writable for one `ibv_port_attr`.
pub(crate) unsafe fn query_port(
    context: *mut ibv_context,
    port: u8,
    attributes: *mut ibv_port_attr,
) -> c_int {
    // SAFETY: a live context; abi_compat is a plain pointer-sized member.
    if unsafe { (*context).abi_compat }.addr() == VERBS_ABI_IS_EXTENDED {
        // SAFETY: an extended context is the last member of a verbs_context,
        // so that record starts this far before it.
        let extended = unsafe {
            context
                .byte_sub(offset_of!(verbs_context, context))
                .cast::<verbs_context>()
        };
        // SAFETY: the extended record is live as long as its context is.
        let (size, query) = unsafe { ((*extended).sz, (*extended).query_port) };
        if size >= size_of::<verbs_context>() - offset_of!(verbs_context, query_port)
            && let Some(query) = query
        {
            // SAFETY: the provider's own query, given the caller's record.
            return unsafe { query(context, port, attributes, size_of::<ibv_port_attr>()) };
        }
    }
    // SAFETY: the caller's writable record, zeroed as the macro zeroes it
    // before the compatibility entry fills it.
    unsafe {
        attributes.write_bytes(0, 1);
        ibv_query_port(context, port, attributes)
    }
}

/// What the SDK's inline `ibv_poll_cq` does: the completion queue's context
/// polls it through its own `poll_cq`, which returns how many of at most
/// `entries` records it wrote, or a negative value.
///
/// # Safety
/// `cq` is a live completion queue whose context's `poll_cq` is set, as
/// librdma sets it, and `wc` is writable for `entries` records.
#[inline]
pub unsafe fn poll_cq(cq: *mut ibv_cq, entries: c_int, wc: *mut ibv_wc) -> c_int {
    // SAFETY: the caller's live queue. The SDK calls this member unchecked.
    unsafe { ((*(*cq).context).ops.poll_cq.unwrap_unchecked())(cq, entries, wc) }
}

/// What the SDK's inline `ibv_post_send` does: the queue pair's context posts
/// the list through its own `post_send` and returns its result, which may
/// name the failed request through `bad`.
///
/// # Safety
/// `qp` is a live queue pair whose context's `post_send` is set, as librdma
/// sets it; `wr` is a valid list of requests whose buffers stay registered
/// until their completions, and `bad` is writable.
#[inline]
pub unsafe fn post_send(
    qp: *mut ibv_qp,
    wr: *mut ibv_send_wr,
    bad: *mut *mut ibv_send_wr,
) -> c_int {
    // SAFETY: the caller's live queue pair. The SDK calls this member unchecked.
    unsafe { ((*(*qp).context).ops.post_send.unwrap_unchecked())(qp, wr, bad) }
}

/// What the SDK's inline `ibv_post_recv` does, as `post_send` for receives.
///
/// # Safety
/// As for `post_send`, with `post_recv`.
#[inline]
pub unsafe fn post_recv(
    qp: *mut ibv_qp,
    wr: *mut ibv_recv_wr,
    bad: *mut *mut ibv_recv_wr,
) -> c_int {
    // SAFETY: the caller's live queue pair. The SDK calls this member unchecked.
    unsafe { ((*(*qp).context).ops.post_recv.unwrap_unchecked())(qp, wr, bad) }
}

/// The size of what `pointer` points to.
const fn pointee_size<T>(_: *const T) -> usize {
    size_of::<T>()
}
/// The width of a mirror's member, measured through a projection of an
/// uninitialized record that reads nothing.
macro_rules! width {
    ($record:ty, $member:ident) => {{
        let record = std::mem::MaybeUninit::<$record>::uninit();
        // SAFETY: a place projection within the record's own storage; the
        // member's bytes are never read.
        pointee_size(unsafe { &raw const (*record.as_ptr()).$member })
    }};
}

/// Each SDK size, alignment, offset, width and value the mirrors above rely
/// on, with the mirror's own figure and the literal both must equal. A
/// struct's size is named for the struct and its alignment with ` align`, a
/// member's offset as `struct.member` and the width of a member Rust reads
/// or writes with ` size`, and a value by its SDK name.
pub(crate) const LAYOUT: &[(&str, usize, usize)] = &[
    ("ibv_device", size_of::<ibv_device>(), 664),
    ("ibv_device align", align_of::<ibv_device>(), 8),
    ("ibv_device._ops", offset_of!(ibv_device, _ops), 0),
    (
        "ibv_device.node_type",
        offset_of!(ibv_device, node_type),
        16,
    ),
    (
        "ibv_device.transport_type",
        offset_of!(ibv_device, transport_type),
        20,
    ),
    (
        "ibv_device.transport_type size",
        width!(ibv_device, transport_type),
        4,
    ),
    ("ibv_device.name", offset_of!(ibv_device, name), 24),
    ("ibv_device.dev_name", offset_of!(ibv_device, dev_name), 88),
    ("ibv_device.dev_path", offset_of!(ibv_device, dev_path), 152),
    (
        "ibv_device.ibdev_path",
        offset_of!(ibv_device, ibdev_path),
        408,
    ),
    ("ibv_context", size_of::<ibv_context>(), 352),
    ("ibv_context align", align_of::<ibv_context>(), 8),
    ("ibv_context.device", offset_of!(ibv_context, device), 0),
    ("ibv_context.ops", offset_of!(ibv_context, ops), 8),
    ("ibv_context_ops", size_of::<ibv_context_ops>(), 256),
    ("ibv_context_ops align", align_of::<ibv_context_ops>(), 8),
    (
        "ibv_context_ops.poll_cq",
        offset_of!(ibv_context_ops, poll_cq),
        88,
    ),
    (
        "ibv_context_ops.poll_cq size",
        width!(ibv_context_ops, poll_cq),
        8,
    ),
    (
        "ibv_context_ops.post_send",
        offset_of!(ibv_context_ops, post_send),
        200,
    ),
    (
        "ibv_context_ops.post_send size",
        width!(ibv_context_ops, post_send),
        8,
    ),
    (
        "ibv_context_ops.post_recv",
        offset_of!(ibv_context_ops, post_recv),
        208,
    ),
    (
        "ibv_context_ops.post_recv size",
        width!(ibv_context_ops, post_recv),
        8,
    ),
    ("ibv_context.cmd_fd", offset_of!(ibv_context, cmd_fd), 264),
    (
        "ibv_context.async_fd",
        offset_of!(ibv_context, async_fd),
        268,
    ),
    (
        "ibv_context.num_comp_vectors",
        offset_of!(ibv_context, num_comp_vectors),
        272,
    ),
    ("ibv_context.mutex", offset_of!(ibv_context, mutex), 280),
    (
        "ibv_context.abi_compat",
        offset_of!(ibv_context, abi_compat),
        344,
    ),
    (
        "ibv_context.abi_compat size",
        width!(ibv_context, abi_compat),
        8,
    ),
    ("verbs_context", size_of::<verbs_context>(), 672),
    ("verbs_context align", align_of::<verbs_context>(), 8),
    (
        "verbs_context.query_port",
        offset_of!(verbs_context, query_port),
        0,
    ),
    (
        "verbs_context.query_port size",
        width!(verbs_context, query_port),
        8,
    ),
    (
        "verbs_context.advise_mr",
        offset_of!(verbs_context, extended),
        8,
    ),
    (
        "verbs_context._ABI_placeholder3",
        offset_of!(verbs_context, abi_placeholder),
        304,
    ),
    ("verbs_context.sz", offset_of!(verbs_context, sz), 312),
    ("verbs_context.sz size", width!(verbs_context, sz), 8),
    (
        "verbs_context.context",
        offset_of!(verbs_context, context),
        320,
    ),
    ("ibv_port_attr", size_of::<ibv_port_attr>(), 52),
    ("ibv_port_attr align", align_of::<ibv_port_attr>(), 4),
    ("ibv_port_attr.state", offset_of!(ibv_port_attr, state), 0),
    ("ibv_port_attr.state size", width!(ibv_port_attr, state), 4),
    (
        "ibv_port_attr.max_mtu",
        offset_of!(ibv_port_attr, max_mtu),
        4,
    ),
    (
        "ibv_port_attr.active_mtu",
        offset_of!(ibv_port_attr, active_mtu),
        8,
    ),
    (
        "ibv_port_attr.gid_tbl_len",
        offset_of!(ibv_port_attr, gid_tbl_len),
        12,
    ),
    (
        "ibv_port_attr.port_cap_flags",
        offset_of!(ibv_port_attr, port_cap_flags),
        16,
    ),
    (
        "ibv_port_attr.max_msg_sz",
        offset_of!(ibv_port_attr, max_msg_sz),
        20,
    ),
    (
        "ibv_port_attr.bad_pkey_cntr",
        offset_of!(ibv_port_attr, bad_pkey_cntr),
        24,
    ),
    (
        "ibv_port_attr.qkey_viol_cntr",
        offset_of!(ibv_port_attr, qkey_viol_cntr),
        28,
    ),
    (
        "ibv_port_attr.pkey_tbl_len",
        offset_of!(ibv_port_attr, pkey_tbl_len),
        32,
    ),
    ("ibv_port_attr.lid", offset_of!(ibv_port_attr, lid), 34),
    ("ibv_port_attr.lid size", width!(ibv_port_attr, lid), 2),
    (
        "ibv_port_attr.sm_lid",
        offset_of!(ibv_port_attr, sm_lid),
        36,
    ),
    ("ibv_port_attr.lmc", offset_of!(ibv_port_attr, lmc), 38),
    (
        "ibv_port_attr.max_vl_num",
        offset_of!(ibv_port_attr, max_vl_num),
        39,
    ),
    ("ibv_port_attr.sm_sl", offset_of!(ibv_port_attr, sm_sl), 40),
    (
        "ibv_port_attr.subnet_timeout",
        offset_of!(ibv_port_attr, subnet_timeout),
        41,
    ),
    (
        "ibv_port_attr.init_type_reply",
        offset_of!(ibv_port_attr, init_type_reply),
        42,
    ),
    (
        "ibv_port_attr.active_width",
        offset_of!(ibv_port_attr, active_width),
        43,
    ),
    (
        "ibv_port_attr.active_speed",
        offset_of!(ibv_port_attr, active_speed),
        44,
    ),
    (
        "ibv_port_attr.phys_state",
        offset_of!(ibv_port_attr, phys_state),
        45,
    ),
    (
        "ibv_port_attr.link_layer",
        offset_of!(ibv_port_attr, link_layer),
        46,
    ),
    ("ibv_port_attr.flags", offset_of!(ibv_port_attr, flags), 47),
    (
        "ibv_port_attr.port_cap_flags2",
        offset_of!(ibv_port_attr, port_cap_flags2),
        48,
    ),
    ("ibv_mr", size_of::<ibv_mr>(), 48),
    ("ibv_mr align", align_of::<ibv_mr>(), 8),
    ("ibv_mr.context", offset_of!(ibv_mr, context), 0),
    ("ibv_mr.pd", offset_of!(ibv_mr, pd), 8),
    ("ibv_mr.addr", offset_of!(ibv_mr, addr), 16),
    ("ibv_mr.length", offset_of!(ibv_mr, length), 24),
    ("ibv_mr.handle", offset_of!(ibv_mr, handle), 32),
    ("ibv_mr.lkey", offset_of!(ibv_mr, lkey), 36),
    ("ibv_mr.lkey size", width!(ibv_mr, lkey), 4),
    ("ibv_mr.rkey", offset_of!(ibv_mr, rkey), 40),
    ("ibv_cq", size_of::<ibv_cq>(), 152),
    ("ibv_cq align", align_of::<ibv_cq>(), 8),
    ("ibv_cq.context", offset_of!(ibv_cq, context), 0),
    ("ibv_cq.context size", width!(ibv_cq, context), 8),
    ("ibv_cq.channel", offset_of!(ibv_cq, channel), 8),
    ("ibv_cq.cq_context", offset_of!(ibv_cq, cq_context), 16),
    ("ibv_cq.handle", offset_of!(ibv_cq, handle), 24),
    ("ibv_cq.cqe", offset_of!(ibv_cq, cqe), 28),
    ("ibv_cq.mutex", offset_of!(ibv_cq, mutex), 32),
    ("ibv_cq.cond", offset_of!(ibv_cq, cond), 96),
    (
        "ibv_cq.comp_events_completed",
        offset_of!(ibv_cq, comp_events_completed),
        144,
    ),
    (
        "ibv_cq.async_events_completed",
        offset_of!(ibv_cq, async_events_completed),
        148,
    ),
    ("ibv_gid", size_of::<ibv_gid>(), 16),
    ("ibv_gid align", align_of::<ibv_gid>(), 8),
    ("ibv_qp_cap", size_of::<ibv_qp_cap>(), 20),
    ("ibv_qp_cap align", align_of::<ibv_qp_cap>(), 4),
    (
        "ibv_qp_cap.max_send_wr",
        offset_of!(ibv_qp_cap, max_send_wr),
        0,
    ),
    (
        "ibv_qp_cap.max_send_wr size",
        width!(ibv_qp_cap, max_send_wr),
        4,
    ),
    (
        "ibv_qp_cap.max_recv_wr",
        offset_of!(ibv_qp_cap, max_recv_wr),
        4,
    ),
    (
        "ibv_qp_cap.max_recv_wr size",
        width!(ibv_qp_cap, max_recv_wr),
        4,
    ),
    (
        "ibv_qp_cap.max_send_sge",
        offset_of!(ibv_qp_cap, max_send_sge),
        8,
    ),
    (
        "ibv_qp_cap.max_send_sge size",
        width!(ibv_qp_cap, max_send_sge),
        4,
    ),
    (
        "ibv_qp_cap.max_recv_sge",
        offset_of!(ibv_qp_cap, max_recv_sge),
        12,
    ),
    (
        "ibv_qp_cap.max_recv_sge size",
        width!(ibv_qp_cap, max_recv_sge),
        4,
    ),
    (
        "ibv_qp_cap.max_inline_data",
        offset_of!(ibv_qp_cap, max_inline_data),
        16,
    ),
    (
        "ibv_qp_cap.max_inline_data size",
        width!(ibv_qp_cap, max_inline_data),
        4,
    ),
    ("ibv_qp_init_attr", size_of::<ibv_qp_init_attr>(), 64),
    ("ibv_qp_init_attr align", align_of::<ibv_qp_init_attr>(), 8),
    (
        "ibv_qp_init_attr.qp_context",
        offset_of!(ibv_qp_init_attr, qp_context),
        0,
    ),
    (
        "ibv_qp_init_attr.qp_context size",
        width!(ibv_qp_init_attr, qp_context),
        8,
    ),
    (
        "ibv_qp_init_attr.send_cq",
        offset_of!(ibv_qp_init_attr, send_cq),
        8,
    ),
    (
        "ibv_qp_init_attr.send_cq size",
        width!(ibv_qp_init_attr, send_cq),
        8,
    ),
    (
        "ibv_qp_init_attr.recv_cq",
        offset_of!(ibv_qp_init_attr, recv_cq),
        16,
    ),
    (
        "ibv_qp_init_attr.recv_cq size",
        width!(ibv_qp_init_attr, recv_cq),
        8,
    ),
    (
        "ibv_qp_init_attr.srq",
        offset_of!(ibv_qp_init_attr, srq),
        24,
    ),
    (
        "ibv_qp_init_attr.srq size",
        width!(ibv_qp_init_attr, srq),
        8,
    ),
    (
        "ibv_qp_init_attr.cap",
        offset_of!(ibv_qp_init_attr, cap),
        32,
    ),
    (
        "ibv_qp_init_attr.cap size",
        width!(ibv_qp_init_attr, cap),
        20,
    ),
    (
        "ibv_qp_init_attr.qp_type",
        offset_of!(ibv_qp_init_attr, qp_type),
        52,
    ),
    (
        "ibv_qp_init_attr.qp_type size",
        width!(ibv_qp_init_attr, qp_type),
        4,
    ),
    (
        "ibv_qp_init_attr.sq_sig_all",
        offset_of!(ibv_qp_init_attr, sq_sig_all),
        56,
    ),
    (
        "ibv_qp_init_attr.sq_sig_all size",
        width!(ibv_qp_init_attr, sq_sig_all),
        4,
    ),
    ("ibv_global_route", size_of::<ibv_global_route>(), 24),
    ("ibv_global_route align", align_of::<ibv_global_route>(), 8),
    (
        "ibv_global_route.dgid",
        offset_of!(ibv_global_route, dgid),
        0,
    ),
    (
        "ibv_global_route.dgid size",
        width!(ibv_global_route, dgid),
        16,
    ),
    (
        "ibv_global_route.flow_label",
        offset_of!(ibv_global_route, flow_label),
        16,
    ),
    (
        "ibv_global_route.sgid_index",
        offset_of!(ibv_global_route, sgid_index),
        20,
    ),
    (
        "ibv_global_route.sgid_index size",
        width!(ibv_global_route, sgid_index),
        1,
    ),
    (
        "ibv_global_route.hop_limit",
        offset_of!(ibv_global_route, hop_limit),
        21,
    ),
    (
        "ibv_global_route.hop_limit size",
        width!(ibv_global_route, hop_limit),
        1,
    ),
    (
        "ibv_global_route.traffic_class",
        offset_of!(ibv_global_route, traffic_class),
        22,
    ),
    ("ibv_ah_attr", size_of::<ibv_ah_attr>(), 32),
    ("ibv_ah_attr align", align_of::<ibv_ah_attr>(), 8),
    ("ibv_ah_attr.grh", offset_of!(ibv_ah_attr, grh), 0),
    ("ibv_ah_attr.grh size", width!(ibv_ah_attr, grh), 24),
    ("ibv_ah_attr.dlid", offset_of!(ibv_ah_attr, dlid), 24),
    ("ibv_ah_attr.dlid size", width!(ibv_ah_attr, dlid), 2),
    ("ibv_ah_attr.sl", offset_of!(ibv_ah_attr, sl), 26),
    (
        "ibv_ah_attr.src_path_bits",
        offset_of!(ibv_ah_attr, src_path_bits),
        27,
    ),
    (
        "ibv_ah_attr.static_rate",
        offset_of!(ibv_ah_attr, static_rate),
        28,
    ),
    (
        "ibv_ah_attr.is_global",
        offset_of!(ibv_ah_attr, is_global),
        29,
    ),
    (
        "ibv_ah_attr.is_global size",
        width!(ibv_ah_attr, is_global),
        1,
    ),
    (
        "ibv_ah_attr.port_num",
        offset_of!(ibv_ah_attr, port_num),
        30,
    ),
    (
        "ibv_ah_attr.port_num size",
        width!(ibv_ah_attr, port_num),
        1,
    ),
    ("ibv_qp_attr", size_of::<ibv_qp_attr>(), 144),
    ("ibv_qp_attr align", align_of::<ibv_qp_attr>(), 8),
    ("ibv_qp_attr.qp_state", offset_of!(ibv_qp_attr, qp_state), 0),
    (
        "ibv_qp_attr.qp_state size",
        width!(ibv_qp_attr, qp_state),
        4,
    ),
    (
        "ibv_qp_attr.cur_qp_state",
        offset_of!(ibv_qp_attr, cur_qp_state),
        4,
    ),
    ("ibv_qp_attr.path_mtu", offset_of!(ibv_qp_attr, path_mtu), 8),
    (
        "ibv_qp_attr.path_mtu size",
        width!(ibv_qp_attr, path_mtu),
        4,
    ),
    (
        "ibv_qp_attr.path_mig_state",
        offset_of!(ibv_qp_attr, path_mig_state),
        12,
    ),
    ("ibv_qp_attr.qkey", offset_of!(ibv_qp_attr, qkey), 16),
    ("ibv_qp_attr.rq_psn", offset_of!(ibv_qp_attr, rq_psn), 20),
    ("ibv_qp_attr.rq_psn size", width!(ibv_qp_attr, rq_psn), 4),
    ("ibv_qp_attr.sq_psn", offset_of!(ibv_qp_attr, sq_psn), 24),
    ("ibv_qp_attr.sq_psn size", width!(ibv_qp_attr, sq_psn), 4),
    (
        "ibv_qp_attr.dest_qp_num",
        offset_of!(ibv_qp_attr, dest_qp_num),
        28,
    ),
    (
        "ibv_qp_attr.dest_qp_num size",
        width!(ibv_qp_attr, dest_qp_num),
        4,
    ),
    (
        "ibv_qp_attr.qp_access_flags",
        offset_of!(ibv_qp_attr, qp_access_flags),
        32,
    ),
    (
        "ibv_qp_attr.qp_access_flags size",
        width!(ibv_qp_attr, qp_access_flags),
        4,
    ),
    ("ibv_qp_attr.cap", offset_of!(ibv_qp_attr, cap), 36),
    ("ibv_qp_attr.ah_attr", offset_of!(ibv_qp_attr, ah_attr), 56),
    ("ibv_qp_attr.ah_attr size", width!(ibv_qp_attr, ah_attr), 32),
    (
        "ibv_qp_attr.alt_ah_attr",
        offset_of!(ibv_qp_attr, alt_ah_attr),
        88,
    ),
    (
        "ibv_qp_attr.pkey_index",
        offset_of!(ibv_qp_attr, pkey_index),
        120,
    ),
    (
        "ibv_qp_attr.pkey_index size",
        width!(ibv_qp_attr, pkey_index),
        2,
    ),
    (
        "ibv_qp_attr.alt_pkey_index",
        offset_of!(ibv_qp_attr, alt_pkey_index),
        122,
    ),
    (
        "ibv_qp_attr.en_sqd_async_notify",
        offset_of!(ibv_qp_attr, en_sqd_async_notify),
        124,
    ),
    (
        "ibv_qp_attr.sq_draining",
        offset_of!(ibv_qp_attr, sq_draining),
        125,
    ),
    (
        "ibv_qp_attr.max_rd_atomic",
        offset_of!(ibv_qp_attr, max_rd_atomic),
        126,
    ),
    (
        "ibv_qp_attr.max_dest_rd_atomic",
        offset_of!(ibv_qp_attr, max_dest_rd_atomic),
        127,
    ),
    (
        "ibv_qp_attr.min_rnr_timer",
        offset_of!(ibv_qp_attr, min_rnr_timer),
        128,
    ),
    (
        "ibv_qp_attr.port_num",
        offset_of!(ibv_qp_attr, port_num),
        129,
    ),
    (
        "ibv_qp_attr.port_num size",
        width!(ibv_qp_attr, port_num),
        1,
    ),
    ("ibv_qp_attr.timeout", offset_of!(ibv_qp_attr, timeout), 130),
    (
        "ibv_qp_attr.retry_cnt",
        offset_of!(ibv_qp_attr, retry_cnt),
        131,
    ),
    (
        "ibv_qp_attr.rnr_retry",
        offset_of!(ibv_qp_attr, rnr_retry),
        132,
    ),
    (
        "ibv_qp_attr.alt_port_num",
        offset_of!(ibv_qp_attr, alt_port_num),
        133,
    ),
    (
        "ibv_qp_attr.alt_timeout",
        offset_of!(ibv_qp_attr, alt_timeout),
        134,
    ),
    (
        "ibv_qp_attr.rate_limit",
        offset_of!(ibv_qp_attr, rate_limit),
        136,
    ),
    ("ibv_qp", size_of::<ibv_qp>(), 184),
    ("ibv_qp align", align_of::<ibv_qp>(), 8),
    ("ibv_qp.context", offset_of!(ibv_qp, context), 0),
    ("ibv_qp.context size", width!(ibv_qp, context), 8),
    ("ibv_qp.qp_context", offset_of!(ibv_qp, qp_context), 8),
    ("ibv_qp.pd", offset_of!(ibv_qp, pd), 16),
    ("ibv_qp.send_cq", offset_of!(ibv_qp, send_cq), 24),
    ("ibv_qp.recv_cq", offset_of!(ibv_qp, recv_cq), 32),
    ("ibv_qp.srq", offset_of!(ibv_qp, srq), 40),
    ("ibv_qp.handle", offset_of!(ibv_qp, handle), 48),
    ("ibv_qp.qp_num", offset_of!(ibv_qp, qp_num), 52),
    ("ibv_qp.qp_num size", width!(ibv_qp, qp_num), 4),
    ("ibv_qp.state", offset_of!(ibv_qp, state), 56),
    ("ibv_qp.state size", width!(ibv_qp, state), 4),
    ("ibv_qp.qp_type", offset_of!(ibv_qp, qp_type), 60),
    ("ibv_qp.mutex", offset_of!(ibv_qp, mutex), 64),
    ("ibv_qp.cond", offset_of!(ibv_qp, cond), 128),
    (
        "ibv_qp.events_completed",
        offset_of!(ibv_qp, events_completed),
        176,
    ),
    ("ibv_wc", size_of::<ibv_wc>(), 48),
    ("ibv_wc align", align_of::<ibv_wc>(), 8),
    ("ibv_wc.wr_id", offset_of!(ibv_wc, wr_id), 0),
    ("ibv_wc.wr_id size", width!(ibv_wc, wr_id), 8),
    ("ibv_wc.status", offset_of!(ibv_wc, status), 8),
    ("ibv_wc.status size", width!(ibv_wc, status), 4),
    ("ibv_wc.opcode", offset_of!(ibv_wc, opcode), 12),
    ("ibv_wc.opcode size", width!(ibv_wc, opcode), 4),
    ("ibv_wc.vendor_err", offset_of!(ibv_wc, vendor_err), 16),
    ("ibv_wc.byte_len", offset_of!(ibv_wc, byte_len), 20),
    ("ibv_wc.byte_len size", width!(ibv_wc, byte_len), 4),
    ("ibv_wc.imm_data", offset_of!(ibv_wc, imm_data), 24),
    ("ibv_wc.qp_num", offset_of!(ibv_wc, qp_num), 28),
    ("ibv_wc.src_qp", offset_of!(ibv_wc, src_qp), 32),
    ("ibv_wc.wc_flags", offset_of!(ibv_wc, wc_flags), 36),
    ("ibv_wc.pkey_index", offset_of!(ibv_wc, pkey_index), 40),
    ("ibv_wc.slid", offset_of!(ibv_wc, slid), 42),
    ("ibv_wc.sl", offset_of!(ibv_wc, sl), 44),
    (
        "ibv_wc.dlid_path_bits",
        offset_of!(ibv_wc, dlid_path_bits),
        45,
    ),
    ("ibv_sge", size_of::<ibv_sge>(), 16),
    ("ibv_sge align", align_of::<ibv_sge>(), 8),
    ("ibv_sge.addr", offset_of!(ibv_sge, addr), 0),
    ("ibv_sge.addr size", width!(ibv_sge, addr), 8),
    ("ibv_sge.length", offset_of!(ibv_sge, length), 8),
    ("ibv_sge.length size", width!(ibv_sge, length), 4),
    ("ibv_sge.lkey", offset_of!(ibv_sge, lkey), 12),
    ("ibv_sge.lkey size", width!(ibv_sge, lkey), 4),
    ("ibv_send_wr", size_of::<ibv_send_wr>(), 128),
    ("ibv_send_wr align", align_of::<ibv_send_wr>(), 8),
    ("ibv_send_wr.wr_id", offset_of!(ibv_send_wr, wr_id), 0),
    ("ibv_send_wr.wr_id size", width!(ibv_send_wr, wr_id), 8),
    ("ibv_send_wr.next", offset_of!(ibv_send_wr, next), 8),
    ("ibv_send_wr.next size", width!(ibv_send_wr, next), 8),
    ("ibv_send_wr.sg_list", offset_of!(ibv_send_wr, sg_list), 16),
    ("ibv_send_wr.sg_list size", width!(ibv_send_wr, sg_list), 8),
    ("ibv_send_wr.num_sge", offset_of!(ibv_send_wr, num_sge), 24),
    ("ibv_send_wr.num_sge size", width!(ibv_send_wr, num_sge), 4),
    ("ibv_send_wr.opcode", offset_of!(ibv_send_wr, opcode), 28),
    ("ibv_send_wr.opcode size", width!(ibv_send_wr, opcode), 4),
    (
        "ibv_send_wr.send_flags",
        offset_of!(ibv_send_wr, send_flags),
        32,
    ),
    (
        "ibv_send_wr.send_flags size",
        width!(ibv_send_wr, send_flags),
        4,
    ),
    (
        "ibv_send_wr.imm_data",
        offset_of!(ibv_send_wr, imm_data),
        36,
    ),
    ("ibv_send_wr.wr", offset_of!(ibv_send_wr, wr), 40),
    ("ibv_send_wr.wr size", width!(ibv_send_wr, wr), 32),
    ("ibv_send_wr.qp_type", offset_of!(ibv_send_wr, qp_type), 72),
    ("ibv_send_wr.qp_type size", width!(ibv_send_wr, qp_type), 4),
    ("ibv_send_wr.bind_mw", offset_of!(ibv_send_wr, bind_mw), 80),
    ("ibv_send_wr.bind_mw size", width!(ibv_send_wr, bind_mw), 48),
    ("ibv_recv_wr", size_of::<ibv_recv_wr>(), 32),
    ("ibv_recv_wr align", align_of::<ibv_recv_wr>(), 8),
    ("ibv_recv_wr.wr_id", offset_of!(ibv_recv_wr, wr_id), 0),
    ("ibv_recv_wr.wr_id size", width!(ibv_recv_wr, wr_id), 8),
    ("ibv_recv_wr.next", offset_of!(ibv_recv_wr, next), 8),
    ("ibv_recv_wr.next size", width!(ibv_recv_wr, next), 8),
    ("ibv_recv_wr.sg_list", offset_of!(ibv_recv_wr, sg_list), 16),
    ("ibv_recv_wr.sg_list size", width!(ibv_recv_wr, sg_list), 8),
    ("ibv_recv_wr.num_sge", offset_of!(ibv_recv_wr, num_sge), 24),
    ("ibv_recv_wr.num_sge size", width!(ibv_recv_wr, num_sge), 4),
    (
        "IBV_TRANSPORT_THUNDERBOLT",
        IBV_TRANSPORT_THUNDERBOLT as usize,
        100,
    ),
    ("IBV_PORT_ACTIVE", IBV_PORT_ACTIVE as usize, 4),
    ("IBV_MTU_4096", IBV_MTU_4096 as usize, 5),
    ("IBV_QPT_UC", IBV_QPT_UC as usize, 3),
    ("IBV_QPS_INIT", IBV_QPS_INIT as usize, 1),
    ("IBV_QPS_RTR", IBV_QPS_RTR as usize, 2),
    ("IBV_QPS_RTS", IBV_QPS_RTS as usize, 3),
    ("IBV_QPS_ERR", IBV_QPS_ERR as usize, 6),
    ("IBV_QP_STATE", IBV_QP_STATE as usize, 1),
    ("IBV_QP_ACCESS_FLAGS", IBV_QP_ACCESS_FLAGS as usize, 8),
    ("IBV_QP_PKEY_INDEX", IBV_QP_PKEY_INDEX as usize, 16),
    ("IBV_QP_PORT", IBV_QP_PORT as usize, 32),
    ("IBV_QP_AV", IBV_QP_AV as usize, 128),
    ("IBV_QP_PATH_MTU", IBV_QP_PATH_MTU as usize, 256),
    ("IBV_QP_RQ_PSN", IBV_QP_RQ_PSN as usize, 4096),
    ("IBV_QP_SQ_PSN", IBV_QP_SQ_PSN as usize, 65536),
    ("IBV_QP_CAP", IBV_QP_CAP as usize, 524288),
    ("IBV_QP_DEST_QPN", IBV_QP_DEST_QPN as usize, 1048576),
    ("IBV_ACCESS_LOCAL_WRITE", IBV_ACCESS_LOCAL_WRITE as usize, 1),
    ("IBV_WC_SUCCESS", IBV_WC_SUCCESS as usize, 0),
    ("IBV_WC_LOC_LEN_ERR", IBV_WC_LOC_LEN_ERR as usize, 1),
    ("IBV_WC_WR_FLUSH_ERR", IBV_WC_WR_FLUSH_ERR as usize, 5),
    ("IBV_WC_SEND", IBV_WC_SEND as usize, 0),
    ("IBV_WC_RECV", IBV_WC_RECV as usize, 128),
    ("IBV_WR_SEND", IBV_WR_SEND as usize, 2),
    ("IBV_SEND_SIGNALED", IBV_SEND_SIGNALED as usize, 2),
    (
        "__VERBS_ABI_IS_EXTENDED",
        VERBS_ABI_IS_EXTENDED,
        18446744073709551615,
    ),
];
const _: () = {
    let mut index = 0;
    while index < LAYOUT.len() {
        let (name, mirror, literal) = LAYOUT[index];
        if mirror != literal {
            panic!("{}", name);
        }
        index += 1;
    }
};

#[cfg(test)]
#[path = "ibv_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "ibv_fake.rs"]
pub(crate) mod fake;
