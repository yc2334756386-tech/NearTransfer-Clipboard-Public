import UIKit
import SwiftUI
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        let providers = items.flatMap { $0.attachments ?? [] }
        let host = UIHostingController(rootView: ShareView(providers: providers, openApp: { [weak self] completion in
            guard let context = self?.extensionContext, let url = URL(string: "neartransfer://share-inbox") else { completion(false); return }
            // Share extensions may be refused by iOS. Never use responder-chain
            // UIApplication/private selectors; keep the durable queue on refusal.
            context.open(url) { opened in DispatchQueue.main.async { completion(opened) } }
        }, finish: { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil)
        }, cancel: { [weak self] in
            self?.extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
        }))
        addChild(host); host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([host.view.topAnchor.constraint(equalTo: view.topAnchor), host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor), host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor)])
        host.didMove(toParent: self)
    }
}

struct ShareView: View {
    let providers: [NSItemProvider]
    let openApp: (@escaping (Bool) -> Void) -> Void
    let finish: () -> Void
    let cancel: () -> Void
    @State private var peers = RecordStore.peers()
    @StateObject private var discovery = Discovery()
    @State private var pairing: DiscoveredPeer?
    @State private var deletingPeer: PeerDevice?
    @State private var pending = RecordStore.all().filter { $0.state != .completed }
    @State private var selected: String?
    @State private var busy = false
    @State private var error: String?
    @State private var prepared = 0
    @State private var queued: [String] = []
    @State private var progress: Double = 0
    @State private var importProgress = Progress(totalUnitCount: 1000)
    @State private var currentName = ""
    @State private var handoffComplete = false
    @State private var opening = false
    @State private var openDeclined = false
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label("\(providers.count) 个项目", systemImage: "square.and.arrow.up").font(.headline)
                    Text(AppConfig.hasSharedContainer ? "把原文件交给近传主应用，再由主应用分块和传送。此面板不再校验大文件或生成缩略图。" : "当前签名没有共享空间，无法交给主应用。发送期间请保持此面板打开；大文件建议在近传内选择。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                if !handoffComplete { Section(AppConfig.hasSharedContainer ? "主应用的接收电脑" : "发送到") {
                    if peers.isEmpty { Text(AppConfig.hasSharedContainer ? "可先交给近传，打开主应用后配对电脑再发送。" : "正在查找同一局域网的电脑，请保持电脑端近传运行。").font(.footnote).foregroundStyle(.secondary) }
                    ForEach(peers) { peer in
                        HStack {
                            Button { selected = peer.id } label: {
                                HStack { Label(peer.name, systemImage: "laptopcomputer"); Spacer(); if selected == peer.id { Image(systemName: "checkmark") } }
                            }.buttonStyle(.borderless).disabled(busy)
                            Button { deletingPeer = peer } label: { Image(systemName: "trash").foregroundStyle(.secondary) }
                                .buttonStyle(.borderless).accessibilityLabel("删除设备").disabled(busy)
                        }
                    }
                    ForEach(discovery.nearby.filter { candidate in !peers.contains { $0.id == candidate.id } }) { candidate in
                        Button { pairing = candidate } label: { HStack { Label(candidate.name, systemImage: "laptopcomputer"); Spacer(); Text("连接") } }.disabled(busy)
                    }
                } }
                if !AppConfig.hasSharedContainer {
                    Section {
                        Text("独立分享模式：当前签名未提供共享空间，因此需在此确认一次电脑。确认会保存，下次无需重复。主应用的配对仍可继续使用。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !pending.isEmpty {
                        Section("上次未完成") {
                            ForEach(pending) { record in
                                HStack {
                                    Text(record.manifest.name).lineLimit(1)
                                    Spacer()
                                    Button("继续") {
                                        guard let peer = peers.first(where: { $0.id == record.peerID }) else { error = "请先连接原来的电脑"; return }
                                        busy = true; error = nil
                                        Task {
                                            do {
                                                try await ForegroundSender(peer: peer).send(record.id)
                                                pending.removeAll { $0.id == record.id }
                                            } catch { self.error = error.localizedDescription }
                                            busy = false
                                        }
                                    }.disabled(busy)
                                }
                            }
                        }
                    }
                }
                if busy { Section {
                    ProgressView(value: progress)
                    Text(AppConfig.hasSharedContainer ? "正在交接第 \(min(prepared + 1, providers.count))/\(providers.count) 项" : "正在发送，请稍候…").font(.footnote)
                    if !currentName.isEmpty { Text(currentName).lineLimit(2).font(.caption).foregroundStyle(.secondary) }
                    if AppConfig.hasSharedContainer { Text("云端文件仍需先由来源 App 下载或导出；请等原文件准备完成。").font(.caption).foregroundStyle(.secondary) }
                } }
                if let error { Section { Text(error).foregroundStyle(.red).font(.footnote) } }
                if handoffComplete {
                    Section {
                        Label("已交接 \(prepared) 个原文件", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        Text(openDeclined ? "iOS 未允许分享面板打开主应用。点下方完成，再打开近传，文件会自动开始发送，无需重选。" : "打开近传后自动开始传送，无需重新选择文件。").font(.footnote).foregroundStyle(.secondary)
                        Button(opening ? "正在打开近传…" : "打开近传继续传送", action: requestOpen).disabled(opening)
                        Button("完成，稍后打开近传", action: finish)
                    }
                } else { Section {
                    Button {
                        busy = true; error = nil
                        if AppConfig.hasSharedContainer { Task { await handoff() } }
                        else if let peer = peers.first(where: { $0.id == selected }) { Task { await send(to: peer) } }
                        else { busy = false }
                    } label: {
                        HStack { Spacer(); if busy { ProgressView(); Text("\(prepared)/\(providers.count)") } else { Text(AppConfig.hasSharedContainer ? "在近传中发送" : queued.isEmpty ? "发送" : "继续发送").fontWeight(.semibold) }; Spacer() }
                    }.disabled(busy || (!AppConfig.hasSharedContainer && selected == nil) || providers.isEmpty)
                } }
            }.navigationTitle("近传").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) {
                    Button(busy && AppConfig.hasSharedContainer ? "停止准备" : "取消") {
                        if busy { importProgress.cancel() }
                        else if prepared > 0 { finish() } else { cancel() }
                    }.disabled(busy && !AppConfig.hasSharedContainer)
                } }
                .onAppear {
                    let saved = UserDefaults(suiteName: AppConfig.group)?.string(forKey: "selectedPeerID")
                    selected = peers.first(where: { $0.id == saved })?.id ?? peers.first?.id
                }
                .task { discovery.start() }
                .task(id: busy) {
                    while busy && !Task.isCancelled {
                        if AppConfig.hasSharedContainer {
                            progress = (Double(prepared) + min(1, importProgress.fractionCompleted)) / Double(max(providers.count, 1))
                        } else {
                            progress = queued.compactMap { try? RecordStore.read($0) }.reduce(0) { $0 + $1.progress } / Double(max(providers.count, 1))
                        }
                        do { try await Task.sleep(nanoseconds: 250_000_000) } catch { break }
                    }
                }
                .onDisappear {
                    discovery.stop()
                    if busy && AppConfig.hasSharedContainer { importProgress.cancel() }
                }
                .onChange(of: discovery.nearby) { _, candidates in
                    for candidate in candidates {
                        if let index = peers.firstIndex(where: { $0.id == candidate.id && $0.fingerprint == candidate.fingerprint }) {
                            peers[index].baseURL = candidate.address
                        }
                    }
                    try? RecordStore.savePeers(peers)
                }
                .sheet(item: $pairing) { candidate in
                    QuickPairView(candidate: candidate) { peer in
                        var updated = RecordStore.peers().filter { $0.id != peer.id }; updated.append(peer)
                        try RecordStore.savePeers(updated); peers = updated; selected = peer.id
                    }
                }
                .confirmationDialog("删除这台设备？", isPresented: Binding(get: { deletingPeer != nil }, set: { if !$0 { deletingPeer = nil } }), titleVisibility: .visible) {
                    if let peer = deletingPeer {
                        Button("删除 \(peer.name)", role: .destructive) {
                            Task {
                                for record in RecordStore.all() where record.peerID == peer.id && record.state != .completed {
                                    try? await EnginePool.shared.engine(for: record).pause(record.id)
                                }
                                struct Reply: Decodable { var ok: Bool }
                                let _: Reply? = try? await PeerAPI(peer: peer).call("pair/self", method: "DELETE")
                                peers.removeAll { $0.id == peer.id }; try? RecordStore.savePeers(peers); Keychain.remove("token.\(peer.id)")
                                selected = peers.first?.id
                            }
                            deletingPeer = nil
                        }
                    }
                } message: { Text("再次发送需要重新配对，已保存的原文件保留。") }
        }
    }
    @MainActor private func requestOpen() {
        opening = true
        openApp { opened in
            opening = false; openDeclined = !opened
            if opened { finish() }
        }
    }
    @MainActor private func handoff() async {
        do {
            for provider in providers.dropFirst(prepared) {
                currentName = provider.suggestedName ?? "正在读取原文件…"
                importProgress = Progress(totalUnitCount: 1000)
                _ = try await ImportedFile.stage(provider, inbox: AppConfig.shareInbox, peerID: selected, progress: importProgress)
                prepared += 1
            }
            busy = false; handoffComplete = true; requestOpen()
        } catch {
            self.error = error is CancellationError ? "已停止准备。已交接的 \(prepared) 项仍会保留，打开近传即可继续。" : error.localizedDescription
            busy = false
        }
    }
    @MainActor private func send(to peer: PeerDevice) async {
        do {
            for id in queued {
                if let record = try? RecordStore.read(id), record.state != .completed { try await sendRecord(record, to: peer) }
            }
            for provider in providers.dropFirst(prepared) {
                let url = try await ImportedFile.copy(provider)
                defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                let manifest = try await Task.detached { try ChunkStore.prepare(url) }.value
                let record = TransferRecord(manifest: manifest, peerID: peer.id, direction: .send, sessionID: AppConfig.sessionPrefix + peer.id + ".share")
                try RecordStore.save(record); queued.append(record.id); prepared += 1
                try await sendRecord(record, to: peer)
            }
            finish()
        } catch { self.error = error.localizedDescription; busy = false }
    }
    private func sendRecord(_ record: TransferRecord, to peer: PeerDevice) async throws {
        guard record.peerID == peer.id else { throw TransferError.message("请选回原来的电脑继续发送，或取消后重新分享") }
        do {
            if AppConfig.hasSharedContainer { try await EnginePool.shared.engine(for: record).start(record.id) }
            else { try await ForegroundSender(peer: peer).send(record.id) }
        } catch {
            _ = try? RecordStore.update(record.id) { $0.state = .failed; $0.error = error.localizedDescription }
            throw error
        }
    }
}
