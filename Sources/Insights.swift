import AppKit
import IOKit.ps

enum MonitorMode: String, Codable, CaseIterable {
    case speed = "Максимальная скорость", stable = "Стабильность", eco = "Экономичный"
    var period: Double { self == .eco ? 36 : self == .speed ? 12 : 20 }
    static func lowBattery() -> Bool {
        guard let source = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(source)?.takeRetainedValue() as? [CFTypeRef] else { return false }
        for item in list {
            guard let info = IOPSGetPowerSourceDescription(source, item)?.takeUnretainedValue() as? [String:Any],
                  info["Power Source State"] as? String == "Battery Power",
                  let level = info["Current Capacity"] as? Int, let full = info["Max Capacity"] as? Int, full > 0 else { continue }
            return level * 100 <= full * 20
        }
        return false
    }
}

struct QualityBucket: Codable {
    var count = 0, good = 0, total = 0
    var percent: Int { count == 0 ? 0 : Int((Double(good) * 100 / Double(count)).rounded()) }
    var average: Int { good == 0 ? 0 : total / good }
    mutating func add(_ ms: Int?) { count += 1; if let ms { total += ms; good += 1 } }
    mutating func merge(_ other: QualityBucket) { count += other.count; good += other.good; total += other.total }
}
struct MinuteSummary: Codable {
    var all = QualityBucket()
    var countries = [String:QualityBucket]()
    var networks = [String:QualityBucket]()
    var recovered = 0, transient = 0, warnings = 0, observed = 0, confirmed = 0
}
struct HourSummary: Codable {
    var observed: Int?
    var confirmed: Int?
    var minutes: [Int:MinuteSummary]?
    var all = QualityBucket()
    var countries = [String:QualityBucket]()
    var networks = [String:QualityBucket]()
    var recovered = 0, transient = 0, warnings = 0
}
final class Insights {
    private let defaults: UserDefaults
    private(set) var hours: [Int:HourSummary]
    private(set) var samples: [Int] = []
    private var last: (Date,Bool)?
    private var failing = false
    private var warned = false
    var changed: (() -> Void)?
    init(_ defaults: UserDefaults) {
        self.defaults = defaults
        hours = defaults.data(forKey: "aggregate4").flatMap { try? JSONDecoder().decode([Int:HourSummary].self, from: $0) } ?? [:]
        prune()
    }
    func prune() {
        let now = Int(Date().timeIntervalSince1970 / 3600)
        let old = hours.count
        hours = hours.filter { $0.key > now - 28*24 && $0.key <= now }
        if old != hours.count { save() }
    }
    func resetTrend() { last = nil; samples = []; warned = false; failing = false }
    func clear() { hours = [:]; resetTrend(); save() }
    func save() {
        let now = hour
        for key in hours.keys where key < now - 1 && hours[key]?.minutes != nil { hours[key]?.minutes = nil }
        if let data = try? JSONEncoder().encode(hours) { defaults.set(data, forKey: "aggregate4") }
        changed?()
    }
    var hour: Int { Int(Date().timeIntervalSince1970 / 3600) }
    var degrading: Bool {
        guard samples.count >= 8 else { return false }
        let baseline = samples.dropLast(3).sorted()
        let normal = baseline[baseline.count / 2]
        return samples.suffix(3).allSatisfy { $0 > max(normal * 2, normal + 200) }
    }
    func observe(_ ms: Int?, country: String?, scope: UUID, recovering: Bool) {
        let minute = Int(Date().timeIntervalSince1970 / 60)
        let slot = minute / 60
        var row = hours[slot] ?? HourSummary()
        var part = row.minutes?[minute] ?? MinuteSummary()
        let time = Date()
        if let prior = last {
            let seconds = Int(time.timeIntervalSince(prior.0).rounded())
            if (1...45).contains(seconds) {
                part.observed += seconds
                row.observed = (row.observed ?? 0) + seconds
                if prior.1 && ms != nil { part.confirmed += seconds; row.confirmed = (row.confirmed ?? 0) + seconds }
            }
        }
        last = (time, ms != nil)
        row.all.add(ms); part.all.add(ms)
        if row.minutes == nil { row.minutes = [:] }
        let network = String(scope.uuidString.prefix(8))
        part.networks[network,default:QualityBucket()].add(ms)
        if let country, country.count == 2 { part.countries[country,default:QualityBucket()].add(ms); row.countries[country, default: QualityBucket()].add(ms) }
        row.networks[String(scope.uuidString.prefix(8)), default: QualityBucket()].add(ms)
        if let ms {
            if failing && !recovering { row.transient += 1; part.transient += 1 }
            failing = false
            samples = Array((samples + [ms]).suffix(24))
            if degrading && !warned { row.warnings += 1; part.warnings += 1 }
            warned = degrading
        } else { failing = true }
        row.minutes?[minute] = part; hours[slot] = row; save()
    }
    func restored() {
        let minute = Int(Date().timeIntervalSince1970 / 60)
        var row = hours[minute/60] ?? HourSummary()
        if row.minutes == nil { row.minutes = [:] }
        row.minutes?[minute,default:MinuteSummary()].recovered += 1
        row.recovered += 1; hours[minute/60] = row; failing = false; save()
    }
    func report(_ span: Int) -> HourSummary {
        var result = HourSummary()
        let now = hour
        if span == 1 {
            let minute = Int(Date().timeIntervalSince1970 / 60)
            for m in (minute-59)...minute {
                guard let part = hours[m/60]?.minutes?[m] else { continue }
                result.all.merge(part.all)
                result.observed = (result.observed ?? 0) + part.observed
                result.confirmed = (result.confirmed ?? 0) + part.confirmed
                result.recovered += part.recovered; result.transient += part.transient; result.warnings += part.warnings
                for (key,value) in part.countries { result.countries[key, default:QualityBucket()].merge(value) }
                for (key,value) in part.networks { result.networks[key, default:QualityBucket()].merge(value) }
            }
            return result
        }
        for (h, entry) in hours where h > now - span && h <= now {
            result.observed = (result.observed ?? 0) + (entry.observed ?? 0)
            result.confirmed = (result.confirmed ?? 0) + (entry.confirmed ?? 0)
            result.all.merge(entry.all)
            result.recovered += entry.recovered; result.transient += entry.transient; result.warnings += entry.warnings
            for (key,value) in entry.countries { result.countries[key, default:QualityBucket()].merge(value) }
            for (key,value) in entry.networks { result.networks[key, default:QualityBucket()].merge(value) }
        }
        return result
    }
    func series(_ span: Int) -> [Int] {
        let now = hour
        if span == 1 {
            let minute = Int(Date().timeIntervalSince1970 / 60)
            return ((minute-59)...minute).map { hours[$0/60]?.minutes?[$0]?.all.average ?? -1 }
        }
        return ((now-span+1)...now).map { hours[$0]?.all.average ?? -1 }
    }
    func days() -> [Int?] {
        let cal = Calendar.current
        return (0..<28).reversed().map { distance in
            let day = cal.date(byAdding: .day, value: -distance, to: Date())!
            var bucket = QualityBucket()
            for (h,row) in hours where cal.isDate(Date(timeIntervalSince1970: Double(h)*3600), inSameDayAs: day) { bucket.merge(row.all) }
            return bucket.count > 0 ? bucket.percent : nil
        }
    }
}

final class ActivityView: NSView {
    var days: [Int?] = [] { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        for (i,p) in days.enumerated() {
            let color: NSColor = p.map { $0 >= 98 ? .systemGreen : $0 >= 90 ? .systemTeal : $0 >= 70 ? .systemOrange : .systemRed } ?? .quaternaryLabelColor
            color.setFill()
            NSBezierPath(roundedRect: NSRect(x: CGFloat(i)*25, y: 3, width: 21, height: 21), xRadius: 4, yRadius: 4).fill()
        }
    }
}
