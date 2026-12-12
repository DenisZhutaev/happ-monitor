import AppKit

// Reuse a single noninteractive header while the menu tracks the mouse.
final class MenuHeader: NSView {
    let title = NSTextField(labelWithString: "")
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
        super.init(frame: NSRect(x: 0, y: 0, width: 402, height: 153))
        func place(_ child: NSView, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
            child.frame = NSRect(x: rtl ? bounds.width - x - width : x, y: y, width: width, height: height)
            addSubview(child)
        }
        place(trend, 18, 116, 366, 34)
        place(symbol, 17, 91, 19, 19)
        place(title, 43, 89, 342, 22)
        place(detail, 18, 49, 366, 37)
        place(server, 18, 29, 255, 19)
        place(latency, 280, 29, 104, 19)
        place(timing, 18, 6, 366, 18)
        for label in [title, detail, server, latency, timing] {
            label.baseWritingDirection = rtl ? .rightToLeft : .leftToRight
            label.alignment = rtl ? .right : .left
            label.font = .systemFont(ofSize: 13)
            if label !== detail { label.lineBreakMode = .byTruncatingTail }
        }
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        detail.textColor = .secondaryLabelColor
        detail.maximumNumberOfLines = 2
        timing.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        timing.textColor = .secondaryLabelColor
        latency.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        latency.alignment = rtl ? .left : .right
        for index in 0..<4 {
            let bar = NSView()
            place(bar, 18 + CGFloat(index) * 93, 12, 87, 5)
            bar.wantsLayer = true; bar.layer?.cornerRadius = 2.5
            segments.append(bar)
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    func update(title: String, detail: String, server: String, latency: String, timing: String,
                color: NSColor, icon: String, stage: Int) {
        for (label, text) in [(self.title,title), (self.detail,detail), (self.server,server),
                              (self.latency,latency), (self.timing,timing)] where label.stringValue != text {
            label.stringValue = text; label.toolTip = text
        }
        if lastIcon != icon {
            symbol.image = NSImage(systemSymbolName: icon, accessibilityDescription: title)
            lastIcon = icon
        }
        symbol.contentTintColor = color
        self.timing.isHidden = stage > 0
        for (i, bar) in segments.enumerated() {
            bar.isHidden = stage == 0
            let tint: NSColor = i < stage - 1 ? .systemGreen : i == stage - 1 ? .controlAccentColor : .separatorColor
            bar.layer?.backgroundColor = tint.cgColor
        }
    }
}
