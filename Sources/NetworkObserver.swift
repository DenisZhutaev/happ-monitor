import Foundation
import SystemConfiguration

/// Observe the underlying network, excluding tunnel-only changes to avoid reconnect loops.
final class NetworkObserver {
    private var store: SCDynamicStore?
    private var previous: String?
    private var pending: DispatchWorkItem?
    var onChange: (() -> Void)?
    func start() {
        var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        store = SCDynamicStoreCreate(nil, "Happ Monitor network" as CFString, { _, _, info in
            guard let info else { return }
            Unmanaged<NetworkObserver>.fromOpaque(info).takeUnretainedValue().changed()
        }, &context)
        guard let store else { return }
        previous = signature(store)
        SCDynamicStoreSetNotificationKeys(store, ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"] as CFArray,
                                         ["State:/Network/Interface/.*/IPv4", "State:/Network/Interface/.*/AirPort", "State:/Network/Interface/.*/Link"] as CFArray)
        SCDynamicStoreSetDispatchQueue(store, .main)
    }
    private func signature(_ store: SCDynamicStore) -> String {
        let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any] ?? [:]
        let interface = global["PrimaryInterface"] as? String ?? ""
        let primary = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(interface)/IPv4" as CFString) as? [String: Any] ?? [:]
        let airport = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(interface)/AirPort" as CFString) as? [String: Any] ?? [:]
        // Kept only in memory. No IP, SSID or service identifier is logged or transmitted.
        return [interface, global["PrimaryService"] as? String ?? "", global["Router"] as? String ?? "",
                (primary["Addresses"] as? [String] ?? []).joined(separator: ","), airport["SSID_STR"] as? String ?? ""].joined(separator: "|")
    }
    private func changed() {
        guard let store else { return }
        let current = signature(store)
        guard current != previous else { return }
        previous = current; pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.onChange?() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }
    deinit { pending?.cancel(); if let store { SCDynamicStoreSetDispatchQueue(store, nil) } }
}
