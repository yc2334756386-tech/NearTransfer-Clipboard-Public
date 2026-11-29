import Foundation
import UIKit
import UniformTypeIdentifiers

enum ImportedFile {
    static func copy(_ provider: NSItemProvider) async throws -> URL {
        try await access(provider) { url, name in
            let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            do {
                let target = staging.appendingPathComponent(name)
                try FileSnapshot.copy(url, to: target)
                return target
            } catch { try? FileManager.default.removeItem(at: staging); throw error }
        }
    }
    static func stage(_ provider: NSItemProvider, inbox: ShareInbox, peerID: String?, progress: Progress) async throws -> ShareImportJob {
        try await access(provider, progress: progress) { url, name in
            try inbox.stage(url, name: name, peerID: peerID, cancelled: { progress.isCancelled }) { copied, total in
                progress.completedUnitCount = total == 0 ? 900 : Int64(Double(copied) / Double(total) * 900)
            }
        }
    }
    private static func access<T>(_ provider: NSItemProvider, progress: Progress? = nil,
                                  use: @escaping (URL, String) throws -> T) async throws -> T {
        // File URLs are references, not the text contents of a public.file-url
        // representation. Prefer the original image/movie/data representation.
        let type = provider.registeredTypeIdentifiers.first { identifier in
            guard let type = UTType(identifier), !type.conforms(to: .url) else { return false }
            return type.conforms(to: .data) || type.conforms(to: .content)
        }
        return try await withCheckedThrowingContinuation { continuation in
            let receive: (URL?, Error?) -> Void = { url, error in
                do {
                    if progress?.isCancelled == true { throw CancellationError() }
                    if let error { throw error }
                    guard let url else { throw TransferError.message("无法读取分享的文件") }
                    guard url.isFileURL else { throw TransferError.message("请选择本机或文件 App 中的文件") }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let name = try ReceivedFiles.importedName(suggested: provider.suggestedName, temporary: url)
                    var coordinationError: NSError?
                    var result: Result<T, Error>?
                    // Provider URLs expire after the callback/read claim. Finish
                    // the private snapshot before relinquishing either one.
                    NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { file in
                        result = Result { try use(file, name) }
                    }
                    if let coordinationError { throw coordinationError }
                    guard let result else { throw TransferError.message("原文件暂不可读取，请在文件 App 中下载后重试") }
                    continuation.resume(with: result)
                } catch { continuation.resume(throwing: error) }
            }
            if let type {
                let loading = provider.loadInPlaceFileRepresentation(forTypeIdentifier: type) { url, _, error in
                    if let url { receive(url, error) }
                    else if progress?.isCancelled == true { receive(nil, CancellationError()) }
                    else {
                        let fallback = provider.loadFileRepresentation(forTypeIdentifier: type, completionHandler: receive)
                        progress?.addChild(fallback, withPendingUnitCount: 50)
                    }
                }
                progress?.addChild(loading, withPendingUnitCount: 50)
            } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { value, error in
                    let url = (value as? URL) ?? (value as? NSURL).map { $0 as URL }
                    receive(url, error)
                }
            } else {
                continuation.resume(throwing: TransferError.message("此项目不能作为文件发送"))
            }
        }
    }
}
