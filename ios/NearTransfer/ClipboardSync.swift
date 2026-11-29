import Foundation
import UIKit
import CryptoKit
import UniformTypeIdentifiers
import ImageIO

/// Only explicit local buttons or authenticated remote commands read the board.
@MainActor final class ClipboardSync {
    private var task: Task<Void, Never>?
    private var peers: () -> [PeerDevice] = { [] }
    private var clients: [String: PeerAPI] = [:]
    private var busy = false { didSet { busyChanged(busy) } }
    private var responses: [String: (Date, ManualClipboardPayload)] = [:]
    private let defaults = UserDefaults(suiteName: AppConfig.group)
    private var completed: [String: ManualClipboardLocalReceipt] = [:]
    private var completionOrder: [String] = []
    var received: (String) -> Void = { _ in }
    var sent: (String) -> Void = { _ in }
    var failed: (String) -> Void = { _ in }
    var busyChanged: (Bool) -> Void = { _ in }
    private var active: Bool { UIApplication.shared.applicationState == .active }

    init() {
        if let data = defaults?.data(forKey: "manualClipboardReceipts"),
           let values = try? JSONDecoder().decode([ManualClipboardLocalReceipt].self, from: data) {
            for value in values { completed[value.key] = value; completionOrder.append(value.key) }
        }
    }
    func start(peers: @escaping () -> [PeerDevice]) {
        guard task == nil else { return }
        self.peers = peers
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                try? await Task.sleep(nanoseconds: 800_000_000)
            }
        }
    }
    func stop() { task?.cancel(); task = nil }
    private func client(_ peer: PeerDevice) -> PeerAPI {
        if clients[peer.id]?.peer != peer { clients[peer.id] = PeerAPI(peer: peer) }
        return clients[peer.id]!
    }
    private func remember(_ receipt: ManualClipboardReceipt, peerID: String, ackPending: Bool) {
        let value = ManualClipboardLocalReceipt(peerID: peerID, receipt: receipt, ackPending: ackPending)
        if completed[value.key] == nil { completionOrder.append(value.key) }
        completed[value.key] = value
        while completionOrder.count > 4096 { completed.removeValue(forKey: completionOrder.removeFirst()) }
        if let data = try? JSONEncoder().encode(completionOrder.compactMap { completed[$0] }) {
            defaults?.set(data, forKey: "manualClipboardReceipts")
        }
    }
    private func check(_ receipt: ManualClipboardReceipt) throws {
        guard receipt.ok else { throw TransferError.message(receipt.error ?? "剪贴板操作失败，请重试") }
    }
    private func capture() throws -> ManualClipboardPayload {
        guard active else { throw TransferError.message("请在近传前台操作剪贴板") }
        let board = UIPasteboard.general, count = UIPasteboard.general.changeCount
        let result: ManualClipboardPayload
        if board.hasImages {
            guard let data = board.data(forPasteboardType: UTType.png.identifier) ?? board.image?.pngData(), validImage(data) else {
                throw TransferError.message("图片不可读取或超过 32 MB／4000 万像素，请改用文件发送")
            }
            result = ManualClipboardPayload(kind: "image", imageData: data,
                imageSHA256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), imageBytes: data.count)
        } else {
            guard let text = board.string, text.utf8.count <= 65536 else {
                throw TransferError.message("请先复制文字或图片，并在系统提示中允许近传粘贴；文本最多 64 KB")
            }
            result = ManualClipboardPayload(kind: "text", text: text)
        }
        guard count == board.changeCount else { throw TransferError.message("剪贴板刚刚变化，请重试") }
        return result
    }
    private func validImage(_ data: Data) -> Bool {
        guard data.count <= 32 * 1024 * 1024,
              data.prefix(8) == Data([137, 80, 78, 71, 13, 10, 26, 10]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int else { return false }
        return width > 0 && height > 0 && Int64(width) * Int64(height) <= 40_000_000
    }
    private func apply(_ command: ManualClipboardCommand, api: PeerAPI, expected: Int) async throws {
        guard let value = command.payload else { throw TransferError.message("剪贴板内容无效") }
        var items: [String: Any]
        if value.kind == "image", let hash = value.imageSHA256, let bytes = value.imageBytes {
            let data = try await api.clipboardImage(command.id, sha256: hash, bytes: bytes, manual: true)
            guard validImage(data) else { throw TransferError.message("剪贴板图片无效") }
            items = [UTType.png.identifier: data]
        } else if value.kind == "text", let text = value.text, text.utf8.count <= 65536 {
            items = [UTType.utf8PlainText.identifier: text]
        } else { throw TransferError.message("剪贴板内容无效") }
        guard active, !Task.isCancelled, peers().contains(where: { $0.id == api.peer.id }) else {
            throw TransferError.message("请返回近传并确认设备仍已配对后重新获取")
        }
        guard UIPasteboard.general.changeCount == expected else {
            throw TransferError.message("已保留你刚复制的新内容，请重新点击获取")
        }
        UIPasteboard.general.setItems([items], options: [.localOnly: true])
    }
    private func ack(_ receipt: ManualClipboardReceipt, api: PeerAPI) async throws {
        let _: ManualClipboardReceipt = try await api.call("clipboard/manual/ack", method: "POST", body: JSONEncoder().encode(receipt))
        remember(receipt, peerID: api.peer.id, ackPending: false)
    }
    private func submit(_ path: String, body: Data, api: PeerAPI) async throws -> ManualClipboardReceipt {
        for attempt in 0..<3 {
            do { return try await api.call("clipboard/manual/" + path, method: "POST", body: body) }
            catch {
                guard error is URLError, attempt < 2, active, !Task.isCancelled else { throw error }
                try await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        throw TransferError.message("连接中断，请重试")
    }
    func perform(send: Bool, peer: PeerDevice) async {
        guard active, !busy else { return }
        busy = true; defer { busy = false }
        let api = client(peer), id = UUID().uuidString.lowercased()
        do {
            if send {
                let body = try JSONEncoder().encode(ManualClipboardUpload(id: id, payload: capture()))
                let receipt = try await submit("send", body: body, api: api)
                try check(receipt); sent(peer.name)
            } else {
                let expected = UIPasteboard.general.changeCount
                let command: ManualClipboardCommand = try await api.call("clipboard/manual/read", method: "POST",
                    body: JSONSerialization.data(withJSONObject: ["id": id]))
                do {
                    try await apply(command, api: api, expected: expected)
                    let receipt = ManualClipboardReceipt(id: id, ok: true)
                    remember(receipt, peerID: peer.id, ackPending: true); received(peer.name)
                    try? await ack(receipt, api: api)
                } catch {
                    let receipt = ManualClipboardReceipt(id: id, ok: false, error: error.localizedDescription)
                    remember(receipt, peerID: peer.id, ackPending: true); try? await ack(receipt, api: api); throw error
                }
            }
        } catch { failed(error.localizedDescription) }
    }
    private func poll() async {
        guard active, !busy, !Task.isCancelled else { return }
        responses = responses.filter { Date().timeIntervalSince($0.value.0) < 180 }
        for peer in peers() {
            guard active, !busy, !Task.isCancelled else { return }
            let api = client(peer)
            let expected = UIPasteboard.general.changeCount
            do {
                for value in Array(completed.values) where value.peerID == peer.id && value.ackPending {
                    do { try await ack(value.receipt, api: api) }
                    catch {
                        if !(error is URLError) { remember(value.receipt, peerID: peer.id, ackPending: false) }
                    }
                }
                // A lost response can arrive after the desktop removed its command.
                // Retry the frozen answer, without reading the board a second time.
                for (key, frozen) in Array(responses) where key.hasPrefix(peer.id + ":") {
                    let id = String(key.dropFirst(peer.id.count + 1))
                    let body = try JSONEncoder().encode(ManualClipboardUpload(id: id, payload: frozen.1))
                    let receipt = try await submit("respond", body: body, api: api)
                    remember(receipt, peerID: peer.id, ackPending: false); responses.removeValue(forKey: key)
                    if receipt.ok { sent(peer.name) } else { failed(receipt.error ?? "发送失败") }
                }
                let mailbox: ManualClipboardCommands = try await api.call("clipboard/manual/commands", timeout: 3)
                guard active, !busy, !Task.isCancelled, peers().contains(where: { $0.id == peer.id }) else { return }
                for command in mailbox.commands {
                    guard active, !Task.isCancelled else { return }
                    guard UUID(uuidString: command.id) != nil else { continue }
                    busy = true
                    defer { busy = false }
                    if command.type == "deliver" {
                        if let value = completed[peer.id + ":" + command.id] { try? await ack(value.receipt, api: api); continue }
                        let receipt: ManualClipboardReceipt
                        do {
                            try await apply(command, api: api, expected: expected)
                            receipt = ManualClipboardReceipt(id: command.id, ok: true)
                        } catch {
                            // Suspension leaves the command pending until foreground.
                            if !active || Task.isCancelled { return }
                            receipt = ManualClipboardReceipt(id: command.id, ok: false, error: error.localizedDescription)
                        }
                        remember(receipt, peerID: peer.id, ackPending: true)
                        if receipt.ok { received(peer.name) } else { failed(receipt.error ?? "接收失败") }
                        try? await ack(receipt, api: api)
                    } else if command.type == "request" {
                        if completed[peer.id + ":" + command.id] != nil { continue }
                        let key = peer.id + ":" + command.id
                        let responseBody: Data
                        do {
                            let value: ManualClipboardPayload
                            if let frozen = responses[key] { value = frozen.1 }
                            else {
                                value = try capture()
                                var bufferedBytes: Int = value.imageData?.count ?? 0
                                for frozen in responses.values { bufferedBytes += frozen.1.imageData?.count ?? 0 }
                                guard bufferedBytes <= 67_108_864 else {
                                    throw TransferError.message("剪贴板传输繁忙，请稍后重试")
                                }
                                responses[key] = (Date(), value)
                            }
                            responseBody = try JSONEncoder().encode(ManualClipboardUpload(id: command.id, payload: value))
                        } catch {
                            responseBody = try JSONSerialization.data(withJSONObject: ["id": command.id, "ok": false])
                        }
                        let receipt = try await submit("respond", body: responseBody, api: api)
                        remember(receipt, peerID: peer.id, ackPending: false); responses.removeValue(forKey: key)
                        if receipt.ok { sent(peer.name) } else { failed(receipt.error ?? "发送失败") }
                    }
                }
            } catch { /* Offline polling never reads or changes the clipboard. */ }
        }
    }
}
