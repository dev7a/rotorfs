import Foundation
import OSLog
import RotorFSCore

/// The Agent's in-process RDMA device enumeration through librdma, installed
/// as `TLRDMADeviceEnumeration`'s enumerator at startup. A child the Agent
/// spawned would hold no RDMA entitlement once the Agent is sandboxed.
enum RotorFSRDMADevices {
    private static let nameBytes = 64
    private static let capacity = 16

    // The worker's start and completion beside the time its thread was
    // started tell a host that stopped running the thread (it ran late, or
    // ran in milliseconds and was read late) from a wedged device (it ran
    // on time and did not return). A stale or timed-out outcome carries
    // that timeline, and a worker event after a caller gave up is a
    // notice; a healthy enumeration's events stay debug traces.
    static let diagnostic: TLRDMADeviceEnumeration.DiagnosticHandler = { event in
        switch event.kind {
        case .requested, .workerStarted, .workerCompleted:
            let level: OSLogType =
                event.callerGaveUp && event.kind != .requested ? .default : .debug
            RotorFSLog.rdmaMonitor.log(level: level,
                "rdma_enumeration event=\(event.kind.rawValue, privacy: .public) enumeration=\(event.enumerationID.uuidString, privacy: .public) requested_ns=\(event.requestedAtNanoseconds ?? 0) queued_ns=\(event.queuedAtNanoseconds) worker_started_ns=\(event.workerStartedAtNanoseconds ?? 0) worker_completed_ns=\(event.workerCompletedAtNanoseconds ?? 0) observed_ns=\(event.observedAtNanoseconds) caller_gave_up=\(event.callerGaveUp)")
        case .available, .unavailable, .stale, .cancelled, .timeout:
            let withinMonitoringAge = TLConnectionRelayInterruptionPolicy.successfulRDMAProbeIsFresh(
                startedAtNanoseconds: event.queuedAtNanoseconds,
                observedAtNanoseconds: event.observedAtNanoseconds)
            // Cancellation is a caller ending its wait, not an inventory
            // failure. A successful but late sample still needs evidence.
            let level: OSLogType = event.kind == .cancelled ||
                (event.kind == .available && withinMonitoringAge) ? .debug : .error
            RotorFSLog.rdmaMonitor.log(level: level,
                "rdma_enumeration event=\(event.kind.rawValue, privacy: .public) enumeration=\(event.enumerationID.uuidString, privacy: .public) requested_ns=\(event.requestedAtNanoseconds ?? 0) queued_ns=\(event.queuedAtNanoseconds) worker_started_ns=\(event.workerStartedAtNanoseconds ?? 0) worker_completed_ns=\(event.workerCompletedAtNanoseconds ?? 0) observed_ns=\(event.observedAtNanoseconds) host_gap_ns=\(event.hostGapNanoseconds ?? 0) device_count=\(event.deviceCount ?? -1) within_monitoring_age=\(withinMonitoringAge)")
        }
    }

    /// The names of the Thunderbolt RDMA devices whose port is active, or
    /// nil when the device list cannot be read.
    static let activeThunderbolt: TLRDMADeviceEnumeration.Enumerator = {
        var names = [CChar](repeating: 0, count: nameBytes * capacity)
        let count = names.withUnsafeMutableBufferPointer { buffer in
            TLActiveThunderboltRDMADevices(
                buffer.baseAddress, nameBytes, Int32(capacity))
        }
        guard count >= 0 else {
            let failure = errno
            RotorFSLog.rdmaMonitor.error("rdma_inventory_failed errno=\(failure)")
            return nil
        }
        return names.withUnsafeBufferPointer { buffer in
            (0..<Int(count)).map {
                String(cString: buffer.baseAddress! + $0 * nameBytes)
            }
        }
    }
}
