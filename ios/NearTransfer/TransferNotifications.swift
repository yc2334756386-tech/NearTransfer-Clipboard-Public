import Foundation
import Photos
import UIKit
import UniformTypeIdentifiers

enum TransferNotifications {
    static func saveToPhotos(_ url: URL, requestPermission: Bool = true) async throws {
        guard let type = UTType(filenameExtension: url.pathExtension),
              type.conforms(to: .image) || type.conforms(to: .movie) else { return }
        let status: PHAuthorizationStatus
        if requestPermission { status = await PHPhotoLibrary.requestAuthorization(for: .addOnly) }
        else { status = PHPhotoLibrary.authorizationStatus(for: .addOnly) }
        guard status == .authorized || status == .limited else { throw TransferError.message("请在系统设置中允许近传添加照片；原文件已保存在近传和文件 App 中") }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = url.lastPathComponent
            request.addResource(with: type.conforms(to: .movie) ? .video : .photo, fileURL: url, options: options)
        }
    }
}
