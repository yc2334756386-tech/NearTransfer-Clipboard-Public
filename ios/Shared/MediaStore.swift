import Foundation
import UIKit
import ImageIO
import AVFoundation
import UniformTypeIdentifiers

enum MediaStore {
    private static let previewLock = NSLock()
    static func thumbnail(_ id: String) -> URL { RecordStore.folder(id).appendingPathComponent("thumbnail.jpg") }
    static func makeThumbnail(_ source: URL, id: String) {
        var image: CGImage?
        if let input = CGImageSourceCreateWithURL(source as CFURL, nil) {
            image = CGImageSourceCreateThumbnailAtIndex(input, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 480,
                kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
        } else if UTType(filenameExtension: source.pathExtension)?.conforms(to: .movie) == true {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: source))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 480, height: 480)
            image = try? generator.copyCGImage(at: CMTime(seconds: 0, preferredTimescale: 600), actualTime: nil)
        }
        if let image, let data = UIImage(cgImage: image).jpegData(compressionQuality: 0.78) {
            try? data.write(to: thumbnail(id), options: .atomic)
        }
    }
    static func preview(_ record: TransferRecord) throws -> URL {
        previewLock.lock(); defer { previewLock.unlock() }
        if let path = record.destinationPath, RecordStore.fm.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
        let cached = RecordStore.folder(record.id).appendingPathComponent("Preview", isDirectory: true).appendingPathComponent(record.manifest.name)
        if RecordStore.fm.fileExists(atPath: cached.path) { return cached }
        guard record.direction == .send else { throw TransferError.message("文件尚未接收完成") }
        return try ChunkStore.assemble(record, previewOnly: true)
    }
}
