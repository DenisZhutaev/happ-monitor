import AppKit
import ApplicationServices
import ServiceManagement
import UserNotifications

if CommandLine.arguments.contains("--menu-self-test") { AppDelegate.runMenuSelfTests(); exit(0) }
if CommandLine.arguments.contains("--ui-self-test") { runUISelfTests(); exit(0) }
if CommandLine.arguments.contains("--self-test") { runSelfTests(); exit(0) }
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
    private var recoveryControlBusy = false
    private let recoveryPermit = RecoveryPermit()
    private var backoff = RecoveryBackoff()
    private var networkSettlingUntil = Date.distantPast
    private let networkObserver = NetworkObserver()
    private var repairRequested = false
    private var repairRequestedAt = Date.distantPast
    private var liveMenuUpdates: [() -> Void] = []
    private var generation = 0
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.menu = menu; menu.delegate = self; menu.autoenablesItems = false
        settings.connectionStatus = { [weak self] in self?.vpn.status ?? "Unknown" }
        settings.diagnosticSummary = { [weak self] in self?.shortDiagnosis() ?? "Проверка соединения…" }
        settings.onRepair = { [weak self] in self?.repairNow() }
        networkObserver.onChange = { [weak self] in self?.networkChanged() }
        networkObserver.start()
        settings.onLanguageChange = { [weak self] in self?.renderIcon(); self?.rebuildMenu() }
        settings.onRequestControl = { [weak self] in self?.requestAccessibility() }
        settings.onOpenHapp = { [weak self] in self?.openHapp() }
        DiagnosticLog.shared.maintenance()
        DiagnosticLog.shared.record("app.started", fields: ["version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown", "os": ProcessInfo.processInfo.operatingSystemVersionString, "paused": String(store.preferences.paused()), "automatic": String(store.preferences.automatic)])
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
            openDiagnostics()
        }
        timer = startMonitorTimer { [weak self] in self?.tick() }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(woke), name: NSWorkspace.didWakeNotification, object: nil)
    }
    @objc private func woke() {
        DiagnosticLog.shared.maintenance()
        DiagnosticLog.shared.record("system.wake")
        generation += 1; probeLease = nil; probing = false; health = nil; healthAt = nil; probeFailures = 0
        lastSnapshot = .distantPast
        lastProbe = .distantPast; lastStatusPoll = .distantPast
        if recovering { cancelRecovery("Проверка после пробуждения") }
        networkSettlingUntil = Date().addingTimeInterval(8)
        store.log("Mac вышел из сна; состояние проверяется заново"); tick()
    }
    private func networkChanged() {
        DiagnosticLog.shared.record("network.changed")
        if recovering { cancelRecovery("Сеть изменилась; проверяю подключение заново") }
        generation += 1; probeLease = nil; probing = false; health = nil; healthAt = nil; probeFailures = 0
        networkSettlingUntil = Date().addingTimeInterval(8)
        lastStatusPoll = .distantPast; lastProbe = .distantPast; lastSnapshot = .distantPast
        message = "Сеть изменилась; проверяю подключение заново"
        tick()
    }
    private func tick() {
        if Date().timeIntervalSince(lastMaintenance) >= 60 { lastMaintenance = Date(); store.pruneHistory(); DiagnosticLog.shared.maintenance() }
        if let until = store.preferences.pauseUntil, Date() >= until {
            store.preferences.pauseUntil = nil; store.save()
            store.log("Пауза завершена; автовосстановление возобновлено")
            nextRecovery = .distantPast
        }
        if Date().timeIntervalSince(lastStatusPoll) >= 2 && !fetchingStatus {
            fetchingStatus = true; lastStatusPoll = Date()
            let runner = statusRunner
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let value = runner()
                DispatchQueue.main.async { [weak self] in self?.applyStatus(value) }
            }
        }
        if Date().timeIntervalSince(lastSnapshot) >= 5 && !recovering { readSnapshot() }
        if recovering { stepRecovery() }
        else if vpn.connected && !probing && Date().timeIntervalSince(lastProbe) >= (health?.healthy == true ? 20 : 5) { startProbe(forCandidate: false) }
        if !recovering && store.preferences.automatic && !store.preferences.paused() && automaticRecoveryReady(connected: vpn.connected, failures: probeFailures, connectedSince: connectedSince, settlingUntil: networkSettlingUntil, nextAttempt: nextRecovery) {
            if vpn.status == "Disconnected", let downSince, Date().timeIntervalSince(downSince) >= 8 {
                beginRecovery(manual: false)
            } else if vpn.connected && probeFailures >= 2 {
                beginRecovery(manual: false)
            }
        }
        renderIcon(); rebuildMenu()
        if CommandLine.arguments.contains("--verify-state") { writeState() }
    }
    private func applyStatus(_ value: VPNInfo) {
        fetchingStatus = false
        let changed = value != vpn
        if changed {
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
        if changed && value.connected && !recovering && !probing { startProbe(forCandidate: false) }
        renderIcon(); rebuildMenu()
        if CommandLine.arguments.contains("--verify-recovery"), phase == .idle, recoveryStarted == Date.distantPast {
            beginRecovery(manual: true)
        }
    }
    private func readSnapshot() {
        guard !readingSnapshot, !recovering else { return }
        readingSnapshot = true; lastSnapshot = Date()
        let epoch = generation
        controlQueue.async { [weak self] in
            guard let self else { return }
            let result = Result { try self.control.snapshot() }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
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
            generation += 1; probeLease = nil; probing = false; health = nil; healthAt = nil; probeFailures = 0; lastProbe = .distantPast
            if let name = snapshot.selected { store.log("Выбран сервер: \(name)") }
        }
        subscription = snapshot.subscription; selected = snapshot.selected; serverSnapshot = snapshot.servers; snapshotFresh = true
        if lastSnapshotFailure != nil {
            DiagnosticLog.shared.record("happ.access.restored", fields: ["candidate_count": String(snapshot.servers.count)])
            lastSnapshotFailure = nil
        }
        if vpn.connected && !probing && health == nil && !recovering { startProbe(forCandidate: false) }
    }
    private func startProbe(forCandidate: Bool) {
        guard vpn.connected && !probing else { return }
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
                let previous = self.health?.healthy
                self.health = result; self.healthAt = Date()
                if !self.recovering {
                    self.message = result.healthy ? "Автовосстановление готово" : result.message
                }
                if result.healthy { self.probeFailures = 0 }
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
    private func beginRecovery(manual: Bool) {
        guard !recovering && !store.preferences.paused() else { return }
        phase = .preparing; generation += 1; probeLease = nil; probing = false; recoveryStarted = Date(); recoveryDeadline = Date().addingTimeInterval(210)
        operationID = UUID().uuidString; recoveryPermit.set(operationID); candidateAttempt = 0; candidateIDs.removeAll()
        DiagnosticLog.shared.record("recovery.started", operation: operationID, fields: ["manual": String(manual)])
        manualOptimization = manual
        wasHealthyBeforeRecovery = health?.healthy == true && healthAt.map { Date().timeIntervalSince($0) < 45 } == true
        originalServer = selected
        samples = []; queue = []; candidate = nil; recoverySubscription = nil
        message = "Подготовка списка серверов…"
        store.log(manual ? "Запущен ручной подбор сервера" : "Запущено автовосстановление")
        if !AXIsProcessTrusted() { finishRecovery("Нужен доступ для управления Happ", success: false); return }
        // Reveal only for actual recovery, never while opening the status menu.
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/Applications/Happ.app"), configuration: NSWorkspace.OpenConfiguration())
        controlQueue.async { [weak self] in try? self?.control.revealMainWindow() }
        rebuildMenu()
    }
    private func startMeasurement() {
        guard !recoveryControlBusy else { return }
        phase = .measuring; recoveryControlBusy = true
        let operation = operationID
        DiagnosticLog.shared.record("recovery.measurement.started", operation: operation, fields: ["sample": String(samples.count + 1)])
        message = "Замер пинга \(samples.count + 1) из 3…"
        controlQueue.async { [weak self] in
            guard let self else { return }
            let result = Result {
                guard self.recoveryPermit.accepts(operation) else { throw ControlError.message("Восстановление отменено пользователем") }
                try self.control.measure()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.operationID == operation else { return }
                self.recoveryControlBusy = false
                switch result {
                case .success:
                    self.measurementStarted = Date(); self.sawMeasurement = false; self.settled = []; self.settledTicks = 0
                case .failure(let error): self.finishRecovery(error.localizedDescription, success: false)
                }
                self.rebuildMenu()
            }
        }
    }
    private func stepRecovery() {
        guard store.preferences.automatic || manualOptimization else { cancelRecovery("Автовосстановление выключено"); return }
        guard !store.preferences.paused() else { cancelRecovery("Автовосстановление приостановлено"); return }
        if Date() > recoveryDeadline { finishRecovery("Истекло время восстановления", success: false); return }
        guard !recoveryControlBusy else { return }
        recoveryControlBusy = true
        let operation = operationID
        controlQueue.async { [weak self] in
            guard let self else { return }
            let result = Result { () -> HappSnapshot in
                guard self.recoveryPermit.accepts(operation) else { throw ControlError.message("Восстановление отменено пользователем") }
                try self.control.beginRecovery()
                return try self.control.snapshot()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.operationID == operation else { return }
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
                if phase == .preparing && elapsed < 15 { return }
                if phase == .connecting && elapsed < 15 { return }
                throw error
            }
            switch phase {
            case .idle: return
            case .preparing:
                recoverySubscription = snapshot.subscription; subscription = snapshot.subscription
                selected = snapshot.selected; serverSnapshot = snapshot.servers; snapshotFresh = true
                startMeasurement()
            case .measuring:
                if snapshot.testing { sawMeasurement = true }
                let results = snapshot.candidates
                let signature = results.map { "\($0.name):\($0.ping)" }
                settledTicks = signature == settled ? settledTicks + 1 : 0; settled = signature
                if measurementSettled(testing: snapshot.testing, sawTesting: sawMeasurement, stableTicks: settledTicks, elapsed: Date().timeIntervalSince(measurementStarted)) {
                    DiagnosticLog.shared.record("recovery.measurement.finished", operation: operationID, fields: ["sample": String(samples.count + 1), "candidate_count": String(results.count)])
                    samples.append(results)
                    if samples.count < 3 { startMeasurement() } else { try chooseMeasuredServer() }
                } else if Date().timeIntervalSince(measurementStarted) > 60 {
                    throw ControlError.message("Не удалось подтвердить завершение свежего замера пинга")
                }
            case .connecting:
                if let name = snapshot.selected, name != candidate?.name { throw ControlError.message("Выбор сервера изменён в Happ; восстановление остановлено") }
                if let server = candidate, let sub = recoverySubscription, !serverAllowed(server.name, subscription: sub, preferences: store.preferences) {
                    throw ControlError.message("Сервер больше не разрешён настройками выбора")
                }
                connectedTicks = vpn.connected ? connectedTicks + 1 : 0
                let elapsed = Date().timeIntervalSince(attemptStarted)
                if connectedTicks >= 3 && elapsed >= 3 && !candidateProbeStarted && !probing {
                    candidateProbeStarted = true; startProbe(forCandidate: true)
                }
                if elapsed >= 6 && vpn.status == "Disconnected" && !attemptedConnect {
                    attemptedConnect = true
                    DispatchQueue.global(qos: .utility).async { _ = runCommand("/usr/sbin/scutil", ["--nc", "start", "Happ"], timeout: 8) }
                }
                if elapsed > 40 { failCandidate("Подключение или HTTPS-проверка не подтверждены") }
            }
        } catch { finishRecovery(error.localizedDescription, success: false) }
    }
    private func chooseMeasuredServer() throws {
        guard let sub = recoverySubscription else { throw ControlError.message("Подписка не определена") }
        queue = rankedServers(samples: samples, subscription: sub, preferences: store.preferences)
        for server in serverSnapshot {
            let id = UUID().uuidString; candidateIDs[server.name] = id
            let responses = samples.filter { $0.contains(where: { $0.name == server.name }) }.count
            let reason = selectionExclusion(server.name, subscription: sub, preferences: store.preferences) ?? (responses < samples.count / 2 + 1 ? "insufficient_responses" : "eligible")
            DiagnosticLog.shared.record("recovery.candidate.evaluated", operation: operationID, fields: ["candidate_id": id, "reason": reason])
        }
        DiagnosticLog.shared.record("recovery.ranked", operation: operationID, fields: ["candidate_count": String(queue.count), "reason": queue.isEmpty ? "no_allowed_candidates" : "ranked"])
        recoveryDeadline = Date().addingTimeInterval(30 + Double(queue.count) * 45)
        guard let best = queue.first else { throw ControlError.message("Нет разрешённых стабильных серверов. Проверьте исключения, закрепление и временные блокировки") }
        if manualOptimization && wasHealthyBeforeRecovery, let originalServer,
           let current = queue.first(where: { $0.name == originalServer }) {
            let samePriority = effectiveCountry(current.name, subscription: sub, preferences: store.preferences) != nil || effectiveCountry(best.name, subscription: sub, preferences: store.preferences) == nil
            if samePriority && keepWorkingServer(current: current, best: best, pinned: store.preferences.pinned[sub]) {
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
            candidateAttempt += 1
            DiagnosticLog.shared.record("recovery.candidate.selected", operation: operationID, fields: ["candidate_id": candidateIDs[server.name] ?? "unknown", "attempt": String(candidateAttempt), "latency_ms": String(server.ping)])
            message = "Подключение: \(server.name) · медиана \(server.ping) мс"
            store.log(message)
            selected = server.name; recoveryControlBusy = true
            let operation = operationID
            let preferences = store.preferences
            controlQueue.async { [weak self] in
                guard let self else { return }
                let result = Result {
                    guard self.recoveryPermit.accepts(operation) else { throw ControlError.message("Восстановление отменено пользователем") }
                    try self.control.select(server, preferences: preferences)
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.operationID == operation else { return }
                    self.recoveryControlBusy = false; self.attemptStarted = Date()
                    if case .failure(let error) = result { self.failCandidate(error.localizedDescription) }
                    self.rebuildMenu()
                }
            }
            return
        }
        throw ControlError.message("Разрешённые серверы проверены, восстановить VPN не удалось")
    }
    private func failCandidate(_ reason: String) {
        DiagnosticLog.shared.record("recovery.candidate.failed", level: "error", operation: operationID, fields: ["reason": diagnosticReason(reason), "duration_ms": String(Int(Date().timeIntervalSince(attemptStarted) * 1000))])
        generation += 1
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
        if recovering { cancelRecovery("Настройки изменены; подбор остановлен") }
        nextRecovery = Date().addingTimeInterval(8)
        store.log("Настройки выбора обновлены"); rebuildMenu()
    }
    private func renderIcon() {
        guard let item else { return }
        let healthy = vpn.connected && health?.healthy == true && healthAt.map { Date().timeIntervalSince($0) < 45 } == true
        let color: NSColor = healthy ? .systemGreen : (vpn.connected || vpn.status == "Connecting" ? .systemOrange : .systemRed)
        let appearance = item.button?.effectiveAppearance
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
        image.accessibilityDescription = L(summary()) + " · " + L(modeDescription())
        item.button?.image = image; item.button?.title = store.preferences.paused() ? "Ⅱ" : ""; item.button?.contentTintColor = nil
        item.button?.toolTip = L(summary()) + " · " + L(modeDescription())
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
    func menuWillOpen(_ menu: NSMenu) { guard menu === self.menu else { return }; rebuildMenu(); menuTracking = true; lastStatusPoll = .distantPast; readSnapshot() }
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
            field?.stringValue = L(text()); row?.isHidden = !visible()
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
        if menuTracking { liveMenuUpdates.forEach { $0() }; return }
        menu.removeAllItems(); liveMenuUpdates.removeAll()
        liveLabel { [unowned self] in self.summary() }
        liveLabel { [unowned self] in self.shortDiagnosis() }
        liveLabel { [unowned self] in "Сервер: \(self.selected ?? L("не определён"))" }
        liveLabel({ [unowned self] in "HTTPS через туннель: \(self.health?.milliseconds ?? 0) мс" }, visible: { [unowned self] in self.health?.milliseconds != nil })
        liveAction({ "Исправить подключение" }, selector: #selector(repairNow), enabled: { [unowned self] in !self.recovering && !self.repairRequested }, visible: { [unowned self] in !self.store.preferences.paused() })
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
        let checks = NSMenuItem(title: L("Проверки и сведения"), action: nil, keyEquivalent: "")
        let checksMenu = NSMenu(); checksMenu.autoenablesItems = false; checks.submenu = checksMenu; menu.addItem(checks)
        liveAction({ "Проверить трафик сейчас" }, selector: #selector(checkNow), parent: checksMenu, enabled: { [unowned self] in self.vpn.connected && !self.probing && !self.recovering })
        liveAction({ "Проверить и подобрать сервер" }, selector: #selector(recoverNow), parent: checksMenu, enabled: { [unowned self] in !self.recovering && !self.store.preferences.paused() && !self.repairRequested })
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
        action("Настройки стран и серверов…", #selector(openSettings))
        action("История соединений…", #selector(openHistory))
        action("Диагностика…", #selector(openDiagnostics))
        action("Открыть Happ", #selector(openHapp))
        liveAction({ "Разрешить управление Happ…" }, selector: #selector(requestAccessibility), visible: { !AXIsProcessTrusted() })
        let login = action("Запускать при входе", #selector(toggleLogin)); login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator()); action("Завершить Happ Monitor", #selector(quit))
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
        if !snapshotFresh { openHapp(); readSnapshot() }
        tick()
    }
    private func shortDiagnosis() -> String {
        if store.preferences.paused() { return "Мониторинг на паузе. Нажмите «Возобновить»." }
        if recovering { return message + " · " + L("Идёт восстановление: \(Int(Date().timeIntervalSince(recoveryStarted))) с") }
        if repairRequested { return "Проверяю службу и соединение…" }
        if probing { return "Проверка трафика через выбранный сервер…" }
        if vpn.connected && health?.healthy == true && healthAt.map({ Date().timeIntervalSince($0) < 45 }) == true {
            return snapshotFresh ? "Связь работает. Дополнительная проверка не нужна." : "Связь работает. Для автовыбора откройте окно Happ."
        }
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
    @objc private func recoverNow() { beginRecovery(manual: true) }
    @objc private func toggleAutomatic() { store.preferences.automatic.toggle(); store.save(); if recovering && !store.preferences.automatic { cancelRecovery("Автовосстановление выключено") }; rebuildMenu() }
    @objc private func pauseVPN(_ sender: NSMenuItem) {
        cancelRecovery("VPN отключён вручную")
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
        store.preferences.manualPause = false; store.preferences.pauseUntil = nil; store.preferences.automatic = true; store.save()
        pauseDisconnectError = nil
        DiagnosticLog.shared.record("pause.resumed", fields: ["paused": "false"])
        nextRecovery = .distantPast; lastProbe = .distantPast; store.log("VPN возобновлён пользователем")
        if vpn.connected && !probing { startProbe(forCandidate: false) }
        if !vpn.connected { beginRecovery(manual: true) }; rebuildMenu()
    }
    @objc private func openSettings() { readSnapshot(); settings.show(subscription: subscription, servers: serverSnapshot) }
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
        func texts() -> [String] { controller.menu.items.compactMap { ($0.view?.subviews.first as? NSTextField)?.stringValue } }
        let originals = controller.menu.items.map(ObjectIdentifier.init)
        controller.vpn = VPNInfo(status: "Connected", interface: "utun1", address: "198.18.0.1")
        controller.health = ProbeResult(healthy: true, verified: true, milliseconds: 42, message: "HTTPS через туннель работает")
        controller.healthAt = Date(); controller.subscription = "Demo"; controller.selected = "Finland"; controller.rebuildMenu()
        check(row(#selector(checkNow)).isEnabled, "traffic action enabled while menu stays open")
        check(texts().contains(L("Happ: трафик через туннель проходит")), "status updates without reopening menu")
        check(texts().contains(L("Сервер: Finland")), "server updates without reopening menu")
        controller.probing = true; controller.rebuildMenu()
        check(!row(#selector(checkNow)).isEnabled, "no duplicate live probe")
        controller.phase = .measuring; controller.recoveryStarted = Date(); controller.rebuildMenu()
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
        print("\(count) live menu checks passed")
    }
    @objc private func quit() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
