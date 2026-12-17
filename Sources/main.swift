import AppKit
import UniformTypeIdentifiers
import ApplicationServices
import ServiceManagement
import UserNotifications

if CommandLine.arguments.contains("--menu-self-test") { AppDelegate.runMenuSelfTests(); exit(0) }
if CommandLine.arguments.contains("--ui-self-test") { runUISelfTests(); exit(0) }
if CommandLine.arguments.contains("--self-test") { runSelfTests(); exit(0) }
if CommandLine.arguments.contains("--compare-status") {
    let native = ServiceReader.shared.read()
    let reference = commandStatus()
    print("Native status available: \(native != nil), matches system: \(native == reference)")
    exit(native == reference ? 0 : 1)
}
if CommandLine.arguments.contains("--status") {
    let status = happStatus(); print("Happ: \(status.status); tunnel: \(status.interface ?? "unavailable")"); exit(0)
}
if CommandLine.arguments.contains("--probe") {
    let result = TunnelProbe.check(happStatus())
    print("\(result.message); verified=\(result.verified); healthy=\(result.healthy); ms=\(result.milliseconds ?? -1)")
    exit(result.healthy ? 0 : 1)
}
if CommandLine.arguments.contains("--control-check") {
    do {
        let control = HappControl()
        print("\(try control.subscriptionName()); selected: \(try control.selectedServerName() ?? "unknown"); servers: \(try control.servers().count)")
        exit(0)
    } catch { print(error.localizedDescription); exit(1) }
}

