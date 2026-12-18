//! The reader's session over wire peers, run by the reader core through its C
//! interface: its control watch, the terminal report, the resume poll and the
//! outcomes it reports (session.rs); retirement after the stream's
//! quiescence, the control watch beside a stream, and resumes that rebuild a
//! lane family or leave RDMA for TCP (transport.rs); the handshake's bounds,
//! an RDMA lane whose credential names no region, the link watcher a lane's
//! handshake starts, and the admission of read lanes and of write lanes
//! (handshake.rs); the terminal classes and the refusals that keep a session
//! (terminal.rs), over a decrypted TCP server for reads and read-ahead among
//! others (tcp.rs); a failure found while draining, a stream job's hold on
//! its owner, cleanup of a lane family and the striped scheduler
//! (lifetime.rs); what the reader refuses before it asks, request IDs and
//! generations, spellings, listings, folder change polls, handles and their
//! accounting (metadata.rs); the RDMA cache, its retries and striped assembly
//! over cells of each file's pattern (cache.rs); TCP read-ahead
//! (read_ahead.rs); a parallel write's assembly and accounting, a striped
//! read whose lane fails, and the resume poll's pace once a family lost one
//! of its links, as the link watcher a lane's handshake starts notes it
//! (writes.rs, handshake.rs); and an RDMA lane's attachment to the
//! Agent's link, its cells through its port, the loss of its link and the
//! resume that attaches again (attach.rs).
//!
//! Each reader is owned by an Objective-C object this binary defines at run
//! time, whose dealloc destroys the core as the extension's reader does, so
//! the core's stream jobs, watch events and resume polls hold and load a real
//! native owner. A credential broker runs in this process, in a mkdtemp
//! container laid out as the Agent lays out its own; the share server's side
//! of every control channel is a Unix socket this binary serves, plainly, as
//! past the TLS relay (peer.rs).
//!
//! An RDMA lane has no queue pair: it attaches to a link the Agent made and
//! runs its cells through a port to the Agent. This binary is the Agent too
//! (agent.rs): it makes each link with a link hello, makes the folder's
//! region, hands both to the reader in its credential or its route, and
//! relays the lane's control channel through a relay bound to the folder.
//! The links' queue pairs are on made-up verbs, which this binary serves as
//! the share server: the link's route proof, then READ, WRITE and their
//! refusals in fixed-length cells (verbs.rs). No link outlives its case.
//!
//! The binary defines dispatch_queue_create, dispatch_time, dispatch_after_f,
//! dispatch_sync_f, dispatch_source_create,
//! dispatch_source_set_event_handler_f, dispatch_source_cancel, dup, connect,
//! send, close, clock_gettime, os_sync_wait_on_address_with_timeout,
//! clock_gettime_nsec_np and librdma's device and resource calls, so the
//! static linker binds the core's calls to these definitions (hooks.rs,
//! verbs.rs). Each libSystem and libdispatch definition forwards to the
//! system's through dlsym(RTLD_NEXT). The queues and watch sources a reader
//! creates are kept for its case to fence, count and hold. A failed session's
//! resume poll runs every twenty milliseconds instead of every two seconds,
//! the pace it asked for is kept, and the polls scheduled on each resume
//! queue, and those that ran to their end, are counted. A case that must see
//! a failed session before its poll rebinds it holds the reader's resume
//! queue until it has, and a case that checks no poll asked the broker holds
//! every resume poll scheduled from its start until each of its readers is
//! invalidated or gone. A case can fail one dup, watch for a join or a close,
//! move one thread's raw clock a minute ahead and count that thread's waits
//! on shared memory, and hold the core's raw clock and move it on. Each wait
//! for what must come is guarded by one long horizon, never a measure of
//! speed. A broker exchange runs alone, and the reader's request send returns
//! only once the broker has handled the request, so a report is counted, and
//! its observer has run, before the reader goes on, as the broker's own
//! answer would be. Cases run one after another; any panic, on any thread,
//! aborts the process once it has removed the broker's container and the case
//! directories still there, so a failing case leaves nothing under
//! /private/tmp. Names given as arguments choose the cases whose names
//! contain one of them; arguments that start with '-' are libtest's flags,
//! which cargo passes on, and choose nothing.
use std::fs;

