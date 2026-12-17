import AppKit

// Reuse a single noninteractive header while the menu tracks the mouse.
final class MenuHeader: NSView {
    let title = NSTextField(wrappingLabelWithString: "")
    let detail = NSTextField(wrappingLabelWithString: "")
    let server = NSTextField(labelWithString: "")
    let latency = NSTextField(labelWithString: "")
    let timing = NSTextField(labelWithString: "")
    let trend = LatencyChart()
    private var lastIcon = ""
    private let symbol = NSImageView()
    private var segments: [NSView] = []
    private let rtl = UIStrings.rtl
    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 412, height: 164))
        func place(_ child: NSView, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
            child.frame = NSRect(x: rtl ? bounds.width - x - width : x, y: y, width: width, height: height)
            addSubview(child)
        }
        place(symbol, 22, 125, 21, 21)
        place(title, 48, 122, 346, 25)
        place(detail, 21, 83, 370, 36)
        place(server, 21, 59, 232, 21)
        place(latency, 254, 59, 137, 22)
        place(trend, 21, 31, 370, 26)
        place(timing, 21, 11, 370, 18)
        for label in [title, detail, server, latency, timing] {
            label.baseWritingDirection = rtl ? .rightToLeft : .leftToRight
            label.alignment = rtl ? .right : .left
            label.font = .systemFont(ofSize: 13)
            if label !== detail && label !== title { label.lineBreakMode = .byTruncatingTail }
        }
        title.maximumNumberOfLines = 2
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        detail.textColor = HMStyle.muted
        server.font = .systemFont(ofSize: 14,weight:.medium)
        detail.maximumNumberOfLines = 2
        timing.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        timing.textColor = HMStyle.muted
        latency.font = .monospacedSystemFont(ofSize: 14, weight: .medium)
        latency.alignment = rtl ? .left : .right
        for index in 0..<4 {
            let bar = NSView()
            place(bar, 22 + CGFloat(index) * 93, 15, 87, 6)
            bar.wantsLayer = true; bar.layer?.cornerRadius = 2.5
            segments.append(bar)
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        HMStyle.fill(bounds.insetBy(dx:7,dy:4),HMStyle.surface,18)
    }
    required init?(coder: NSCoder) { fatalError() }
    func update(title: String, detail: String, server: String, latency: String, timing: String,
                color: NSColor, icon: String, stage: Int) {
        for (label, text) in [(self.title,title), (self.detail,detail), (self.server,server),
                              (self.latency,latency), (self.timing,timing)] where label.stringValue != text {
            label.stringValue = text; label.toolTip = text
        }
        let wide = (title as NSString).size(withAttributes:[.font:self.title.font!]).width > self.title.frame.width - 5
        self.title.frame.size.height = wide ? 41 : 24
        self.title.frame.origin.y = wide ? 114 : 124
        self.detail.frame.origin.y = wide ? 80 : 85
        if lastIcon != icon {
            symbol.image = NSImage(systemSymbolName: icon, accessibilityDescription: title)
            lastIcon = icon
        }
        symbol.contentTintColor = color
        trend.tint = color
        let empty = trend.isHidden
        self.server.frame.origin.y = empty ? 44 : 58
        self.latency.frame.origin.y = empty ? 44 : 58
        self.title.textColor = HMStyle.ink
        self.server.textColor = HMStyle.ink
        self.latency.textColor = HMStyle.ink
        self.timing.isHidden = stage > 0
        for (i, bar) in segments.enumerated() {
            bar.isHidden = stage == 0
            let tint: NSColor = i < stage - 1 ? .systemGreen : i == stage - 1 ? .controlAccentColor : .separatorColor
            bar.layer?.backgroundColor = tint.cgColor
        }
    }
}