final class MonitorNotifications {
    private var lastFailure: Date = .distantPast
    func request(store: MonitorStore, explain: Bool = false, completion: (() -> Void)? = nil) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            if settings.authorizationStatus == .denied {
                DispatchQueue.main.async {
                    store.preferences.notifications = false; store.save()
                    if explain {
                        let alert = NSAlert(); alert.messageText = L("Уведомления отключены в macOS")
                        alert.informativeText = L("Разрешите их в разделе «Системные настройки → Уведомления → Happ Monitor», затем включите эту настройку снова.")
                        alert.runModal()
                    }
                    completion?()
                }
                return
            }
            guard settings.authorizationStatus == .notDetermined else { DispatchQueue.main.async { completion?() }; return }
            center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                DispatchQueue.main.async {
                    store.preferences.notificationPermissionRequested = true
                    if !granted { store.preferences.notifications = false; store.log("Уведомления macOS не разрешены") }
                    store.save()
                    completion?()
                }
            }
        }
    }
    func send(_ message: String, success: Bool, store: MonitorStore) {
        guard store.preferences.notifications, !success || store.preferences.notifySuccess else { return }
        if !success {
            guard Date().timeIntervalSince(lastFailure) > 900 else { return }
            lastFailure = Date()
        }
        let content = UNMutableNotificationContent()
        content.title = L(success ? "VPN восстановлен" : "Не удалось восстановить VPN")
        content.body = L(message)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: success ? "vpn-restored" : "vpn-failure", content: content, trigger: nil))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let store: MonitorStore
    init(store: MonitorStore = .shared) { self.store = store; super.init() }
    private let control = HappControl()
    private let notifications = MonitorNotifications()
    private lazy var settings = SettingsWindow(store: store)
    private var item: NSStatusItem!
    private let menu = NSMenu()
    private lazy var recent = RecentServers.restore(store.defaults)
    private lazy var insights = Insights(store.defaults)
    private weak var serverList: NSMenu?
    private weak var favoritesList: NSMenu?
    private let shortcuts = Shortcuts()
    private let updater = ReleaseCheck()
    private var lowBattery = false
    private var mode: MonitorMode { lowBattery && store.preferences.batterySaver != false ? .eco : store.preferences.mode ?? .stable }
    private var decisionPreferences: MonitorPreferences { var p = store.preferences; p.mode = mode; return p }
    private var manualUntil = Date.distantPast
    private var requestedServer: (String,String)?
    private var reserve: ServerCandidate?
    private var statusTicket = UUID()
    private var snapshotTicket = UUID()
    private var recoveryOrigin: String?
    private var lastUpdate = Date.distantPast
    private var fastPath = false
    private var retriedWindow = false
    private var busySince = Date()
    private var sleeping = false
    private var timer: Timer?
    private var vpn = VPNInfo(status: "Unknown", interface: nil, address: nil)
    private var health: ProbeResult?
    private var healthAt: Date?
    private var probeFailures = 0
    private var probing = false
    private var probeLease: ProbeLease?
    private var probeRunner: (VPNInfo, String?) -> ProbeResult = { TunnelProbe.check($0, operation: $1) }
    private let controlQueue = DispatchQueue(label: "local.happ-monitor.control", qos: .utility)
    private var readingSnapshot = false
    private var recoveryControlBusy = false { didSet { if recoveryControlBusy { busySince = Date() } } }
    private let recoveryPermit = RecoveryPermit()
    private var backoff = RecoveryBackoff()
    private var networkSettlingUntil = Date.distantPast
    private let networkObserver = NetworkObserver()
    private var repairRequested = false
    private var repairRequestedAt = Date.distantPast
    private var liveMenuUpdates: [() -> Void] = []
    private var generation = 0
    private var lostConnectionPending = false
    private var fetchingStatus = false
    private var statusRunner: () -> VPNInfo = happStatus
    private var lastStatusPoll = Date.distantPast
    private var lastSnapshot = Date.distantPast
    private var lastProbe = Date.distantPast
    private var lastCheck = Date()
    private var connectedSince: Date?
    private var downSince: Date?
    private var subscription: String?
    private var selected: String?
    private var serverSnapshot: [ServerCandidate] = []
    private var snapshotFresh = false
    private var message = "Проверка соединения…"
    private var pauseDisconnectError: String?
    private var nextRecovery = Date.distantPast
    private enum Phase { case idle, preparing, measuring, connecting }
    private var phase = Phase.idle
    private var recovering: Bool { phase != .idle }
    private var recoveryStarted = Date.distantPast
    private var recoveryDeadline = Date.distantPast
    private var candidateIDs: [String: String] = [:]
    private var candidateAttempt = 0
    private var operationID: String?
    private var lastMaintenance = Date.distantPast
    private var lastSnapshotFailure: String?
    private var attemptStarted = Date()
    private var measurementStarted = Date()
    private var refinement: [String] = []
    private var refining: String?
    private var sawMeasurement = false
    private var settled: [String] = []
    private var settledTicks = 0
    private var samples: [[ServerCandidate]] = []
    private var queue: [ServerCandidate] = []
    private var candidate: ServerCandidate?
    private var connectedTicks = 0
    private var attemptedConnect = false
    private var manualOptimization = false
    private var wasHealthyBeforeRecovery = false
    private var originalServer: String?
    private var recoverySubscription: String?
    private var candidateProbeStarted = false

    private func applyTheme() {
        let appearance = (store.preferences.theme ?? .system).appearance
        NSApp.appearance = appearance
        menu.applyAppearance(appearance)
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        applyTheme()
        settings.onThemeChange = { [weak self] in self?.applyTheme() }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.menu = menu; menu.delegate = self; menu.autoenablesItems = false
        settings.bestServers = { [weak self] in
            guard let self, let sub = self.subscription else { return [] }
            return self.recent.recent(scope: self.networkObserver.scope, sub: sub)
                .sorted { $0.cost < $1.cost }.map(\.description)
        }
        settings.insights = insights
        settings.clearRecent = { [weak self] in
            guard let self else { return }
            self.recent = RecentServers(); self.recent.persist(self.store.defaults); self.insights.clear()
        }
        settings.connectionStatus = { [weak self] in self?.vpn.status ?? "Unknown" }
        settings.diagnosticSummary = { [weak self] in self?.shortDiagnosis() ?? "Проверка соединения…" }
        settings.onRepair = { [weak self] in self?.repairNow() }
        networkObserver.onChange = { [weak self] in self?.networkChanged() }
        networkObserver.onRoute = { [weak self] in self?.lastStatusPoll = .distantPast; self?.scheduleTick(soon: true) }
        networkObserver.start(); configureKeys()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        settings.onLanguageChange = { [weak self] in self?.renderIcon(); self?.rebuildMenu() }
        settings.onRequestControl = { [weak self] in self?.requestAccessibility() }
        settings.onOpenHapp = { [weak self] in self?.openHapp() }
        DiagnosticLog.shared.maintenance()
        DiagnosticLog.shared.record("app.started", fields: ["version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown", "os": ProcessInfo.processInfo.operatingSystemVersionString, "paused": String(store.preferences.paused()), "automatic": String(store.preferences.automatic)])
        settings.onModeChange = { [weak self] in self?.prepareReserve(); self?.rebuildMenu() }
        settings.onChange = { [weak self] in self?.preferencesChanged() }
        settings.onRequestNotifications = { [weak self] in
            guard let self else { return }
            self.notifications.request(store: self.store, explain: true) { [weak self] in self?.settings.refreshNotificationControls() }
        }
        settings.onPause = { [weak self] minutes in let item = NSMenuItem(); item.tag = minutes; self?.pauseVPN(item) }
        settings.onResume = { [weak self] in self?.resumeVPN() }
        if store.preferences.notifications { notifications.request(store: store) }
        if CommandLine.arguments.contains("--request-accessibility") { requestAccessibility() }
        store.log("Happ Monitor запущен")
        tick()
        if CommandLine.arguments.contains("--show-settings") { openSettings() }
        else if !UserDefaults.standard.bool(forKey: "onboarding.seen.v1") {
            UserDefaults.standard.set(true, forKey: "onboarding.seen.v1")
            wizard()
        }
        scheduleTick()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(woke), name: NSWorkspace.didWakeNotification, object: nil)
    }
    private func scheduleTick(soon: Bool = false) {
        guard item != nil, !sleeping else { return }
        let stable = health?.healthy == true && vpn.connected && !probing
        var interval: TimeInterval = stable ? 4 : 1
        if store.preferences.paused() { interval = 15 }
        if menuTracking || recovering || repairRequested || soon { interval = 1 }
        if let until = store.preferences.pauseUntil, until > Date() { interval = min(interval, max(0.1, until.timeIntervalSinceNow)) }
        if let timer, timer.isValid && timer.fireDate.timeIntervalSinceNow <= interval { return }
        timer?.invalidate()
        let next = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            self?.timer = nil
            self?.tick()
        }
        next.fireDate = Date().addingTimeInterval(interval)
        next.tolerance = interval * 0.05
        timer = next
        RunLoop.main.add(next, forMode: .common)
    }
    @objc private func willSleep() {
        timer?.invalidate(); timer = nil
        sleeping = true; insights.resetTrend()
        generation += 1; probeLease = nil; probing = false
        if recovering { cancelRecovery("Проверка после пробуждения") }
    }
    @objc private func woke() {
        sleeping = false
        DiagnosticLog.shared.maintenance()
        DiagnosticLog.shared.record("system.wake")
        generation += 1; probeLease = nil; probing = false; health = nil; healthAt = nil; probeFailures = 0
        lastSnapshot = .distantPast
        lastProbe = .distantPast; lastStatusPoll = .distantPast
        if recovering { cancelRecovery("Проверка после пробуждения") }
        snapshotFresh = false
        networkSettlingUntil = Date().addingTimeInterval(8)
        store.log("Mac вышел из сна; состояние проверяется заново"); tick()
    }
    private func networkChanged() {
        manualUntil = .distantPast; insights.resetTrend(); reserve = nil
        DiagnosticLog.shared.record("network.changed")
        if recovering { cancelRecovery("Сеть изменилась; проверяю подключение заново") }
        snapshotFresh = false
        generation += 1; probeLease = nil; probing = false; health = nil; healthAt = nil; probeFailures = 0
        networkSettlingUntil = Date().addingTimeInterval(8)
        lastStatusPoll = .distantPast; lastProbe = .distantPast; lastSnapshot = .distantPast
        message = "Сеть изменилась; проверяю подключение заново"
        tick()
    }
    private var recoveryDue: Bool {
        networkObserver.hasLink && Date() >= manualUntil && store.preferences.automatic && !store.preferences.paused() &&
            automaticRecoveryReady(connected: vpn.connected, failures: probeFailures, connectedSince: connectedSince,
                                   settlingUntil: networkSettlingUntil, nextAttempt: nextRecovery)
    }
    private func tick() {
        guard !sleeping else { return }
        defer { scheduleTick() }
        if item != nil && store.preferences.updates != false && Date().timeIntervalSince(lastUpdate) > 86400 && networkObserver.hasLink {
            lastUpdate = Date()
            let key = "checkedUpdate4"
            if Date().timeIntervalSince1970 - store.defaults.double(forKey:key) >= 86400 {
                store.defaults.set(Date().timeIntervalSince1970, forKey:key)
                updater.check(manual:false)
            }
        }
        let paused = store.preferences.paused()
        let stable = health?.healthy == true && !repairRequested && !recovering && !menuTracking
        let poll: TimeInterval = paused ? 30 : (stable ? (mode == .eco ? 16 : 8) : 2)
        let snapshotInterval: TimeInterval = stable ? mode.period : 5
        if fetchingStatus && Date().timeIntervalSince(lastStatusPoll) > 12 {
            statusTicket = UUID(); fetchingStatus = false
            DiagnosticLog.shared.record("status.timeout", level: "error")
        }
        if readingSnapshot && Date().timeIntervalSince(lastSnapshot) > 20 {
            snapshotTicket = UUID(); readingSnapshot = false; snapshotFresh = false
            DiagnosticLog.shared.record("snapshot.timeout", level: "error")
        }
        if let lease = probeLease, Date().timeIntervalSince(lease.started) > 12 {
            probeLease = nil; probing = false; candidateProbeStarted = false; lastProbe = .distantPast
            DiagnosticLog.shared.record("probe.timeout", level: "error")
        }
        if Date().timeIntervalSince(lastMaintenance) >= 60 { lastMaintenance = Date(); lowBattery = MonitorMode.lowBattery(); insights.prune(); recent.prune(); recent.persist(store.defaults); store.pruneHistory(); DiagnosticLog.shared.maintenance() }
        if let until = store.preferences.pauseUntil, Date() >= until {
            store.preferences.pauseUntil = nil; store.save(); lastStatusPoll = .distantPast; lastProbe = .distantPast
            store.log("Пауза завершена; автовосстановление возобновлено")
            nextRecovery = .distantPast
        }
        if Date().timeIntervalSince(lastStatusPoll) >= poll && !fetchingStatus {
            fetchingStatus = true; lastStatusPoll = Date()
            statusTicket = UUID()
            let runner = statusRunner, epoch = generation, ticket = statusTicket
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let value = runner()
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    guard self.statusTicket == ticket else { return }
                    if self.generation != epoch { self.fetchingStatus = false; self.lastStatusPoll = .distantPast; return }
                    self.applyStatus(value)
                }
            }
        }
        if !paused && Date().timeIntervalSince(lastSnapshot) >= snapshotInterval && !recovering { readSnapshot() }
        if recovering && !networkObserver.hasLink && phase != .connecting { cancelRecovery("Нет сети") }
        if recovering { stepRecovery() }

        if !recovering && !repairRequested && !probing && !fetchingStatus && recoveryDue {
            if vpn.status == "Disconnected", let downSince, Date().timeIntervalSince(downSince) >= 8 {
                beginRecovery(manual: false)
            } else if vpn.connected && probeFailures >= 2 {
                beginRecovery(manual: false)
            }
        }
        if !repairRequested && !recovering && !paused && vpn.connected && !probing && !fetchingStatus && Date().timeIntervalSince(lastProbe) >= (health?.healthy == true ? mode.period : 5) {
            startProbe(forCandidate: false)
        }
        renderIcon(); rebuildMenu()
        if CommandLine.arguments.contains("--verify-state") { writeState() }
    }
    private func applyStatus(_ value: VPNInfo) {
        fetchingStatus = false
        guard !sleeping else { return }
        let changed = value != vpn
        if changed {
            if vpn.connected && !store.preferences.paused() && !recovering { lostConnectionPending = true }
            if value.connected || store.preferences.paused() || recovering { lostConnectionPending = false }
            if lostConnectionPending && value.status == "Disconnected" {
                lostConnectionPending = false
                if snapshotFresh, let sub = subscription, let name = selected,
                   let server = serverSnapshot.first(where: { $0.name == name }), Date() >= networkSettlingUntil {
                    recent.record(scope: networkObserver.scope, sub: sub, server: server, latency: nil, dropped: true)
                }
                DiagnosticLog.shared.record("connection.lost")
            }
            DiagnosticLog.shared.record("connection.changed", fields: ["status": value.status])
            candidateProbeStarted = false
            generation += 1; probeLease = nil; probing = false; health = nil; healthAt = nil; lastProbe = .distantPast; probeFailures = 0
            if value.connected {
                connectedSince = Date(); downSince = nil
                store.log("macOS: VPN подключён; проверяется прохождение трафика")
            } else {
                connectedSince = nil
                if value.status == "Disconnected" { downSince = Date(); store.log("macOS: VPN отключён") }
                else { downSince = nil }
            }
        }
        vpn = value; lastCheck = Date()
        if repairRequested && !recovering && !probing {
            if value.connected { startProbe(forCandidate: false) }
            else if value.status == "Disconnected" || Date().timeIntervalSince(repairRequestedAt) >= 15 {
                repairRequested = false; beginRecovery(manual: true)
            }
        }
        if value.connected && !recovering && !probing && !recoveryDue && (changed || Date().timeIntervalSince(lastProbe) >= (health?.healthy == true ? mode.period : 5)) {
            startProbe(forCandidate: false)
        }
        if changed || recoveryDue { scheduleTick(soon: true) }
        renderIcon(); rebuildMenu()
        if CommandLine.arguments.contains("--verify-recovery"), phase == .idle, recoveryStarted == Date.distantPast {
            beginRecovery(manual: true)
        }
    }
    private func readSnapshot() {
        guard !readingSnapshot, !recovering else { return }
        readingSnapshot = true; lastSnapshot = Date()
        snapshotTicket = UUID()
        let epoch = generation, ticket = snapshotTicket
        controlQueue.async { [weak self] in
            guard let self else { return }
            let result = Result { try self.control.snapshot() }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.snapshotTicket == ticket else { return }
                self.readingSnapshot = false
                guard !self.recovering, self.generation == epoch else { return }
                switch result {
                case .success(let snapshot): self.applySnapshot(snapshot)
                case .failure(let error):
                    self.snapshotFresh = false
                    let reason = diagnosticReason(error.localizedDescription)
                    if self.lastSnapshotFailure != reason {
                        DiagnosticLog.shared.record("happ.access.failed", level: "error", fields: ["reason": reason, "error_code": String((error as NSError).code)])
                        self.lastSnapshotFailure = reason
                    }
                }
                self.renderIcon(); self.rebuildMenu()
            }
        }
    }
    private func applySnapshot(_ snapshot: HappSnapshot) {
        if subscription != snapshot.subscription { store.log("Выбрана подписка: \(snapshot.subscription)") }
        if selected != snapshot.selected || subscription != snapshot.subscription {
            if selected != nil && snapshot.selected != nil {
                manualUntil = Date().addingTimeInterval(120)
            }
            insights.resetTrend(); reserve = nil
            generation += 1; probeLease = nil; probing = false; health = nil; healthAt = nil; probeFailures = 0; lastProbe = .distantPast
            if let name = snapshot.selected { store.log("Выбран сервер: \(name)") }
        }
        subscription = snapshot.subscription; selected = snapshot.selected; serverSnapshot = snapshot.servers; snapshotFresh = true
        prepareReserve()
        if lastSnapshotFailure != nil {
            DiagnosticLog.shared.record("happ.access.restored", fields: ["candidate_count": String(snapshot.servers.count)])
            lastSnapshotFailure = nil
        }
        if vpn.connected && !probing && health == nil && !recovering { startProbe(forCandidate: false) }
    }
    private func startProbe(forCandidate: Bool) {
        guard vpn.connected && !probing && !sleeping && !store.preferences.paused() else { return }
        probing = true; lastProbe = Date()
        let lease = ProbeLease(id: UUID(), generation: generation, vpn: vpn, started: Date())
        probeLease = lease
        let snapshot = vpn, runner = probeRunner
        let probeID = forCandidate ? operationID : UUID().uuidString
        DiagnosticLog.shared.record("probe.started", operation: probeID)
        if forCandidate { message = "Проверка трафика через выбранный сервер…" }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = runner(snapshot, probeID)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard lease.id == self.probeLease?.id else { return }
                self.probing = false; self.probeLease = nil
                guard lease.accepts(id: lease.id, generation: self.generation, vpn: self.vpn) else {
                    DiagnosticLog.shared.record("probe.discarded", operation: probeID, fields: ["reason": "state_changed"])
                    if forCandidate { self.candidateProbeStarted = false }
                    return
                }
                if result.verified {
                    let country = self.snapshotFresh ? self.selected.flatMap { name in self.subscription.flatMap { effectiveCountry(name, subscription: $0, preferences: self.store.preferences) } } : nil
                    self.insights.observe(result.healthy ? result.milliseconds : nil, country: country, scope: self.networkObserver.scope, recovering: self.recovering)
                    if self.insights.degrading { self.prepareReserve() }
                    DiagnosticLog.shared.record("probe.accepted", operation: probeID, fields: ["healthy": String(result.healthy), "latency_ms": String(result.milliseconds ?? 0)])
                    if let sub = self.subscription, let name = self.selected,
                       self.snapshotFresh, let server = self.serverSnapshot.first(where: { $0.name == name }) {
                        self.recent.record(scope: self.networkObserver.scope, sub: sub, server: server, latency: result.healthy ? result.milliseconds : nil)
                        if self.item != nil { self.recent.persist(self.store.defaults) }
                    }
                }
                let previous = self.health?.healthy
                self.health = result; self.healthAt = Date()
                if !self.recovering {
                    self.message = result.healthy ? "Автовосстановление готово" : result.message
                }
                if result.healthy { self.probeFailures = 0 }
                else if !result.verified && self.connectedSince.map({ Date().timeIntervalSince($0) > 30 }) == true {
                    self.lastStatusPoll = .distantPast
                    DiagnosticLog.shared.record("probe.interface_missing", level: "error")
                }
                else if result.verified { self.probeFailures += 1 }
                if previous != result.healthy { self.store.log(result.message) }
                if self.repairRequested && !forCandidate {
                    if result.healthy { self.repairRequested = false }
                    else if result.verified || Date().timeIntervalSince(self.repairRequestedAt) >= 10 {
                        self.repairRequested = false; self.beginRecovery(manual: true)
                    }
                }
                if forCandidate && self.phase == .connecting && !self.store.preferences.paused() {
                    if result.healthy, let server = self.candidate {
                        self.finishRecovery("Подключён: \(server.name) · HTTPS \(result.milliseconds ?? 0) мс", success: true)
                    } else if result.verified { self.failCandidate("Трафик через туннель не проходит") }
                    else { self.candidateProbeStarted = false }
                }
                self.renderIcon(); self.rebuildMenu()
            }
        }
    }
    private func prepareReserve() {
        guard let sub = subscription, snapshotFresh else { reserve = nil; return }
        let choices = serverSnapshot.filter { $0.name != selected && serverAllowed($0.name, subscription: sub, preferences: store.preferences) }
        let knownCountry = choices.contains { effectiveCountry($0.name, subscription: sub, preferences: store.preferences) != nil }
        let allowed = choices.filter { !knownCountry || effectiveCountry($0.name, subscription: sub, preferences: store.preferences) != nil }
        reserve = rankedServers(samples: [allowed], subscription: sub, preferences: decisionPreferences,
                                penalties: recent.penalties(scope: networkObserver.scope, sub: sub)).first
    }
    private func beginRecovery(manual: Bool, optimize: Bool = false, target: (String,String)? = nil) {
        guard !recovering && !store.preferences.paused() else { return }
        guard networkObserver.hasLink else { message = "Нет сети"; rebuildMenu(); return }
        requestedServer = target; recoveryOrigin = subscription
        scheduleTick(soon: true)
        phase = .preparing; generation += 1; probeLease = nil; probing = false; recoveryStarted = Date(); recoveryDeadline = Date().addingTimeInterval(210)
        operationID = UUID().uuidString; recoveryPermit.set(operationID); candidateAttempt = 0; candidateIDs.removeAll()
        DiagnosticLog.shared.record("recovery.started", operation: operationID, fields: ["manual": String(manual)])
        manualOptimization = manual; fastPath = !optimize; retriedWindow = false
        wasHealthyBeforeRecovery = health?.healthy == true && healthAt.map { Date().timeIntervalSince($0) < 45 } == true
        originalServer = selected
        refinement = []; refining = nil; samples = []; queue = []; candidate = nil; recoverySubscription = nil
        message = "Подготовка списка серверов…"
        store.log(manual ? "Запущен ручной подбор сервера" : "Запущено автовосстановление")
        if !AXIsProcessTrusted() { finishRecovery("Нужен доступ для управления Happ", success: false); return }
        if !snapshotFresh { openHapp() }
        rebuildMenu()
    }
    private func startMeasurement(target: String? = nil) {
        guard !recoveryControlBusy else { return }
        refining = target; phase = .measuring; recoveryControlBusy = true
        let operation = operationID
        DiagnosticLog.shared.record("recovery.measurement.started", operation: operation, fields: ["sample": String(samples.count + 1)])
        message = "Проверяю доступные серверы…"
        controlQueue.async { [weak self] in
            guard let self else { return }
            let result = Result {
                guard self.recoveryPermit.accepts(operation) else { throw ControlError.message("Восстановление отменено пользователем") }
                if let target {
                    try self.control.refine(target) { self.recoveryPermit.accepts(operation) }
                } else {
                    try self.control.measure { self.recoveryPermit.accepts(operation) }
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.operationID == operation else { return }
                self.recoveryControlBusy = false
                switch result {
                case .success:
                    self.measurementStarted = Date(); self.sawMeasurement = false; self.settled = []; self.settledTicks = 0
                case .failure(let error):
                    if target != nil {
                        do { try self.chooseMeasuredServer() } catch { self.finishRecovery(error.localizedDescription, success: false) }
                    } else { self.finishRecovery(error.localizedDescription, success: false) }
                }
                self.rebuildMenu()
            }
        }
    }
    private func stepRecovery() {
        guard store.preferences.automatic || manualOptimization else { cancelRecovery("Автовосстановление выключено"); return }
        guard !store.preferences.paused() else { cancelRecovery("Автовосстановление приостановлено"); return }
        if Date() > recoveryDeadline { finishRecovery("Истекло время восстановления", success: false); return }
        if recoveryControlBusy && Date().timeIntervalSince(busySince) > 18 {
            finishRecovery("Истекло время восстановления", success: false); return
        }
        guard !recoveryControlBusy else { return }
        recoveryControlBusy = true
        let operation = operationID, attempt = candidateAttempt, expectedPhase = phase
        controlQueue.async { [weak self] in
            guard let self else { return }
            let result = Result { () -> HappSnapshot in
                guard self.recoveryPermit.accepts(operation) else { throw ControlError.message("Восстановление отменено пользователем") }
                try self.control.beginRecovery()
                return try self.control.snapshot()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.operationID == operation else { return }
                guard self.candidateAttempt == attempt && self.phase == expectedPhase else { return }
                self.recoveryControlBusy = false
                self.applyRecoverySnapshot(result)
                self.renderIcon(); self.rebuildMenu()
            }
        }
    }
    private func applyRecoverySnapshot(_ result: Result<HappSnapshot, Error>) {
        do {
            let snapshot: HappSnapshot
            switch result {
            case .success(let value): snapshot = value
            case .failure(let error):
                // A short-lived inaccessible Happ window should not abort a connecting server.
                let elapsed = Date().timeIntervalSince(phase == .preparing ? recoveryStarted : attemptStarted)
                if phase == .preparing && elapsed < 15 {
                    if elapsed >= 4 && !retriedWindow { retriedWindow = true; openHapp() }
                    return
                }
                if phase == .connecting && elapsed < 15 { return }
                throw error
            }
            if let recoveryOrigin, recoveryOrigin != snapshot.subscription {
                cancelRecovery("Подписка изменена в Happ; автовыбор остановлен"); return
            }
            if phase == .measuring || phase == .preparing, let originalServer, let current = snapshot.selected, originalServer != current {
                manualUntil = Date().addingTimeInterval(120)
                cancelRecovery("Выбор сервера изменён в Happ; восстановление остановлено"); return
            }
            switch phase {
            case .idle: return
            case .preparing:
                recoverySubscription = snapshot.subscription; subscription = snapshot.subscription
                selected = snapshot.selected; serverSnapshot = snapshot.servers; snapshotFresh = true
                if let target = requestedServer {
                    guard snapshot.subscription == target.0, let matches = snapshot.servers.first(where: { $0.name == target.1 }),
                          serverAllowed(matches.name, subscription: target.0, preferences: store.preferences) else {
                        throw ControlError.message("Сервер исключён настройками выбора")
                    }
                    fastPath = false; queue = [matches]; try selectNextServer(); return
                }
                prepareReserve()
                if fastPath {
                    queue = recent.shortlist(scope: networkObserver.scope, snapshot: snapshot, preferences: store.preferences, skip: vpn.connected ? selected : nil)
                    if let reserve, !queue.contains(where: { $0.name == reserve.name }) {
                        let country = effectiveCountry(reserve.name, subscription: snapshot.subscription, preferences: store.preferences)
                        if country != nil || !snapshot.servers.contains(where: { serverAllowed($0.name, subscription: snapshot.subscription, preferences: store.preferences) && effectiveCountry($0.name, subscription: snapshot.subscription, preferences: store.preferences) != nil }) {
                            queue.append(reserve)
                        }
                    }
                    if !queue.isEmpty { try selectNextServer(); return }
                }
                fastPath = false
                originalServer = snapshot.selected; startMeasurement()
            case .measuring:
                if snapshot.testing { sawMeasurement = true }
                let results = snapshot.candidates
                let signature = results.map { "\($0.name):\($0.ping)" }
                settledTicks = signature == settled ? settledTicks + 1 : 0; settled = signature
                if measurementSettled(testing: snapshot.testing, sawTesting: sawMeasurement, stableTicks: settledTicks, elapsed: Date().timeIntervalSince(measurementStarted)) {
                    DiagnosticLog.shared.record("recovery.measurement.finished", operation: operationID, fields: ["sample": String(samples.count + 1), "candidate_count": String(results.count)])
                    if let target = refining {
                        let old = samples[0].first { $0.name == target }
                        samples[0].removeAll { $0.name == target }
                        if let updated = results.first(where: { $0.name == target }) {
                            samples[0].append(ServerCandidate(name: target, ping: max(old?.ping ?? 0, updated.ping)))
                        }
                    } else {
                        if results.isEmpty && samples.isEmpty { samples = [[]]; startMeasurement(); return }
                        samples = [results]
                        // Only refine a close manual contest. Outage recovery should never wait for this.
                        if manualOptimization && wasHealthyBeforeRecovery && !fastPath, let sub = recoverySubscription {
                            let leaders = rankedServers(samples: samples, subscription: sub, preferences: decisionPreferences, penalties: recent.penalties(scope: networkObserver.scope, sub: sub))
                            if leaders.count > 1, abs(leaders[0].ping - leaders[1].ping) <= 20,
                               (effectiveCountry(leaders[0].name, subscription: sub, preferences: store.preferences) != nil) ==
                               (effectiveCountry(leaders[1].name, subscription: sub, preferences: store.preferences) != nil) {
                                refinement = leaders.prefix(2).map(\.name)
                            }
                        }
                    }
                    if !refinement.isEmpty { startMeasurement(target: refinement.removeFirst()) }
                    else { try chooseMeasuredServer() }
                } else if Date().timeIntervalSince(measurementStarted) > 60 {
                    throw ControlError.message("Не удалось подтвердить завершение свежего замера пинга")
                }
            case .connecting:
                if let name = snapshot.selected, name != candidate?.name {
                    manualUntil = Date().addingTimeInterval(120)
                    cancelRecovery("Выбор сервера изменён в Happ; восстановление остановлено"); return
                }
                if let server = candidate, let sub = recoverySubscription, !serverAllowed(server.name, subscription: sub, preferences: store.preferences) {
                    throw ControlError.message("Сервер больше не разрешён настройками выбора")
                }
                connectedTicks = vpn.connected && snapshot.selected == candidate?.name && lastCheck >= attemptStarted ? connectedTicks + 1 : 0
                let elapsed = Date().timeIntervalSince(attemptStarted)
                if connectedTicks >= 3 && elapsed >= 3 && !candidateProbeStarted && !probing {
                    candidateProbeStarted = true; startProbe(forCandidate: true)
                }
                if elapsed >= 1 && lastCheck >= attemptStarted && vpn.status == "Disconnected" && !attemptedConnect {
                    attemptedConnect = true
                    let permit = recoveryPermit, operation = operationID
                    DispatchQueue.global(qos: .utility).async {
                        guard permit.accepts(operation) else { return }
                        _ = runCommand("/usr/sbin/scutil", ["--nc", "start", "Happ"], timeout: 8)
                    }
                }
                if elapsed > (fastPath ? 16 : 40) { failCandidate("Подключение или HTTPS-проверка не подтверждены") }
            }
        } catch { finishRecovery(error.localizedDescription, success: false) }
    }
    private func chooseMeasuredServer() throws {
        guard let sub = recoverySubscription else { throw ControlError.message("Подписка не определена") }
        queue = rankedServers(samples: samples, subscription: sub, preferences: decisionPreferences, penalties: recent.penalties(scope: networkObserver.scope, sub: sub))
        for server in serverSnapshot {
            let id = UUID().uuidString; candidateIDs[server.name] = id
            let responses = samples.filter { $0.contains(where: { $0.name == server.name }) }.count
            let reason = selectionExclusion(server.name, subscription: sub, preferences: store.preferences) ?? (responses < samples.count / 2 + 1 ? "insufficient_responses" : "eligible")
            DiagnosticLog.shared.record("recovery.candidate.evaluated", operation: operationID, fields: ["candidate_id": id, "reason": reason])
        }
        DiagnosticLog.shared.record("recovery.ranked", operation: operationID, fields: ["candidate_count": String(queue.count), "reason": queue.isEmpty ? "no_allowed_candidates" : "ranked"])
        recoveryDeadline = Date().addingTimeInterval(30 + Double(queue.count) * 45)
        guard let best = queue.first else { throw ControlError.message("Нет разрешённых стабильных серверов. Проверьте исключения, закрепление и временные блокировки") }
        if manualOptimization && wasHealthyBeforeRecovery && vpn.connected && health?.healthy == true, let originalServer,
           let current = queue.first(where: { $0.name == originalServer }) {
            let samePriority = effectiveCountry(current.name, subscription: sub, preferences: store.preferences) != nil || effectiveCountry(best.name, subscription: sub, preferences: store.preferences) == nil
            let evidence = recent.penalties(scope: networkObserver.scope, sub: sub)
            let reliable = (evidence[current.name] ?? 1) <= (evidence[best.name] ?? 1) * 1.5
            if samePriority && reliable && keepWorkingServer(current: current, best: best, pinned: store.preferences.pinned[sub]) {
                candidate = current
                finishRecovery("Сохранён работающий сервер: \(originalServer); значимого выигрыша по задержке нет", success: true)
                return
            }
        }
        try selectNextServer()
    }
    private func selectNextServer() throws {
        guard let sub = recoverySubscription else { throw ControlError.message("Подписка не определена") }
        while !queue.isEmpty {
            let server = queue.removeFirst()
            if !serverAllowed(server.name, subscription: sub, preferences: store.preferences) { continue }
            candidate = server; generation += 1; probeLease = nil; probing = false; health = nil; healthAt = nil; probeFailures = 0
            phase = .connecting; attemptStarted = Date(); connectedTicks = 0; candidateProbeStarted = false; attemptedConnect = false
            candidateAttempt += 1; lastStatusPoll = .distantPast
            if candidateIDs[server.name] == nil { candidateIDs[server.name] = UUID().uuidString }
            DiagnosticLog.shared.record("recovery.candidate.selected", operation: operationID, fields: ["candidate_id": candidateIDs[server.name] ?? "unknown", "attempt": String(candidateAttempt), "latency_ms": String(server.ping)])
            message = "Подключаюсь к \(server.name)…"
            store.log(message)
            let priorSelection = selected
            selected = server.name; recoveryControlBusy = true
            let operation = operationID
            let preferences = store.preferences
            controlQueue.async { [weak self] in
                guard let self else { return }
                let result = Result {
                    guard self.recoveryPermit.accepts(operation) else { throw ControlError.message("Восстановление отменено пользователем") }
                    if let priorSelection, let active = try self.control.selectedServerName(), active != priorSelection && active != server.name {
                        throw ControlError.message("Выбор сервера изменён в Happ; восстановление остановлено")
                    }
                    try self.control.select(server, preferences: preferences) { self.recoveryPermit.accepts(operation) }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.operationID == operation else { return }
                    self.recoveryControlBusy = false; self.attemptStarted = Date()
                    if case .failure(let error) = result {
                        self.selected = priorSelection
                        if error.localizedDescription.contains("изменён в Happ") || error.localizedDescription.contains("Подписка") {
                            self.manualUntil = Date().addingTimeInterval(120)
                            self.cancelRecovery(error.localizedDescription)
                        } else { self.failCandidate(error.localizedDescription) }
                    }
                    self.rebuildMenu()
                }
            }
            return
        }
        if fastPath {
            originalServer = selected; fastPath = false; candidate = nil; recoveryDeadline = Date().addingTimeInterval(140)
            startMeasurement(); return
        }
        throw ControlError.message("Разрешённые серверы проверены, восстановить VPN не удалось")
    }
    private func failCandidate(_ reason: String) {
        DiagnosticLog.shared.record("recovery.candidate.failed", level: "error", operation: operationID, fields: ["reason": diagnosticReason(reason), "duration_ms": String(Int(Date().timeIntervalSince(attemptStarted) * 1000))])
        generation += 1; probeLease = nil; probing = false; recoveryControlBusy = false
        if let server = candidate, let sub = recoverySubscription {
            store.outcome(subscription: sub, server: server.name, success: false)
            store.log("\(server.name): \(reason). Исключён на 10 минут")
        }
        do { try selectNextServer() } catch { finishRecovery(error.localizedDescription, success: false) }
    }
    private func cancelRecovery(_ reason: String) {
        DiagnosticLog.shared.record("recovery.cancelled", operation: operationID, fields: ["reason": diagnosticReason(reason)])
        operationID = nil; recoveryPermit.set(nil)
        generation += 1; probeLease = nil; probing = false; recoveryControlBusy = false
        controlQueue.async { [weak self] in self?.control.endRecovery() }; phase = .idle; candidate = nil
        nextRecovery = Date().addingTimeInterval(15); message = reason; store.log(reason)
    }
    private func finishRecovery(_ result: String, success: Bool) {
        DiagnosticLog.shared.record("recovery.finished", level: success ? "info" : "error", operation: operationID, fields: ["healthy": String(success), "duration_ms": String(Int(Date().timeIntervalSince(recoveryStarted) * 1000)), "reason": diagnosticReason(result)])
        operationID = nil; recoveryPermit.set(nil)
        if success && !manualOptimization { insights.restored() }
        if success { prepareReserve() }
        if success && requestedServer != nil { manualUntil = Date().addingTimeInterval(120) }
        if success, let server = candidate, let sub = recoverySubscription { store.outcome(subscription: sub, server: server.name, success: true) }
        recoveryControlBusy = false
        controlQueue.async { [weak self] in self?.control.endRecovery() }; phase = .idle; message = result
        backoff.finished(success: success)
        nextRecovery = Date().addingTimeInterval(backoff.delay)
        if !success { generation += 1; probeLease = nil; probing = false; lastProbe = .distantPast }
        store.log(result); notifications.send(result, success: success, store: store)
        if CommandLine.arguments.contains("--verify-recovery") { try? result.write(toFile: "/private/tmp/happ-monitor-result-v2.txt", atomically: true, encoding: .utf8) }
    }
    private func preferencesChanged() {
        DiagnosticLog.shared.record("preferences.changed", fields: ["automatic": String(store.preferences.automatic)])
        prepareReserve()
        if recovering { cancelRecovery("Настройки изменены; подбор остановлен") }
        nextRecovery = Date().addingTimeInterval(8)
        store.log("Настройки выбора обновлены"); rebuildMenu()
    }
    private var lastIconKey = ""
    private var menuLanguage = ""
    private func renderIcon() {
        guard let item else { return }
        let healthy = vpn.connected && health?.healthy == true && healthAt.map { Date().timeIntervalSince($0) < 45 } == true
        let waiting = recovering || repairRequested
        let color: NSColor = waiting ? .systemOrange : healthy ? .systemGreen : (vpn.connected || vpn.status == "Connecting" ? .systemOrange : .systemRed)
        let appearance = item.button?.effectiveAppearance
        let description = L(summary()) + " · " + L(modeDescription())
        let key = description + (appearance?.name.rawValue ?? "") + String(healthy) + String(waiting)
        guard key != lastIconKey else { return }
        lastIconKey = key
        let image = NSImage(size: NSSize(width: 29, height: 20), flipped: false) { _ in
            let dark = appearance?.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            (dark ? NSColor.white : NSColor.black).setStroke()
            let path = NSBezierPath(); path.lineWidth = 3.6; path.lineCapStyle = .round; path.lineJoinStyle = .round
            path.move(to: NSPoint(x: 3, y: 3)); path.line(to: NSPoint(x: 3, y: 17))
            path.move(to: NSPoint(x: 3, y: 10)); path.line(to: NSPoint(x: 12, y: 10))
            path.move(to: NSPoint(x: 12, y: 3)); path.line(to: NSPoint(x: 12, y: 17)); path.line(to: NSPoint(x: 19, y: 9))
            path.line(to: NSPoint(x: 26, y: 17)); path.line(to: NSPoint(x: 26, y: 3)); path.stroke()
            color.setStroke(); let accent = NSBezierPath(); accent.lineWidth = 3.6; accent.lineCapStyle = .round
            accent.move(to: NSPoint(x: 12, y: 5)); accent.line(to: NSPoint(x: 12, y: 15)); accent.stroke(); return true
        }
        image.isTemplate = false
        image.accessibilityDescription = description
        item.button?.image = image; item.button?.title = store.preferences.paused() ? "Ⅱ" : ""; item.button?.contentTintColor = nil
        item.button?.toolTip = description
    }
    private func summary() -> String {
        if vpn.connected {
            let fresh = healthAt.map { Date().timeIntervalSince($0) < 45 } == true
            if health?.healthy == true && fresh { return "Happ: трафик через туннель проходит" }
            if health?.verified == true && health?.healthy == false && fresh { return "Happ: контрольные запросы через VPN не проходят" }
            return "Happ: VPN подключён, трафик пока не подтверждён"
        }
        if vpn.status == "Disconnected" { return "Happ: VPN отключён" }
        if vpn.status == "Connecting" { return "Happ: подключение…" }
        if vpn.status == "Disconnecting" { return "Happ: отключение…" }
        return "Happ: статус неизвестен"
    }
    private var menuTracking = false
    func menuWillOpen(_ menu: NSMenu) { if menu === serverList || menu === favoritesList { fillServers(menu); return }; guard menu === self.menu else { return }; menuTracking = true; scheduleTick(soon: true); rebuildMenu(); lastStatusPoll = .distantPast; readSnapshot() }
    func menuDidClose(_ menu: NSMenu) { if menu === self.menu { menuTracking = false; rebuildMenu() } }
    private func label(_ text: String) {
        menu.addItem(informationRow(text))
    }
    private func informationRow(_ text: String) -> NSMenuItem {
        let row = NSMenuItem(); let field = NSTextField(labelWithString: L(text))
        field.font = .menuFont(ofSize: 13); field.textColor = .labelColor
        let size = field.fittingSize
        let view = NSView(frame: NSRect(x: 0, y: 0, width: min(700, max(330, size.width + 40)), height: 25))
        field.frame = NSRect(x: 20, y: 3, width: min(660, size.width), height: 19)
        field.baseWritingDirection = UIStrings.rtl ? .rightToLeft : .leftToRight; field.alignment = UIStrings.rtl ? .right : .left
        field.lineBreakMode = .byTruncatingTail; view.addSubview(field); row.view = view
        return row
    }
    @discardableResult private func action(_ title: String, _ selector: Selector, tag: Int = 0, parent: NSMenu? = nil) -> NSMenuItem {
        let row = NSMenuItem(title: L(title), action: selector, keyEquivalent: ""); row.target = self; row.tag = tag; (parent ?? menu).addItem(row); return row
    }
    private func liveLabel(_ text: @escaping () -> String, parent: NSMenu? = nil, visible: @escaping () -> Bool = { true }) {
        let row = informationRow(text())
        // Fixed width prevents the menu shifting beneath the pointer while live values change.
        row.view?.frame.size.width = 530
        let field = row.view?.subviews.first as? NSTextField
        field?.frame.size.width = 490
        (parent ?? menu).addItem(row)
        liveMenuUpdates.append { [weak row, weak field] in
            let value = L(text())
            if field?.stringValue != value { field?.stringValue = value }
            row?.isHidden = !visible()
        }
    }
    @discardableResult private func liveAction(_ title: @escaping () -> String, selector: Selector, parent: NSMenu? = nil,
                                               enabled: @escaping () -> Bool = { true },
                                               visible: @escaping () -> Bool = { true }) -> NSMenuItem {
        let row = action(title(), selector, parent: parent)
        liveMenuUpdates.append { [weak row] in row?.title = L(title()); row?.isEnabled = enabled(); row?.isHidden = !visible() }
        return row
    }
    private func rebuildMenu() {
        if !menu.items.isEmpty && menuLanguage == UIStrings.language {
            if menuTracking { liveMenuUpdates.forEach { $0() } }
            return
        }
        menuLanguage = UIStrings.language
        menu.removeAllItems(); liveMenuUpdates.removeAll()
        let top = NSMenuItem(), header = MenuHeader()
        top.view = header; menu.addItem(top)
        liveMenuUpdates.append { [unowned self, weak header] in
            guard let header else { return }
            let paused = self.store.preferences.paused()
            let working = self.recovering || self.repairRequested
            let ok = self.vpn.connected && self.health?.healthy == true && self.healthAt.map { Date().timeIntervalSince($0) < 45 } == true
            let pending = working || (!ok && (self.vpn.connected || self.vpn.status == "Connecting"))
            let color: NSColor = paused ? .secondaryLabelColor : pending ? .systemOrange : ok ? .systemGreen : .systemRed
            let icon = paused ? "pause.circle.fill" : pending ? "clock.fill" : ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
            let stage = self.recovering ? (self.phase == .preparing ? 1 : self.phase == .measuring ? 2 : self.candidateProbeStarted ? 4 : 3) : 0
            let seconds = max(0, Int(Date().timeIntervalSince(self.connectedSince ?? Date())))
            let duration = String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            let when = self.healthAt.map { L("Проверено в " + self.time($0)) } ?? ""
            let timing = self.connectedSince == nil || paused ? L(self.modeDescription()) : [duration, when].filter { !$0.isEmpty }.joined(separator: "   ·   ")
            let title = paused ? L("Пауза") : working ? L("Восстановление связи") : L(self.summary())
            let detail = stage > 0 ? "\(stage)/4   " + self.shortDiagnosis() : L(self.shortDiagnosis())
            let server = self.selected ?? L("не определён")
            let latency = ok && !paused ? self.health?.milliseconds.map { "HTTPS  \($0) ms" } ?? "" : ""
            if header.trend.values != self.insights.samples { header.trend.values = self.insights.samples }
            header.trend.isHidden = self.insights.samples.isEmpty || paused
            let quality = self.insights.report(1).all
            let score = quality.count > 0 ? "   ·   " + String(quality.percent) + "%" : ""
            header.update(title: title, detail: detail, server: L("Сервер: " + server), latency: latency,
                          timing: timing + score, color: color, icon: icon, stage: stage)
        }
        menu.addItem(.separator())
        liveAction({ "Исправить подключение" }, selector: #selector(repairNow), enabled: { [unowned self] in !self.recovering && !self.repairRequested }, visible: { [unowned self] in !self.store.preferences.paused() })
        addServerMenus()
        liveAction({ "Проверить и подобрать сервер" }, selector: #selector(recoverNow), enabled: { [unowned self] in !self.recovering && !self.store.preferences.paused() && !self.repairRequested })
        liveAction({ "Возобновить VPN" }, selector: #selector(resumeVPN), visible: { [unowned self] in self.store.preferences.paused() })
        liveAction({ "Отменить восстановление" }, selector: #selector(cancelRecoveryByUser), visible: { [unowned self] in self.recovering })
        menu.addItem(.separator())
        let automatic = liveAction({ [unowned self] in "Автовосстановление · \(self.subscription ?? L("подписка не определена"))" }, selector: #selector(toggleAutomatic))
        liveMenuUpdates.append { [unowned self, weak automatic] in automatic?.state = self.store.preferences.automatic ? .on : .off }
        let pause = NSMenuItem(title: L("Отключить VPN на время"), action: nil, keyEquivalent: "")
        let sub = NSMenu(); sub.autoenablesItems = false; pause.submenu = sub
        action("На 15 минут", #selector(pauseVPN(_:)), tag: 15, parent: sub)
        action("На час", #selector(pauseVPN(_:)), tag: 60, parent: sub)
        action("До ручного включения", #selector(pauseVPN(_:)), tag: -1, parent: sub)
        menu.addItem(pause)
        liveMenuUpdates.append { [unowned self, weak pause] in pause?.isHidden = self.store.preferences.paused() }
        let checks = NSMenuItem(title: L("Проверки и сведения"), action: nil, keyEquivalent: "")
        let checksMenu = NSMenu(); checksMenu.autoenablesItems = false; checks.submenu = checksMenu; menu.addItem(checks)
        liveAction({ "Проверить трафик сейчас" }, selector: #selector(checkNow), parent: checksMenu, enabled: { [unowned self] in self.vpn.connected && !self.probing && !self.recovering && !self.store.preferences.paused() })

        checksMenu.addItem(.separator())
        liveLabel({ "Приоритет: серверы стран, затем остальные" }, parent: checksMenu)
        liveLabel({ [unowned self] in self.modeDescription() }, parent: checksMenu)
        liveLabel({ [unowned self] in "Подписка: \(self.subscription ?? L("не определена"))" }, parent: checksMenu)
        liveLabel({ [unowned self] in "Последняя проверка трафика: \(self.time(self.healthAt ?? Date()))" }, parent: checksMenu, visible: { [unowned self] in self.healthAt != nil })
        liveLabel({ [unowned self] in
            let seconds = Int(Date().timeIntervalSince(self.connectedSince ?? Date()))
            return "Соединение наблюдается: " + String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        }, parent: checksMenu, visible: { [unowned self] in self.connectedSince != nil })
        menu.addItem(.separator())
        action("Статистика", #selector(openStatistics))
        action("Настройки стран и серверов…", #selector(openSettings))
        action("История соединений…", #selector(openHistory), parent: checksMenu)
        action("Диагностика…", #selector(openDiagnostics), parent: checksMenu)
        action("Открыть Happ", #selector(openHapp))
        liveAction({ "Разрешить управление Happ…" }, selector: #selector(requestAccessibility), visible: { !AXIsProcessTrusted() })
        let login = action("Запускать при входе", #selector(toggleLogin), parent: checksMenu); login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        liveMenuUpdates.append { [weak login] in login?.state = SMAppService.mainApp.status == .enabled ? .on : .off }
        menu.addItem(.separator()); action("Завершить Happ Monitor", #selector(quit))
        utilities(checksMenu)
        let icons: [Selector: String] = [
            #selector(toggleAutomatic): "arrow.triangle.2.circlepath", #selector(requestAccessibility): "accessibility",
            #selector(repairNow): "wrench.and.screwdriver", #selector(recoverNow): "arrow.left.arrow.right",
            #selector(resumeVPN): "play", #selector(cancelRecoveryByUser): "xmark.circle",
            #selector(openSettings): "gearshape", #selector(openStatistics): "chart.bar",
            #selector(openHapp): "arrow.up.forward.app", #selector(quit): "power"
        ]
        for row in menu.items {
            if let action = row.action, let name = icons[action] { row.image = NSImage(systemSymbolName: name, accessibilityDescription: nil) }
        }
        checks.image = NSImage(systemSymbolName: "stethoscope", accessibilityDescription: nil)
        pause.image = NSImage(systemSymbolName: "pause", accessibilityDescription: nil)
        menu.applyAppearance((store.preferences.theme ?? .system).appearance)
        liveMenuUpdates.forEach { $0() }
    }
    private func time(_ date: Date) -> String { let formatter = DateFormatter(); formatter.locale = UIStrings.locale; formatter.timeStyle = .medium; return formatter.string(from: date) }
    private func modeDescription() -> String {
        if store.preferences.manualPause { return "Режим: пауза до ручного включения" }
        if let until = store.preferences.pauseUntil, until > Date() { return "Режим: пауза до \(time(until))" }
        return store.preferences.automatic ? "Режим: автовосстановление включено" : "Режим: автовосстановление выключено"
    }
    @objc private func cancelRecoveryByUser() { cancelRecovery("Восстановление отменено пользователем"); nextRecovery = Date().addingTimeInterval(120); rebuildMenu() }
    @objc private func openDiagnostics() { settings.showDiagnostics(subscription: subscription, servers: serverSnapshot) }
    @objc private func repairNow() {
        guard !recovering && !repairRequested else { return }
        store.preferences.manualPause = false; store.preferences.pauseUntil = nil; store.save()
        repairRequested = true; repairRequestedAt = Date()
        generation += 1; probeLease = nil; probing = false
        lastStatusPoll = .distantPast; lastProbe = .distantPast
        message = "Проверяю службу и соединение…"
        DiagnosticLog.shared.record("repair.requested")
        if !snapshotFresh { readSnapshot() }
        tick()
    }
    private func shortDiagnosis() -> String {
        if store.preferences.paused(), let pauseDisconnectError { return pauseDisconnectError }
        if store.preferences.paused() { return "Мониторинг на паузе. Нажмите «Возобновить»." }
        if !networkObserver.hasLink { return "Нет сети" }
        if recovering { return L(message) + " · " + String(max(0, Int(Date().timeIntervalSince(recoveryStarted)))) + " s" }
        if repairRequested { return "Проверяю службу и соединение…" }
        if probing { return "Проверка трафика через выбранный сервер…" }
        if insights.degrading && health?.healthy == true { return "Задержка растёт" }
        if vpn.connected && health?.healthy == true && healthAt.map({ Date().timeIntervalSince($0) < 45 }) == true {
            return snapshotFresh ? "Связь работает. Дополнительная проверка не нужна." : "Связь работает. Для автовыбора откройте окно Happ."
        }
        if Date() < manualUntil { return "Сохранён ручной выбор" }
        if !AXIsProcessTrusted() { return "Разрешите управление Happ в настройках macOS." }
        if Date() < nextRecovery && (vpn.status == "Disconnected" || probeFailures > 0) {
            return "Повторная попытка через \(max(1, Int(nextRecovery.timeIntervalSinceNow))) с"
        }
        if vpn.connected {
            if health?.verified == false { return "Ожидаю интерфейс подключения. Проверка повторится автоматически." }
            if health?.healthy == false { return "Туннель подключён, но контрольные запросы не проходят." }
            return "Проверка соединения…"
        }
        if !snapshotFresh { return "Для списка серверов откройте главное окно Happ." }
        return vpn.status == "Disconnected" ? "Соединение разорвано. Можно запустить исправление." : "Ожидаю состояние службы Happ."
    }
    @objc private func checkNow() { if !probing && vpn.connected { startProbe(forCandidate: false) } }
    @objc private func recoverNow() { beginRecovery(manual: true, optimize: true) }
    @objc private func toggleAutomatic() { store.preferences.automatic.toggle(); store.save(); if recovering && !store.preferences.automatic { cancelRecovery("Автовосстановление выключено") }; rebuildMenu() }
    @objc private func pauseVPN(_ sender: NSMenuItem) {
        repairRequested = false
        insights.resetTrend()
        if recovering { cancelRecovery("VPN отключён вручную") }
        pauseDisconnectError = nil
        store.preferences.manualPause = sender.tag == -1
        store.preferences.pauseUntil = sender.tag > 0 ? Date().addingTimeInterval(Double(sender.tag * 60)) : nil
        store.save(); DiagnosticLog.shared.record("pause.started", fields: ["paused": "true", "manual": String(sender.tag == -1)]); generation += 1; probeLease = nil; probing = false; health = nil
        store.log(sender.tag > 0 ? "Пауза VPN на \(sender.tag) минут" : "Пауза VPN до ручного включения")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = runCommand("/usr/sbin/scutil", ["--nc", "stop", "Happ"], timeout: 8)
            if result.code != 0 { DispatchQueue.main.async { [weak self] in
                self?.pauseDisconnectError = "Не удалось отправить команду отключения Happ"
                self?.store.log("Команда ручного отключения Happ не выполнена")
            } }
        }
        rebuildMenu()
    }
    @objc private func resumeVPN() {
        scheduleTick(soon: true)
        store.preferences.manualPause = false; store.preferences.pauseUntil = nil; store.save()
        pauseDisconnectError = nil
        DiagnosticLog.shared.record("pause.resumed", fields: ["paused": "false"])
        nextRecovery = .distantPast; lastProbe = .distantPast; store.log("VPN возобновлён пользователем")
        if vpn.connected && !probing { startProbe(forCandidate: false) }
        if !vpn.connected { beginRecovery(manual: true) }; rebuildMenu()
    }
    @objc private func openSettings() { readSnapshot(); settings.show(subscription: subscription, servers: serverSnapshot) }
    @objc private func openStatistics() { settings.showStatistics(subscription: subscription, servers: serverSnapshot) }
    @objc private func openHistory() { settings.show(subscription: subscription, servers: serverSnapshot, history: true) }
    @objc private func openHapp() { NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/Applications/Happ.app"), configuration: NSWorkspace.OpenConfiguration()); controlQueue.async { [weak self] in try? self?.control.revealMainWindow() } }
    @objc private func requestAccessibility() { _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary); NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!) }
    @objc private func toggleLogin() {
        do { if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() } }
        catch { let alert = NSAlert(); alert.messageText = L("Не удалось изменить автозапуск"); alert.informativeText = L(error.localizedDescription); alert.runModal() }
    }
    private func writeState() {
        let state: [String: Any] = ["vpn": vpn.status, "interface": vpn.interface ?? "", "healthy": health?.healthy ?? false,
            "verified": health?.verified ?? false, "subscription": subscription ?? "", "server": selected ?? "", "message": message,
            "paused": store.preferences.paused(), "recovering": recovering, "historyCount": store.history.count,
            "probing": probing, "snapshotFresh": snapshotFresh, "lastStatusAt": lastCheck.timeIntervalSince1970,
            "lastProbeAt": healthAt?.timeIntervalSince1970 ?? 0, "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"]
        if let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) {
            let url = URL(fileURLWithPath: "/private/tmp/happ-monitor-state-v2.json")
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
    static func runMenuSelfTests() {
        _ = NSApplication.shared
        let suite = "HappMonitor.MenuTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = AppDelegate(store: MonitorStore(defaults: defaults))
        controller.menu.autoenablesItems = false
        controller.rebuildMenu(); controller.menuTracking = true
        var count = 0
        func check(_ value: @autoclosure () -> Bool, _ message: String) {
            count += 1
            if !value() { fputs("FAIL: \(message)\n", stderr); exit(1) }
        }
        func row(_ selector: Selector) -> NSMenuItem {
            func find(_ menu: NSMenu) -> NSMenuItem? {
                for item in menu.items { if item.action == selector { return item }; if let sub = item.submenu, let found = find(sub) { return found } }; return nil
            }; return find(controller.menu)!
        }
        func texts() -> [String] { controller.menu.items.flatMap { $0.view?.subviews.compactMap { ($0 as? NSTextField)?.stringValue } ?? [] } }
        let originals = controller.menu.items.map(ObjectIdentifier.init)
        controller.vpn = VPNInfo(status: "Connected", interface: "utun1", address: "198.18.0.1")
        controller.health = ProbeResult(healthy: true, verified: true, milliseconds: 42, message: "HTTPS через туннель работает")
        controller.healthAt = Date(); controller.subscription = "Demo"; controller.selected = "Finland"; controller.rebuildMenu()
        check(controller.menu.items.first?.view is MenuHeader, "compact header")
        let actions = controller.menu.items.filter { !$0.isSeparatorItem && $0.view == nil }
        check(!actions.isEmpty && actions.allSatisfy { $0.image != nil }, "all primary menu icons assigned")
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) {
            check(actions.allSatisfy { $0.preferredImageVisibility == .visible }, "macOS 27 shows icons")
        }
        #endif
        check(texts().contains("HTTPS  42 ms"), "confirmed HTTPS duration")
        check(row(#selector(openStatistics)).menu === controller.menu, "statistics one click away")
        check(row(#selector(checkNow)).isEnabled, "traffic action enabled while menu stays open")
        check(texts().contains(L("Happ: трафик через туннель проходит")), "status updates without reopening menu")
        check(texts().contains(L("Сервер: Finland")), "server updates without reopening menu")
        controller.probing = true; controller.rebuildMenu()
        check(!row(#selector(checkNow)).isEnabled, "no duplicate live probe")
        controller.phase = .measuring; controller.recoveryStarted = Date(); controller.rebuildMenu()
        check(texts().contains { $0.hasPrefix("2/4") }, "measurement progress")
        check(!row(#selector(recoverNow)).isEnabled && !row(#selector(cancelRecoveryByUser)).isHidden, "recovery actions update live")
        controller.phase = .idle; controller.probing = false; controller.store.preferences.manualPause = true; controller.rebuildMenu()
        check(!row(#selector(resumeVPN)).isHidden && !row(#selector(recoverNow)).isEnabled, "pause visible live")
        controller.store.preferences.manualPause = false; controller.rebuildMenu()
        check(row(#selector(resumeVPN)).isHidden && row(#selector(recoverNow)).isEnabled, "resume visible live")
        check(originals == controller.menu.items.map(ObjectIdentifier.init), "menu keeps same rows under pointer")
        // A common-mode heartbeat must run outside the default mode, as during menu tracking.
        let mode = CFRunLoopMode("HappMonitor.TestTracking" as CFString)
        CFRunLoopAddCommonMode(CFRunLoopGetMain(), mode)
        var ticks = 0
        let heartbeat = startMonitorTimer(interval: 0.02) { ticks += 1 }
        let deadline = Date().addingTimeInterval(0.2)
        while Date() < deadline { CFRunLoopRunInMode(mode, 0.03, false) }
        heartbeat.invalidate()
        check(ticks >= 3, "monitor heartbeat continues in tracking mode")
        controller.probeRunner = { _, _ in ProbeResult(healthy: true, verified: true, milliseconds: 7, message: "HTTPS через туннель работает") }
        controller.applyStatus(VPNInfo(status: "Connected", interface: "utun2", address: "198.18.0.2"))
        check(controller.probing, "connection discovery immediately schedules a probe without user action")
        let probeDeadline = Date().addingTimeInterval(1)
        while controller.probing && Date() < probeDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        check(controller.health?.healthy == true, "automatic first probe reaches healthy state")
        controller.applySnapshot(HappSnapshot(subscription: "New demo", selected: "Germany", servers: [], candidates: [], testing: false))
        check(controller.probing, "discovered server immediately schedules fresh probe")
        let snapshotDeadline = Date().addingTimeInterval(1)
        while controller.probing && Date() < snapshotDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        check(controller.health?.healthy == true, "server discovery needs no manual check")
        controller.phase = .connecting; controller.candidateProbeStarted = true
        controller.applyStatus(VPNInfo(status: "Connected", interface: "utun2", address: "198.18.0.3"))
        check(!controller.candidateProbeStarted, "tunnel change re-arms candidate verification instead of waiting for timeout")
        check(controller.recovering, "tunnel address update keeps candidate recovery active")
        controller.phase = .idle
        controller.vpn = VPNInfo(status: "Connected", interface: "utun2", address: "198.18.0.2")
        controller.statusRunner = { VPNInfo(status: "Connected", interface: "utun2", address: "198.18.0.2") }
        controller.snapshotFresh = true; controller.lastSnapshot = Date()
        controller.repairNow()
        let repairDeadline = Date().addingTimeInterval(1)
        while (controller.repairRequested || controller.probing) && Date() < repairDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        check(controller.health?.healthy == true && !controller.repairRequested && !controller.recovering, "repair of healthy connection checks only, no server switch")
        check(controller.shortDiagnosis() == "Связь работает. Дополнительная проверка не нужна.", "plain-language diagnosis after repair")
        controller.networkSettlingUntil = Date().addingTimeInterval(8)
        check(!automaticRecoveryReady(connected: true, failures: 2, connectedSince: Date().addingTimeInterval(-100), settlingUntil: controller.networkSettlingUntil, nextAttempt: .distantPast), "new network cannot immediately trigger switching")
        controller.store.preferences.automatic = false
        controller.store.preferences.manualPause = true
        controller.resumeVPN()
        check(!controller.store.preferences.automatic, "resume preserves disabled recovery")
        controller.serverSnapshot = [ServerCandidate(name:"Finland",ping:78), ServerCandidate(name:"Russia",ping:5), ServerCandidate(name:"Auto",ping:1)]
        controller.subscription = "test"; controller.selected = "Germany"
        controller.store.preferences.rules[MonitorPreferences.key("test","Finland")] = ServerRule(favorite:true)
        controller.prepareReserve()
        check(controller.reserve?.name == "Finland", "reserve respects exclusions and countries")
        let allMenu = controller.serverList!, favMenu = controller.favoritesList!
        controller.fillServers(allMenu); controller.fillServers(favMenu)
        check(allMenu.items.count == 3 && allMenu.items.first(where: { $0.title.hasPrefix("Russia") })?.isEnabled == false, "excluded item disabled")
        check(favMenu.items.count == 1 && favMenu.items[0].title.hasPrefix("Finland"), "filtered favorites")
        controller.lowBattery = true
        check(controller.mode == .eco, "battery override")
        controller.store.preferences.batterySaver = false
        check(controller.mode == .stable, "battery opt out")
        controller.applySnapshot(HappSnapshot(subscription:"test",selected:"Finland",servers:controller.serverSnapshot,candidates:[],testing:false))
        check(controller.manualUntil > Date() && !controller.recoveryDue, "manual selection grace period")
        print("\(count) live menu checks passed")
    }
    @objc private func quit() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

extension AppDelegate {
    private func submenu(_ title: String, _ symbol: String, parent: NSMenu? = nil) -> NSMenu {
        let row = NSMenuItem(title: L(title), action:nil, keyEquivalent:"")
        row.image = NSImage(systemSymbolName:symbol,accessibilityDescription:nil)
        let child = NSMenu(); child.autoenablesItems = false; row.submenu = child
        (parent ?? menu).addItem(row)
        return child
    }
    private func addServerMenus() {
        let all = submenu("Сменить сервер","globe")
        let stars = submenu("Избранные","star")
        all.delegate = self; stars.delegate = self
        serverList = all; favoritesList = stars
        let modes = submenu("Режим","slider.horizontal.3")
        for (index,value) in MonitorMode.allCases.enumerated() {
            let row = action(value.rawValue,#selector(selectMode(_:)),tag:index,parent:modes)
            liveMenuUpdates.append { [unowned self, weak row] in row?.state = (self.store.preferences.mode ?? .stable) == value ? .on : .off }
        }
        modes.addItem(.separator())
        let auto = action("Экономия при заряде до 20%",#selector(saver),parent:modes)
        liveMenuUpdates.append { [unowned self, weak auto, weak modes] in
            auto?.state = self.store.preferences.batterySaver == false ? .off : .on
            modes?.supermenu?.items.first(where: { $0.submenu === modes })?.title = L("Режим") + " · " + L(self.mode.rawValue)
        }
    }
    private func fillServers(_ parent: NSMenu) {
        parent.removeAllItems()
        guard let sub = subscription, !serverSnapshot.isEmpty else {
            parent.addItem(informationRow("Для списка серверов откройте главное окно Happ."))
            action("Открыть Happ",#selector(openHapp),parent:parent); return
        }
        let active = !recovering && !repairRequested && !store.preferences.paused() && networkObserver.hasLink
        let p = store.preferences
        let list = serverSnapshot.filter { server in
            let key = MonitorPreferences.key(sub, server.name)
            let country = effectiveCountry(server.name, subscription:sub, preferences:p)
            return parent !== favoritesList || p.rules[key]?.favorite == true || country.map(p.favoriteCountries.contains) == true
        }.sorted { ($0.ping > 0 ? $0.ping : Int.max) < ($1.ping > 0 ? $1.ping : Int.max) }
        for server in list {
            let name = server.name
            let row = action("",#selector(switchTo(_:)),parent:parent)
            row.title = name + (server.ping > 0 ? "   ·   \\(server.ping) ms" : "")
            row.representedObject = [sub,name]
            row.state = name == selected ? .on : .off
            row.isEnabled = active && selected != name && serverAllowed(name,subscription:sub,preferences:p)
            if reserve?.name == name { row.image = NSImage(systemSymbolName:"shield",accessibilityDescription:L("Резерв")); row.toolTip = L("Резерв") }
        }
        if list.isEmpty { action("Настройки стран и серверов…",#selector(openSettings),parent:parent) }
        parent.applyAppearance((store.preferences.theme ?? .system).appearance)
    }
    @objc private func switchTo(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2, pair[0] == subscription,
              serverAllowed(pair[1],subscription:pair[0],preferences:store.preferences), !repairRequested else { return }
        beginRecovery(manual:true, target:(pair[0],pair[1]))
    }
    @objc private func selectMode(_ row: NSMenuItem) {
        store.preferences.mode = MonitorMode.allCases[row.tag]; settings.refreshMode(); store.save(); prepareReserve(); rebuildMenu()
    }
    @objc private func saver() {
        store.preferences.batterySaver = store.preferences.batterySaver == false; store.save(); rebuildMenu()
    }
    private func utilities(_ parent: NSMenu) {
        parent.addItem(.separator())
        action("Мастер настройки",#selector(wizard),parent:parent)
        action("Сохранить настройки…",#selector(saveConfig),parent:parent)
        action("Загрузить настройки…",#selector(loadConfig),parent:parent)
        action("Диагностический отчёт…",#selector(diagnosticFile),parent:parent)
        let keys = action("Горячие клавиши",#selector(toggleKeys),parent:parent)
        let updates = action("Проверять обновления ежедневно",#selector(toggleUpdates),parent:parent)
        action("Проверить обновления…",#selector(checkUpdates),parent:parent)
        liveMenuUpdates.append { [unowned self,weak keys,weak updates] in
            keys?.state = self.store.preferences.shortcuts == true ? .on : .off
            updates?.state = self.store.preferences.updates == false ? .off : .on
        }
    }
    @objc private func checkUpdates() { updater.check(manual:true) }
    @objc private func toggleUpdates() { store.preferences.updates = store.preferences.updates == false; store.save(); rebuildMenu() }
    @objc private func toggleKeys() {
        if store.preferences.shortcuts != true {
            let text = "⌃⌥⌘H   " + L("Меню") + "\n⌃⌥⌘R   " + L("Исправить подключение") + "\n⌃⌥⌘S   " + L("Статистика")
            guard dialog("Горячие клавиши",text,["Включить","Отмена"]) == 0 else { return }
        }
        store.preferences.shortcuts = store.preferences.shortcuts != true
        configureKeys(); store.save(); rebuildMenu()
    }
    private func configureKeys() {
        shortcuts.run = { [weak self] key in
            guard let self else { return }
            if key == 0 { self.item.button?.performClick(nil) }
            if key == 1 && !self.store.preferences.paused() { self.repairNow() }
            if key == 2 { self.openStatistics() }
        }
        if !shortcuts.enable(store.preferences.shortcuts == true) {
            store.preferences.shortcuts = false; store.save(); dialog("Комбинация занята")
        }
    }
    @objc private func wizard() {
        let first = dialog("Happ Monitor 4.2", "1/3    " + L("Откройте Happ и выберите сервер"), ["Открыть Happ","Далее","Отмена"])
        if first == 2 { return }
        if first == 0 { openHapp() }
        let access = AXIsProcessTrusted()
        let step = dialog("Мастер настройки", "2/3    " + L(access ? "Доступ к управлению: разрешён" : "Разрешите управление Happ в настройках macOS."), access ? ["Далее","Отмена"] : ["Разрешить управление Happ…","Далее","Отмена"])
        if access && step != 0 || !access && step == 2 { return }
        if !access && step == 0 { requestAccessibility() }
        let choice = dialog("Режим", "3/3    " + L("Выберите режим работы"),MonitorMode.allCases.map(\.rawValue) + ["Отмена"])
        if MonitorMode.allCases.indices.contains(choice) { store.preferences.mode = MonitorMode.allCases[choice]; store.save(); rebuildMenu() }
    }
    @objc private func saveConfig() {
        let panel = NSSavePanel(); panel.nameFieldStringValue = "Happ-Monitor-settings.json"
        panel.message = L("Файл содержит имена подписок и серверов")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try JSONEncoder().encode(PortableSettings(store.preferences)).write(to:url,options:.atomic) }
        catch { dialog("Ошибка",error.localizedDescription) }
    }
    @objc private func loadConfig() {
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = false; panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf:url,options:.mappedIfSafe)
            let (preferences,language) = try PortableSettings.parse(data,current:store.preferences)
            guard dialog("Заменить настройки?",url.lastPathComponent,["Загрузить","Отмена"]) == 0 else { return }
            store.preferences = preferences; UIStrings.preference = language; applyTheme()
            store.save(); configureKeys(); preferencesChanged(); openSettings()
        } catch { dialog("Ошибка",error.localizedDescription) }
    }
    @objc private func diagnosticFile() {
        let panel = NSSavePanel(); panel.nameFieldStringValue = "Happ-Monitor-report.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let header = "Happ Monitor 4.2\n" + L(mode.rawValue) + "\n" + L(summary()) + "\n"
        DispatchQueue.global(qos:.utility).async {
            let events = DiagnosticLog.shared
            let text = header + DailyStats(events.snapshot()).summary + "\n\n" + events.report(errorsOnly:true)
            do { try text.write(to:url,atomically:true,encoding:.utf8) }
            catch { DispatchQueue.main.async { dialog("Ошибка",error.localizedDescription) } }
        }
    }
}
