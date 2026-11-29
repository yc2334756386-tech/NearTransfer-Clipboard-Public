import SwiftUI
import Photos
import UIKit
import PhotosUI
import UniformTypeIdentifiers
import QuickLook

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var discovery = Discovery()
    @Environment(\.scenePhase) private var phase
    @State private var pairing = false
    @State private var pairAddress = ""
    @State private var nearbyPair: DiscoveredPeer?
    @State private var openedRecord: TransferRecord?
    var body: some View {
        TabView {
            Tab("传送", systemImage: "dot.radiowaves.left.and.right") {
                NavigationStack { HomeView(discovery: discovery, pair: openPair, pairNearby: { nearbyPair = $0 }) }
            }
            Tab("记录", systemImage: "clock.arrow.circlepath") { NavigationStack { HistoryView() } }
            Tab("设置", systemImage: "gearshape") { NavigationStack { SettingsView(pair: { openPair("") }) } }
        }
        .tint(.blue)
        .overlay(alignment: .top) {
            if let banner = model.clipboardBanner {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Image(systemName: banner.failed ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(banner.failed ? .orange : .blue)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(banner.title ?? banner.device).font(.subheadline.weight(.semibold))
                            Text(banner.message ?? banner.fileName ?? "来自 \(banner.device)，可以直接粘贴。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Button { model.clipboardBanner = nil } label: { Image(systemName: "xmark") }
                            .accessibilityLabel("关闭剪贴板提醒")
                    }
                    if let id = banner.recordID {
                        Button("查看文件", systemImage: "doc.viewfinder") {
                            openedRecord = try? RecordStore.read(id); model.clipboardBanner = nil
                        }.font(.subheadline.weight(.medium)).buttonStyle(.bordered)
                    }
                }
                .padding(16).glassEffect(.regular, in: .rect(cornerRadius: 22))
                .frame(maxWidth: 480)
                .padding(.horizontal, 16).padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
                .accessibilityElement(children: .contain)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.clipboardBanner?.id)
        .sheet(isPresented: $pairing) { PairView(address: pairAddress) }
        .sheet(item: $nearbyPair) { QuickPairView(candidate: $0) { peer in try model.addPeer(peer); await model.refresh() } }
        .sheet(item: $openedRecord) { RecordDetailView(recordID: $0.id) }
        .alert("近传", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("好", role: .cancel) { model.notice = nil }
        } message: { Text(model.notice ?? "") }
        .task { discovery.start(); model.activate(); openNotifiedFile() }
        .onOpenURL { url in Task { await model.openSharedURL(url) } }
        .onReceive(NotificationCenter.default.publisher(for: .init("NearTransferSharedImport"))) { _ in
            Task { await model.processSharedImports() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .init("NearTransferClipboardShortcutSent"))) { note in
            guard let device = note.userInfo?["device"] as? String else { return }
            let kind = note.userInfo?["kind"] as? String == "image" ? "图片" : "文字"
            model.clipboardResult(title: "发送成功", message: "\(kind)已发送到 \(device)，可以直接粘贴。", device: device)
        }
        .onReceive(NotificationCenter.default.publisher(for: .init("NearTransferOpenRecord"))) { _ in openNotifiedFile() }
        .onChange(of: discovery.nearby) { _, peers in Task { await model.reconcileNearby(peers) } }
        .onChange(of: phase) { _, newValue in
            if newValue == .active { discovery.start(); model.activate(); openNotifiedFile() }
            else if newValue == .background { discovery.stop(); model.deactivate() }
        }
    }
    private func openNotifiedFile() {
        guard let id = UserDefaults.standard.string(forKey: "openTransfer"), let record = try? RecordStore.read(id) else { return }
        openedRecord = record; UserDefaults.standard.removeObject(forKey: "openTransfer")
    }
    private func openPair(_ address: String) { pairAddress = address; pairing = true }
}

