import OSLog

/// The one unified-log definition site for the Swift processes and the
/// FSKit extension. Every line carries the product subsystem, so one
/// predicate reads a whole session back from `log show`; the extension's
/// telemetry (`RotorFSTelemetry`) logs under the `fskit` category. Two line
/// sources are outside it, both in the Rust core, which writes through
/// `CoreRust/src/oslog.rs` under the same subsystem, every field public.
/// The link watcher (`CoreRust/src/link_watch.rs`) runs in the extension
/// and in the Agent with no reader or server to hand its lines to: it logs
/// under the `link-watch` category, an ended peer at the default level and
/// a failed start as `.error`. The Agent's relay (`CoreRust/src/relay.rs`)
/// logs one line under the `relay` category, as `.error`, when it stops at
/// a hello it does not pass: the line names the rule that refused the
/// hello, a word from a fixed list, and nothing of the hello.
///
/// Levels: lifecycle is `.notice`, a failure or refusal is `.error`, and
/// chatter is `.debug`. `.info` is not persisted by default and `.fault`
/// triggers diagnostics collection, so neither is used, except that the
/// share server's `native-rdma` lines keep `.info`: the server's read
/// profile, `server_read_profile`, is logged at that level, the `fskit`
/// category's events are `.info` like the extension telemetry's lines
/// beside them (a read answered with a failure its file held is `.error`),
/// and the `tls` category reports its two ownership invariant failures as
/// `.fault`.
///
/// Privacy: paths, mount points, share and peer names, addresses, trust and
/// notification identifiers, fingerprints, signing team identifiers, tokens,
/// credential material, error descriptions, and other free-form text are
/// `.private`; share, connection, event and enumeration UUIDs, enum raw
/// values, event, stage, signal and transport names, counts, sizes,
/// durations, generation, request, lane and interface-index numbers, errnos,
/// error domains and codes, process and user IDs, exit statuses, file and
/// I/O Registry IDs, and local interface and RDMA device names are
/// `.public`. An error is logged as its domain and code, public, beside its
/// description, private. `script/test.sh` refuses a public interpolation
/// whose name says it is one of the private kinds.
enum RotorFSLog {
    static let subsystem = "com.dev7a.RotorFS"

    /// Process lifecycle, inventory, shutdown, and notifications.
    static let agent = Logger(subsystem: subsystem, category: "agent")
    /// Hosted share servers and their authenticated sessions.
    static let share = Logger(subsystem: subsystem, category: "share")
    /// The share server's own lines (RotorFSServerHostConfig.log): the read
    /// profile and RDMA failures, fixed stages and numbers only.
    static let nativeRDMA = Logger(subsystem: subsystem, category: "native-rdma")
    /// Hosted connection sessions.
    static let connection = Logger(
        subsystem: subsystem, category: "connection")
    /// The authenticated TLS channels: connect failures by errno, and the
    /// relay's ownership invariant failures.
    static let tls = Logger(subsystem: subsystem, category: "tls")
    /// RDMA device probe timing and native inventory availability.
    static let rdmaMonitor = Logger(subsystem: subsystem, category: "rdma-monitor")
    /// Connection-health decisions and their probe observation timeline.
    static let connectionHealth = Logger(subsystem: subsystem, category: "connection-health")
    /// The peer-control server and trust reconciliation.
    static let peerControl = Logger(
        subsystem: subsystem, category: "peer-control")
    /// XPC admission and verb refusals.
    static let xpc = Logger(subsystem: subsystem, category: "xpc")
    /// Connection interruptions, ejects, and recovery.
    static let interruption = Logger(
        subsystem: subsystem, category: "interruption")
    /// The app.
    static let host = Logger(subsystem: subsystem, category: "host")
    /// The FSKit extension's mount events.
    static let fskit = Logger(subsystem: subsystem, category: "fskit")
}
