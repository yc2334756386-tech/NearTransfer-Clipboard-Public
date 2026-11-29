import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Own the picker delegate and copy selected provider files while access is
/// still valid. No deferred security-scoped URL escapes into a SwiftUI task.
struct DocumentPicker: UIViewControllerRepresentable {
    let completion: (Result<[URL], Error>) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(completion: completion) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        picker.shouldShowFileExtensions = true
        return picker
    }
    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let completion: (Result<[URL], Error>) -> Void
        init(completion: @escaping (Result<[URL], Error>) -> Void) { self.completion = completion }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { completion(.success([])) }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            controller.view.isUserInteractionEnabled = false
            let progress = UIActivityIndicatorView(style: .large)
            progress.center = controller.view.center; progress.autoresizingMask = [.flexibleTopMargin, .flexibleBottomMargin, .flexibleLeftMargin, .flexibleRightMargin]
            controller.view.addSubview(progress); progress.startAnimating()
            let scopes = urls.map { $0.startAccessingSecurityScopedResource() }
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result { try Self.stage(urls) }
                for (url, scoped) in zip(urls, scopes) where scoped { url.stopAccessingSecurityScopedResource() }
                DispatchQueue.main.async { self.completion(result) }
            }
        }
        private static func stage(_ urls: [URL]) throws -> [URL] {
            var staged: [URL] = []
            do {
                for source in urls {
                    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Import-" + UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let destination = folder.appendingPathComponent(source.lastPathComponent)
                    var coordinationError: NSError?, copyError: Error?
                    NSFileCoordinator().coordinate(readingItemAt: source, options: .withoutChanges, error: &coordinationError) { readable in
                        do {
                            guard try readable.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw TransferError.message("请选择文件；文件夹请先压缩后发送") }
                            try FileManager.default.copyItem(at: readable, to: destination)
                        } catch { copyError = error }
                    }
                    if let error = coordinationError { try? FileManager.default.removeItem(at: folder); throw error }
                    if let error = copyError { try? FileManager.default.removeItem(at: folder); throw error }
                    staged.append(destination)
                }
                return staged
            } catch {
                staged.forEach { try? FileManager.default.removeItem(at: $0.deletingLastPathComponent()) }
                throw error
            }
        }
    }
}
