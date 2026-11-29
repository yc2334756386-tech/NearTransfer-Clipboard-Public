import Foundation
import Darwin

struct PeerDevice: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var baseURL: String
    var fingerprint: String
    var platform: String
}

struct FileManifest: Codable, Equatable {
    var id: String
    var name: String
    var size: Int64
    var chunkSize: Int
    var sha256: String
    var chunks: [String]

    func bytes(in index: Int) -> Int64 {
        min(Int64(chunkSize), size - Int64(index) * Int64(chunkSize))
    }

    func validate() throws {
        try ReceivedFiles.validateName(name)
        guard UUID(uuidString: id) != nil, !name.isEmpty, name.count <= 180,
              !name.contains("/"), !name.contains("\\"), name != ".", name != "..",
              size >= 0, size <= 2 * 1024 * 1024 * 1024 * 1024,
              (1_048_576...67_108_864).contains(chunkSize),
              chunks.count == Int((size + Int64(chunkSize) - 1) / Int64(chunkSize)),
              chunks.count <= 50_000,
              ([sha256] + chunks).allSatisfy({ $0.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil })
        else { throw TransferError.message("文件信息无效") }
    }
}

enum TransferDirection: String, Codable { case send, receive }
enum TransferState: String, Codable, Hashable {
    case queued, transferring, paused, failed, verifying, completed
    var title: String {
        switch self {
        case .queued: return "等待连接"
        case .transferring: return "正在传输"
        case .paused: return "已暂停"
        case .failed: return "等待重试"
        case .verifying: return "校验文件"
        case .completed: return "已完成"
        }
    }
}

struct TransferRecord: Codable, Identifiable {
    var id: String { manifest.id }
    var manifest: FileManifest
    var peerID: String
    var direction: TransferDirection
    var state: TransferState = .queued
    var completedChunks: Set<Int> = []
    var generation: Int = 0
    var sessionID: String
    var createdAt: Date = Date()
    var finishedAt: Date?
    var error: String?
    var destinationPath: String?
    var deletedAt: Date?
    var confirmedBytes: Int64 { completedChunks.reduce(0) { $0 + manifest.bytes(in: $1) } }
    var transferredBytes: Int64 {
        min(manifest.size, confirmedBytes + TransferProgress.shared.bytes(id, generation: generation,
            completed: completedChunks, sizes: { manifest.chunks.indices.contains($0) ? manifest.bytes(in: $0) : 0 }))
    }
    var progress: Double { state == .completed ? 1 : (manifest.size == 0 ? 0 : min(0.99, Double(transferredBytes) / Double(manifest.size))) }
}

struct RemoteStatus: Decodable { var missing: [Int]; var complete: Bool }
struct Inbox: Decodable { var files: [FileManifest] }
struct PairReply: Decodable { var id: String; var name: String; var platform: String; var token: String }

enum TransferError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(text) = self { return text }; return nil }
}

enum AppConfig {
    static let group: String = {
        let configured = Bundle.main.object(forInfoDictionaryKey: "ApplicationGroupIdentifier") as? String ?? "group.dev.neartransfer.app"
        // Read the installed executable, not just the profile's allowed list:
        // re-signers may grant a profile capability but omit its signed value.
        let granted = SignedGroups.candidates(in: Bundle.main)
        let usable = Array(Set([configured] + granted)).filter {
            !$0.contains("*") && FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) != nil
        }.sorted()
        // Compare both bundles so a signer's renamed group is selected consistently.
        let companion: Bundle?
        if Bundle.main.bundleURL.pathExtension == "appex" {
            companion = Bundle(url: Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent())
        } else {
            let plugins = Bundle.main.bundleURL.appendingPathComponent("PlugIns")
            let extensions = (try? FileManager.default.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil)) ?? []
            companion = extensions.first(where: { $0.pathExtension == "appex" }).flatMap { Bundle(url: $0) }
        }
        let common: [String] = companion.map { bundle in
            let groups = Set(SignedGroups.candidates(in: bundle))
            return usable.filter { groups.contains($0) }
        } ?? []
        let choices = common.isEmpty ? usable : common
        let hostBundle = Bundle.main.bundleURL.pathExtension == "appex" ? companion : Bundle.main
        let bundleGroup = "group." + (hostBundle?.bundleIdentifier ?? "dev.neartransfer.app")
        for preferred in [bundleGroup, configured] where choices.contains(preferred) { return preferred }
        if let named = choices.first(where: { $0.lowercased().contains("neartransfer") }) { return named }
        if let first = choices.first { return first }
        return configured
    }()
    static let sessionPrefix = "dev.neartransfer.background."
    static let chunkSize = 16 * 1024 * 1024
    static let sharedContainer = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    static var hasSharedContainer: Bool { sharedContainer != nil }
    static var clientRole: String {
        #if APP_EXTENSION
        return hasSharedContainer ? "app" : "share"
        #else
        return "app"
        #endif
    }
    static let shared: URL = {
        let fallback = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NearTransfer", isDirectory: true)
        if let sharedContainer {
            // Upgrade from a main-only self-signed install after App Groups
            // becomes available. Never replace already-shared peers or records.
            let fm = FileManager.default
            let oldPeers = fallback.appendingPathComponent("peers.json")
            let peers = sharedContainer.appendingPathComponent("peers.json")
            if !fm.fileExists(atPath: peers.path), let data = try? Data(contentsOf: oldPeers) {
                try? data.write(to: peers, options: .atomic)
            }
            let oldTransfers = fallback.appendingPathComponent("Transfers", isDirectory: true)
            let transfers = sharedContainer.appendingPathComponent("Transfers", isDirectory: true)
            if let folders = try? fm.contentsOfDirectory(at: oldTransfers, includingPropertiesForKeys: nil), !folders.isEmpty {
                try? fm.createDirectory(at: transfers, withIntermediateDirectories: true)
                for folder in folders where UUID(uuidString: folder.lastPathComponent) != nil {
                    let target = transfers.appendingPathComponent(folder.lastPathComponent, isDirectory: true)
                    if !fm.fileExists(atPath: target.path) { try? fm.moveItem(at: folder, to: target) }
                }
            }
            return sharedContainer
        }
        do { try FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true) }
        catch { fatalError("无法创建应用存储：\(error.localizedDescription)") }
        return fallback
    }()
    static var parallelConnections: Int {
        let value = UserDefaults(suiteName: group)?.integer(forKey: "connections") ?? 0
        return (1...8).contains(value) ? value : 6
    }
}

