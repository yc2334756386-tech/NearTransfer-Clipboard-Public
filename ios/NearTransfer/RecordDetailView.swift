import SwiftUI
import UIKit
import QuickLook
import UniformTypeIdentifiers

struct MediaThumbnail: View {
    let record: TransferRecord
    var size: CGFloat = 64
    @State private var image: UIImage?
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let image { Image(uiImage: image).resizable().scaledToFill() }
                else { Image(systemName: isVideo ? "video.fill" : "doc.fill").font(.title2).foregroundStyle(.blue).frame(maxWidth: .infinity, maxHeight: .infinity).background(.blue.opacity(0.07)) }
            }.frame(width: size, height: size).clipped().clipShape(.rect(cornerRadius: 13))
            if isVideo { Image(systemName: "play.circle.fill").font(.title3).foregroundStyle(.white).shadow(radius: 3).padding(5) }
        }
        .task(id: record.state) {
            // A remote thumbnail may arrive after the transfer row was first shown.
            while !Task.isCancelled {
                image = UIImage(contentsOfFile: MediaStore.thumbnail(record.id).path)
                if image != nil { break }
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { break }
            }
        }
        .accessibilityLabel(isVideo ? "视频缩略图" : "文件缩略图")
    }
    private var isVideo: Bool { UTType(filenameExtension: (record.manifest.name as NSString).pathExtension)?.conforms(to: .movie) == true }
}

struct RecordDetailView: View {
    let recordID: String
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var file: URL?
    @State private var preview: URL?
    @State private var error: String?
    @State private var loading = true
    private var record: TransferRecord? { model.records.first { $0.id == recordID } ?? (try? RecordStore.read(recordID)) }
    var body: some View {
        NavigationStack {
            ScrollView {
                if let record {
                    VStack(spacing: 22) {
                        MediaThumbnail(record: record, size: 210).padding(.top, 20)
                        Text(record.manifest.name).font(.title3.bold()).multilineTextAlignment(.center).textSelection(.enabled)
                        Text("\(record.direction == .send ? "发送" : "接收") · \(record.state.title) · \(ByteCountFormatter.string(fromByteCount: record.manifest.size, countStyle: .file))").font(.subheadline).foregroundStyle(.secondary)
                        if record.state != .completed { ProgressView(value: record.progress) }
                        if loading { ProgressView("正在准备预览…") }
                        if let file {
                            Button("打开原文件", systemImage: "arrow.up.forward.app") { preview = file }.buttonStyle(.glassProminent)
                            ShareLink(item: file) { Label("分享文件", systemImage: "square.and.arrow.up") }.buttonStyle(.glass)
                            if isMedia(record) {
                                Button("保存到相册", systemImage: "photo.badge.arrow.down") {
                                    Task {
                                        do { try await TransferNotifications.saveToPhotos(file); error = "已保存到相册" }
                                        catch { self.error = error.localizedDescription }
                                    }
                                }.buttonStyle(.glass)
                            }
                        }
                        if let error { Text(error).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center) }
                        if record.state != .completed {
                            Button(record.state == .transferring ? "暂停传输" : "继续传输") { Task { await model.toggle(record) } }.buttonStyle(.glass)
                        }
                    }.padding(24).frame(maxWidth: .infinity)
                }
            }.navigationTitle("文件详情").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
                .quickLookPreview($preview)
                .task(id: record?.state) {
                    guard let record else { loading = false; return }
                    do {
                        let url = try await Task.detached { try MediaStore.preview(record) }.value
                        file = url
                        if isMedia(record) { preview = url }
                    } catch { self.error = error.localizedDescription }
                    loading = false
                }
        }
    }
    private func isMedia(_ record: TransferRecord) -> Bool {
        guard let type = UTType(filenameExtension: (record.manifest.name as NSString).pathExtension) else { return false }
        return type.conforms(to: .image) || type.conforms(to: .movie)
    }
}
