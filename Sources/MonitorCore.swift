import Foundation
import SystemConfiguration

struct ServerRule: Codable {
    var country: String? = nil
    var blocked = false
    var favorite = false
}
struct ServerRecord: Codable {
    var successes = 0
    var failures = 0
    var blockedUntil: Date? = nil
}
enum InterfaceTheme: String, Codable, CaseIterable { case system, light, dark }
struct MonitorPreferences: Codable {
    var theme: InterfaceTheme?
    var mode: MonitorMode?
    var batterySaver: Bool?
    var updates: Bool?
    var shortcuts: Bool?
    var automatic = true
    var manualPause = false
    var pauseUntil: Date? = nil
    var excludedCountries = ["RU"]
    var favoriteCountries: [String] = []
    var blockUnknown = false
    var notifications = true
    var notifySuccess = false
    var notificationPermissionRequested = false
    var rules: [String: ServerRule] = [:]
    var records: [String: ServerRecord] = [:]
    var pinned: [String: String] = [:]
    func paused(at now: Date = Date()) -> Bool { manualPause || (pauseUntil.map { $0 > now } ?? false) }
    static func key(_ subscription: String, _ server: String) -> String { subscription + "\u{1F}" + server }
}
struct HistoryEntry: Codable {
    var date: Date
    var message: String
}
final class MonitorStore {
    static let shared = MonitorStore()
    var preferences: MonitorPreferences
    private(set) var history: [HistoryEntry]
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        preferences = defaults.data(forKey: "preferences.v2").flatMap { try? JSONDecoder().decode(MonitorPreferences.self, from: $0) } ?? MonitorPreferences()
        history = defaults.data(forKey: "history.v2").flatMap { try? JSONDecoder().decode([HistoryEntry].self, from: $0) } ?? []
        pruneHistory()
    }
    let defaults: UserDefaults
    func save() { if let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: "preferences.v2") } }
    func pruneHistory(now: Date = Date()) {
        let oldCount = history.count
        history.removeAll { now.timeIntervalSince($0.date) >= DiagnosticLog.retention }
        if oldCount != history.count, let data = try? JSONEncoder().encode(history) { defaults.set(data, forKey: "history.v2") }
    }
    func log(_ message: String) {
        pruneHistory()
        if let last = history.last, last.message == message, Date().timeIntervalSince(last.date) < 120 { return }
        history.append(HistoryEntry(date: Date(), message: message))
        history = Array(history.suffix(100))
        if let data = try? JSONEncoder().encode(history) { defaults.set(data, forKey: "history.v2") }
    }
    func outcome(subscription: String, server: String, success: Bool) {
        let key = MonitorPreferences.key(subscription, server)
        var record = preferences.records[key] ?? ServerRecord()
        if success { record.successes += 1; record.blockedUntil = nil }
        else { record.failures += 1; record.blockedUntil = Date().addingTimeInterval(600) }
        preferences.records[key] = record
        save()
    }
}

private let countryCache = NSCache<NSString, NSString>()
func countryCode(for name: String) -> String? {
    let key = name as NSString
    if let cached = countryCache.object(forKey: key) { return cached.length == 0 ? nil : cached as String }
    let result = inferCountryCode(for: name)
    countryCache.setObject((result ?? "") as NSString, forKey: key)
    return result
}
private let regionCodes = Locale.Region.isoRegions.map(\.identifier).filter { $0.count == 2 }
private let regionMatchers: [(String, NSRegularExpression)] = regionCodes.compactMap { code in
    let labels = ["ru_RU", "en_US"].compactMap { Locale(identifier: $0).localizedString(forRegionCode: code) } + [code]
    let alternatives = labels.map(NSRegularExpression.escapedPattern).joined(separator: "|")
    let pattern = #"(?i)(?<![\p{L}\p{N}])(?:"# + alternatives + #")(?![\p{L}\p{N}])"#
    return (try? NSRegularExpression(pattern: pattern)).map { (code, $0) }
}
private func inferCountryCode(for name: String) -> String? {
    if isRussianServer(name) { return "RU" }
    let scalars = Array(name.unicodeScalars)
    if scalars.count > 1 {
        for index in 0..<(scalars.count - 1) {
            let a = scalars[index].value, b = scalars[index + 1].value
            if (0x1F1E6...0x1F1FF).contains(a) && (0x1F1E6...0x1F1FF).contains(b) {
                let code = String(UnicodeScalar(a - 0x1F1E6 + 65)!) + String(UnicodeScalar(b - 0x1F1E6 + 65)!)
                if regionCodes.contains(code) { return code }
            }
        }
    }
    let range = NSRange(name.startIndex..., in: name)
    for (code, regex) in regionMatchers where regex.firstMatch(in: name, range: range) != nil { return code }
    if name.range(of: #"(?i)(?<![\p{L}])(сша|usa|uk)(?![\p{L}])"#, options: .regularExpression) != nil {
        return name.lowercased().contains("uk") ? "GB" : "US"
    }
    return nil
}
func effectiveCountry(_ name: String, subscription: String, preferences: MonitorPreferences) -> String? {
    if isRussianServer(name) { return "RU" }
    return preferences.rules[MonitorPreferences.key(subscription, name)]?.country ?? countryCode(for: name)
}
func serverAllowed(_ name: String, subscription: String, preferences: MonitorPreferences, now: Date = Date(), checkCooldown: Bool = true) -> Bool {
    selectionExclusion(name, subscription: subscription, preferences: preferences, now: now, checkCooldown: checkCooldown) == nil
}
func selectionExclusion(_ name: String, subscription: String, preferences: MonitorPreferences, now: Date = Date(), checkCooldown: Bool = true) -> String? {
    let key = MonitorPreferences.key(subscription, name)
    let rule = preferences.rules[key] ?? ServerRule()
    let country = effectiveCountry(name, subscription: subscription, preferences: preferences)
    if rule.blocked { return "server_excluded" }
    if let country, preferences.excludedCountries.contains(country) { return "country_excluded" }
    if country == nil && preferences.blockUnknown { return "unknown_country" }
    if checkCooldown, let until = preferences.records[key]?.blockedUntil, until > now { return "cooldown" }
    if let pinned = preferences.pinned[subscription], !pinned.isEmpty, pinned != name { return "other_server_pinned" }
    return nil
}

