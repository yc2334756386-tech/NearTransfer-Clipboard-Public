import AppIntents
import Foundation
import UIKit
import UniformTypeIdentifiers
import CryptoKit
import ImageIO

struct PeerEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "已配对电脑"
    static var defaultQuery = PeerQuery()
    var id: String
    var name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
    var peer: PeerDevice? { RecordStore.peers().first { $0.id == id } }
}
struct PeerQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [PeerEntity] {
        RecordStore.peers().filter { identifiers.contains($0.id) }.map { PeerEntity(id: $0.id, name: $0.name) }
    }
    func suggestedEntities() async throws -> [PeerEntity] { RecordStore.peers().map { PeerEntity(id: $0.id, name: $0.name) } }
}

struct SendFileIntent: AppIntent {
    static var title: LocalizedStringResource = "发送文件到电脑"
    static var description = IntentDescription("将照片、视频或文件加入近传的后台传输队列。")
    static var openAppWhenRun = true
    @Parameter(title: "文件") var file: IntentFile
    @Parameter(title: "电脑") var device: PeerEntity
    static var parameterSummary: some ParameterSummary { Summary("将\(\.$file)发送到\(\.$device)") }
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let peer = device.peer else { throw TransferError.message("请先在近传中配对电脑") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source: URL
        if let url = file.fileURL { source = url }
        else {
            source = folder.appendingPathComponent((file.filename as NSString).lastPathComponent)
            try file.data.write(to: source, options: .atomic)
        }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let manifest = try await Task.detached { try ChunkStore.prepare(source) }.value
        let record = TransferRecord(manifest: manifest, peerID: peer.id, direction: .send,
            sessionID: AppConfig.sessionPrefix + peer.id + ".app")
        try RecordStore.save(record)
        do { try await EnginePool.shared.engine(for: record).start(record.id) }
        catch {
            _ = try? RecordStore.update(record.id) { $0.state = .failed; $0.error = error.localizedDescription }
            throw error
        }
        return .result(dialog: "已加入后台传输")
    }
}

/// A share-sheet Shortcut runs the main app through the system, avoiding the
/// Share Extension's restriction on launching its containing application.
struct OpenSharedFilesIntent: AppIntent {
    static var title: LocalizedStringResource = "在近传中打开并发送"
    static var description = IntentDescription("在分享表单快捷指令中接收文件，打开近传主应用并发送到上次选择的电脑。")
    static var openAppWhenRun = true
    @Parameter(title: "文件") var files: [IntentFile]
    static var parameterSummary: some ParameterSummary { Summary("在近传中发送\(\.$files)") }
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let saved = UserDefaults(suiteName: AppConfig.group)?.string(forKey: "selectedPeerID")
        let peers = RecordStore.peers()
        let peerID = peers.first(where: { $0.id == saved })?.id ?? (peers.count == 1 ? peers.first?.id : nil)
        guard !files.isEmpty else { throw TransferError.message("请将分享表单中的文件作为快捷指令输入") }
        for file in files {
            guard let url = file.fileURL else {
                throw TransferError.message("来源未提供文件地址，请先存到文件 App，再用近传打开；已导入项目仍保留")
            }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let name = try ReceivedFiles.importedName(suggested: file.filename, temporary: url)
            _ = try await Task.detached(priority: .userInitiated) {
                var failure: NSError?, result: Result<ShareImportJob, Error>?
                NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &failure) { source in
                    result = Result { try AppConfig.shareInbox.stage(source, name: name, peerID: peerID) }
                }
                if let failure { throw failure }
                guard let result else { throw ShareImportError.notAFile }
                return try result.get()
            }.value
        }
        NotificationCenter.default.post(name: .init("NearTransferSharedImport"), object: nil)
        return .result(dialog: "已交给近传主应用，开始准备原文件")
    }
}