struct HomeView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var discovery: Discovery
    let pair: (String) -> Void
    let pairNearby: (DiscoveredPeer) -> Void
    @State private var importFiles = false
    @State private var importMedia = false
    @State private var deletingPeer: PeerDevice?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                securityCaption
                clipboardActions
                if !model.sharedImports.isEmpty { sharedImportSection }
                welcomeSection
                deviceSection
                transferActions
                if model.preparing || model.importingShares {
                    HStack(spacing: 10) { ProgressView(); Text("正在准备原文件，完成后即可退到后台").font(.footnote).foregroundStyle(.secondary) }
                }
                activeTransfers
                recentTransfer
                Label("开始传输后，可以切换到其他 App", systemImage: "rectangle.on.rectangle")
                    .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity)
            }.padding(.horizontal, 24).padding(.bottom, 30)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("近传")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { Task { await model.refresh() } } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("刷新设备")
            }
        }
        .refreshable { await model.refresh() }
        .sheet(isPresented: $importFiles) {
            DocumentPicker { result in
                importFiles = false
                switch result {
                case .success(let urls):
                    Task {
                        for url in urls {
                            await model.send(url)
                            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                        }
                    }
                case .failure(let error): model.notice = "无法导入文件：\(error.localizedDescription)"
                }
            }
        }
        .confirmationDialog("删除这台已配对设备？", isPresented: Binding(get: { deletingPeer != nil }, set: { if !$0 { deletingPeer = nil } }), titleVisibility: .visible) {
            if let peer = deletingPeer { Button("删除 \(peer.name)", role: .destructive) { Task { await model.forget(peer) }; deletingPeer = nil } }
        } message: { Text("此设备未完成的传输将暂停，再次连接需要配对。") }
        .sheet(isPresented: $importMedia) {
            MediaPicker { results in
                importMedia = false
                Task {
                    for result in results {
                        do {
                            let url = try await ImportedFile.copy(result.itemProvider)
                            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                            await model.send(url)
                        } catch { model.notice = error.localizedDescription }
                    }
                }
            }
        }
    }

    private var sharedImportSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("分享的原文件 · \(model.sharedImports.count) 项", systemImage: "square.and.arrow.down.on.square").font(.headline)
            Text(model.sharedImportStatus.isEmpty ? "打开近传后自动准备并发送，无需重新选择。" : model.sharedImportStatus)
                .font(.footnote).foregroundStyle(.secondary)
            ForEach(model.sharedImports.prefix(4)) { job in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(job.name).lineLimit(1)
                        if let error = job.error { Text(error).font(.caption).foregroundStyle(.red).lineLimit(2) }
                    }
                    Spacer()
                    if !model.importingShares {
                        Button(role: .destructive) { model.removeSharedImport(job) } label: { Image(systemName: "trash") }
                            .accessibilityLabel("移除待发送的 \(job.name)")
                    }
                }
            }
            if !model.importingShares {
                Button(model.selectedPeer.map { "发送到 \($0.name)" } ?? "请先配对电脑") { Task { await model.retrySharedImports() } }
                    .buttonStyle(.glass).disabled(model.selectedPeer == nil)
            }
        }.padding(16).glassEffect(.regular, in: .rect(cornerRadius: 22))
    }
    private var clipboardActions: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("剪贴板接力", systemImage: "clipboard").font(.headline)
                Spacer()
                if model.clipboardBusy { ProgressView() }
            }
            HStack(spacing: 12) {
                Button { Task { await model.manualClipboard(send: true) } } label: {
                    Label("发送本机", systemImage: "arrow.up.doc.on.clipboard").frame(maxWidth: .infinity)
                }
                Button { Task { await model.manualClipboard(send: false) } } label: {
                    Label("使用电脑", systemImage: "laptopcomputer").frame(maxWidth: .infinity)
                }
            }.buttonStyle(.glass).disabled(model.selectedPeer == nil || model.clipboardBusy)
            Text(model.clipboardStatus).font(.caption).foregroundStyle(.secondary)
                .accessibilityLabel("剪贴板状态：\(model.clipboardStatus)")
        }.padding(16).glassEffect(.regular, in: .rect(cornerRadius: 22))
    }
    private var securityCaption: some View {
        HStack(spacing: 6) {
            Image(systemName: "lock.shield.fill").foregroundStyle(.blue)
            Text("局域网直连 · 原文件直传").foregroundStyle(.secondary)
            Spacer()
        }.font(.caption)
    }
    private var welcomeSection: some View {
        VStack(spacing: 16) {
            discoveryIllustration
            Text("让文件，自在流动。").font(.system(.title2, design: .rounded, weight: .semibold))
            Text(model.peers.isEmpty ? "照片、视频与文件，轻轻一点就送达。" : "选择设备，即可开始传送。")
                .font(.subheadline).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity)
    }
    private var discoveryIllustration: some View {
        ZStack {
            ForEach(0..<3) { ring in
                Circle().stroke(Color.blue.opacity(0.07 + Double(2 - ring) * 0.025), lineWidth: 1)
                    .frame(width: CGFloat(112 + ring * 58), height: CGFloat(112 + ring * 58))
            }
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 40, weight: .light)).foregroundStyle(.blue)
                .frame(width: 92, height: 92)
                .glassEffect(.regular.tint(.blue.opacity(0.06)), in: .circle)
                .symbolEffect(.breathe, options: .repeating, isActive: !reduceMotion && !model.peers.isEmpty)
            Image(systemName: "sparkle").font(.system(size: 15)).foregroundStyle(.blue.opacity(0.5)).offset(x: 83, y: -70)
        }.frame(maxWidth: .infinity).frame(height: 245).accessibilityHidden(true)
    }
    private var unpairedNearby: [DiscoveredPeer] {
        discovery.nearby.filter { candidate in !model.peers.contains { $0.id == candidate.id } }
    }
    private var deviceSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("你的设备").font(.headline)
                Spacer()
                Button { pair("") } label: { Image(systemName: "plus").font(.body.weight(.semibold)) }
                    .buttonStyle(.glass).accessibilityLabel("配对设备")
            }
            if model.peers.isEmpty {
                Button { pair("") } label: {
                    Label("手动连接（备用）", systemImage: "laptopcomputer.badge.plus")
                        .frame(maxWidth: .infinity).padding(.vertical, 18)
                }.buttonStyle(.glass)
            } else { pairedDevices }
            if model.peers.isEmpty && unpairedNearby.isEmpty {
                HStack(spacing: 10) { ProgressView(); Text("正在寻找同一 Wi-Fi 下的近传电脑端…").font(.footnote).foregroundStyle(.secondary) }
            }
            ForEach(unpairedNearby) { candidate in
                Button { pairNearby(candidate) } label: {
                    HStack { Label(candidate.name, systemImage: "laptopcomputer"); Spacer(); Text("配对").font(.subheadline) }
                }.padding(.vertical, 5)
            }
        }
    }
    private var pairedDevices: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 18) {
                ForEach(model.peers) { peer in
                    VStack(spacing: 8) {
                        DeviceBadge(peer: peer, selected: model.selectedPeer?.id == peer.id, online: model.online.contains(peer.id)) {
                            withAnimation(.snappy) { model.selectedPeerID = peer.id }
                        }
                        Button("删除设备", systemImage: "trash", role: .destructive) { deletingPeer = peer }.font(.caption)
                    }
                }
            }.padding(.vertical, 5)
        }
    }
    private var transferActions: some View {
        GlassEffectContainer(spacing: 16) {
            HStack(spacing: 12) {
                Button { importMedia = true } label: {
                    Label("照片与视频", systemImage: "photo.on.rectangle.angled").frame(maxWidth: .infinity).padding(.vertical, 13)
                }.buttonStyle(.glassProminent)
                Button { importFiles = true } label: {
                    Label("文件", systemImage: "folder").frame(maxWidth: .infinity).padding(.vertical, 13)
                }.buttonStyle(.glass)
            }.font(.subheadline.weight(.semibold))
        }.disabled(model.selectedPeer == nil || model.preparing)
    }
    @ViewBuilder private var activeTransfers: some View {
        if !model.activeRecords.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("正在传送").font(.headline)
                    Spacer()
                    if model.speed > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(model.speed), countStyle: .file) + "/s")
                            .font(.caption.monospacedDigit()).foregroundStyle(.blue)
                    }
                }
                ForEach(model.activeRecords) { record in TransferRow(record: record) }
            }
        }
    }
    @ViewBuilder private var recentTransfer: some View {
        if let latest = model.completedRecords.first {
            VStack(alignment: .leading, spacing: 12) {
                Text("最近送达").font(.headline)
                TransferRow(record: latest)
            }
        }
    }
}