enum SignedGroups {
    /// Ask the running process for its effective entitlements, including DER-only
    /// signatures. Dynamically resolve the functions for third-party signing tools.
    private static func effectiveGroups() -> [String]? {
        guard let library = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY | RTLD_LOCAL) else { return nil }
        defer { dlclose(library) }
        typealias CreateTask = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
        typealias CopyValue = @convention(c) (CFTypeRef, CFString, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFTypeRef>?
        guard let createAddress = dlsym(library, "SecTaskCreateFromSelf"),
              let copyAddress = dlsym(library, "SecTaskCopyValueForEntitlement") else { return nil }
        let create = unsafeBitCast(createAddress, to: CreateTask.self)
        let copy = unsafeBitCast(copyAddress, to: CopyValue.self)
        guard let task = create(nil)?.takeRetainedValue(),
              let value = copy(task, "com.apple.security.application-groups" as CFString, nil)?.takeRetainedValue() else { return nil }
        return value as? [String]
    }
    static func candidates(in bundle: Bundle) -> [String] {
        if bundle.bundleURL == Bundle.main.bundleURL, let groups = effectiveGroups() {
            return Array(Set(groups)).filter { $0.hasPrefix("group.") && !$0.contains("*") }.sorted()
        }
        var groups = read(bundle)
        if let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
           let raw = try? Data(contentsOf: url), let start = raw.range(of: Data("<?xml".utf8)),
           let end = raw.range(of: Data("</plist>".utf8), in: start.lowerBound..<raw.endIndex),
           let plist = try? PropertyListSerialization.propertyList(from: raw.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any],
           let ent = plist["Entitlements"] as? [String: Any],
           let allowed = ent["com.apple.security.application-groups"] as? [String] {
            groups += allowed
        }
        return Array(Set(groups)).filter { !$0.isEmpty && !$0.contains("*") }.sorted()
    }
    static func read(_ bundle: Bundle = .main) -> [String] {
        guard let url = bundle.executableURL, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return [] }
        func number(_ offset: Int, big: Bool = false) -> Int? {
            guard offset >= 0, offset <= data.count - 4 else { return nil }
            let bytes = Array(data[offset..<offset + 4])
            return (big ? bytes : Array(bytes.reversed())).reduce(0) { ($0 << 8) | Int($1) }
        }
        guard number(0) == 0xfeedfacf, let count = number(16), count < 4096 else { return [] }
        var offset = 32
        for _ in 0..<count {
            guard let command = number(offset), let length = number(offset + 4), length >= 8, offset + length <= data.count else { return [] }
            if command == 0x1d {
                guard let start = number(offset + 8), let size = number(offset + 12), start + size <= data.count,
                      number(start, big: true) == 0xfade0cc0, let blobs = number(start + 8, big: true), blobs < 4096 else { return [] }
                for index in 0..<blobs {
                    guard let position = number(start + 16 + index * 8, big: true) else { return [] }
                    let blob = start + position
                    guard let length = number(blob + 4, big: true), length >= 8, blob + length <= start + size else { continue }
                    if number(blob, big: true) == 0xfade7171,
                       let plist = try? PropertyListSerialization.propertyList(from: data.subdata(in: blob + 8..<blob + length), format: nil) as? [String: Any] {
                        return plist["com.apple.security.application-groups"] as? [String] ?? []
                    }
                }
                return []
            }
            offset += length
        }
        return []
    }
}