struct SendClipboardIntent: AppIntent {
    static var title: LocalizedStringResource = "发送手机剪贴板到电脑"
    static var description = IntentDescription("接在系统“获取剪贴板”之后，后台发送文字或图片，不打开近传。未指定电脑时使用上次选择的电脑。")
    static var openAppWhenRun = false
    static var supportedModes: IntentModes { .background }
    @Parameter(title: "剪贴板内容", inputConnectionBehavior: .connectToPreviousIntentResult) var content: IntentFile
    static var parameterSummary: some ParameterSummary { Summary("将\(\.$content)发送到电脑") }
    @Parameter(title: "电脑") var device: PeerEntity?

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let peers = RecordStore.peers()
        let peer: PeerDevice
        if let device {
            guard let chosen = peers.first(where: { $0.id == device.id }) else {
                throw TransferError.message("所选电脑已解除配对，请重新选择")
            }
            peer = chosen
        } else {
            let saved = UserDefaults(suiteName: AppConfig.group)?.string(forKey: "selectedPeerID")
            if let chosen = peers.first(where: { $0.id == saved }) { peer = chosen }
            else if peers.count == 1, let chosen = peers.first { peer = chosen }
            else {
                throw TransferError.message(peers.isEmpty ? "请先在近传中配对电脑" : "请在近传首页选择电脑，或在此快捷指令的“电脑”参数中指定")
            }
        }
        let value = try await captureInput()
        let id = UUID().uuidString.lowercased()
        let api = PeerAPI(peer: peer)
        var received: ManualClipboardReceipt?
        for attempt in 0..<3 {
            do {
                let receipt: ManualClipboardReceipt = try await api.sendClipboard(value, id: id)
                received = receipt
                break
            } catch {
                // The same frozen payload and ID make connection retries safe.
                guard error is URLError, attempt < 2, !Task.isCancelled else { throw error }
                try await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        guard let receipt = received, receipt.id == id else {
            throw TransferError.message("发送结果未能确认，请重新点击发送")
        }
        guard receipt.ok else { throw TransferError.message(receipt.error ?? "电脑未接收，请重试") }
        NotificationCenter.default.post(name: .init("NearTransferClipboardShortcutSent"), object: nil,
            userInfo: ["device": peer.name, "kind": value.kind])
        if value.kind == "image" { return .result(dialog: "图片发送成功，电脑已接收，可以直接粘贴") }
        return .result(dialog: "文字发送成功，电脑已接收，可以直接粘贴")
    }

    @MainActor private func captureInput() throws -> ManualClipboardPayload {
        let scoped = content.fileURL?.startAccessingSecurityScopedResource() ?? false
        defer { if scoped { content.fileURL?.stopAccessingSecurityScopedResource() } }
        let data: Data
        if let url = content.fileURL {
            let size = (try url.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
            guard size <= 128 * 1024 * 1024 else { throw TransferError.message("剪贴板图片最多 128 MB；更大内容请使用文件传输") }
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } else { data = content.data }
        guard !data.isEmpty, data.count <= 128 * 1024 * 1024 else {
            throw TransferError.message("剪贴板为空或内容过大，请先添加系统“获取剪贴板”动作")
        }
        let declaredImage = content.type?.conforms(to: .image) == true
        let declaredText = content.type?.conforms(to: .text) == true
        // Shortcuts often exports copied text as an RTF file. Decode the rich
        // document before considering its bytes to be a plain-text message.
        let header = String(data: data.prefix(256), encoding: .ascii)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let richText = content.type?.conforms(to: .rtf) == true || header.hasPrefix("{\\rtf")
        let richTextWithAttachments = content.type?.conforms(to: .rtfd) == true
        if richText || richTextWithAttachments {
            let documentType: NSAttributedString.DocumentType = richTextWithAttachments ? .rtfd : .rtf
            let document: NSAttributedString
            do {
                document = try NSAttributedString(data: data,
                    options: [.documentType: documentType], documentAttributes: nil)
            } catch {
                throw TransferError.message("无法读取复制的富文本，请重新复制后再发送")
            }
            return try textPayload(document.string)
        }
        // ImageIO can create a source for incomplete or non-image input. A source
        // alone does not mean that a Shortcuts file contains a decodable image.
        var decodedText: String?
        if data.starts(with: [0xFF, 0xFE]) { decodedText = String(data: data, encoding: .utf16LittleEndian) }
        else if data.starts(with: [0xFE, 0xFF]) { decodedText = String(data: data, encoding: .utf16BigEndian) }
        else { decodedText = String(data: data, encoding: .utf8) }
        if let text = decodedText, !declaredImage,
           declaredText || !text.unicodeScalars.contains(where: {
               CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\r" && $0 != "\t"
           }) {
            return try textPayload(text)
        }
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let identifier = CGImageSourceGetType(source),
           UTType(identifier as String)?.conforms(to: .image) == true,
           CGImageSourceGetCount(source) > 0 {
            guard let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = info[kCGImagePropertyPixelWidth] as? Int,
                  let height = info[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0 else {
                throw TransferError.message("图片内容不完整或无法读取，请重新复制图片")
            }
            guard width <= 100_000_000 / height else {
                throw TransferError.message("图片尺寸超过 1 亿像素，请使用文件传输")
            }
            let png: Data
            if data.prefix(8) == Data([137, 80, 78, 71, 13, 10, 26, 10]) { png = data }
            else {
                guard let image = UIImage(data: data), let converted = image.pngData() else {
                    throw TransferError.message("图片无法转换，请重新复制")
                }
                png = converted
            }
            guard png.count <= 128 * 1024 * 1024 else { throw TransferError.message("图片转换后超过 128 MB，请使用文件传输") }
            let hash = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
            return ManualClipboardPayload(kind: "image", imageData: png, imageSHA256: hash, imageBytes: png.count)
        }
        if !declaredImage, let text = decodedText { return try textPayload(text) }
        throw TransferError.message("内容无法读取，请把“剪贴板内容”连接到系统“获取剪贴板”的输出")
    }

    private func textPayload(_ value: String) throws -> ManualClipboardPayload {
        let text = value.hasPrefix("\u{FEFF}") ? String(value.dropFirst()) : value
        guard !text.isEmpty else { throw TransferError.message("剪贴板文字为空") }
        guard text.utf8.count <= 65536 else {
            throw TransferError.message("剪贴板文字最多 64 KB，请将更长内容作为文件发送")
        }
        return ManualClipboardPayload(kind: "text", text: text)
    }
}

struct SendTextIntent: AppIntent {
    static var title: LocalizedStringResource = "发送文本到电脑"
    static var description = IntentDescription("与快捷指令的“获取剪贴板”组合，将文字发送到电脑，不需要更换输入法。")
    @Parameter(title: "文本") var text: String
    @Parameter(title: "电脑") var device: PeerEntity
    static var parameterSummary: some ParameterSummary { Summary("将\(\.$text)接力到\(\.$device)") }
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let peer = device.peer else { throw TransferError.message("请先配对电脑") }
        guard text.utf8.count <= 64 * 1024 else { throw TransferError.message("文本不能超过 64 KB") }
        let body = ManualClipboardUpload(id: UUID().uuidString.lowercased(), payload: ManualClipboardPayload(kind: "text", text: text))
        let receipt: ManualClipboardReceipt = try await PeerAPI(peer: peer).call("clipboard/manual/send", method: "POST", body: JSONEncoder().encode(body))
        guard receipt.ok else { throw TransferError.message(receipt.error ?? "发送失败，请重试") }
        return .result(dialog: "发送成功，电脑已接收")
    }
}

struct GetRemoteClipboardIntent: AppIntent {
    static var title: LocalizedStringResource = "获取电脑剪贴板"
    static var description = IntentDescription("返回电脑上的文本。后接“复制到剪贴板”即可在 iPhone 中粘贴。")
    @Parameter(title: "电脑") var device: PeerEntity
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let peer = device.peer else { throw TransferError.message("请先配对电脑") }
        let api = PeerAPI(peer: peer), id = UUID().uuidString.lowercased()
        let command: ManualClipboardCommand = try await api.call("clipboard/manual/read", method: "POST",
            body: JSONSerialization.data(withJSONObject: ["id": id]))
        let text = command.payload?.kind == "text" ? command.payload?.text : nil
        let receipt = ManualClipboardReceipt(id: id, ok: text != nil)
        let _: ManualClipboardReceipt = try await api.call("clipboard/manual/ack", method: "POST", body: JSONEncoder().encode(receipt))
        guard let text else { throw TransferError.message("电脑剪贴板是图片，请在近传首页点“使用电脑”") }
        return .result(value: text)
    }
}

struct ResumeTransfersIntent: AppIntent {
    static var title: LocalizedStringResource = "继续未完成的传输"
    static var openAppWhenRun = true
    func perform() async throws -> some IntentResult & ProvidesDialog {
        for record in RecordStore.all() where record.state == .paused || record.state == .failed || record.state == .queued {
            try await EnginePool.shared.engine(for: record).retry(record.id)
        }
        return .result(dialog: "已恢复传输")
    }
}

struct NearTransferShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SendClipboardIntent(), phrases: ["用\(.applicationName)发送手机剪贴板", "用\(.applicationName)发送剪贴板到电脑"], shortTitle: "发送手机剪贴板", systemImageName: "doc.on.clipboard")
        AppShortcut(intent: GetRemoteClipboardIntent(), phrases: ["用\(.applicationName)获取电脑剪贴板"], shortTitle: "获取电脑剪贴板", systemImageName: "document.on.clipboard")
        AppShortcut(intent: SendFileIntent(), phrases: ["用\(.applicationName)发送文件"], shortTitle: "发送文件", systemImageName: "arrow.up.document")
        AppShortcut(intent: OpenSharedFilesIntent(), phrases: ["用\(.applicationName)发送分享文件"], shortTitle: "打开并发送", systemImageName: "square.and.arrow.up")
        AppShortcut(intent: SendTextIntent(), phrases: ["用\(.applicationName)发送文本"], shortTitle: "发送文本", systemImageName: "text.bubble")
        AppShortcut(intent: ResumeTransfersIntent(), phrases: ["用\(.applicationName)继续传输"], shortTitle: "继续传输", systemImageName: "arrow.clockwise")
    }
}