func rankedServers(samples: [[ServerCandidate]], subscription: String, preferences: MonitorPreferences, penalties: [String: Double] = [:], now: Date = Date()) -> [ServerCandidate] {
    var values: [String: [Int]] = [:]
    for sample in samples {
        for (name, servers) in Dictionary(grouping: sample, by: \.name) {
            if let ping = servers.map(\.ping).min(), ping > 0 { values[name, default: []].append(ping) }
        }
    }
    let minimum = max(1, samples.count / 2 + 1)
    let candidates = values.compactMap { name, pings -> ServerCandidate? in
        guard pings.count >= minimum, serverAllowed(name, subscription: subscription, preferences: preferences, now: now) else { return nil }
        let sorted = pings.sorted()
        return ServerCandidate(name: name, ping: sorted[sorted.count / 2])
    }
    func score(_ server: ServerCandidate) -> Double {
        let key = MonitorPreferences.key(subscription, server.name)
        let record = preferences.records[key] ?? ServerRecord()
        let rate = Double(record.failures) / Double(max(1, record.successes + record.failures))
        let country = effectiveCountry(server.name, subscription: subscription, preferences: preferences)
        let favorite = preferences.rules[key]?.favorite == true || country.map { preferences.favoriteCountries.contains($0) } == true
        if preferences.mode == .speed { return Double(server.ping) * (favorite ? 0.8 : 1) }
        return Double(server.ping) * (1 + rate * 2) * (favorite ? 0.8 : 1) * (penalties[server.name] ?? 1)
    }
    return candidates.sorted {
        let leftCountry = effectiveCountry($0.name, subscription: subscription, preferences: preferences) != nil
        let rightCountry = effectiveCountry($1.name, subscription: subscription, preferences: preferences) != nil
        if leftCountry != rightCountry { return leftCountry }
        return score($0) == score($1) ? $0.name < $1.name : score($0) < score($1)
    }
}
func keepWorkingServer(current: ServerCandidate, best: ServerCandidate, pinned: String?) -> Bool {
    guard pinned == nil || pinned == "" else { return current.name == best.name }
    return current.name == best.name || current.ping - best.ping < max(30, current.ping / 5)
}

