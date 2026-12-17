import AppKit
import ApplicationServices

private final class TopOriginView: NSView {
    override var isFlipped: Bool { true }
    override init(frame frameRect: NSRect) { super.init(frame: frameRect); setAccessibilityElement(true); setAccessibilityRole(.group) }
    required init?(coder: NSCoder) { super.init(coder: coder); setAccessibilityElement(true); setAccessibilityRole(.group) }
    override func accessibilityChildren() -> [Any]? { subviews }
}
final class SettingsWindow: NSObject, NSWindowDelegate, NSSearchFieldDelegate, NSTabViewDelegate {
    private var window: NSWindow?
    private var tabs: NSTabView!
    private var rail = SectionRail()
    private func setUpSections(in content: NSView) {
        rail = SectionRail()
        content.addSubview(rail)
        let names = ["slider.horizontal.3","globe","server.rack","clock","character.bubble","stethoscope","chart.bar"]
        for (i,item) in tabs.tabViewItems.enumerated() {
            let button = NSButton(title:UIStrings.rtl ? item.label + "  " : "  " + item.label, target:self, action:#selector(openSection(_:)))
            button.setButtonType(.pushOnPushOff)
            button.isBordered = false
            button.focusRingType = .exterior
            button.alignment = UIStrings.rtl ? .right : .left
            button.image = NSImage(systemSymbolName:names[i],accessibilityDescription:nil)
            button.imagePosition = UIStrings.rtl ? .imageRight : .imageLeft
            button.tag = i
            button.setAccessibilityLabel(item.label)
            button.frame = NSRect(x:24,y:122+i*45,width:156,height:32)
            rail.addSubview(button)
            rail.buttons.append(button)
        }
        rail.select(tabs.indexOfTabViewItem(tabs.selectedTabViewItem!))
        layoutSections(content)
    }
    @objc private func openSection(_ button: NSButton) {
        tabs.selectTabViewItem(at:button.tag)
        rail.select(button.tag)
    }
    func windowDidResize(_ notification: Notification) {
        if let content = window?.contentView, tabs != nil { layoutSections(content) }
    }
    private func layoutSections(_ content: NSView) {
        let width = content.bounds.width, height = content.bounds.height
        let compact = width < 990
        rail.isHidden = compact
        rail.frame = NSRect(x:UIStrings.rtl ? width-204 : 0,y:0,width:204,height:height)
        let kind: NSTabView.TabType = compact ? .topTabsBezelBorder : .noTabsNoBorder
        if tabs.tabViewType != kind { tabs.tabViewType = kind }
        if compact {
            tabs.frame = content.bounds.insetBy(dx:12,dy:10)
        } else {
            let x = (width-204-750)/2 + (UIStrings.rtl ? 0 : 204)
            tabs.frame = NSRect(x:x,y:16,width:750,height:height-32)
        }
    }
    private var callbacks: [ObjectIdentifier: () -> Void] = [:]
    private let store: MonitorStore
    private var displayModes: [MonitorMode] {
        UIStrings.rtl ? Array(MonitorMode.allCases.reversed()) : MonitorMode.allCases
    }
    private weak var modeControl: NSSegmentedControl?
    var onThemeChange: (() -> Void)?
    var onModeChange: (() -> Void)?
    func refreshMode() {
        modeControl?.selectedSegment = displayModes.firstIndex(of:store.preferences.mode ?? .stable) ?? 1
    }
    var onChange: (() -> Void)?
    var onRequestNotifications: (() -> Void)?
    var onPause: ((Int) -> Void)?
    var onResume: (() -> Void)?
    var onLanguageChange: (() -> Void)?
    var onRequestControl: (() -> Void)?
    var onOpenHapp: (() -> Void)?
    private var diagnosticText: NSTextView?
    private var permissionLabel: NSTextField?
    private var serviceLabel: NSTextField?
    var connectionStatus: (() -> String)?
    var diagnosticSummary: (() -> String)?
    var onRepair: (() -> Void)?
    private var diagnosisLabel: NSTextField?
    private var errorsOnly = false
    private var savedSubscription: String?
    private var savedServers: [ServerCandidate] = []
    private var refreshTimer: Timer?
    private var countryLocale: Locale { UIStrings.locale }
    private var countrySearch: NSSearchField?
    private var countryScroll: NSScrollView?
    private var mirroredViews = Set<ObjectIdentifier>()
    private var countryCallbackKeys: [ObjectIdentifier] = []
    private var successNotificationControl: NSButton?
    private var failureNotificationControl: NSButton?
    func refreshNotificationControls() {
        failureNotificationControl?.state = store.preferences.notifications ? .on : .off
        successNotificationControl?.isEnabled = store.preferences.notifications
    }
    init(store: MonitorStore) { self.store = store }
    private var countries: [String] { Locale.Region.isoRegions.map(\.identifier).filter { $0.count == 2 }.sorted {
        (countryLocale.localizedString(forRegionCode: $0) ?? $0) < (countryLocale.localizedString(forRegionCode: $1) ?? $1)
    } }
    private func countryTitle(_ code: String) -> String { "\(countryLocale.localizedString(forRegionCode: code) ?? code) (\(code))" }
    private func label(_ text: String, x: CGFloat = 12, y: CGFloat, width: CGFloat = 700, localized: Bool = true) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: localized ? L(text) : text)
        label.frame = NSRect(x: x, y: y, width: width, height: 36)
        label.font = .systemFont(ofSize: 13)
        return label
    }
    private func checkbox(_ title: String, checked: Bool, x: CGFloat, y: CGFloat, width: CGFloat = 130, callback: @escaping (Bool) -> Void) -> NSButton {
        let button = NSButton(checkboxWithTitle: L(title), target: self, action: #selector(invoke(_:)))
        button.frame = NSRect(x: x, y: y, width: width, height: 26)
        button.state = checked ? .on : .off
        callbacks[ObjectIdentifier(button)] = { [weak button] in if let button { callback(button.state == .on) } }
        return button
    }
    @objc private func invoke(_ sender: NSControl) { callbacks[ObjectIdentifier(sender)]?() }
    private func changed() { store.save(); onChange?() }
    private func scroll(document: NSView) -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 750, height: 480))
        scroll.hasVerticalScroller = true
        scroll.autoresizingMask = [.width, .height]
        scroll.documentView = document
        document.autoresizingMask = [.width]
        return scroll
    }
    private func addTab(_ title: String, _ view: NSView) {
        let tab = NSTabViewItem(identifier: title)
        tab.label = L(title); tab.view = view; tabs.addTabViewItem(tab)
    }
    func show(subscription: String?, servers: [ServerCandidate], history: Bool = false) {
        refreshTimer?.invalidate(); window?.close()
        savedSubscription = subscription; savedServers = servers
        NSApp.setActivationPolicy(.regular)
        callbacks.removeAll(); mirroredViews.removeAll()
        countryCallbackKeys = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1002, height: 568), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = L("Настройки Happ Monitor")
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 800, height: 550)
        window.appearance = (store.preferences.theme ?? .system).appearance
        window.backgroundColor = HMStyle.paper
        window.contentView = SettingsCanvas(frame:window.contentView!.bounds)
        self.window = window
        tabs = NSTabView(frame: NSRect(x: 12, y: 12, width: 776, height: 526))
        tabs.autoresizingMask = [.width, .height]
        window.contentView?.addSubview(tabs)
        let general = TopOriginView(frame: NSRect(x: 0, y: 0, width: 750, height: 470))
        func section(_ text: String, _ y: CGFloat, large: Bool = false) {
            let field = label(text, x: 16, y: y)
            field.font = .systemFont(ofSize: large ? 24 : 17, weight: .semibold)
            general.addSubview(field)
        }
        section("Режим", 4, large:true)
        let modes = displayModes
        let duration = DateComponentsFormatter()
        duration.unitsStyle = .abbreviated
        duration.allowedUnits = [.second]
        var calendar = Calendar(identifier:.gregorian)
        calendar.locale = UIStrings.locale
        duration.calendar = calendar
        let selector = NSSegmentedControl(labels:modes.map { L($0.rawValue) + "  ·  " + (duration.string(from:$0.period) ?? String(Int($0.period)) + " s") }, trackingMode:.selectOne, target:self, action:#selector(invoke(_:)))
        selector.frame = NSRect(x:14,y:39,width:722,height:34)
        selector.segmentDistribution = .fillEqually
        selector.controlSize = .large
        selector.selectedSegment = modes.firstIndex(of:store.preferences.mode ?? .stable) ?? 1
        selector.setAccessibilityLabel(L("Режим"))
        callbacks[ObjectIdentifier(selector)] = { [weak self, weak selector] in
            guard let i = selector?.selectedSegment, modes.indices.contains(i) else { return }
            self?.store.preferences.mode = modes[i]
            self?.store.save()
            self?.onModeChange?()
        }
        general.addSubview(selector)
        modeControl = selector
        let cadence = label("Режим определяет интервал проверок HTTPS.",x:16,y:80)
        cadence.textColor = HMStyle.muted
        general.addSubview(cadence)
        let legend = L("Зелёный: трафик через VPN проходит. Жёлтый: проверка ещё не завершена или контрольные запросы не проходят. Красный: VPN отключён.")
        let guide = [legend, L("Для переключения серверов может понадобиться открытое окно Happ. Сама проверка соединения работает в фоне."), L("Настройки сохраняются сразу. После неудачного подключения сервер исключается на 10 минут. При подборе учитываются задержка и история соединений.")].joined(separator:"\n\n")
        let help = NSButton(title:"", target:self, action:#selector(invoke(_:)))
        help.bezelStyle = .helpButton
        help.frame = NSRect(x:704,y:3,width:28,height:28)
        help.toolTip = guide
        help.setAccessibilityLabel(guide)
        callbacks[ObjectIdentifier(help)] = { dialog("Happ Monitor",guide) }
        general.addSubview(help)
        let themeLabel = label("Оформление", x:16, y:117, width:178)
        themeLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        general.addSubview(themeLabel)
        let themes = UIStrings.rtl ? Array(InterfaceTheme.allCases.reversed()) : InterfaceTheme.allCases
        let picker = NSSegmentedControl(labels: themes.map { L($0.label) }, trackingMode: .selectOne,
                                        target: self, action: #selector(invoke(_:)))
        picker.identifier = NSUserInterfaceItemIdentifier("interfaceTheme")
        picker.frame = NSRect(x:196,y:110,width:540,height:34)
        picker.controlSize = .large
        picker.segmentDistribution = .fillEqually
        picker.selectedSegment = themes.firstIndex(of:store.preferences.theme ?? .system) ?? 0
        picker.setAccessibilityLabel(L("Оформление"))
        callbacks[ObjectIdentifier(picker)] = { [weak self, weak picker] in
            guard let self, let i = picker?.selectedSegment, themes.indices.contains(i) else { return }
            self.store.preferences.theme = themes[i]
            self.store.save()
            self.window?.appearance = themes[i].appearance
            self.onThemeChange?()
        }
        general.addSubview(picker)
        section("Восстановление связи",162)
        general.addSubview(checkbox("Автовосстановление", checked: store.preferences.automatic, x: 16, y: 193, width: 400) { [weak self] value in self?.store.preferences.automatic = value; self?.changed() })
        let failureControl = checkbox("Уведомлять, если восстановить VPN не удалось", checked: store.preferences.notifications, x: 16, y: 228, width: 600) { [weak self] value in
            self?.store.preferences.notifications = value; self?.successNotificationControl?.isEnabled = value
            self?.changed(); if value { self?.onRequestNotifications?() }
        }
        failureNotificationControl = failureControl; general.addSubview(failureControl)
        let successControl = checkbox("Также уведомлять об успешном восстановлении", checked: store.preferences.notifySuccess, x: 16, y: 263, width: 600) { [weak self] value in self?.store.preferences.notifySuccess = value; self?.changed() }
        successControl.isEnabled = store.preferences.notifications; successNotificationControl = successControl; general.addSubview(successControl)
        general.addSubview(checkbox("Не выбирать серверы с неизвестной страной", checked: store.preferences.blockUnknown, x: 16, y: 298, width: 600) { [weak self] value in self?.store.preferences.blockUnknown = value; self?.changed() })
        for button in general.subviews.compactMap({ $0 as? NSButton }) where button !== help {
            if UIStrings.rtl {
                button.alignment = .right
                button.imagePosition = .imageRight
            }
        }
        let hint = label("Страны исключаются галочками. Если страна сервера не определилась, укажите её на вкладке «Серверы».", x:16, y:334, width:716)
        hint.textColor = HMStyle.muted
        general.addSubview(hint)
        section("Пауза", 389)
        for (index, entry) in [("Пауза 15 мин", 15), ("Пауза на час", 60), ("До включения", -1), ("Возобновить", 0)].enumerated() {
            let button = NSButton(title: L(entry.0), target: self, action: #selector(invoke(_:)))
            button.frame = NSRect(x: 12 + index * 180, y: 424, width: 170, height: 28)
            button.bezelStyle = .rounded
            callbacks[ObjectIdentifier(button)] = { [weak self] in
                if entry.1 == 0 { self?.onResume?() } else { self?.onPause?(entry.1) }
            }
            general.addSubview(button)
        }
        addTab("Основные", general)

        let countryPage = TopOriginView(frame: NSRect(x: 0, y: 0, width: 750, height: 470))
        let search = NSSearchField(frame: NSRect(x: 12, y: 10, width: 400, height: 28))
        search.placeholderString = L("Найти страну по названию или коду"); search.delegate = self
        search.setAccessibilityLabel(L("Поиск страны")); countrySearch = search; countryPage.addSubview(search)
        let list = scroll(document: TopOriginView(frame: .zero))
        list.frame = NSRect(x: 0, y: 48, width: 750, height: 422); countryScroll = list
        countryPage.addSubview(list); rebuildCountryList(); addTab("Страны", countryPage)

        let serverDoc = TopOriginView(frame: NSRect(x: 0, y: 0, width: 750, height: max(460, CGFloat(servers.count * 46 + 130))))
        serverDoc.addSubview(label(subscription ?? "Подписка не определена. Откройте Happ и выберите сервер.", y: 8, localized: subscription == nil))
        serverDoc.addSubview(label("Закреплённый сервер:", y: 50, width: 220))
        let pinned = NSPopUpButton(frame: NSRect(x: 220, y: 46, width: 450, height: 30))
        pinned.addItem(withTitle: L("Автоматический выбор"))
        pinned.lastItem?.representedObject = ""
        for server in servers {
            pinned.addItem(withTitle: server.name); pinned.lastItem?.representedObject = server.name
        }
        if let subscription, let name = store.preferences.pinned[subscription],
           let item = pinned.itemArray.first(where: { $0.representedObject as? String == name }) { pinned.select(item) }
        pinned.isEnabled = subscription != nil
        pinned.target = self; pinned.action = #selector(invoke(_:))
        callbacks[ObjectIdentifier(pinned)] = { [weak self, weak pinned] in
            guard let self, let subscription else { return }
            self.store.preferences.pinned[subscription] = pinned?.selectedItem?.representedObject as? String
            self.changed()
        }
        serverDoc.addSubview(pinned)
        serverDoc.addSubview(label("При закреплении другие серверы не выбираются. Исключения стран и серверов имеют приоритет.", y: 83))
        if let subscription {
            for (index, server) in servers.enumerated() {
                let y = CGFloat(index * 46 + 126)
                let key = MonitorPreferences.key(subscription, server.name)
                let rule = store.preferences.rules[key] ?? ServerRule()
                serverDoc.addSubview(label(server.name, y: y + 4, width: 220, localized: false))
                let popup = NSPopUpButton(frame: NSRect(x: 240, y: y, width: 270, height: 30))
                let inferred = countryCode(for: server.name).map(countryTitle) ?? L("не определена")
                popup.addItem(withTitle: L("Авто: ") + inferred); popup.lastItem?.representedObject = ""
                for code in countries { popup.addItem(withTitle: countryTitle(code)); popup.lastItem?.representedObject = code }
                if let country = rule.country, let item = popup.itemArray.first(where: { $0.representedObject as? String == country }) { popup.select(item) }
                popup.target = self; popup.action = #selector(invoke(_:))
                popup.setAccessibilityLabel(L("Страна сервера: %@".replacingOccurrences(of: "%@", with: server.name)))
                callbacks[ObjectIdentifier(popup)] = { [weak self, weak popup] in
                    guard let self else { return }
                    var rule = self.store.preferences.rules[key] ?? ServerRule()
                    let country = popup?.selectedItem?.representedObject as? String
                    rule.country = country == "" ? nil : country
                    self.store.preferences.rules[key] = rule; self.changed()
                }
                serverDoc.addSubview(popup)
                let blocked = checkbox("Запрет", checked: rule.blocked, x: 525, y: y, width: 95) { [weak self] value in
                    guard let self else { return }; var rule = self.store.preferences.rules[key] ?? ServerRule()
                    rule.blocked = value; self.store.preferences.rules[key] = rule; self.changed()
                }
                blocked.setAccessibilityLabel(L("Запретить сервер: %@".replacingOccurrences(of: "%@", with: server.name))); serverDoc.addSubview(blocked)
                let favorite = checkbox("Избранный", checked: rule.favorite, x: 625, y: y, width: 120) { [weak self] value in
                    guard let self else { return }; var rule = self.store.preferences.rules[key] ?? ServerRule()
                    rule.favorite = value; self.store.preferences.rules[key] = rule; self.changed()
                }
                favorite.setAccessibilityLabel(L("Избранный сервер: %@".replacingOccurrences(of: "%@", with: server.name))); serverDoc.addSubview(favorite)
            }
        }
        addTab("Серверы", scroll(document: serverDoc))
        let historyScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 750, height: 470))
        historyScroll.hasVerticalScroller = true
        let text = NSTextView(frame: historyScroll.bounds)
        text.isEditable = false; text.isSelectable = true
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.autoresizingMask = [.width]; text.isVerticallyResizable = true
        let formatter = DateFormatter(); formatter.locale = UIStrings.locale; formatter.dateStyle = .short; formatter.timeStyle = .medium
        text.string = store.history.reversed().map { "\(formatter.string(from: $0.date))  \(L($0.message))" }.joined(separator: "\n\n")
        if text.string.isEmpty { text.string = L("Событий пока нет.") }
        historyScroll.documentView = text
        addTab("История", historyScroll)
        addLanguageTab()
        addDiagnosticsTab()
        addStatisticsTab()
        tabs.delegate = self
        setUpSections(in: window.contentView!)
        window.delegate = self
        mirrorAndAlign(window.contentView!)
        if history { tabs.selectTabViewItem(at: 3) }
        window.center(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    func windowWillClose(_ notification: Notification) { refreshTimer?.invalidate(); NSApp.setActivationPolicy(.accessory) }
    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSSearchField === countrySearch { rebuildCountryList() }
    }
    private func rebuildCountryList() {
        for key in countryCallbackKeys { callbacks.removeValue(forKey: key) }; countryCallbackKeys = []
        let query = countrySearch?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let filtered = countries.filter { code in
            query.isEmpty || [countryTitle(code), Locale(identifier: "ru").localizedString(forRegionCode: code) ?? "", Locale(identifier: "en").localizedString(forRegionCode: code) ?? ""].contains { $0.localizedCaseInsensitiveContains(query) }
        }
        let doc = TopOriginView(frame: NSRect(x: 0, y: 0, width: 750, height: max(420, CGFloat(filtered.count * 34 + 60))))
        doc.addSubview(label(filtered.isEmpty ? "Ничего не найдено" : "Исключение запрещает автовыбор. Избранное даёт небольшой приоритет.", y: 10))
        for (index, code) in filtered.enumerated() {
            let y = CGFloat(index * 34 + 60)
            doc.addSubview(label(countryTitle(code), y: y + 4, width: 350))
            let excluded = checkbox("Исключить", checked: store.preferences.excludedCountries.contains(code), x: 380, y: y) { [weak self] value in
                guard let self else { return }
                self.store.preferences.excludedCountries.removeAll { $0 == code }
                if value { self.store.preferences.excludedCountries.append(code) }; self.changed()
            }
            excluded.setAccessibilityLabel(L("Исключить: %@".replacingOccurrences(of: "%@", with: countryTitle(code))))
            countryCallbackKeys.append(ObjectIdentifier(excluded)); doc.addSubview(excluded)
            let favorite = checkbox("Избранная", checked: store.preferences.favoriteCountries.contains(code), x: 540, y: y) { [weak self] value in
                guard let self else { return }
                self.store.preferences.favoriteCountries.removeAll { $0 == code }
                if value { self.store.preferences.favoriteCountries.append(code) }; self.changed()
            }
            favorite.setAccessibilityLabel(L("Избранная страна: %@".replacingOccurrences(of: "%@", with: countryTitle(code))))
            countryCallbackKeys.append(ObjectIdentifier(favorite)); doc.addSubview(favorite)
        }
        countryScroll?.documentView = doc
        mirrorAndAlign(doc); doc.scroll(.zero)
    }
    private func mirrorAndAlign(_ view: NSView) {
        if let field = view as? NSTextField {
            field.baseWritingDirection = UIStrings.rtl ? .rightToLeft : .leftToRight
            field.alignment = UIStrings.rtl ? .right : .left
        }
        if let text = view as? NSTextView { text.baseWritingDirection = UIStrings.rtl ? .rightToLeft : .leftToRight }
        if UIStrings.rtl, view is TopOriginView, !mirroredViews.contains(ObjectIdentifier(view)) {
            for child in view.subviews { child.frame.origin.x = view.bounds.width - child.frame.maxX }
            mirroredViews.insert(ObjectIdentifier(view))
        }
        for child in view.subviews { mirrorAndAlign(child) }
    }
    private func button(_ title: String, x: CGFloat, y: CGFloat, width: CGFloat, in view: NSView, callback: @escaping () -> Void) {
        let control = NSButton(title: L(title), target: self, action: #selector(invoke(_:)))
        control.frame = NSRect(x: x, y: y, width: width, height: 30); control.bezelStyle = .rounded
        callbacks[ObjectIdentifier(control)] = callback; view.addSubview(control)
    }
    private func addLanguageTab() {
        let view = TopOriginView(frame: NSRect(x: 0, y: 0, width: 750, height: 470))
        let heading = label("Язык интерфейса", y: 24)
        heading.font = .systemFont(ofSize:24, weight:.semibold)
        view.addSubview(heading)
        let popup = NSPopUpButton(frame: NSRect(x: 12, y: 70, width: 440, height: 32))
        for entry in UIStrings.languages {
            popup.addItem(withTitle: entry.1); popup.lastItem?.representedObject = entry.0
            if entry.0 == UIStrings.preference { popup.select(popup.lastItem) }
        }
        popup.target = self; popup.action = #selector(invoke(_:))
        popup.setAccessibilityLabel(L("Язык интерфейса"))
        callbacks[ObjectIdentifier(popup)] = { [weak self, weak popup] in
            guard let self, let code = popup?.selectedItem?.representedObject as? String else { return }
            UIStrings.preference = code
            DiagnosticLog.shared.record("language.changed", fields: ["language": code])
            self.onLanguageChange?()
            self.show(subscription: self.savedSubscription, servers: self.savedServers)
            self.tabs.selectTabViewItem(withIdentifier: "Язык")
        }
        view.addSubview(popup)
        view.addSubview(label("Язык меняется сразу. Язык Happ на эту настройку не влияет.", y: 130))
        addTab("Язык", view)
    }
    private func addDiagnosticsTab() {
        let view = TopOriginView(frame: NSRect(x: 0, y: 0, width: 750, height: 470))
        let permission = label("Доступ к управлению: \(L(AXIsProcessTrusted() ? "разрешён" : "не выдан"))", y: 4, width: 470)
        permissionLabel = permission; view.addSubview(permission)
        let service = label("", x: 485, y: 4, width: 240); serviceLabel = service; view.addSubview(service)
        let diagnosis = label(diagnosticSummary?() ?? "После подключения проверка связи запускается автоматически.", y: 37)
        diagnosisLabel = diagnosis; view.addSubview(diagnosis)
        button("Исправить подключение", x: 12, y: 80, width: 180, in: view) { [weak self] in self?.onRepair?() }
        button("Разрешить управление Happ…", x: 200, y: 80, width: 280, in: view) { [weak self] in self?.onRequestControl?() }
        view.addSubview(checkbox("Только ошибки", checked: errorsOnly, x: 490, y: 80, width: 230) { [weak self] value in self?.errorsOnly = value; self?.refreshDiagnostics() })
        let scroller = NSScrollView(frame: NSRect(x: 12, y: 120, width: 720, height: 232))
        scroller.hasVerticalScroller = true; scroller.hasHorizontalScroller = false
        let text = NSTextView(frame: scroller.bounds); text.isEditable = false; text.isSelectable = true
        text.font = .monospacedSystemFont(ofSize: 11, weight: .regular); text.isVerticallyResizable = true
        text.autoresizingMask = [.width]; scroller.documentView = text; view.addSubview(scroller); diagnosticText = text
        button("Обновить", x: 12, y: 360, width: 130, in: view) { [weak self] in self?.refreshDiagnostics() }
        button("Скопировать ошибку", x: 150, y: 360, width: 220, in: view) {
            let error = DiagnosticLog.shared.report(errorsOnly: true).split(separator: "\n").last.map(String.init) ?? L("Журнал пуст")
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(error, forType: .string)
        }
        button("Экспорт…", x: 380, y: 360, width: 160, in: view) { [weak self] in self?.previewExport() }
        button("Очистить…", x: 550, y: 360, width: 180, in: view) { [weak self] in
            let alert = NSAlert(); alert.messageText = L("Удалить локальные логи?")
            alert.addButton(withTitle: L("Удалить")); alert.addButton(withTitle: L("Отмена"))
            if alert.runModal() == .alertFirstButtonReturn {
                do { try DiagnosticLog.shared.clear(); self?.clearRecent?() } catch { self?.showDiagnosticError() }
                self?.refreshDiagnostics()
            }
        }
        let note = label("Логи хранятся локально до 24 часов, максимум 20 МБ. После сна или закрытия очистка выполняется при следующем запуске. Экспорт отправляется только вручную.", y: 404)
        note.frame.size.height = 64; view.addSubview(note)
        addTab("Диагностика", view)
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.tabs.selectedTabViewItem?.identifier as? String == "Статистика" { self.refreshStatistics(); return }
            guard self.tabs.selectedTabViewItem?.identifier as? String == "Диагностика" else { return }
            self.refreshDiagnostics()
        }
    }
    private func refreshDiagnostics() {
        permissionLabel?.stringValue = L("Доступ к управлению: \(L(AXIsProcessTrusted() ? "разрешён" : "не выдан"))")
        let status = ["Connected": "подключено", "Disconnected": "отключено", "Connecting": "подключение", "Disconnecting": "отключение"][connectionStatus?() ?? ""] ?? "неизвестно"
        serviceLabel?.stringValue = L("Служба Happ: \(L(status))")
        diagnosisLabel?.stringValue = L(diagnosticSummary?() ?? "После подключения проверка связи запускается автоматически.")
        let filter = errorsOnly
        let target = diagnosticText
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let report = DiagnosticLog.shared.report(errorsOnly: filter)
            let unavailable = DiagnosticLog.shared.unavailable
            DispatchQueue.main.async { [weak self] in
                guard let self, self.errorsOnly == filter, self.diagnosticText === target else { return }
                target?.string = unavailable ? L("Запись журнала недоступна. Проверьте свободное место и права доступа.") : (report.isEmpty ? L("Журнал пуст") : report)
            }
        }
    }
    private func showDiagnosticError() {
        let alert = NSAlert(); alert.messageText = L("Не удалось сохранить отчёт"); alert.runModal()
    }
    private func previewExport() {
        let report = DiagnosticLog.shared.report()
        let alert = NSAlert(); alert.messageText = L("Отчёт показан ниже. Проверьте его перед сохранением.")
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 300)); scroll.hasVerticalScroller = true
        let text = NSTextView(frame: scroll.bounds); text.isEditable = false; text.isSelectable = true
        text.font = .monospacedSystemFont(ofSize: 11, weight: .regular); text.string = report.isEmpty ? L("Журнал пуст") : report
        scroll.documentView = text; alert.accessoryView = scroll
        alert.addButton(withTitle: L("Сохранить отчёт")); alert.addButton(withTitle: L("Отмена"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let panel = NSSavePanel(); panel.nameFieldStringValue = "Happ-Monitor-diagnostics.jsonl"
        if panel.runModal() == .OK, let url = panel.url {
            do { try report.write(to: url, atomically: true, encoding: .utf8) } catch { showDiagnosticError() }
        }
    }
    func showDiagnostics(subscription: String?, servers: [ServerCandidate]) {
        show(subscription: subscription, servers: servers); tabs.selectTabViewItem(withIdentifier: "Диагностика")
    }


    var insights: Insights?
    var bestServers: (() -> [String])?
    var clearRecent: (() -> Void)?
    private weak var metrics: NSTextField?
    private weak var chart: LatencyChart?
    private weak var ranking: NSTextField?
    private weak var failures: NSTextField?
    func showStatistics(subscription: String?, servers: [ServerCandidate]) {
        show(subscription: subscription, servers: servers)
        tabs.selectTabViewItem(withIdentifier: "Статистика")
    }
    private weak var period: NSSegmentedControl?
    private weak var alternate: NSView?
    private weak var dayView: NSView?
    private weak var trend: LatencyChart?
    private weak var calendar: ActivityView?
    private weak var totals: NSTextField?
    private weak var countryList: NSTextField?
    private weak var networkList: NSTextField?
    private func addStatisticsTab() {
        let view = TopOriginView(frame: NSRect(x: 0, y: 0, width: 750, height: 470))
        func heading(_ title: String, _ y: CGFloat) {
            let field = label(title, x: 20, y: y)
            field.font = .systemFont(ofSize: 15, weight: .semibold)
            view.addSubview(field)
        }
        heading("За последние 24 часа", 16)
        let info = label("Событий пока нет.", x: 20, y: 46)
        info.frame.size.height = 65; view.addSubview(info); metrics = info
        heading("Задержка HTTPS · последние 100 проверок", 118)
        let graph = LatencyChart(frame: NSRect(x: 20, y: 150, width: 700, height: 95))
        view.addSubview(graph); chart = graph
        heading("Серверы текущей сети", 260)
        let best = label("", x: 20, y: 287)
        best.frame.size.height = 83; view.addSubview(best); ranking = best
        heading("Последние ошибки", 378)
        let errors = label("", x: 20, y: 405)
        errors.frame.size.height = 56; view.addSubview(errors); failures = errors
        let host = TopOriginView(frame:view.frame)
        let picker = NSSegmentedControl(labels:["Сводка","Час","Сутки","Неделя"].map(L), trackingMode:.selectOne,target:self,action:#selector(invoke(_:)))
        picker.selectedSegment = 0; picker.frame = NSRect(x:20,y:2,width:700,height:32)
        host.addSubview(picker); period = picker
        callbacks[ObjectIdentifier(picker)] = { [weak self] in self?.refreshStatistics() }
        view.frame.origin.y = 34; host.addSubview(view); dayView = view
        let more = TopOriginView(frame: view.frame); host.addSubview(more); alternate = more; more.isHidden = true
        let summary = label("",x:20,y:8); summary.frame.size.height = 63; more.addSubview(summary); totals = summary
        let line = LatencyChart(frame:NSRect(x:20,y:78,width:700,height:100)); more.addSubview(line); trend = line
        more.addSubview(label("Страны",x:20,y:194,width:330))
        more.addSubview(label("Сети",x:386,y:194,width:330))
        let left = label("",x:20,y:218,width:340); left.frame.size.height = 115; more.addSubview(left); countryList = left
        let right = label("",x:386,y:218,width:330); right.frame.size.height = 115; more.addSubview(right); networkList = right
        more.addSubview(label("Стабильность за 28 дней",x:20,y:342))
        let grid = ActivityView(frame:NSRect(x:20,y:370,width:700,height:28)); more.addSubview(grid); calendar = grid
        more.addSubview(label("Серый цвет означает отсутствие данных",x:20,y:404))
        addTab("Статистика", host)
    }
    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        guard tabView === tabs else { return }
        if let tabViewItem { rail.select(tabs.indexOfTabViewItem(tabViewItem)) }
        if let page = tabViewItem?.view { mirrorAndAlign(page) }
        switch tabViewItem?.identifier as? String {
        case "Статистика": refreshStatistics()
        case "Диагностика": refreshDiagnostics()
        default: break
        }
    }
    private func refreshStatistics() {
        let index = period?.selectedSegment ?? 0
        alternate?.isHidden = index == 0; dayView?.isHidden = index != 0
        if index > 0, let insights {
            let span = [24,1,24,168][index]
            let stats = insights.report(span)
            let bucket = stats.all
            let rate = bucket.count == 0 ? "—" : String(bucket.percent) + "%"
            let observed = stats.observed ?? 0
            let uptime = observed == 0 ? "—" : String(Int(Double(stats.confirmed ?? 0) * 100 / Double(observed))) + "%"
            totals?.stringValue = L("Связь подтверждена") + " " + uptime + "    ·    " + L("Успешные проверки") + "  " + rate + "  ·  HTTPS  " + (bucket.good > 0 ? String(bucket.average) + " ms" : "—") +
                "\n" + L("Автовосстановления") + "  " + String(stats.recovered) + "   ·   " + L("Без переключения") + "  " + String(stats.transient) +
                "\n" + L("Рост задержки") + "  " + String(stats.warnings)
            func lines(_ map: [String:QualityBucket], countries: Bool) -> String {
                if map.isEmpty { return L("Событий пока нет.") }
                return map.sorted { a,b in a.value.percent == b.value.percent ? a.value.average < b.value.average : a.value.percent > b.value.percent }.prefix(6).map { key, item in
                    let name = countries ? (UIStrings.locale.localizedString(forRegionCode:key) ?? key) : "#" + key
                    return name + "   " + String(item.percent) + "%   ·   " + (item.good > 0 ? String(item.average) + " ms" : "—")
                }.joined(separator:"\n")
            }
            countryList?.stringValue = lines(stats.countries,countries:true)
            networkList?.stringValue = lines(stats.networks,countries:false)
            trend?.values = insights.series(span)
            calendar?.days = insights.days()
            return
        }
        guard let metrics else { return }
        let names = bestServers?() ?? []
        ranking?.stringValue = names.isEmpty ? L("Событий пока нет.") : names.joined(separator: "\n")
        DispatchQueue.global(qos: .utility).async { [weak self, weak metrics] in
            let report = DailyStats(DiagnosticLog.shared.snapshot())
            DispatchQueue.main.async { [weak self, weak metrics] in
                guard let self, let metrics, metrics === self.metrics else { return }
                metrics.stringValue = report.summary
                self.chart?.values = Array(report.latencies.suffix(100))
                self.failures?.stringValue = report.errors.isEmpty ? L("Событий пока нет.") : report.errors.map {
                    DateFormatter.localizedString(from: $0.timestamp, dateStyle: .none, timeStyle: .medium) + "   " + L(DailyStats.reason($0))
                }.joined(separator: "\n")
            }
        }
    }
}
