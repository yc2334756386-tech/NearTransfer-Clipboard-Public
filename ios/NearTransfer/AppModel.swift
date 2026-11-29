import SwiftUI
import UIKit
import Combine

struct ClipboardBanner: Identifiable {
    let id = UUID()
    var device: String
    var title: String?
    var message: String?
    var failed = false
    var recordID: String?
    var fileName: String?
}

@MainActor final class AppModel: ObservableObject {
    @Published var peers = RecordStore.peers()
    @Published var records = RecordStore.all()
    @Published var selectedPeerID = UserDefaults(suiteName: AppConfig.group)?.string(forKey: "selectedPeerID") {
        didSet {
            clipboardBanner = nil
            UserDefaults(suiteName: AppConfig.group)?.set(selectedPeerID, forKey: "selectedPeerID")
        }
    }
    @Published var preparing = false
    @Published var sharedImports: [ShareImportJob] = []
    @Published var sharedImportStatus = ""
    @Published var importingShares = false
    @Published var notice: String?
    @Published var clipboardBanner: ClipboardBanner?
    @Published var clipboardBusy = false
    @Published var clipboardStatus = "点击后接力文字或图片，对方直接接收。"
    @Published var clipboardNotifications = UserDefaults(suiteName: AppConfig.group)?.object(forKey: "clipboardNotifications") as? Bool ?? true {
        didSet { UserDefaults(suiteName: AppConfig.group)?.set(clipboardNotifications, forKey: "clipboardNotifications") }
    }
    @Published var online: Set<String> = []
    @Published var speed: Double = 0
    private var timer: Timer?
    private let clipboardSync = ClipboardSync()
    private var lastBytes: Int64 = 0
    private var lastTick = Date()
    private var refreshing = false
    private var resolving: Set<String> = []
    private var knownCompleted = Set(UserDefaults(suiteName: AppConfig.group)?.stringArray(forKey: "completionBannerSeen")
        ?? RecordStore.all().filter { $0.state == .completed }.map(\.id))
    private var lastHaptic = Date.distantPast
    init() {
        // Persist the baseline before a background daemon can relaunch us.
        UserDefaults(suiteName: AppConfig.group)?.set(Array(knownCompleted), forKey: "completionBannerSeen")
    }
    var selectedPeer: PeerDevice? { peers.first { $0.id == selectedPeerID } ?? peers.first }
    var activeRecords: [TransferRecord] { records.filter { $0.state != .completed } }
    var completedRecords: [TransferRecord] { records.filter { $0.state == .completed } }