private struct DeviceBadge: View {
    let peer: PeerDevice
    let selected: Bool
    let online: Bool
    let select: () -> Void
    var body: some View {
        Button(action: select) {
            VStack(spacing: 9) {
                ZStack(alignment: .bottomTrailing) {
                    Image(systemName: "laptopcomputer").font(.system(size: 29, weight: .light))
                        .frame(width: 76, height: 76)
                        .glassEffect(.regular.tint(selected ? Color.blue.opacity(0.12) : Color.clear), in: .circle)
                    Image(systemName: online ? "checkmark.circle.fill" : "circle.dotted")
                        .font(.system(size: 19)).foregroundStyle(online ? Color.green : Color.secondary)
                        .background(.background, in: Circle())
                }
                Text(peer.name).font(.subheadline.weight(.medium)).lineLimit(1).frame(width: 114)
                Text(online ? "已连接" : "已配对 · 离线").font(.caption).foregroundStyle(.secondary)
            }
        }.buttonStyle(.plain).foregroundStyle(selected ? Color.blue : Color.primary)
            .accessibilityLabel("\(peer.name)，\(online ? "已连接" : "离线")")
    }
}

struct TransferRow: View {
    @EnvironmentObject private var model: AppModel
    let record: TransferRecord
    @State private var preview: URL?
    @State private var detail = false
    @State private var deleting = false
    var body: some View {
        HStack(spacing: 14) {
            Button { detail = true } label: {
                HStack(spacing: 14) {
                    MediaThumbnail(record: record, size: 64)
                    VStack(alignment: .leading, spacing: 7) {
                Text(record.manifest.name).font(.subheadline.weight(.medium)).lineLimit(1)
                if record.state != .completed { ProgressView(value: record.progress).tint(.blue) }
                HStack(spacing: 5) {
                    Text(record.state.title)
                    Text("·")
                    Text(ByteCountFormatter.string(fromByteCount: record.manifest.size, countStyle: .file))
                    if record.state != .completed { Text("· \(Int(record.progress * 100))%").monospacedDigit() }
                }.font(.caption).foregroundStyle(.secondary)
                if let error = record.error { Text(error).font(.caption2).foregroundStyle(.orange).lineLimit(2) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if record.state == .completed {
                if let path = record.destinationPath {
                    Menu {
                        Button("预览", systemImage: "eye") { preview = URL(fileURLWithPath: path) }
                        ShareLink(item: URL(fileURLWithPath: path)) { Label("分享或保存到照片", systemImage: "square.and.arrow.up") }
                    } label: { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.title3) }
                } else { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.title3) }
            } else {
                Button { Task { await model.toggle(record) } } label: {
                    Image(systemName: record.state == .transferring || record.state == .queued ? "pause.fill" : "arrow.clockwise")
                        .frame(width: 34, height: 34)
                }.buttonStyle(.glass).accessibilityLabel(record.state == .transferring ? "暂停" : "继续传输")
            }
            Button { deleting = true } label: { Image(systemName: "trash").frame(width: 30, height: 38).foregroundStyle(.secondary) }
                .buttonStyle(.plain).accessibilityLabel("删除传输记录")
        }.padding(16).background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 20))
            .sheet(isPresented: $detail) { RecordDetailView(recordID: record.id) }
            .quickLookPreview($preview)
            .confirmationDialog("删除这条传输记录？", isPresented: $deleting, titleVisibility: .visible) {
                Button("删除记录", role: .destructive) { Task { await model.deleteRecord(record) } }
            } message: { Text("未完成的任务将停止，已接收至文件或相册的原文件会保留。") }
    }
    private var symbol: String {
        let ext = (record.manifest.name as NSString).pathExtension.lowercased()
        if ["mov", "mp4", "m4v"].contains(ext) { return "video" }
        if ["heic", "jpg", "jpeg", "png"].contains(ext) { return "photo" }
        return "doc"
    }
}

