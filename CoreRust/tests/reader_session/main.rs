//! The reader's session over wire peers, run by the reader core through its C
//! interface: its control watch, the terminal report, the resume poll and the
//! outcomes it reports, retirement after the stream's quiescence; the
//! handshake's bounds, device selection, route proof and its deadline, and lane
//! admission (handshake.rs); the terminal classes and the refusals that keep a
//! session (terminal.rs), over a decrypted TCP server for reads and read-ahead
//! among others (tcp.rs); a failure found while draining, a stream job's hold
//! on its owner, cleanup of a lane family and the striped scheduler
//! (lifetime.rs); what the reader refuses before it asks, request IDs and
//! generations, spellings, listings, folder change polls, handles and their
//! accounting (metadata.rs); the RDMA cache, its retries and striped assembly over frames
//! of each file's pattern (cache.rs); TCP read-ahead (read_ahead.rs); and a
//! parallel write's assembly and accounting, and a striped read whose lane
//! fails (writes.rs). Each reader is owned by an Objective-C
//! object this binary defines at run time, whose dealloc destroys the core as
//! the extension's reader does, so the core's stream jobs, watch events and
//! resume polls hold and load a real native owner. A credential broker runs in
//! this process, in a mkdtemp container laid out as the Agent lays out its own;
//! the share server's side of every control channel is a Unix socket this
//! binary serves, plainly, as past the TLS relay, and the RDMA sessions run
//! over made-up verbs whose queue pairs this binary serves too: the route
//! proof, READ, WRITE and their refusals (verbs.rs).
//!
//! The binary defines dispatch_queue_create, dispatch_after_f,
//! dispatch_sync_f, dispatch_source_create,
//! dispatch_source_set_event_handler_f, dispatch_source_cancel, dup, connect,
//! send, close, clock_gettime and librdma's device and resource calls, so
//! the static linker binds the core's calls to these definitions (hooks.rs,
//! verbs.rs). Each libSystem and libdispatch definition forwards to the
//! system's through dlsym(RTLD_NEXT). The queues and watch sources a reader
//! creates are kept for its case to fence, count and hold. A failed session's
//! resume poll runs every twenty milliseconds instead of every two seconds,
//! and the polls scheduled on each resume queue are counted. A case that
//! must see a failed session before its poll rebinds it holds the reader's
//! resume queue until it has. A case can fail one dup, watch for a join or a
//! close, and move one thread's raw clock a minute ahead. A broker exchange
//! runs alone, and the reader's request send returns only once the broker
//! has handled the request, so a report is counted, and its observer has
//! run, before the reader goes on, as the broker's own answer would be.
//! Cases run one after another; any panic, on any thread, aborts the process
//! once it has removed the broker's container and the case directories still
//! there, so a failing case leaves nothing under /private/tmp. Names given as
//! arguments choose the cases whose names contain one of them; arguments
//! that start with '-' are libtest's flags, which cargo passes on, and choose
//! nothing.
use std::fs;

#[allow(dead_code, unused_imports)]
#[path = "../../src/big_endian.rs"]
mod big_endian;
mod broker;
mod cache;
mod core;
mod handshake;
mod hooks;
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
        (
            "watch_installation_failure",
            session::watch_installation_failure as fn(),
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
            "control_watch_rearms_after_send_failure",
            transport::control_watch_rearms_after_send_failure,
        ),
        ("proof_deadline", transport::proof_deadline),
        (
            "lost_link_fences_the_lane",
            transport::lost_link_fences_the_lane,
        ),
        ("configuration_bounds", handshake::configuration_bounds),
        ("invalid_selected_gids", handshake::invalid_selected_gids),
        (
            "selected_device_is_exact_and_unique",
            handshake::selected_device_is_exact_and_unique,
        ),
        ("selected_route_proof", handshake::selected_route_proof),
        (
            "local_rdma_error_does_not_retry",
            handshake::local_rdma_error_does_not_retry,
        ),
        (
            "lane_admission_is_unique_and_atomic",
            handshake::lane_admission_is_unique_and_atomic,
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
            "rdma_ambiguous_write_fails_terminally",
            terminal::rdma_ambiguous_write_fails_terminally,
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
            "read_admission_and_invalid_frames",
            metadata::read_admission_and_invalid_frames,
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
            "damaged_frames_retry_within_the_read",
            cache::damaged_frames_retry_within_the_read,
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
            "rdma_reproof_restarts_the_uplink",
            transport::rdma_reproof_restarts_the_uplink,
        ),
    ] {
        if !chosen.is_empty() && !chosen.iter().any(|part| name.contains(part.as_str())) {
            continue;
        }
        case();
        *broker::SPY.lock().unwrap() = None;
        println!("reader session {name} ... ok");
        ran += 1;
    }
    if ran == 0 {
        println!("reader session: no case matches {chosen:?}");
    }
    fs::remove_dir_all(&broker::broker().container).unwrap();
}
