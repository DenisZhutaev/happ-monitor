import Foundation

func runStabilityTests() -> Int {
    var count = 0
    func check(_ value: @autoclosure () -> Bool, _ message: String) {
        count += 1
        if !value() { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }
    check(measurementSettled(testing: false, sawTesting: false, stableTicks: 4, elapsed: 5), "identical fast pings complete after command acknowledgement and settling")
    check(!measurementSettled(testing: true, sawTesting: true, stableTicks: 8, elapsed: 30), "active measurement never completes")
    check(!measurementSettled(testing: false, sawTesting: false, stableTicks: 8, elapsed: 1), "do not reuse old pings immediately after command")
    check(!measurementSettled(testing: false, sawTesting: true, stableTicks: 0, elapsed: 30), "changing results do not settle")
    check(measurementSettled(testing: false, sawTesting: true, stableTicks: 2, elapsed: 2), "observed finished measurement")
    let vpn = VPNInfo(status: "Connected", interface: "utun9", address: "198.18.0.1")
    let lease = ProbeLease(id: UUID(), generation: 1, vpn: vpn, started: Date())
    check(lease.accepts(id: lease.id, generation: 1, vpn: vpn), "current result accepted")
    check(!lease.accepts(id: UUID(), generation: 1, vpn: vpn), "old callback cannot clear new probe")
    check(!lease.accepts(id: nil, generation: 1, vpn: vpn), "cancelled result rejected")
    check(!lease.accepts(id: lease.id, generation: 2, vpn: vpn), "server change rejects previous result")
    check(!lease.accepts(id: lease.id, generation: 1, vpn: VPNInfo(status: "Connected", interface: "utun9", address: "198.18.0.2")), "address change on same tunnel rejects old result")
    check(!lease.accepts(id: lease.id, generation: 1, vpn: VPNInfo(status: "Disconnected", interface: nil, address: nil)), "disconnected probe rejected")
    let permit = RecoveryPermit()
    permit.set("old"); check(permit.accepts("old"), "current control command allowed")
    permit.set(nil); check(!permit.accepts("old"), "cancelled queued command rejected")
    permit.set("new"); check(!permit.accepts("old") && permit.accepts("new"), "previous recovery cannot control new one")
    var prefs = MonitorPreferences(); let sub = "Test"
    let nodes = [ServerCandidate(name: "Авто", ping: 1), ServerCandidate(name: "Germany", ping: 250), ServerCandidate(name: "Custom", ping: 2), ServerCandidate(name: "Finland", ping: 150), ServerCandidate(name: "Россия", ping: 3)]
    let samples = [nodes, nodes, nodes]
    check(rankedServers(samples: samples, subscription: sub, preferences: prefs).map(\.name) == ["Finland", "Germany", "Авто", "Custom"], "country tier before fallback sorted by latency")
    prefs.rules[MonitorPreferences.key(sub, "Авто")] = ServerRule(favorite: true)
    check(rankedServers(samples: samples, subscription: sub, preferences: prefs).first?.name == "Finland", "generic favorite does not override country tier")
    prefs.excludedCountries += ["FI", "DE"]
    check(rankedServers(samples: samples, subscription: sub, preferences: prefs).map(\.name) == ["Авто", "Custom"], "fallback available when countries excluded")
    prefs.blockUnknown = true
    check(rankedServers(samples: samples, subscription: sub, preferences: prefs).isEmpty, "unknown block respected for fallback")
    prefs.blockUnknown = false; prefs.excludedCountries = ["RU"]; prefs.pinned[sub] = "Авто"
    check(rankedServers(samples: samples, subscription: sub, preferences: prefs).map(\.name) == ["Авто"], "explicit pin respected")
    prefs.pinned = [:]; prefs.rules[MonitorPreferences.key(sub, "Custom")] = ServerRule(country: "NL")
    check(rankedServers(samples: samples, subscription: sub, preferences: prefs).first?.name == "Custom", "manual country participates in first tier")
    prefs.records[MonitorPreferences.key(sub, "Custom")] = ServerRecord(blockedUntil: Date().addingTimeInterval(600))
    check(rankedServers(samples: samples, subscription: sub, preferences: prefs).first?.name == "Finland", "failed country server cooldown respected")
    var backoff = RecoveryBackoff()
    for expected in [120.0, 240, 480, 900, 900] {
        backoff.finished(success: false); check(backoff.delay == expected, "failed recoveries back off rather than loop")
    }
    backoff.finished(success: true); check(backoff.delay == 60 && backoff.failures == 0, "successful connection resets failure backoff")
    let now = Date()
    check(!automaticRecoveryReady(connected: true, failures: 1, connectedSince: now.addingTimeInterval(-100), settlingUntil: .distantPast, nextAttempt: .distantPast, now: now), "one failed probe cannot switch server")
    check(!automaticRecoveryReady(connected: true, failures: 2, connectedSince: now.addingTimeInterval(-10), settlingUntil: .distantPast, nextAttempt: .distantPast, now: now), "new connection gets time to settle")
    check(automaticRecoveryReady(connected: true, failures: 2, connectedSince: now.addingTimeInterval(-31), settlingUntil: .distantPast, nextAttempt: .distantPast, now: now), "confirmed outage permits recovery")
    check(!automaticRecoveryReady(connected: false, failures: 0, connectedSince: nil, settlingUntil: now.addingTimeInterval(8), nextAttempt: .distantPast, now: now), "network change grace period")
    check(!automaticRecoveryReady(connected: false, failures: 0, connectedSince: nil, settlingUntil: .distantPast, nextAttempt: now.addingTimeInterval(120), now: now), "failure backoff respected while disconnected")
    return count
}
