import AppKit

struct DailyStats {
    var latencies: [Int] = []
    var losses = 0, seconds = 0
    var recoveries: [Int] = []
    var errors: [DiagnosticEvent] = []
    init(_ events: [DiagnosticEvent]) {
        var previous: Date?
        var automatic = Set<String>()
        for e in events {
            switch e.event {
            case "probe.accepted":
                guard e.fields["healthy"] == "true" else { previous = nil; errors.append(e); continue }
                if let ms = Int(e.fields["latency_ms"] ?? "") { latencies.append(ms) }
                if let last = previous {
                    let elapsed = Int(e.timestamp.timeIntervalSince(last))
                    if (0...45).contains(elapsed) { seconds += elapsed }
                }
                previous = e.timestamp
            case "connection.lost": losses += 1; previous = nil
            case "app.started", "connection.changed", "network.changed", "pause.started", "system.wake": previous = nil
            case "recovery.started":
                if e.fields["manual"] == "false", let id = e.operation { automatic.insert(id) }
            case "recovery.finished":
                if e.fields["healthy"] == "true", let id = e.operation, automatic.contains(id),
                   let ms = Int(e.fields["duration_ms"] ?? "") { recoveries.append(ms) }
            default: break
            }
            if e.level == "error" && e.event != "probe.endpoint.finished" { errors.append(e) }
        }
        errors = Array(errors.suffix(3).reversed())
    }
    static func reason(_ e: DiagnosticEvent) -> String {
        switch e.event {
        case "happ.access.failed": return "Для списка серверов откройте главное окно Happ."
        case "probe.interface_missing": return "Ожидаю интерфейс подключения. Проверка повторится автоматически."
        case "probe.timeout": return "Проверка заняла слишком много времени"
        case "probe.accepted": return "Трафик через туннель не проходит"
        default: return "Не удалось восстановить VPN"
        }
    }
    var summary: String {
        let duration = String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        let avg = recoveries.isEmpty ? "—" : String(format: "%.1f s", Double(recoveries.reduce(0,+)) / Double(recoveries.count) / 1000)
        let ms = latencies.isEmpty ? "—" : String(latencies.reduce(0,+) / latencies.count) + " ms"
        return L("Связь подтверждена") + "   " + duration + "     ·     " + L("Обрывы") + "   " + String(losses) +
          "\n" + L("Автовосстановления") + "   " + String(recoveries.count) + "     ·     " + L("Среднее время") + "   " + avg +
          "\n" + L("Средняя задержка") + "   " + ms
    }
}

final class LatencyChart: NSView {
    var values: [Int] = [] { didSet { needsDisplay = true } }
    var tint: NSColor = HMStyle.ink { didSet { if tint != oldValue { needsDisplay = true } } }
    override func draw(_ dirtyRect: NSRect) {
        let small = bounds.height < 50
        let left: CGFloat = small ? 4 : 86
        let pad: CGFloat = small ? 4 : 14
        if !small { HMStyle.fill(bounds,HMStyle.surface,16) }
        HMStyle.ink.withAlphaComponent(0.16).setFill()
        for x in stride(from:left,through:bounds.width-pad,by:9) {
            for y in stride(from:bounds.midY.truncatingRemainder(dividingBy:9),through:bounds.height,by:9) {
                NSBezierPath(ovalIn:NSRect(x:x,y:y,width:1.6,height:1.6)).fill()
            }
        }
        guard let peak = values.max(), peak >= 0 else {
            if !small { (L("Событий пока нет.") as NSString).draw(at:NSPoint(x:14,y:40),withAttributes:[.foregroundColor:HMStyle.muted]) }
            return
        }
        if !small {
            ("↑ \(peak) ms" as NSString).draw(at:NSPoint(x:10,y:bounds.midY-8),withAttributes:[.foregroundColor:HMStyle.muted,.font:NSFont.monospacedSystemFont(ofSize:11,weight:.medium)])
        }
        let path = NSBezierPath()
        var gap = true
        for (index, ms) in values.enumerated() {
            if ms < 0 { gap = true; continue }
            let x = left + (bounds.width - left - pad) * CGFloat(index) / CGFloat(max(1, values.count - 1))
            let y = pad + (bounds.height - 2*pad) * CGFloat(ms) / CGFloat(max(1, peak))
            let point = NSPoint(x: x, y: y)
            if gap { path.move(to: point); gap = false } else { path.line(to: point) }
            tint.setFill()
            NSBezierPath(ovalIn: NSRect(x: x-2, y: y-2, width: 4, height: 4)).fill()
        }
        tint.setStroke(); path.lineJoinStyle = .round; path.lineWidth = small ? 1.6 : 2; path.stroke()
    }
}