mod agent;
mod attach;
#[allow(dead_code, unused_imports)]
#[path = "../../src/big_endian.rs"]
mod big_endian;
mod broker;
mod cache;
mod core;
mod handshake;
mod hooks;
// Its definitions of IOKit serve the link watcher, which the Agent's links
// start and a lane's handshake starts for itself. Two cases end a peer
// interface (handshake.rs, writes.rs); what else the module offers a test is
// not used here.
#[allow(dead_code)]
#[path = "../../src/iokit_hooks.rs"]
mod iokit_hooks;
mod lifetime;
mod metadata;
mod peer;
mod read_ahead;
mod session;
mod tcp;
mod terminal;
mod transport;
mod verbs;
mod writes;

fn main() {
    // A panic on any thread aborts the process, after removing the broker's
    // container and the case directories still there.
    let default = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        default(info);
        if let Some(broker) = broker::BROKER.get() {
            let _ = fs::remove_dir_all(&broker.container);
        }
        peer::remove_remaining_scratch();
        std::process::abort();
    }));
    broker::broker().socket("BROKER");
    // Names given on the command line choose the cases whose names contain
    // one of them; with none, every case runs.
    let chosen: Vec<String> = std::env::args()
        .skip(1)
        .filter(|argument| !argument.starts_with('-'))
        .collect();
    let mut ran = 0;
    for (name, case) in [
        // First: it needs a process in which no link was made yet.
        (
            "lane_handshake_starts_the_link_watcher",
            handshake::lane_handshake_starts_the_link_watcher as fn(),
        ),
        (
            "watch_installation_failure",
            session::watch_installation_failure,
        ),
        (
            "resume_poll_is_refused_until_armed",
            session::resume_poll_is_refused_until_armed,
        ),
        (
            "resume_poll_reports_every_refusal",
            session::resume_poll_reports_every_refusal,
        ),
        (
            "broker_poll_holds_no_monitor",
            session::broker_poll_holds_no_monitor,
        ),
        (
            "idle_relay_end_fails_the_session",
            session::idle_relay_end_fails_the_session,
        ),
        (
            "in_flight_relay_end_fails_through_the_operation",
            session::in_flight_relay_end_fails_through_the_operation,
        ),
        (
            "unsolicited_idle_bytes_fail_the_session",
            session::unsolicited_idle_bytes_fail_the_session,
        ),
        (
            "rebind_refuses_foreign_identity",
            session::rebind_refuses_foreign_identity,
        ),
        (
            "rebind_refuses_read_only_downgrade",
            session::rebind_refuses_read_only_downgrade,
        ),
        (
            "resumed_generation_makes_old_verifiers_stale",
            session::resumed_generation_makes_old_verifiers_stale,
        ),
        (
            "reopen_after_resume_reports_the_servers_item_id",
            session::reopen_after_resume_reports_the_servers_item_id,
        ),
        (
            "resume_checks_mounted_case_format",
            session::resume_checks_mounted_case_format,
        ),
        (
            "retirement_after_quiescence",
            transport::retirement_after_quiescence,
        ),
        (
            "terminal_report_precedes_blocked_cleanup",
            transport::terminal_report_precedes_blocked_cleanup,
        ),
        (
            "control_watch_respects_read_ahead",
            transport::control_watch_respects_read_ahead,
        ),
        (
            "stale_watch_event_after_rebind",
            transport::stale_watch_event_after_rebind,
        ),
        (
            "control_watch_outlives_a_failed_stream",
            transport::control_watch_outlives_a_failed_stream,
        ),
        ("configuration_bounds", handshake::configuration_bounds),
        ("invalid_selected_gids", handshake::invalid_selected_gids),
        (
            "lane_without_a_region_is_refused",
            handshake::lane_without_a_region_is_refused,
        ),
        (
            "lane_admission_is_unique_and_atomic",
            handshake::lane_admission_is_unique_and_atomic,
        ),
        (
            "write_lane_admission_is_on_its_read_lanes_link",
            handshake::write_lane_admission_is_on_its_read_lanes_link,
        ),
        (
            "invalid_directory_entries_fail_terminally",
            terminal::invalid_directory_entries_fail_terminally,
        ),
        (
            "invalid_symlink_payloads_fail_terminally",
            terminal::invalid_symlink_payloads_fail_terminally,
        ),
        (
            "invalid_handle_fails_terminally",
            terminal::invalid_handle_fails_terminally,
        ),
        (
            "ambiguous_write_fails_terminally",
            terminal::ambiguous_write_fails_terminally,
        ),
        (
            "rdma_ambiguous_write_ends_the_session",
            terminal::rdma_ambiguous_write_ends_the_session,
        ),
        (
            "malformed_response_fails_terminally",
            terminal::malformed_response_fails_terminally,
        ),
        (
            "tcp_data_loss_does_not_report_server_termination",
            terminal::tcp_data_loss_does_not_report_server_termination,
        ),
        (
            "refused_read_fails_terminally",
            terminal::refused_read_fails_terminally,
        ),
        (
            "rdma_read_past_the_retry_limit_fails_terminally",
            terminal::rdma_read_past_the_retry_limit_fails_terminally,
        ),
        (
            "rdma_write_refusal_keeps_the_session",
            terminal::rdma_write_refusal_keeps_the_session,
        ),
        (
            "tcp_read_ahead_rejects_partial_refills",
            terminal::tcp_read_ahead_rejects_partial_refills,
        ),
        (
            "background_failure_during_drain",
            lifetime::background_failure_during_drain,
        ),
        (
            "worker_owner_lifetime_and_cross_lane_join",
            lifetime::worker_owner_lifetime_and_cross_lane_join,
        ),
        (
            "reader_owns_lane_membership",
            lifetime::reader_owns_lane_membership,
        ),
        ("striped_bank_scheduler", lifetime::striped_bank_scheduler),
        (
            "write_admission_preserves_channel",
            metadata::write_admission_preserves_channel,
        ),
        (
            "read_admission_and_invalid_cells",
            metadata::read_admission_and_invalid_cells,
        ),
        ("lookup_bom_semantics", metadata::lookup_bom_semantics),
        (
            "listing_projection_and_partial_failure",
            metadata::listing_projection_and_partial_failure,
        ),
        (
            "handle_lifecycle_and_accounting",
            metadata::handle_lifecycle_and_accounting,
        ),
        (
            "creation_answers_its_handle",
            metadata::creation_answers_its_handle,
        ),
        (
            "metadata_request_generation_and_refusal",
            metadata::metadata_request_generation_and_refusal,
        ),
        ("changes_poll_protocol", metadata::changes_poll_protocol),
        (
            "invalid_request_paths_do_not_consume_channel",
            metadata::invalid_request_paths_do_not_consume_channel,
        ),
        (
            "tcp_committed_prefix_accounting",
            metadata::tcp_committed_prefix_accounting,
        ),
        (
            "tcp_ranges_report_the_last_committed_attributes",
            metadata::tcp_ranges_report_the_last_committed_attributes,
        ),
        (
            "lookup_spelling_and_case_protocol",
            metadata::lookup_spelling_and_case_protocol,
        ),
        (
            "handle_stat_refreshes_reader_bounds",
            metadata::handle_stat_refreshes_reader_bounds,
        ),
        (
            "damaged_cells_retry_within_the_read",
            cache::damaged_cells_retry_within_the_read,
        ),
        ("cache_keeps_files_apart", cache::cache_keeps_files_apart),
        ("striped_cache_assembly", cache::striped_cache_assembly),
        ("read_ahead_transitions", cache::read_ahead_transitions),
        ("striped_end_of_file_wrap", cache::striped_end_of_file_wrap),
        (
            "tcp_read_ahead_ranges_and_invalidation",
            read_ahead::tcp_read_ahead_ranges_and_invalidation,
        ),
        (
            "tcp_read_ahead_alias_end_of_file",
            read_ahead::tcp_read_ahead_alias_end_of_file,
        ),
        (
            "tcp_read_ahead_interleaved_demand",
            read_ahead::tcp_read_ahead_interleaved_demand,
        ),
        (
            "tcp_read_ahead_abandoned_range_yields",
            read_ahead::tcp_read_ahead_abandoned_range_yields,
        ),
        ("parallel_write_assembly", writes::parallel_write_assembly),
        (
            "a_write_lane_carries_writes_beside_the_read_lane",
            writes::a_write_lane_carries_writes_beside_the_read_lane,
        ),
        (
            "a_write_lane_that_lost_its_control_ends_the_session_as_a_loss",
            writes::a_write_lane_that_lost_its_control_ends_the_session_as_a_loss,
        ),
        (
            "parallel_scattered_write_assembly",
            writes::parallel_scattered_write_assembly,
        ),
        (
            "parallel_write_accounting",
            writes::parallel_write_accounting,
        ),
        (
            "stripe_assembly_and_failure",
            writes::stripe_assembly_and_failure,
        ),
        (
            "lost_lane_link_polls_at_the_handover_pace",
            writes::lost_lane_link_polls_at_the_handover_pace,
        ),
        (
            "an_idle_lane_that_lost_its_link_keeps_a_server_fault_from_ending_the_volume",
            writes::an_idle_lane_that_lost_its_link_keeps_a_server_fault_from_ending_the_volume,
        ),
        (
            "resume_rebuilds_read_lane_family",
            transport::resume_rebuilds_read_lane_family,
        ),
        (
            "metadata_relay_alias_is_refused_before_the_broker",
            transport::metadata_relay_alias_is_refused_before_the_broker,
        ),
        (
            "rebind_replaces_rdma_route_with_tcp",
            transport::rebind_replaces_rdma_route_with_tcp,
        ),
        (
            "attached_lane_reads_through_its_port",
            attach::attached_lane_reads_through_its_port,
        ),
        (
            "attached_lane_writes_through_its_port",
            attach::attached_lane_writes_through_its_port,
        ),
        (
            "attached_stripe_uses_a_link_for_each_lane",
            attach::attached_stripe_uses_a_link_for_each_lane,
        ),
        (
            "attached_lane_loss_resumes_on_a_new_link",
            attach::attached_lane_loss_resumes_on_a_new_link,
        ),
        (
            "resumed_session_admits_its_write_lane_again",
            attach::resumed_session_admits_its_write_lane_again,
        ),
        (
            "stale_link_refuses_the_attach",
            attach::stale_link_refuses_the_attach,
        ),
        (
            "attach_that_is_not_bound_fails_the_handshake",
            attach::attach_that_is_not_bound_fails_the_handshake,
        ),
    ] {
        if !chosen.is_empty() && !chosen.iter().any(|part| name.contains(part.as_str())) {
            continue;
        }
        case();
        *broker::SPY.lock().unwrap() = None;
        // Nothing of the Agent's outlives a case: each link went with its
        // last folder, its queue pair destroyed and its device closed.
        assert!(
            peer::eventually(|| verbs::open_devices() == 0),
            "{name} left a link up"
        );
        println!("reader session {name} ... ok");
        ran += 1;
    }
    if ran == 0 {
        println!("reader session: no case matches {chosen:?}");
    }
    fs::remove_dir_all(&broker::broker().container).unwrap();
}
