import Foundation

/// Share extensions without a usable App Group cannot hand files to a host
/// background session. Send in the visible extension instead, using the same
/// authenticated, resumable protocol and its private persistent journal.
final class ForegroundSender {
    let peer: PeerDevice
    private let session: URLSession
    init(peer: PeerDevice) {
        self.peer = peer
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = false
        config.httpMaximumConnectionsPerHost = AppConfig.parallelConnections
        config.timeoutIntervalForRequest = 90
        config.timeoutIntervalForResource = 24 * 60 * 60
        session = URLSession(configuration: config, delegate: PinDelegate(fingerprint: peer.fingerprint), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }
    func send(_ id: String) async throws {
        let record = try RecordStore.read(id), api = PeerAPI(peer: peer)
        let status: RemoteStatus = try await api.call("transfers", method: "POST", body: JSONEncoder().encode(record.manifest))
        guard status.missing.allSatisfy({ record.manifest.chunks.indices.contains($0) }) else { throw TransferError.message("电脑返回的断点无效") }
        try RecordStore.update(id) {
            $0.completedChunks = Set(record.manifest.chunks.indices).subtracting(status.missing)
            $0.state = status.complete ? .completed : .transferring; $0.error = nil
            if status.complete { $0.finishedAt = Date() }
        }
        if status.complete { return }
        // Bound the number of tasks, not merely HTTP connections. Uploads read
        // files directly, avoiding a Data copy for every concurrent chunk.
        try await withThrowingTaskGroup(of: Void.self) { group in
            var iterator = status.missing.makeIterator()
            func upload(_ index: Int) async throws {
                var request = try api.request("transfers/\(id)/chunks/\(index)", method: "PUT")
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                request.setValue(String(record.manifest.bytes(in: index)), forHTTPHeaderField: "Content-Length")
                let (_, response) = try await session.upload(for: request, fromFile: RecordStore.part(id, index))
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw TransferError.message("电脑未确认文件分块，请继续发送重试") }
                try RecordStore.update(id) { $0.completedChunks.insert(index) }
            }
            for _ in 0..<AppConfig.parallelConnections {
                if let index = iterator.next() { group.addTask { try await upload(index) } }
            }
            while try await group.next() != nil {
                if let index = iterator.next() { group.addTask { try await upload(index) } }
            }
        }
        let confirmed: RemoteStatus = try await api.call("transfers/\(id)")
        guard confirmed.complete else { throw TransferError.message("电脑还未完成校验，请继续发送") }
        try RecordStore.update(id) { $0.state = .completed; $0.finishedAt = Date(); $0.error = nil }
    }
}