struct CommandResult { let code: Int32; let output: String }
func runCommand(_ executable: String, _ arguments: [String], timeout: Double = 10) -> CommandResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
        let work = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: work)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        work.cancel()
        return CommandResult(code: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    } catch { return CommandResult(code: -1, output: "") }
}
struct VPNInfo: Equatable {
    let status: String
    let interface: String?
    let address: String?
    var connected: Bool { status == "Connected" }
}
func parseVPNInfo(_ output: String) -> VPNInfo {
    func capture(_ pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
              let range = Range(match.range(at: 1), in: output) else { return nil }
        return String(output[range])
    }
    return VPNInfo(status: output.components(separatedBy: .newlines).first ?? "Unknown",
                   interface: capture(#"InterfaceName\s*:\s*(utun\d+)"#),
                   address: capture(#"Addresses\s*:\s*<array>\s*\{\s*0\s*:\s*([0-9.]+)"#))
}
// Cache only a unique Happ service. Refresh after configuration changes and use
// the system CLI when the native API cannot identify a complete tunnel.
final class ServiceReader {
    static let shared = ServiceReader()
    private let lock = NSLock()
    private var connection: SCNetworkConnection?
    private var refreshAt = Date.distantPast
    func read() -> VPNInfo? {
        lock.lock(); defer { lock.unlock() }
        if Date() >= refreshAt {
            connection = nil
            let output = runCommand("/usr/sbin/scutil", ["--nc", "list"], timeout: 3).output
            let ids = output.components(separatedBy: .newlines).filter {
                $0.contains("(su.ffg.happ)") && $0.contains("\"Happ\"")
            }.compactMap { $0.split(separator: " ").compactMap { UUID(uuidString: String($0)) }.first }
            if ids.count == 1 {
                connection = SCNetworkConnectionCreateWithServiceID(nil, ids[0].uuidString as CFString, nil, nil)
            }
            refreshAt = Date().addingTimeInterval(120)
        }
        guard let connection, SCNetworkConnectionGetStatus(connection) == .connected,
              let info = SCNetworkConnectionCopyExtendedStatus(connection) as? [String: Any],
              let ip = info["IPv4"] as? [String: Any],
              let name = ip["InterfaceName"] as? String, name.hasPrefix("utun"),
              let address = (ip["Addresses"] as? [String])?.first else { return nil }
        return VPNInfo(status: "Connected", interface: name, address: address)
    }
}
func happStatus() -> VPNInfo {
    if let status = ServiceReader.shared.read() { return status }
    return commandStatus()
}
func commandStatus() -> VPNInfo {
    let result = runCommand("/usr/sbin/scutil", ["--nc", "status", "Happ"], timeout: 5)
    return result.code == 0 ? parseVPNInfo(result.output) : VPNInfo(status: "Unknown", interface: nil, address: nil)
}
struct ProbeResult {
    let healthy: Bool
    let verified: Bool
    let milliseconds: Int?
    let message: String
}
func probeLatency(code: Int32, output: String, expectedAddress: String) -> Int? {
    let parts = output.split(separator: " ").map(String.init)
    guard code == 0, parts.count == 3, parts[0] == "204", parts[2] == expectedAddress,
          let seconds = Double(parts[1]), seconds.isFinite, seconds >= 0, seconds < 60 else { return nil }
    return Int(seconds * 1000)
}
final class TunnelProbe {
    static let endpoints = ["https://www.gstatic.com/generate_204", "https://cp.cloudflare.com/generate_204"]
    static func check(_ vpn: VPNInfo, operation: String? = nil) -> ProbeResult {
        guard vpn.connected, let interface = vpn.interface, interface.range(of: #"^utun[0-9]+$"#, options: .regularExpression) != nil,
              let address = vpn.address else { return ProbeResult(healthy: false, verified: false, milliseconds: nil, message: "Интерфейс туннеля не определён") }
        // Start a backup only if the first request fails or takes over one second.
        let race = ProbeRace()
        func launch(_ index: Int) {
            DispatchQueue.global(qos: .utility).async {
                race.complete(request(index, interface: interface, address: address, operation: operation, race: race))
            }
        }
        launch(0)
        if let result = race.wait(until: .now() + 1, count: 1) { return result }
        launch(1)
        if let result = race.wait(until: .now() + 9, count: 2) { return result }
        return ProbeResult(healthy: false, verified: true, milliseconds: nil, message: "Контрольные HTTPS-запросы через туннель не прошли")
    }
    private static func request(_ index: Int, interface: String, address: String, operation: String?, race: ProbeRace) -> ProbeResult? {
            let url = endpoints[index]
            let started = Date()
            var status = 0, elapsed = 0.0, matched: Int32 = 0
            guard !race.done else { return nil }
            let code = hm_request(url, "if!" + interface, address, &status, &elapsed, &matched, { context in
                guard let context else { return 1 }
                return Unmanaged<ProbeRace>.fromOpaque(context).takeUnretainedValue().done ? 1 : 0
            }, Unmanaged.passUnretained(race).toOpaque())
            if code == 42 && race.done { return nil }
            let passed = validResponse(code: code, status: status, matched: matched == 1, elapsed: elapsed)
            DiagnosticLog.shared.record("probe.endpoint.finished", level: passed ? "info" : "error", operation: operation, fields: ["endpoint": String(index + 1), "error_code": String(code), "http_status": String(format: "%03d", status), "duration_ms": String(Int(Date().timeIntervalSince(started) * 1000)), "healthy": String(passed)])
            guard passed else { return nil }
            return ProbeResult(healthy: true, verified: true, milliseconds: Int(elapsed * 1000), message: "HTTPS через туннель работает")
    }
    static func validResponse(code: Int32, status: Int, matched: Bool, elapsed: Double) -> Bool {
        code == 0 && status == 204 && matched && elapsed.isFinite && elapsed >= 0 && elapsed < 60
    }
}

final class ProbeRace {
    private let lock = NSLock()
    private let signal = DispatchSemaphore(value: 0)
    private var winner: ProbeResult?
    var done: Bool { lock.lock(); defer { lock.unlock() }; return winner != nil }
    private var finished = 0
    func complete(_ result: ProbeResult?) {
        lock.lock()
        if winner == nil { winner = result }
        finished += 1
        lock.unlock()
        signal.signal()
    }
    func wait(until deadline: DispatchTime, count: Int) -> ProbeResult? {
        while true {
            lock.lock()
            let result = winner, done = finished >= count
            lock.unlock()
            if done || result != nil { return result }
            if signal.wait(timeout: deadline) == .timedOut { return nil }
        }
    }
}
