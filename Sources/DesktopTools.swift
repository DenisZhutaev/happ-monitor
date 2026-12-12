import AppKit
import Carbon

final class Shortcuts {
    var run: ((UInt32) -> Void)?
    private var handler: EventHandlerRef?
    private var keys: [EventHotKeyRef] = []
    func enable(_ enabled: Bool) -> Bool {
        for key in keys { UnregisterEventHotKey(key) }
        keys.removeAll()
        guard enabled else { return true }
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, raw in
                var key = EventHotKeyID()
                guard let raw, let event, GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr,
                      key.signature == 0x484D3430 else { return OSStatus(eventNotHandledErr) }
                Unmanaged<Shortcuts>.fromOpaque(raw).takeUnretainedValue().run?(key.id)
                return noErr
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
            if status != noErr { return false }
        }
        for (i,key) in [kVK_ANSI_H,kVK_ANSI_R,kVK_ANSI_S].enumerated() {
            var ref: EventHotKeyRef?
            let result = RegisterEventHotKey(UInt32(key), UInt32(cmdKey | optionKey | controlKey), EventHotKeyID(signature: 0x484D3430, id: UInt32(i)), GetApplicationEventTarget(), 0, &ref)
            guard result == noErr, let ref else { _ = enable(false); return false }
            keys.append(ref)
        }
        return true
    }
    deinit { _ = enable(false); if let handler { RemoveEventHandler(handler) } }
}

struct PortableSettings: Codable {
    let schema: Int
    let language: String
    let preferences: MonitorPreferences
    init(_ p: MonitorPreferences) {
        schema = 1; language = UIStrings.preference
        var copy = p
        copy.records = [:]; copy.manualPause = false; copy.pauseUntil = nil
        copy.notificationPermissionRequested = false
        preferences = copy
    }
    static func parse(_ data: Data, current: MonitorPreferences) throws -> (MonitorPreferences,String) {
        guard data.count <= 2097152, let config = try? JSONDecoder().decode(Self.self, from: data),
              config.schema == 1, UIStrings.languages.contains(where: { $0.0 == config.language }),
              config.preferences.rules.count <= 10000 else { throw CocoaError(.fileReadCorruptFile) }
        var copy = config.preferences
        copy.records = current.records; copy.manualPause = current.manualPause; copy.pauseUntil = current.pauseUntil
        copy.notificationPermissionRequested = current.notificationPermissionRequested
        return (copy, config.language)
    }
}

@discardableResult func dialog(_ title: String, _ detail: String = "", _ buttons: [String] = ["OK"]) -> Int {
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = L(title); alert.informativeText = detail
    for button in buttons { alert.addButton(withTitle: L(button)) }
    return alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
}

final class ReleaseCheck {
    struct Asset: Decodable { let name: String; let browser_download_url: URL }
    struct Release: Decodable { let tag_name: String; let assets: [Asset] }
    private var checking = false
    static let home = "https://github.com/DenisZhutaev/happ-monitor/releases/"
    static func components(_ value: String) -> [Int]? {
        let v = value.hasPrefix("v") ? String(value.dropFirst()) : value
        let parts = v.components(separatedBy: ".")
        let numbers = parts.compactMap(Int.init)
        guard (2...3).contains(parts.count), numbers.count == parts.count,
              numbers.map(String.init) == parts, numbers.allSatisfy({ $0 >= 0 }) else { return nil }
        return numbers.count == 2 ? numbers + [0] : numbers
    }
    func check(manual: Bool) {
        guard !checking else { return }
        checking = true
        let url = URL(string:"https://api.github.com/repos/DenisZhutaev/happ-monitor/releases/latest")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("HappMonitor-macOS", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data,response,_ in
            DispatchQueue.main.async {
                self.checking = false
                guard (response as? HTTPURLResponse)?.statusCode == 200, let data,
                      let release = try? JSONDecoder().decode(Release.self, from: data),
                      let next = Self.components(release.tag_name),
                      let current = Self.components(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") else {
                    if manual { dialog("Ошибка проверки обновлений") }; return
                }
                guard current.lexicographicallyPrecedes(next) else { if manual { dialog("Установлена актуальная версия") }; return }
                let tag = release.tag_name
                let prefix = Self.home + "download/" + tag + "/"
                #if arch(arm64)
                let arch = "arm64"
                #else
                let arch = "x86_64"
                #endif
                let asset = release.assets.first { ($0.name.hasSuffix("-" + arch + ".dmg") || $0.name.hasSuffix("-universal.dmg")) && $0.browser_download_url.absoluteString == prefix + $0.name && !$0.name.contains("/") }
                let action = asset == nil ? "Открыть релиз" : "Скачать и установить"
                guard dialog("Доступно обновление", "Happ Monitor " + tag, [action,"Отмена"]) == 0 else { return }
                guard let asset else { NSWorkspace.shared.open(URL(string: Self.home + "tag/" + tag)!); return }
                self.install(asset, version: next)
            }
        }.resume()
    }
    private func install(_ asset: Asset, version: [Int]) {
        URLSession.shared.downloadTask(with: asset.browser_download_url) { temp,response,_ in
            let fm = FileManager.default
            do {
                guard let temp, (response as? HTTPURLResponse)?.statusCode == 200 else { throw CocoaError(.fileReadUnknown) }
                let dest = Bundle.main.bundleURL
                let root = try fm.url(for:.itemReplacementDirectory, in:.userDomainMask, appropriateFor:dest, create:true)
                var canClean = true
                defer { if canClean { try? fm.removeItem(at: root) } }
                let mount = root.appendingPathComponent("mounted")
                try fm.createDirectory(at:mount, withIntermediateDirectories:false)
                guard runCommand("/usr/bin/hdiutil", ["attach","-readonly","-nobrowse","-noautoopen","-mountpoint",mount.path,temp.path], timeout:60).code == 0 else { throw CocoaError(.fileReadCorruptFile) }
                defer { canClean = runCommand("/usr/bin/hdiutil", ["detach",mount.path]).code == 0 }
                let source = mount.appendingPathComponent("Happ Monitor.app")
                let copy = root.appendingPathComponent("Happ Monitor.app")
                guard try source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { throw CocoaError(.fileReadCorruptFile) }
                try fm.copyItem(at:source, to:copy)
                let requirement = runCommand("/usr/bin/codesign", ["-d","-r-",dest.path]).output.components(separatedBy: "designated => ").last?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
                guard requirement.contains("certificate") || requirement.contains("anchor apple"),
                      runCommand("/usr/bin/codesign",["--verify","--strict","--deep","-R="+requirement,copy.path]).code == 0,
                      let new = Bundle(url: copy), new.bundleIdentifier == Bundle.main.bundleIdentifier,
                      let v = new.infoDictionary?["CFBundleShortVersionString"] as? String, Self.components(v) == version else { throw CocoaError(.fileReadCorruptFile) }
                let previous = "Happ Monitor backup-" + UUID().uuidString + ".app"
                _ = try fm.replaceItemAt(dest, withItemAt:copy, backupItemName:previous, options:[.withoutDeletingBackupItem,.usingNewMetadataOnly])
                DispatchQueue.main.async {
                    let config = NSWorkspace.OpenConfiguration(); config.createsNewApplicationInstance = true
                    NSWorkspace.shared.openApplication(at:dest, configuration:config) { _,error in
                        DispatchQueue.main.async {
                            if error == nil { NSApp.terminate(nil) }
                            else { dialog("Не удалось установить обновление", previous) }
                        }
                    }
                }
            } catch { DispatchQueue.main.async { dialog("Не удалось установить обновление", error.localizedDescription) } }
        }.resume()
    }
}
