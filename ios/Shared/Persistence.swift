import Foundation
import Security
import CryptoKit

enum Keychain {
    // App Group identifiers are also keychain access groups on iOS. This avoids
    // a team-prefix placeholder when the IPA is re-signed on another computer.
    private static var sharedGroup: String? { AppConfig.hasSharedContainer ? AppConfig.group : nil }
    private static func query(_ key: String) -> [String: Any] {
        #if APP_EXTENSION
        let service = AppConfig.hasSharedContainer ? "NearTransfer" : "NearTransfer.Share"
        #else
        let service = "NearTransfer"
        #endif
        var value: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: key]
        if let sharedGroup { value[kSecAttrAccessGroup as String] = sharedGroup }
        return value
    }
    static func data(_ key: String) -> Data? {
        var value = query(key)
        value[kSecReturnData as String] = true
        value[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        if SecItemCopyMatching(value as CFDictionary, &result) == errSecSuccess { return result as? Data }
        // Migrate a private keychain item from a previous main-app-only install.
        guard sharedGroup != nil else { return nil }
        value.removeValue(forKey: kSecAttrAccessGroup as String)
        guard SecItemCopyMatching(value as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        try? put(data, key: key)
        return data
    }
    static func put(_ data: Data, key: String) throws {
        let value = query(key)
        let status = SecItemUpdate(value as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = value
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw TransferError.message("无法保存配对凭证（\(added)）") }
        } else if status != errSecSuccess { throw TransferError.message("无法更新配对凭证（\(status)）") }
    }
    static func remove(_ key: String) { SecItemDelete(query(key) as CFDictionary) }
    static func token(_ id: String) throws -> String {
        guard let data = data("token.\(id)"), let token = String(data: data, encoding: .utf8) else {
            throw TransferError.message("配对凭证不存在，请重新配对")
        }
        return token
    }
    static func deviceID() throws -> String {
        if let saved = data("deviceID"), let id = String(data: saved, encoding: .utf8) { return id }
        let id = UUID().uuidString.lowercased()
        try put(Data(id.utf8), key: "deviceID")
        return id
    }
}

/// Each transfer has its own coordinated journal, shared with the Share Extension.
enum RecordStore {
    static let fm = FileManager.default
    static var root: URL { AppConfig.shared.appendingPathComponent("Transfers", isDirectory: true) }
    static func folder(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }
    static func part(_ id: String, _ index: Int) -> URL { folder(id).appendingPathComponent("\(index).part") }
    static func journal(_ id: String) -> URL { folder(id).appendingPathComponent("record.json") }
    static func prepareFolder(_ id: String) throws {
        try fm.createDirectory(at: folder(id), withIntermediateDirectories: true)
        try fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: folder(id).path)
        var url = folder(id)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }
    static func read(_ id: String) throws -> TransferRecord {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var error: NSError?
        var result: Result<TransferRecord, Error>!
        coordinator.coordinate(readingItemAt: journal(id), options: [], error: &error) { url in
            result = Result { try JSONDecoder().decode(TransferRecord.self, from: Data(contentsOf: url)) }
        }
        if let error { throw error }
        let record = try result.get()
        guard record.deletedAt == nil else { throw TransferError.message("此记录已删除") }
        return record
    }
    static func save(_ record: TransferRecord) throws {
        try prepareFolder(record.id)
        var error: NSError?, failure: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: journal(record.id), options: .forReplacing, error: &error) { url in
            do { try JSONEncoder().encode(record).write(to: url, options: .atomic) } catch { failure = error }
        }
        if let error { throw error }; if let failure { throw failure }
    }
    @discardableResult static func update(_ id: String, _ mutation: (inout TransferRecord) throws -> Void) throws -> TransferRecord {
        var error: NSError?, result: Result<TransferRecord, Error>!
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: journal(id), options: .forReplacing, error: &error) { url in
            result = Result {
                var record = try JSONDecoder().decode(TransferRecord.self, from: Data(contentsOf: url))
                guard record.deletedAt == nil else { throw TransferError.message("此记录已删除") }
                try mutation(&record)
                try JSONEncoder().encode(record).write(to: url, options: .atomic)
                return record
            }
        }
        if let error { throw error }
        return try result.get()
    }
    static func all() -> [TransferRecord] {
        let folders = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { try? read($0.lastPathComponent) }.sorted { $0.createdAt > $1.createdAt }
    }
    static func isDeleted(_ id: String) -> Bool {
        guard let data = try? Data(contentsOf: journal(id)),
              let record = try? JSONDecoder().decode(TransferRecord.self, from: data) else { return false }
        return record.deletedAt != nil
    }
    static func delete(_ id: String) throws {
        try update(id) { $0.deletedAt = Date(); $0.generation += 1 }
        purgeDeleted(id)
    }
    static func purgeDeleted(_ id: String) {
        guard isDeleted(id) else { return }
        for file in (try? fm.contentsOfDirectory(at: folder(id), includingPropertiesForKeys: nil)) ?? [] where file.lastPathComponent != "record.json" {
            try? fm.removeItem(at: file)
        }
    }
    static func peers() -> [PeerDevice] {
        guard let data = try? Data(contentsOf: AppConfig.shared.appendingPathComponent("peers.json")) else { return [] }
        return (try? JSONDecoder().decode([PeerDevice].self, from: data)) ?? []
    }
    static func savePeers(_ peers: [PeerDevice]) throws {
        try JSONEncoder().encode(peers).write(to: AppConfig.shared.appendingPathComponent("peers.json"), options: .atomic)
    }
}

