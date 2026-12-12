import Foundation

// Persist only compact, expiring per-network summaries.
struct RecentServers {
    struct Sample: Codable {
        let at: Date
        let ms: Int?
        let dropped: Bool
    }
    struct Entry: Codable {
        let server: ServerCandidate
        var samples: [Sample]
        var date: Date { samples.last(where: { $0.ms != nil })?.at ?? .distantPast }
        var successes: Int { samples.filter { $0.ms != nil }.count }
        var failures: Int { samples.count - successes }
        var drops: Int { samples.filter(\.dropped).count }
        var latency: Double {
            let recent = samples.compactMap(\.ms).suffix(20).sorted()
            return recent.isEmpty ? 0 : Double(recent[recent.count / 2])
        }
        var penalty: Double {
            // Give a new server time to establish a track record. Bound the impact of outages.
            let failed = Double(failures) / Double(samples.count + 3)
            return 1 + min(3, 3 * failed + Double(drops) * 0.25)
        }
        var cost: Double { latency * penalty }
        var description: String {
            let percent = Int((Double(successes) * 100 / Double(max(1, samples.count))).rounded())
            return "\(server.name)   ·   \(Int(latency)) ms   ·   \(percent)%   ·   \(L("Обрывы")) \(drops)"
        }
    }
    private var networks: [UUID: [String: [Entry]]] = [:]
    func persist(_ defaults: UserDefaults = .standard) {
        let compact = networks.mapValues { subscriptions in subscriptions.mapValues { entries in
            entries.map { Entry(server: $0.server, samples: Array($0.samples.suffix(30))) }
        }}
        if let bytes = try? JSONEncoder().encode(compact) { defaults.set(bytes, forKey: "recent4") }
    }
    static func restore(_ defaults: UserDefaults = .standard) -> RecentServers {
        var memory = RecentServers()
        if let data = defaults.data(forKey: "recent4"), let value = try? JSONDecoder().decode([UUID:[String:[Entry]]].self, from: data) {
            memory.networks = value
            memory.prune()
        }
        return memory
    }
    mutating func record(scope: UUID, sub: String, server: ServerCandidate, latency: Int?, dropped: Bool = false, now: Date = Date()) {
        if networks[scope] == nil && networks.count >= 16 { networks.removeAll() }
        var entries = recent(scope: scope, sub: sub, now: now)
        let old = entries.first { $0.server.name == server.name }
        guard old != nil || latency != nil else { return }
        entries.removeAll { $0.server.name == server.name }
        var observations = old?.samples ?? []
        observations.append(Sample(at: now, ms: latency, dropped: dropped))
        let entry = Entry(server: server, samples: Array(observations.suffix(6000)))
        entries.append(entry)
        networks[scope, default: [:]][sub] = Array(entries.sorted { $0.date > $1.date }.prefix(5))
    }
    func recent(scope: UUID, sub: String, now: Date = Date()) -> [Entry] {
        (networks[scope]?[sub] ?? []).compactMap { entry in
            guard now.timeIntervalSince(entry.date) < 86400 else { return nil }
            guard let first = entry.samples.first, now.timeIntervalSince(first.at) >= 86400 else { return entry }
            return Entry(server: entry.server, samples: entry.samples.filter { now.timeIntervalSince($0.at) < 86400 })
        }
    }
    func penalties(scope: UUID, sub: String) -> [String: Double] {
        Dictionary(uniqueKeysWithValues: recent(scope: scope, sub: sub).map { ($0.server.name, $0.penalty) })
    }
    mutating func prune() {
        for scope in networks.keys {
            for sub in networks[scope]!.keys {
                let fresh = recent(scope: scope, sub: sub)
                if fresh.isEmpty { networks[scope]?.removeValue(forKey: sub) } else { networks[scope]?[sub] = fresh }
            }
        }
    }
    func shortlist(scope: UUID, snapshot: HappSnapshot, preferences: MonitorPreferences, skip: String?) -> [ServerCandidate] {
        let sub = snapshot.subscription
        let allowed = snapshot.servers.filter { serverAllowed($0.name, subscription: sub, preferences: preferences) }
        let hasCountry = allowed.contains { effectiveCountry($0.name, subscription: sub, preferences: preferences) != nil }
        let entries = recent(scope: scope, sub: sub).filter { entry in
            let name = entry.server.name
            return name != skip && allowed.contains { $0.name == name } &&
                (!hasCountry || effectiveCountry(name, subscription: sub, preferences: preferences) != nil)
        }
        guard let last = entries.first else { return [] }
        if last.penalty > 1.5 { return entries.sorted { $0.cost < $1.cost }.map(\.server) }
        return [last.server] + entries.dropFirst().sorted { $0.cost < $1.cost }.map(\.server)
    }
}
