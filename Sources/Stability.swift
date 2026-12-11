import Foundation

func startMonitorTimer(interval: TimeInterval = 1, tick: @escaping () -> Void) -> Timer {
    let timer = Timer(timeInterval: interval, repeats: true) { _ in tick() }
    RunLoop.main.add(timer, forMode: .common)
    return timer
}

/// A fast Happ measurement can finish between polls and return exactly the same pings.
/// A successful command acknowledgement followed by settled, idle observations is sufficient.
func measurementSettled(testing: Bool, sawTesting: Bool, stableTicks: Int, elapsed: TimeInterval) -> Bool {
    !testing && stableTicks >= 2 && elapsed >= (sawTesting ? 2 : 5)
}

struct ProbeLease {
    let id: UUID
    let generation: Int
    let vpn: VPNInfo
    let started: Date
    func accepts(id: UUID?, generation: Int, vpn: VPNInfo) -> Bool {
        self.id == id && self.generation == generation && self.vpn == vpn && vpn.connected
    }
}

/// Cancels queued UI commands before they reach Happ. AX actions already executing cannot be recalled.
final class RecoveryPermit {
    private let lock = NSLock()
    private var current: String?
    func set(_ id: String?) { lock.lock(); defer { lock.unlock() }; current = id }
    func accepts(_ id: String?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return id != nil && id == current
    }
}

struct RecoveryBackoff {
    private(set) var failures = 0
    mutating func finished(success: Bool) { failures = success ? 0 : min(4, failures + 1) }
    var delay: TimeInterval { failures == 0 ? 60 : min(900, 120 * pow(2, Double(failures - 1))) }
}

func automaticRecoveryReady(connected: Bool, failures: Int, connectedSince: Date?, settlingUntil: Date,
                            nextAttempt: Date, now: Date = Date()) -> Bool {
    guard now >= settlingUntil, now >= nextAttempt else { return false }
    guard connected else { return true }
    return failures >= 2 && connectedSince.map { now.timeIntervalSince($0) >= 30 } == true
}
