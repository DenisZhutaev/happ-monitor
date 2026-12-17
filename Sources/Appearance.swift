import AppKit

enum HMStyle {
    static func neutral(_ light: CGFloat, _ dark: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            let night = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(white: night ? dark : light, alpha: 1)
        }
    }
    static let paper = neutral(0.992, 0.08)
    static let surface = neutral(0.946, 0.14)
    static let ink = neutral(0.09, 0.965)
    static let muted = neutral(0.34, 0.73)
    static func fill(_ rect: NSRect, _ color: NSColor, _ radius: CGFloat) {
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
    }
}

final class SettingsCanvas: NSView {
    override func draw(_ dirtyRect: NSRect) {
        HMStyle.paper.setFill()
        dirtyRect.fill()
    }
}

final class SectionRail: NSView {
    override var isFlipped: Bool { true }
    var buttons = [NSButton]()
    func select(_ index: Int) {
        for button in buttons {
            let chosen = button.tag == index
            button.state = chosen ? .on : .off
            button.contentTintColor = chosen ? HMStyle.paper : HMStyle.ink
            button.attributedTitle = NSAttributedString(string: button.title, attributes: [
                .font: NSFont.systemFont(ofSize: 14, weight: chosen ? .semibold : .regular),
                .foregroundColor: chosen ? HMStyle.paper : HMStyle.ink
            ])
            button.setAccessibilitySelected(chosen)
        }
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        HMStyle.fill(bounds, HMStyle.surface, 0)
        let x: CGFloat = UIStrings.rtl ? bounds.width - 81 : 22
        let dots = ["100010001","100011011","111110101","100010001","100010001"]
        for (row,line) in dots.enumerated() {
            for (i,dot) in line.enumerated() where dot == "1" {
                HMStyle.fill(NSRect(x:x+CGFloat(i)*7,y:27+CGFloat(row)*7,width:5.5,height:5.5),HMStyle.ink,3)
            }
        }
        let version = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? ""
        let stamp = ("HAPP MONITOR" + (version.isEmpty ? "" : "  /  " + version)) as NSString
        let attrs: [NSAttributedString.Key:Any] = [.font:NSFont.monospacedSystemFont(ofSize:11,weight:.medium), .foregroundColor:HMStyle.muted]
        stamp.draw(at:NSPoint(x:UIStrings.rtl ? bounds.width-22-stamp.size(withAttributes:attrs).width : 22,y:74),withAttributes:attrs)
        if let active = buttons.first(where: { $0.state == .on }) {
            HMStyle.fill(active.frame.insetBy(dx:-10,dy:-3), HMStyle.ink, 19)
        }
    }
}

extension InterfaceTheme {
    var label: String {
        switch self {
        case .system: return "Как в системе"
        case .light: return "Светлая"
        case .dark: return "Тёмная"
        }
    }
    var appearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

extension NSMenu {
    func applyAppearance(_ value: NSAppearance?) {
        appearance = value
        for item in items {
            if item.image != nil {
                #if compiler(>=6.4)
                if #available(macOS 27.0, *) {
                    item.preferredImageVisibility = .visible
                }
                #endif
            }
            item.submenu?.applyAppearance(value)
        }
    }
}