enum ChunkStore {
    static func prepareCoordinated(_ source: URL) throws -> FileManifest {
        var failure: NSError?, result: Result<FileManifest, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: source, options: [], error: &failure) { url in
            result = Result { try prepare(url) }
        }
        if let failure { throw failure }
        guard let result else { throw ShareImportError.notAFile }
        return try result.get()
    }
    static func hash(_ url: URL) throws -> String {
        let input = try FileHandle(forReadingFrom: url); defer { try? input.close() }
        var digest = SHA256()
        while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty { digest.update(data: data) }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
    static func prepare(_ source: URL, id: String = UUID().uuidString.lowercased()) throws -> FileManifest {
        let name = source.lastPathComponent
        try ReceivedFiles.validateName(name)
        guard UUID(uuidString: id) != nil else { throw ShareImportError.invalidJob }
        try RecordStore.prepareFolder(id)
        do {
            let input = try FileHandle(forReadingFrom: source); defer { try? input.close() }
            var hashes: [String] = [], whole = SHA256(), size: Int64 = 0
            while true {
                try Task.checkCancellation()
                let more: Bool = try autoreleasepool {
                    guard let data = try input.read(upToCount: AppConfig.chunkSize), !data.isEmpty else { return false }
                    whole.update(data: data); size += Int64(data.count)
                    try data.write(to: RecordStore.part(id, hashes.count), options: .atomic)
                    hashes.append(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
                    return true
                }
                if !more { break }
            }
            let manifest = FileManifest(id: id, name: name, size: size, chunkSize: AppConfig.chunkSize,
                sha256: whole.finalize().map { String(format: "%02x", $0) }.joined(), chunks: hashes)
            try manifest.validate()
            MediaStore.makeThumbnail(source, id: id)
            return manifest
        } catch {
            try? RecordStore.fm.removeItem(at: RecordStore.folder(id)); throw error
        }
    }
    static func assemble(_ record: TransferRecord, previewOnly: Bool = false) throws -> URL {
        let temp = RecordStore.folder(record.id).appendingPathComponent("assembled-" + UUID().uuidString + ".tmp")
        RecordStore.fm.createFile(atPath: temp.path, contents: nil)
        let output = try FileHandle(forWritingTo: temp)
        do {
            try output.truncate(atOffset: 0)
            var digest = SHA256()
            for index in record.manifest.chunks.indices {
                let input = try FileHandle(forReadingFrom: RecordStore.part(record.id, index))
                defer { try? input.close() }
                while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
                    try Task.checkCancellation()
                    try output.write(contentsOf: data)
                    digest.update(data: data)
                }
            }
            try output.synchronize(); try output.close()
            guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == record.manifest.sha256 else { throw TransferError.message("完整文件校验失败，请重试") }
            guard !RecordStore.isDeleted(record.id) else { throw TransferError.message("此记录已删除") }
            let documents = RecordStore.fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let inbox = previewOnly ? RecordStore.folder(record.id).appendingPathComponent("Preview", isDirectory: true)
                : documents.appendingPathComponent("近传接收", isDirectory: true)
            // Preview caches use the original name; dates belong only to received files.
            if previewOnly {
                try RecordStore.fm.createDirectory(at: inbox, withIntermediateDirectories: true)
                let destination = inbox.appendingPathComponent(record.manifest.name)
                if RecordStore.fm.fileExists(atPath: destination.path) {
                    try RecordStore.fm.removeItem(at: temp)
                    return destination
                }
                try RecordStore.fm.moveItem(at: temp, to: destination)
                return destination
            }
            return try ReceivedFiles.publish(temp, in: inbox, name: record.manifest.name, receivedAt: record.createdAt)
        } catch { try? output.close(); try? RecordStore.fm.removeItem(at: temp); throw error }
    }
}
