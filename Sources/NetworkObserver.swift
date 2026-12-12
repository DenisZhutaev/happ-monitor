import Foundation
import CryptoKit
import Network
import SystemConfiguration

/// Observe the underlying network, excluding tunnel-only changes to avoid reconnect loops.
final class NetworkObserver {
    private var store: SCDynamicStore?
    private let salt: SymmetricKey = {
        let defaults = UserDefaults.standard
        if let bytes = defaults.data(forKey: "networkSalt4") { return SymmetricKey(data: bytes) }
        let key = SymmetricKey(size: .bits256)
        defaults.set(key.withUnsafeBytes { Data($0) }, forKey: "networkSalt4")
        return key
    }()
    private let path = NWPathMonitor()
    private var pathAvailable = true
    private var physical = true
    var hasLink: Bool { pathAvailable && physical }

    private func identifier(_ signature: String) -> UUID {
        let bytes = Array(Data(base64Encoded: signature) ?? Data())
        guard bytes.count >= 16 else { return UUID() }
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
    private var previous: String?
    var onRoute: (() -> Void)?
    private(set) var scope = UUID()
    private var pending: DispatchWorkItem?
    var onChange: (() -> Void)?
    func start() {
        path.pathUpdateHandler = { [weak self] value in
            guard let self else { return }
            let previous = self.pathAvailable
            self.pathAvailable = value.status != .unsatisfied
            if previous != self.pathAvailable { self.onRoute?() }
        }
        path.start(queue: .main)
        var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        store = SCDynamicStoreCreate(nil, "Happ Monitor network" as CFString, { _, _, info in
            guard let info else { return }
            Unmanaged<NetworkObserver>.fromOpaque(info).takeUnretainedValue().changed()
        }, &context)
        guard let store else { return }
        previous = signature(store)
        scope = identifier(previous!)
        SCDynamicStoreSetNotificationKeys(store, ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"] as CFArray,
                                         ["State:/Network/Interface/.*/IPv6", "State:/Network/Interface/.*/IPv4", "State:/Network/Interface/.*/AirPort", "State:/Network/Interface/.*/Link"] as CFArray)
        SCDynamicStoreSetDispatchQueue(store, .main)
    }
    private func signature(_ store: SCDynamicStore) -> String {
        // A tunnel becoming the default route must not count as a Wi-Fi change.
        let keys = SCDynamicStoreCopyKeyList(store, "State:/Network/Interface/en[0-9]+/(IPv4|IPv6|AirPort)" as CFString) as? [String] ?? []
        var linked = false
        let material = keys.sorted().compactMap { key -> String? in
            let values = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any]
            if let ssid = values?["SSID_STR"] as? String { return key + ssid }
            let addresses = (values?["Addresses"] as? [String] ?? []).filter { !$0.hasPrefix("fe80:") }
            guard !addresses.isEmpty else { return nil }
            linked = true
            // Avoid treating rotating IPv6 privacy addresses as a Wi-Fi handover.
            if key.hasSuffix("/IPv6") { return key + "active" }
            return key + addresses.sorted().joined(separator: ",")
        }.joined(separator: "|")
        physical = linked || keys.isEmpty && SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) != nil
        return Data(HMAC<SHA256>.authenticationCode(for: Data(material.utf8), using: salt)).base64EncodedString()
    }
    private func changed() {
        guard let store else { return }
        onRoute?()
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let current = self.signature(store)
            guard current != self.previous else { return }
            self.previous = current
            self.scope = self.identifier(current)
            self.onChange?()
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }
    deinit { path.cancel(); pending?.cancel(); if let store { SCDynamicStoreSetDispatchQueue(store, nil) } }
}