struct HistoryView: View {
    @EnvironmentObject private var model: AppModel
    @State private var clearCompleted = false
    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                if model.records.isEmpty { ContentUnavailableView("还没有传输记录", systemImage: "tray", description: Text("送出的每一份文件，都会在这里留下记录。")) }
                ForEach(model.records) { TransferRow(record: $0) }
            }.padding(20)
        }.navigationTitle("传输记录").background(Color(uiColor: .systemGroupedBackground))
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("清除已完成") { clearCompleted = true }.disabled(model.completedRecords.isEmpty) } }
            .confirmationDialog("清除全部已完成记录？", isPresented: $clearCompleted, titleVisibility: .visible) {
                Button("清除记录", role: .destructive) { let records = model.completedRecords; Task { for record in records { await model.deleteRecord(record) } } }
            } message: { Text("已保存的原文件和相册内容会保留。") }
    }
}

struct PairView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State var address: String
    @State private var code = ""
    @State private var fingerprint = ""
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        Image(systemName: "laptopcomputer.and.iphone").font(.system(size: 43, weight: .ultraLight)).foregroundStyle(.blue)
                        Text("只需相识一次。").font(.title2.weight(.semibold))
                        Text("在同一 Wi-Fi 下启动电脑端服务，填写电脑显示的配对信息。配对后，重启仍然记得彼此。").font(.subheadline).foregroundStyle(.secondary)
                    }.padding(.vertical, 12)
                }
                Section("电脑地址") {
                    TextField("https://192.168.1.8:53319", text: $address).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Section("一次性验证码") {
                    TextField("六位数字", text: $code).keyboardType(.numberPad)
                }
                Section {
                    TextField("电脑显示的 64 位 SHA-256 指纹", text: $fingerprint, axis: .vertical)
                        .font(.caption.monospaced()).lineLimit(3...5).textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { Text("确认电脑身份") } footer: { Text("逐字核对电脑显示的指纹。指纹用于加密连接校验，仅首次配对需要。") }
                if let error { Section { Text(error).foregroundStyle(.red).font(.footnote) } }
                Section {
                    Button {
                        busy = true; error = nil
                        Task {
                            do {
                                let peer = try await PeerAPI.pair(address: address, fingerprint: fingerprint, code: code, deviceName: UIDevice.current.name)
                                try model.addPeer(peer); dismiss()
                            } catch { self.error = error.localizedDescription }
                            busy = false
                        }
                    } label: { HStack { Spacer(); if busy { ProgressView() } else { Text("信任并连接").fontWeight(.semibold) }; Spacer() } }
                    .disabled(busy || code.count != 6 || fingerprint.isEmpty || address.isEmpty)
                }
            }.navigationTitle("配对设备").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(busy) } }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    let pair: () -> Void
    @AppStorage("connections", store: UserDefaults(suiteName: AppConfig.group)) private var connections = 6
    @AppStorage("autoSavePhotos", store: UserDefaults(suiteName: AppConfig.group)) private var autoSavePhotos = false
    var body: some View {
        Form {
            Section("已配对设备") {
                ForEach(model.peers) { peer in NavigationLink { DeviceSettingsView(peer: peer) } label: { Label(peer.name, systemImage: "laptopcomputer") } }
                Button("添加设备", systemImage: "plus", action: pair)
            }
            Section {
                Picker("并行连接", selection: $connections) { ForEach(1...8, id: \.self) { Text("\($0) 条").tag($0) } }
                LabeledContent("分块大小", value: "16 MB")
                Button("清理已完成的暂存分块") { model.cleanCompleted() }
            } header: { Text("传输") } footer: { Text("文件明文直传，保留校验和断点续传，请在可信任的局域网使用。默认 6 条连接；实际速度取决于 Wi-Fi、磁盘和系统调度。配对及剪贴板仍加密。") }
            Section {
                Toggle("发送与接收完成时显示横幅", isOn: $model.clipboardNotifications)
            } header: { Text("剪贴板接力") } footer: { Text("首页点击“发送本机／使用电脑”接力文字和图片，对方直接接收。复制后不会自动同步。电脑主动发送时，打开手机近传即可接收。首次读取可能需要允许粘贴。图片支持 128 MB 内、1 亿像素内的 PNG。快捷指令使用“获取剪贴板 → 发送手机剪贴板到电脑”，可后台发送，无需打开近传；电脑端需更新至 0.7.3.1。") }
            Section("接收与通知") {
                Toggle("收到照片视频后自动存入相册", isOn: $autoSavePhotos)
                    .onChange(of: autoSavePhotos) { _, value in
                        if value { Task { _ = await PHPhotoLibrary.requestAuthorization(for: .addOnly) } }
                    }
                Text("传输完成后，在应用内显示横幅并轻震提醒，横幅可查看文件。后台完成的任务在返回近传时提醒。原文件自动保存在近传和文件 App 中；不发送系统通知。手机完全挂起时，请先打开近传启动新文件接收。").font(.footnote).foregroundStyle(.secondary)
            }
            Section("从其他 App 发送大文件") {
                Label("文件 App：用近传打开", systemImage: "arrow.up.forward.app")
                Text("在系统提供的“打开方式”中选择近传，直接在主应用读取原文件并发送到上次选择的电脑；没有电脑时先保留文件等待配对。").font(.footnote).foregroundStyle(.secondary)
                Text("相册或其他 App：分享至近传，点“在近传中发送”。原文件准备后交给主应用，不在分享面板里分块或生成缩略图。若 iOS 不允许跳转，完成后打开近传即可自动接着发送，无需重选。签名需保留共享空间授权。").font(.footnote).foregroundStyle(.secondary)
                Text("需要通过相册分享直接打开主应用时，可在快捷指令中添加“在近传中打开并发送”，文件设为快捷指令输入，并开启“在共享表单中显示”。云端项目仍需先由来源下载或导出。").font(.footnote).foregroundStyle(.secondary)
            }
            Section("后台传输") {
                Label("开始后可以切换 App 或锁屏", systemImage: "moon")
                Text("主应用开始传输后，申请系统持续后台任务。获准时通过灵动岛或锁屏实时活动显示进度和速度；系统忙碌时使用普通后台传输。取消实时活动会暂停，可返回近传续传。").font(.footnote).foregroundStyle(.secondary)
                Text("系统可能延后任务。强制划掉近传会取消后台任务，再次打开后可续传；重启后需先解锁设备。电脑端服务需要保持运行。").font(.footnote).foregroundStyle(.secondary)
                Text("后台不会持续搜索新文件；请打开近传接收新的电脑传输。").font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("版本", value: "0.7.4 · 开发预览")
                LabeledContent("系统", value: "iOS 26 或更新版本")
                LabeledContent("共享容器", value: AppConfig.hasSharedContainer ? "已授权" : "当前签名未授权")
                if !AppConfig.hasSharedContainer { Text("分享面板可独立连接电脑发送，首次使用需再确认一次。发送时请保持分享面板打开；授予相同共享组后可共用配对和后台发送。").font(.caption).foregroundStyle(.secondary) }
                Text("共享组：\(AppConfig.group)").font(.caption).textSelection(.enabled)
                Text("SwiftUI · Liquid Glass · App Intents").font(.caption).foregroundStyle(.secondary)
            }
        }.navigationTitle("设置")
    }
}

struct DeviceSettingsView: View {
    @EnvironmentObject private var model: AppModel
    let peer: PeerDevice
    @State private var address = ""
    @State private var forget = false
    var body: some View {
        Form {
            Section("连接地址") {
                TextField("HTTPS 地址", text: $address).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                Button("更新地址") { do { try model.updateAddress(peer, address: address) } catch { model.notice = error.localizedDescription } }
            }
            Section("已信任的证书指纹") { Text(peer.fingerprint).font(.caption.monospaced()).textSelection(.enabled) }
            Section { Button("解除配对", role: .destructive) { forget = true } }
        }.navigationTitle(peer.name).onAppear { address = peer.baseURL }
            .confirmationDialog("解除与这台电脑的配对？", isPresented: $forget, titleVisibility: .visible) {
                Button("解除配对", role: .destructive) { Task { await model.forget(peer) } }
            }
    }
}
