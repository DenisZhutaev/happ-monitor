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
    var history = RecentServers()
    let scope = UUID()
    let snapshot = HappSnapshot(subscription: sub, selected: nil, servers: nodes, candidates: nodes, testing: false)
    for (i,node) in nodes.enumerated() {
        history.record(scope: scope, sub: sub, server: node, latency: node.ping, now: now.addingTimeInterval(Double(i)-10))
    }
    history.prune()
    let normal = MonitorPreferences()
    check(history.shortlist(scope: scope, snapshot: snapshot, preferences: normal, skip: nil).map(\.name) == ["Finland","Germany"], "safe recent country list")
    check(history.shortlist(scope: UUID(), snapshot: snapshot, preferences: normal, skip: nil).isEmpty, "no cross-network cache")
    check(history.shortlist(scope: scope, snapshot: snapshot, preferences: normal, skip: "Finland").first?.name == "Germany", "skip broken active server")
    check(history.recent(scope: scope, sub: sub, now: now.addingTimeInterval(86400)).isEmpty, "expire recent")
    var pinned = normal; pinned.pinned[sub] = "Germany"
    check(history.shortlist(scope: scope, snapshot: snapshot, preferences: pinned, skip: nil).map(\.name) == ["Germany"], "respect pin")
    let race = ProbeRace()
    race.complete(nil)
    check(race.wait(until: .now(), count: 1) == nil, "first failure allows backup")
    race.complete(ProbeResult(healthy: true, verified: true, milliseconds: 42, message: "ok"))
    check(race.wait(until: .now(), count: 2)?.milliseconds == 42, "first confirmed result")
    let stats = DailyStats([0,20,900,923].map { DiagnosticEvent(timestamp: now.addingTimeInterval(Double($0)), level: "info", event: "probe.accepted", operation: nil, fields: ["healthy":"true","latency_ms":"75"]) })
    check(stats.seconds == 43 && stats.latencies.count == 4, "exclude unobserved gaps")
    check(TunnelProbe.validResponse(code: 0, status: 204, matched: true, elapsed: 0.1), "native success")
    check(!TunnelProbe.validResponse(code: 0, status: 204, matched: false, elapsed: 0.1), "reject other route")
    check(!TunnelProbe.validResponse(code: 28, status: 204, matched: true, elapsed: 4), "reject timed out response")
    check(!TunnelProbe.validResponse(code: 0, status: 200, matched: true, elapsed: 0.1), "reject captive portal")
    check(!TunnelProbe.validResponse(code: 0, status: 204, matched: true, elapsed: .nan), "reject invalid timing")
    let faster = ServerCandidate(name: "Germany", ping: 48)
    let steady = ServerCandidate(name: "Finland", ping: 65)
    var memory = RecentServers()
    for server in [faster, steady] {
        memory.record(scope: scope, sub: sub, server: server, latency: server.ping, now: now.addingTimeInterval(-120))
    }
    memory.record(scope: scope, sub: sub, server: faster, latency: nil, dropped: true, now: now.addingTimeInterval(-60))
    let weights = memory.penalties(scope: scope, sub: sub)
    let order = rankedServers(samples: [[faster, steady, nodes[0]]], subscription: sub, preferences: normal, penalties: weights)
    check(order.map(\.name) == ["Finland", "Germany", "Авто"], "reliability within country tier")
    check(memory.penalties(scope: UUID(), sub: sub).isEmpty, "no cross-network weight")
    check(memory.penalties(scope: scope, sub: "other").isEmpty, "no cross-subscription weight")
    memory.record(scope: scope, sub: sub, server: faster, latency: 49, now: now)
    let nextDay = memory.recent(scope: scope, sub: sub, now: now.addingTimeInterval(86399))
    check(nextDay.count == 1 && nextDay.first?.drops == 0 && nextDay.first?.successes == 1, "expire individual samples of active server")
    for n in 1...8 { memory.record(scope: scope, sub: sub, server: ServerCandidate(name: "S" + String(n), ping: n), latency: n) }
    check(memory.recent(scope: scope, sub: sub).count == 5, "five entries per network and subscription")
    let id = "HM4.Tests." + UUID().uuidString
    let isolated = UserDefaults(suiteName:id)!
    defer { isolated.removePersistentDomain(forName:id) }
    memory.persist(isolated)
    check(RecentServers.restore(isolated).recent(scope:scope,sub:sub).count == 5, "restart remembers last servers")
    let insight = Insights(isolated)
    for x in [80,81,75,82,90,600,650,700] { insight.observe(x,country:"FI",scope:scope,recovering:false) }
    check(insight.degrading && insight.report(24).warnings == 1, "sustained latency warning")
    insight.observe(nil,country:"FI",scope:scope,recovering:false)
    insight.observe(74,country:"FI",scope:scope,recovering:false)
    insight.restored()
    let persisted = Insights(isolated)
    let week = persisted.report(168)
    check(week.transient == 1 && week.recovered == 1, "transient and restored counts separate")
    check(week.countries["FI"]?.percent == 90 && week.networks.count == 1, "network and country aggregation")
    check(persisted.series(1).count == 60 && persisted.series(24).count == 24 && persisted.series(168).count == 168, "time ranges")
    check(persisted.days().count == 28, "four week calendar")
    persisted.clear(); check(Insights(isolated).report(24).all.count == 0, "clear aggregates")
    var old = MonitorPreferences(); old.automatic = false; old.manualPause = true
    old.rules["test"] = ServerRule(favorite:true)
    let bytes = try! JSONEncoder().encode(old)
    check((try? JSONDecoder().decode(MonitorPreferences.self,from:bytes))?.automatic == false, "3.5 migration preserves choices")
    let exported = try! JSONEncoder().encode(PortableSettings(old))
    let imported = try! PortableSettings.parse(exported,current:normal).0
    check(!imported.manualPause && !imported.automatic && imported.rules["test"]?.favorite == true, "portable choices exclude pause")
    check((try? PortableSettings.parse(Data("{}".utf8),current:normal)) == nil, "invalid config rejected")
    check(ReleaseCheck.components("v4.0.1") == [4,0,1] && ReleaseCheck.components("4.0") == [4,0,0], "version normalization")
    check(ReleaseCheck.components("v4.0.0-rc") == nil && ReleaseCheck.components("../4") == nil, "reject malformed tags")
    check(HappLabels.matches("Select server","Выбрать сервер") && !HappLabels.matches("Delete","Выбрать сервер"), "Happ labels")
    check(race.done, "losing probe can abort")
    return count
}