    func activate() {
        guard timer == nil else { return }
        peers = RecordStore.peers(); reload()
        AppConfig.shareInbox.cleanAbandoned()
        clipboardSync.received = { [weak self] device in
            self?.clipboardResult(title: "接收成功", message: "来自 \(device)，可以直接粘贴。", device: device)
        }
        clipboardSync.sent = { [weak self] device in
            self?.clipboardResult(title: "发送成功", message: "\(device) 已接收，可以直接粘贴。", device: device)
        }
        clipboardSync.failed = { [weak self] message in
            self?.clipboardStatus = message
            self?.showBanner(ClipboardBanner(device: "", title: "剪贴板接力未完成", message: message, failed: true))
        }
        clipboardSync.busyChanged = { [weak self] value in self?.clipboardBusy = value }
        clipboardSync.start(peers: { [weak self] in self?.peers ?? [] })
        timer?.invalidate()
        lastBytes = records.reduce(0) { $0 + $1.transferredBytes }; lastTick = Date()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        Task {
            await EnginePool.shared.setForeground(true)
            await processSharedImports()
            // Reattach all background sessions, including those created by the share extension.
            for record in records where record.state != .completed {
                (try? EnginePool.shared.engine(for: record))?.connect()
                if record.state == .failed {
                    do { try await EnginePool.shared.engine(for: record).retry(record.id) }
                    catch { markFailure(record.id, error) }
                } else if record.state == .queued || record.state == .transferring || record.state == .verifying {
                    do { try await EnginePool.shared.engine(for: record).start(record.id) }
                    catch { markFailure(record.id, error) }
                }
            }
            await refresh()
        }
    }
    func deactivate() {
        timer?.invalidate(); timer = nil; speed = 0; clipboardSync.stop()
        let handoff = UIApplication.shared.beginBackgroundTask(withName: "NearTransfer handoff")
        Task {
            await EnginePool.shared.setForeground(false)
            if handoff != .invalid { UIApplication.shared.endBackgroundTask(handoff) }
        }
    }
    func clipboardResult(title: String, message: String, device: String) {
        clipboardStatus = "\(title) · \(message)"
        if clipboardNotifications { showBanner(ClipboardBanner(device: device, title: title, message: message)) }
    }
    func manualClipboard(send: Bool) async {
        guard let peer = selectedPeer else { notice = "请先配对一台电脑"; return }
        clipboardStatus = send ? "正在发送本机剪贴板…" : "正在获取电脑剪贴板…"
        await clipboardSync.perform(send: send, peer: peer)
    }
    func showBanner(_ banner: ClipboardBanner) {
        clipboardBanner = banner
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if self?.clipboardBanner?.id == banner.id { self?.clipboardBanner = nil }
        }
    }
    func reload() {
        records = RecordStore.all()
        let completed = records.filter { $0.state == .completed }
        let fresh = completed.filter { !knownCompleted.contains($0.id) }
        guard UIApplication.shared.applicationState == .active else { return }
        knownCompleted.formUnion(completed.map(\.id))
        if !fresh.isEmpty {
            UserDefaults(suiteName: AppConfig.group)?.set(Array(knownCompleted), forKey: "completionBannerSeen")
        }
        if let record = fresh.first {
            showBanner(ClipboardBanner(device: record.direction == .receive ? "已收到文件" : "文件已送达",
                recordID: record.id, fileName: fresh.count > 1 ? "\(record.manifest.name) 等 \(fresh.count) 个文件" : record.manifest.name))
            if UIApplication.shared.applicationState == .active && Date().timeIntervalSince(lastHaptic) > 0.8 {
                UINotificationFeedbackGenerator().notificationOccurred(.success); lastHaptic = Date()
            }
        }
    }
    private func tick() {
        reload()
        Task { await processSharedImports() }
        let now = Date(), bytes = records.reduce(Int64(0)) { $0 + $1.transferredBytes }
        speed = max(0, Double(bytes - lastBytes) / max(0.1, now.timeIntervalSince(lastTick)))
        lastBytes = bytes; lastTick = now
        if Int(now.timeIntervalSince1970) % 6 == 0 { Task { await refresh() } }
    }
    func markFailure(_ id: String, _ error: Error) {
        _ = try? RecordStore.update(id) { value in
            if value.state != .paused && value.state != .completed { value.state = .failed; value.error = error.localizedDescription }
        }
        notice = error.localizedDescription; reload()
    }
    func addPeer(_ peer: PeerDevice) throws {
        peers.removeAll { $0.id == peer.id }; peers.append(peer)
        try RecordStore.savePeers(peers); selectedPeerID = peer.id
        online.insert(peer.id)
    }
    func updateAddress(_ peer: PeerDevice, address: String) throws {
        guard let index = peers.firstIndex(where: { $0.id == peer.id }) else { return }
        peers[index].baseURL = try PeerAPI.endpoint(address)
        try RecordStore.savePeers(peers)
        notice = "地址已更新，可以继续未完成的传输。"
    }
    func forget(_ peer: PeerDevice) async {
        for record in activeRecords where record.peerID == peer.id {
            try? await EnginePool.shared.engine(for: record).pause(record.id)
        }
        struct Reply: Decodable { var ok: Bool }
        let _: Reply? = try? await PeerAPI(peer: peer).call("pair/self", method: "DELETE")
        let remaining = peers.filter { $0.id != peer.id }
        do {
            try RecordStore.savePeers(remaining); peers = remaining
            Keychain.remove("token.\(peer.id)"); online.remove(peer.id)
            if selectedPeerID == peer.id { selectedPeerID = remaining.first?.id }
            reload()
        } catch { notice = error.localizedDescription }
    }
    func deleteRecord(_ record: TransferRecord) async {
        do {
            let engine = try? EnginePool.shared.engine(for: record)
            try RecordStore.delete(record.id)
            reload()
            await engine?.cancelDeleted(record.id)
            if let peer = peers.first(where: { $0.id == record.peerID }) {
                struct Reply: Decodable { var ok: Bool }
                // Dismiss a pending PC offer so the next refresh does not
                // download it again. The local tombstone also works offline.
                if record.direction == .receive || record.state != .completed {
                    let _: Reply? = try? await PeerAPI(peer: peer).call("\(record.direction == .receive ? "outgoing" : "transfers")/\(record.id)", method: "DELETE")
                }
            }
        } catch { notice = error.localizedDescription }
    }
    func reconcileNearby(_ candidates: [DiscoveredPeer]) async {
        for candidate in candidates {
            guard let saved = peers.first(where: { $0.id == candidate.id }),
                  saved.baseURL != candidate.address, !resolving.contains(saved.id) else { continue }
            resolving.insert(saved.id)
            defer { resolving.remove(saved.id) }
            do {
                var updated = saved
                updated.baseURL = try PeerAPI.endpoint(candidate.address)
                // Discovery cannot replace stored trust: verify the previous certificate pin.
                let info: PeerInfo = try await PeerAPI(peer: updated).call("info", authenticated: false)
                guard info.id == saved.id, info.fingerprint == saved.fingerprint,
                      let index = peers.firstIndex(where: { $0.id == saved.id }) else { continue }
                peers[index] = updated; try RecordStore.savePeers(peers)
                await refresh()
                for record in records where record.peerID == saved.id && record.state == .failed {
                    do { try await EnginePool.shared.engine(for: record).retry(record.id) }
                    catch { markFailure(record.id, error) }
                }
            } catch { online.remove(saved.id) }
        }
    }
    func send(_ source: URL, to peer: PeerDevice? = nil) async {
        guard let peer = peer ?? selectedPeer else { notice = "请先配对一台电脑"; return }
        preparing = true
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() }; preparing = false }
        do {
            let manifest = try await Task.detached(priority: .userInitiated) { try ChunkStore.prepareCoordinated(source) }.value
            let record = TransferRecord(manifest: manifest, peerID: peer.id, direction: .send,
                sessionID: AppConfig.sessionPrefix + peer.id + ".app")
            try RecordStore.save(record); reload()
            do { try await EnginePool.shared.engine(for: record).start(record.id) }
            catch { markFailure(record.id, error) }
        } catch { notice = error.localizedDescription }
    }
    /// The Files app can open a security-scoped document directly in the main
    /// app. Snapshot once, then process it with the same durable share queue.
    func openSharedURL(_ url: URL) async {
        if url.scheme?.lowercased() == "neartransfer", url.host == "share-inbox" {
            await processSharedImports(); return
        }
        guard url.isFileURL else { return }
        if let peer = selectedPeer {
            // Direct open-in-place path: read the selected original into the
            // resumable chunks once, without a separate full-size import copy.
            await send(url, to: peer); return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let peerID = selectedPeer?.id
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                var failure: NSError?, result: Result<ShareImportJob, Error>?
                NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &failure) { file in
                    result = Result { try AppConfig.shareInbox.stage(file, name: url.lastPathComponent, peerID: peerID) }
                }
                if let failure { throw failure }
                guard let result else { throw ShareImportError.notAFile }
                return try result.get()
            }.value
            await processSharedImports()
        } catch { notice = "无法导入文件：\(error.localizedDescription)" }
    }
    func retrySharedImports() async {
        guard !importingShares else { return }
        for var job in AppConfig.shareInbox.all() {
            job.error = nil
            if let peer = selectedPeer { job.peerID = peer.id }
            try? AppConfig.shareInbox.save(job)
        }
        await processSharedImports()
    }
    func removeSharedImport(_ job: ShareImportJob) {
        guard !importingShares else { return }
        do { try AppConfig.shareInbox.remove(job); sharedImports = AppConfig.shareInbox.all() }
        catch { notice = error.localizedDescription }
    }
    func processSharedImports() async {
        guard !importingShares, UIApplication.shared.applicationState == .active else { return }
        sharedImports = AppConfig.shareInbox.all()
        guard !sharedImports.isEmpty else { return }
        importingShares = true
        defer { importingShares = false; sharedImports = AppConfig.shareInbox.all(); reload() }
        for var job in sharedImports {
            guard UIApplication.shared.applicationState == .active else { break }
            if job.error != nil { continue }
            if RecordStore.isDeleted(job.id) { try? AppConfig.shareInbox.remove(job); continue }
            if (try? RecordStore.read(job.id)) != nil {
                // The transfer journal already owns all chunks after a restart.
                try? AppConfig.shareInbox.remove(job); continue
            }
            let target = job.peerID ?? selectedPeer?.id
            guard let peer = peers.first(where: { $0.id == target }) else {
                sharedImportStatus = "请先选择或配对电脑，再发送分享的文件"; continue
            }
            job.peerID = peer.id
            sharedImportStatus = "正在准备原文件：\(job.name)"
            do {
                try AppConfig.shareInbox.save(job)
                let source = try AppConfig.shareInbox.source(job), id = job.id
                let manifest = try await Task.detached(priority: .userInitiated) { try ChunkStore.prepare(source, id: id) }.value
                let record = TransferRecord(manifest: manifest, peerID: peer.id, direction: .send,
                    sessionID: AppConfig.sessionPrefix + peer.id + ".app")
                try RecordStore.save(record)
                // Only delete the source after a durable journal owns its chunks.
                try? AppConfig.shareInbox.remove(job); reload()
                do { try await EnginePool.shared.engine(for: record).start(record.id) }
                catch { markFailure(record.id, error) }
                sharedImportStatus = "已加入主应用的传输记录"
            } catch {
                job.error = error.localizedDescription
                try? AppConfig.shareInbox.save(job)
                sharedImportStatus = "\(job.name)：\(error.localizedDescription)"
            }
        }
    }
    func receive(_ manifest: FileManifest, from peer: PeerDevice) async throws {
        try manifest.validate()
        if RecordStore.isDeleted(manifest.id) { return }
        if let existing = records.first(where: { $0.id == manifest.id }) {
            guard existing.peerID == peer.id, existing.manifest == manifest else { throw TransferError.message("文件身份冲突，已停止接收") }
            if existing.state == .completed {
                struct Ack: Decodable { var ok: Bool }
                let _: Ack = try await PeerAPI(peer: peer).call("outgoing/\(manifest.id)/ack", method: "POST", body: Data("{}".utf8))
            }
            return
        }
        try RecordStore.prepareFolder(manifest.id)
        let record = TransferRecord(manifest: manifest, peerID: peer.id, direction: .receive,
            sessionID: AppConfig.sessionPrefix + peer.id + ".app")
        try RecordStore.save(record); reload()
        Task {
            if let data = try? await PeerAPI(peer: peer).thumbnail(manifest.id) {
                try? data.write(to: MediaStore.thumbnail(manifest.id), options: .atomic)
            }
        }
        do { try await EnginePool.shared.engine(for: record).start(record.id) }
        catch { markFailure(record.id, error) }
    }
    func refresh() async {
        guard !refreshing else { return }; refreshing = true
        defer { refreshing = false }
        for peer in peers {
            do {
                let inbox: Inbox = try await PeerAPI(peer: peer).call("inbox")
                online.insert(peer.id)
                for manifest in inbox.files { try await receive(manifest, from: peer) }
            } catch { online.remove(peer.id) }
        }
        reload()
    }
    func toggle(_ record: TransferRecord) async {
        do {
            let engine = try EnginePool.shared.engine(for: record)
            if record.state == .transferring || record.state == .queued { try await engine.pause(record.id) }
            else { try await engine.retry(record.id) }
        } catch { markFailure(record.id, error) }
        reload()
    }
    func cleanCompleted() {
        for record in completedRecords {
            for index in record.manifest.chunks.indices { try? RecordStore.fm.removeItem(at: RecordStore.part(record.id, index)) }
        }
        notice = "已清理完成任务的暂存分块，接收的原文件保留在“文件”App 中"
    }
}
