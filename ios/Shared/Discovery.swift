import Foundation
import Combine
import UIKit
import Darwin

struct DiscoveredPeer: Identifiable, Hashable {
    var id: String
    var name: String
    var address: String
    var fingerprint: String
}

final class Discovery: NSObject, ObservableObject, NetServiceBrowserDelegate, NetServiceDelegate {
    @Published var nearby: [DiscoveredPeer] = []
    private let browser = NetServiceBrowser()
    private var services: [NetService] = []
    private var beacon: NetService?
    private var searching = false
    override init() { super.init(); browser.delegate = self }
    func start() {
        guard !searching else { return }; searching = true
        browser.searchForServices(ofType: "_neartransfer._tcp.", inDomain: "local.")
        if let id = try? Keychain.deviceID() {
            // Presence only; transfers use the computer's HTTPS service.
            let service = NetService(domain: "local.", type: "_neartrans-ios._tcp.", name: id, port: 9)
            service.setTXTRecord(NetService.data(fromTXTRecord: ["id": Data(id.utf8), "name": Data(UIDevice.current.name.utf8), "clientRole": Data(AppConfig.clientRole.utf8), "v": Data("2".utf8)]))
            service.publish(); beacon = service
        }
    }
    func stop() {
        searching = false; browser.stop(); services.forEach { $0.stop() }; services.removeAll(); nearby.removeAll()
        beacon?.stop(); beacon = nil
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard !services.contains(where: { $0.name == service.name }) else { return }
        services.append(service); service.delegate = self; service.resolve(withTimeout: 5); service.startMonitoring()
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        services.removeAll { $0 == service }; nearby.removeAll { $0.id == service.name }
    }
    func netService(_ sender: NetService, didUpdateTXTRecord data: Data) { update(sender) }
    func netServiceDidResolveAddress(_ sender: NetService) { update(sender) }
    private func update(_ sender: NetService) {
        guard sender.port > 0 else { return }
        let txt = sender.txtRecordData().map(NetService.dictionary(fromTXTRecord:)) ?? [:]
        func value(_ key: String) -> String? { txt[key].flatMap { String(data: $0, encoding: .utf8) } }
        guard let id = value("id"), UUID(uuidString: id) != nil,
              let pin = value("fp"), pin.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { return }
        let address = sender.addresses?.compactMap { data -> String? in
            data.withUnsafeBytes { bytes in
                guard let pointer = bytes.baseAddress, data.count >= MemoryLayout<sockaddr_in>.size,
                      pointer.assumingMemoryBound(to: sockaddr.self).pointee.sa_family == sa_family_t(AF_INET) else { return nil }
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard getnameinfo(pointer.assumingMemoryBound(to: sockaddr.self), socklen_t(data.count), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
                return String(cString: host)
            }
        }.first
        // Keep the stable Bonjour hostname so the system resolves address
        // changes and can try the computer's available LAN interfaces.
        guard let host = sender.hostName?.trimmingCharacters(in: CharacterSet(charactersIn: ".")) ?? address else { return }
        let peer = DiscoveredPeer(id: id, name: value("name") ?? "附近的电脑", address: "https://\(host):\(sender.port)", fingerprint: pin)
        nearby.removeAll { $0.id == peer.id }; nearby.append(peer)
    }
}
