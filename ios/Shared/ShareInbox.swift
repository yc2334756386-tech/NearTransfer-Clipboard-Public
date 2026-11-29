import Foundation
#if canImport(Darwin)
import Darwin
#endif

#if os(iOS)
extension AppConfig {
    static var shareInbox: ShareInbox { ShareInbox(root: shared.appendingPathComponent("ShareInbox", isDirectory: true)) }
}
#endif

struct ShareImportJob: Codable, Identifiable {
    var id: String
    var name: String
    var peerID: String?
    var bytes: Int64
    var createdAt = Date()
    var error: String?
}

/// The extension publishes a stable file, never chunks or thumbnails. A job's
/// ID becomes its transfer ID, so a crash between journal/save and cleanup
/// cannot create a second transfer when the main app resumes.
struct ShareInbox {
    let root: URL
    private var jobs: URL { root.appendingPathComponent("Ready", isDirectory: true) }
    private let fm = FileManager.default

    private func folder(_ id: String) throws -> URL {
        guard UUID(uuidString: id) != nil, id.count == 36 else { throw ShareImportError.invalidJob }
        return jobs.appendingPathComponent(id, isDirectory: true)
    }
    func source(_ job: ShareImportJob) throws -> URL {
        try ReceivedFiles.validateName(job.name)
        return try folder(job.id).appendingPathComponent("Files", isDirectory: true).appendingPathComponent(job.name)
    }
    func all() -> [ShareImportJob] {
        let folders = (try? fm.contentsOfDirectory(at: jobs, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder -> ShareImportJob? in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("job.json")),
                  let job = try? JSONDecoder().decode(ShareImportJob.self, from: data),
                  job.id == folder.lastPathComponent, let file = try? source(job),
                  fm.fileExists(atPath: file.path) else { return nil }
            return job
        }.sorted { $0.createdAt < $1.createdAt }
    }
    func cleanAbandoned(now: Date = Date()) {
        let preparing = root.appendingPathComponent("Preparing", isDirectory: true)
        for folder in (try? fm.contentsOfDirectory(at: preparing, includingPropertiesForKeys: [.creationDateKey])) ?? [] {
            guard let created = try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate,
                  now.timeIntervalSince(created) > 24 * 60 * 60 else { continue }
            // Ready jobs never expire. Only abandoned unpublished copies qualify.
            try? fm.removeItem(at: folder)
        }
    }
    func save(_ job: ShareImportJob) throws {
        let file = try folder(job.id).appendingPathComponent("job.json")
        try JSONEncoder().encode(job).write(to: file, options: .atomic)
    }
    func remove(_ job: ShareImportJob) throws {
        let target = try folder(job.id)
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
    }
    func stage(_ source: URL, name: String, peerID: String?,
               cancelled: () -> Bool = { false }, progress: (Int64, Int64) -> Void = { _, _ in }) throws -> ShareImportJob {
        try ReceivedFiles.validateName(name)
        let id = UUID().uuidString.lowercased()
        let staging = root.appendingPathComponent("Preparing", isDirectory: true).appendingPathComponent(id, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: jobs, withIntermediateDirectories: true)
        var excluded = root
        var attributes = URLResourceValues(); attributes.isExcludedFromBackup = true
        try? excluded.setResourceValues(attributes)
        #if os(iOS)
        try fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: staging.path)
        #endif
        let files = staging.appendingPathComponent("Files", isDirectory: true)
        try fm.createDirectory(at: files, withIntermediateDirectories: true)
        let target = files.appendingPathComponent(name)
        let size = try FileSnapshot.copy(source, to: target, cancelled: cancelled, progress: progress)
        if cancelled() { throw CancellationError() }
        let job = ShareImportJob(id: id, name: name, peerID: peerID, bytes: size)
        try JSONEncoder().encode(job).write(to: staging.appendingPathComponent("job.json"), options: .atomic)
        // Publish metadata and its payload together, only when the snapshot is complete.
        try fm.moveItem(at: staging, to: folder(id))
        return job
    }
}

enum ShareImportError: LocalizedError {
    case invalidJob, notAFile, changed, cannotCreate
    var errorDescription: String? {
        switch self {
        case .invalidJob: return "分享任务无效，请重新分享"
        case .notAFile: return "请选择文件；文件夹请先压缩后发送"
        case .changed: return "原文件在导入时发生变化，请重新分享"
        case .cannotCreate: return "无法暂存文件，请检查剩余空间"
        }
    }
}

enum FileSnapshot {
    static let bufferSize = 1024 * 1024
    /// APFS clone is a private copy-on-write snapshot, never a hard link to a
    /// mutable original. Other providers/filesystems use a 1 MiB streaming copy.
    @discardableResult static func copy(_ source: URL, to target: URL, preferClone: Bool = true,
        cancelled: () -> Bool = { false }, progress: (Int64, Int64) -> Void = { _, _ in }) throws -> Int64 {
        let fm = FileManager.default
        let before = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
        guard before.isRegularFile == true, let size = before.fileSize else { throw ShareImportError.notAFile }
        guard !fm.fileExists(atPath: target.path) else { throw CocoaError(.fileWriteFileExists) }
        if cancelled() { throw CancellationError() }
        var complete = false
        defer { if !complete { try? fm.removeItem(at: target) } }
        progress(0, Int64(size))
        #if canImport(Darwin)
        if preferClone {
            let status = source.withUnsafeFileSystemRepresentation { from in
                target.withUnsafeFileSystemRepresentation { to in Darwin.clonefile(from!, to!, 0) }
            }
            if status == 0 {
                if cancelled() { throw CancellationError() }
                let cloned = try target.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? size
                complete = true; progress(Int64(cloned), Int64(cloned)); return Int64(cloned)
            }
        }
        #endif
        guard fm.createFile(atPath: target.path, contents: nil) else { throw ShareImportError.cannotCreate }
        let input = try FileHandle(forReadingFrom: source); defer { try? input.close() }
        let output = try FileHandle(forWritingTo: target); defer { try? output.close() }
        var copied: Int64 = 0
        // An explicit autorelease pool keeps provider-created NSData buffers
        // bounded even when a multi-gigabyte file is copied in one callback.
        while true {
            if cancelled() { throw CancellationError() }
            let count: Int = try autoreleasepool {
                guard let data = try input.read(upToCount: bufferSize), !data.isEmpty else { return 0 }
                try output.write(contentsOf: data)
                return data.count
            }
            if count == 0 { break }
            copied += Int64(count); progress(copied, Int64(size))
        }
        try output.synchronize()
        let after = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard copied == Int64(size), before.fileSize == after.fileSize,
              before.contentModificationDate == after.contentModificationDate else { throw ShareImportError.changed }
        complete = true
        return copied
    }
}
