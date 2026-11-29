import Foundation

/// Background tasks own stable on-disk chunk URLs. The journal is updated before acknowledging events.
final class TransferEngine: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let initialPeer: PeerDevice
    var peer: PeerDevice { RecordStore.peers().first { $0.id == initialPeer.id } ?? initialPeer }
    let identifier: String
    private let delegateQueue: OperationQueue
    private let finishLock = NSLock()
    private let finalizeLock = NSLock()
    private var finishHandler: (() -> Void)?
    private var eventsFinished = false
    private var session: URLSession!
    private var fastSession: URLSession!
    private let gate = TransferGate()
    private let modeLock = NSLock()
    private var foreground = false
    private var continuedProcessing = false
    private let grantLock = NSLock()
    private var fileGrants: [String: (String, FileTransportGrant?)] = [:]
    private let finalizationQueue = DispatchQueue(label: "dev.neartransfer.assemble", qos: .userInitiated)

    init(peer: PeerDevice, identifier: String, foreground: Bool = false, continuedProcessing: Bool = false) {
        self.initialPeer = peer; self.identifier = identifier
        self.foreground = foreground
        self.continuedProcessing = continuedProcessing
        delegateQueue = OperationQueue()
        delegateQueue.name = identifier
        delegateQueue.maxConcurrentOperationCount = 1
        super.init()
        let config = URLSessionConfiguration.background(withIdentifier: identifier)
        config.sharedContainerIdentifier = AppConfig.hasSharedContainer ? AppConfig.group : nil
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.waitsForConnectivity = true
        config.allowsCellularAccess = false
        config.httpMaximumConnectionsPerHost = AppConfig.parallelConnections
        config.timeoutIntervalForRequest = 90
        config.timeoutIntervalForResource = 7 * 24 * 60 * 60
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
        let fast = URLSessionConfiguration.ephemeral
        fast.allowsCellularAccess = false
        fast.waitsForConnectivity = true
        fast.httpMaximumConnectionsPerHost = AppConfig.parallelConnections
        fast.timeoutIntervalForRequest = 90
        fast.timeoutIntervalForResource = 7 * 24 * 60 * 60
        self.fastSession = URLSession(configuration: fast, delegate: self, delegateQueue: delegateQueue)
    }
    func connect() { _ = session }
    func onBackgroundEventsFinished(_ handler: @escaping () -> Void) {
        finishLock.lock()
        let finished = eventsFinished
        if !finished { finishHandler = handler }
        finishLock.unlock()
        if finished { DispatchQueue.main.async(execute: handler) }
        connect()
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        finalizationQueue.async { [self] in
            finishLock.lock()
            eventsFinished = true
            let handler = finishHandler; finishHandler = nil
            finishLock.unlock()
            if let handler { DispatchQueue.main.async(execute: handler) }
        }
    }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        PinDelegate.authenticate(challenge, pin: peer.fingerprint, completion: completionHandler)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

    private func identity(_ task: URLSessionTask) -> (String, Int, Int)? {
        let parts = (task.taskDescription ?? "").split(separator: ":")
        guard parts.count == 3, UUID(uuidString: String(parts[0])) != nil,
              let index = Int(parts[1]), let generation = Int(parts[2]) else { return nil }
        return (String(parts[0]), index, generation)
    }

    func start(_ transferID: String) async throws {
        await gate.acquire(); defer { Task { await gate.release() } }
        var record = try RecordStore.read(transferID)
        guard record.peerID == peer.id, record.sessionID == identifier, record.state != .completed else { return }
        try record.manifest.validate()
        #if !APP_EXTENSION
        await MainActor.run { TransferActivity.shared.include(transferID) }
        #endif
        let api = PeerAPI(peer: peer)
        if record.direction == .send {
            let status: RemoteStatus = try await api.call("transfers", method: "POST", body: JSONEncoder().encode(record.manifest))
            guard status.missing.allSatisfy({ record.manifest.chunks.indices.contains($0) }) else { throw TransferError.message("接收端断点无效") }
            record = try RecordStore.update(transferID) { value in
                // A pause/retry during the HTTP request invalidates this scheduling generation.
                guard value.generation == record.generation, value.state != .paused else { return }
                value.completedChunks = Set(value.manifest.chunks.indices).subtracting(status.missing)
                value.state = status.complete ? .completed : .transferring
                value.error = nil
                if status.complete { value.finishedAt = Date() }
            }
        } else {
            // A completed download can precede journal persistence after power loss. Revalidate disk checkpoints.
            var present = Set<Int>()
            for index in record.manifest.chunks.indices {
                let file = RecordStore.part(transferID, index)
                if (try? ChunkStore.hash(file)) == record.manifest.chunks[index] { present.insert(index) }
            }
            record = try RecordStore.update(transferID) { value in
                guard value.generation == record.generation, value.state != .paused else { return }
                value.completedChunks = present; value.state = .transferring; value.error = nil
            }
        }
        guard record.state == .transferring else { return }
        if record.completedChunks.count == record.manifest.chunks.count {
            try finishDownloadIfReady(transferID)
            return
        }
        try await schedule(record)
    }

    private func allTasks() async -> [URLSessionTask] {
        let background = await session.allTasks
        return background + (await fastSession.allTasks)
    }
    private func schedule(_ record: TransferRecord) async throws {
        let transferID = record.id, api = PeerAPI(peer: peer)
        let grant: FileTransportGrant?
        if let cached = grantLock.withLock({ fileGrants[transferID] }), cached.0 == peer.baseURL,
           cached.1 == nil || cached.1!.expiresAt > Date().timeIntervalSince1970 + 60 {
            grant = cached.1
        } else {
            grant = try await api.fileTransport(record)
            grantLock.withLock { fileGrants[transferID] = (peer.baseURL, grant) }
        }
        let tasks = await allTasks()
        let generation = record.generation
        let active = Set(tasks.filter { $0.state != .canceling && $0.state != .completed }.compactMap { task -> Int? in
            guard let (id, index, tag) = identity(task), id == transferID, tag == generation else { return nil }
            return index
        })
        let useForeground = modeLock.withLock { foreground || continuedProcessing }
        // Keep enough foreground requests ready to fill sockets continuously,
        // but avoid hundreds of daemon tasks and their scheduling overhead.
        let capacity = useForeground ? max(0, AppConfig.parallelConnections * 2 - active.count) : Int.max
        var remaining = capacity
        let selectedSession = useForeground ? fastSession! : session!
        finishLock.withLock { eventsFinished = false }
        for index in record.manifest.chunks.indices where !record.completedChunks.contains(index) && !active.contains(index) {
            guard remaining > 0 else { break }; remaining -= 1
            let current = try RecordStore.read(transferID)
            guard current.generation == record.generation, current.state == .transferring else { return }
            let path = "\(record.direction == .send ? "transfers" : "outgoing")/\(transferID)/chunks/\(index)"
            var request = try api.chunkRequest(path, method: record.direction == .send ? "PUT" : "GET", grant: grant)
            let task: URLSessionTask
            if record.direction == .send {
                let file = RecordStore.part(transferID, index)
                guard RecordStore.fm.fileExists(atPath: file.path) else { throw TransferError.message("本机暂存文件缺失，请重新选择原文件") }
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                request.setValue(String(record.manifest.bytes(in: index)), forHTTPHeaderField: "Content-Length")
                task = selectedSession.uploadTask(with: request, fromFile: file)
            } else { task = selectedSession.downloadTask(with: request) }
            task.taskDescription = "\(transferID):\(index):\(record.generation)"
            task.priority = URLSessionTask.highPriority
            task.resume()
        }
    }

    private func refill(_ id: String) async {
        await gate.acquire(); defer { Task { await gate.release() } }
        guard let record = try? RecordStore.read(id), record.state == .transferring else { return }
        do { try await schedule(record) }
        catch { fail(id, generation: record.generation, text: error.localizedDescription) }
    }
    func setForeground(_ active: Bool) async {
        await gate.acquire(); defer { Task { await gate.release() } }
        modeLock.withLock { foreground = active }
        guard !modeLock.withLock({ foreground || continuedProcessing }) else { return }
        try? await handoffToBackground()
    }
    func setContinuedProcessing(_ active: Bool) async {
        await gate.acquire(); defer { Task { await gate.release() } }
        modeLock.withLock { continuedProcessing = active }
        if !modeLock.withLock({ foreground || continuedProcessing }) { try? await handoffToBackground() }
    }
    private func handoffToBackground() async throws {
        let tasks = await allTasks()
        let fastTasks = await fastSession.allTasks
        let affected = Set(fastTasks.filter { $0.state != .completed && $0.state != .canceling }.compactMap { identity($0)?.0 })
        for id in affected {
            do {
                let record = try RecordStore.update(id) {
                    if $0.state == .transferring { $0.generation += 1 }
                }
                for task in tasks where identity(task)?.0 == id { task.cancel() }
                TransferProgress.shared.clear(id)
                if record.state == .transferring { try await schedule(record) }
            } catch { /* The next activation can restore durable checkpoints. */ }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if let (id, index, generation) = identity(task) {
            TransferProgress.shared.update(id, generation: generation, index: index, bytes: totalBytesSent)
        }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if let (id, index, generation) = identity(downloadTask) {
            TransferProgress.shared.update(id, generation: generation, index: index, bytes: totalBytesWritten)
        }
    }

    func pause(_ id: String) async throws {
        try RecordStore.update(id) { value in
            guard value.state != .completed else { return }
            value.generation += 1; value.state = .paused
        }
        for task in await allTasks() where identity(task)?.0 == id { task.cancel() }
        TransferProgress.shared.clear(id)
    }
    func cancelDeleted(_ id: String) async {
        for task in await allTasks() where identity(task)?.0 == id { task.cancel() }
        TransferProgress.shared.clear(id)
        RecordStore.purgeDeleted(id)
    }

    func retry(_ id: String) async throws {
        // Cancel all old tasks first. Generation tags prevent delayed delegate callbacks from corrupting a retry.
        for task in await allTasks() where identity(task)?.0 == id { task.cancel() }
        TransferProgress.shared.clear(id)
        grantLock.withLock { _ = fileGrants.removeValue(forKey: id) }
        try RecordStore.update(id) { value in
            value.generation += 1; value.state = .queued; value.error = nil
        }
        try await start(id)
    }

    private func fail(_ id: String, generation: Int, text: String) {
        if RecordStore.isDeleted(id) { RecordStore.purgeDeleted(id); return }
        _ = try? RecordStore.update(id) { value in
            guard value.generation == generation, value.state != .paused, value.state != .completed else { return }
            value.state = .failed; value.error = text
        }
    }
    private func acknowledge(_ id: String, index: Int, generation: Int) throws {
        let record = try RecordStore.update(id) { value in
            guard value.generation == generation, value.state != .paused, value.state != .completed,
                  value.manifest.chunks.indices.contains(index) else { return }
            value.completedChunks.insert(index)
            if value.completedChunks.count == value.manifest.chunks.count && value.direction == .send {
                value.state = .completed; value.finishedAt = Date(); value.error = nil
            }
        }
        if record.state == .completed { TransferProgress.shared.clear(id) }
        if record.direction == .receive && record.completedChunks.count == record.manifest.chunks.count {
            #if !APP_EXTENSION
            BackgroundFinalizer.schedule()
            #endif
            _ = try? RecordStore.update(id) { if $0.state == .transferring { $0.state = .verifying } }
            finalizationQueue.async { [self] in
                do { try finishDownloadIfReady(id) }
                catch { fail(id, generation: generation, text: error.localizedDescription) }
            }
        } else if record.state == .transferring {
            Task { await refill(id) }
        }
    }
    func finalizeDownloadedFile(_ id: String) throws { try finishDownloadIfReady(id) }
    private func finishDownloadIfReady(_ id: String) throws {
        finalizeLock.lock(); defer { finalizeLock.unlock() }
        let record = try RecordStore.read(id)
        guard record.direction == .receive, record.state != .completed, record.state != .paused,
              record.completedChunks.count == record.manifest.chunks.count else { return }
        #if !APP_EXTENSION
        BackgroundFinalizer.schedule()
        #endif
        try RecordStore.update(id) { $0.state = .verifying }
        let destination = try ChunkStore.assemble(record)
        try RecordStore.update(id) { value in
            value.destinationPath = destination.path; value.state = .completed; value.finishedAt = Date(); value.error = nil
        }
        TransferProgress.shared.clear(id)
        MediaStore.makeThumbnail(destination, id: id)
        #if !APP_EXTENSION
        Task {
            if UserDefaults(suiteName: AppConfig.group)?.bool(forKey: "autoSavePhotos") == true {
                try? await TransferNotifications.saveToPhotos(destination, requestPermission: false)
            }
        }
        #endif
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let (id, index, generation) = identity(downloadTask) else { return }
        do {
            let record = try RecordStore.read(id)
            guard record.generation == generation, record.state != .paused,
                  record.manifest.chunks.indices.contains(index) else { return }
            guard let response = downloadTask.response as? HTTPURLResponse, response.statusCode == 200 else {
                throw TransferError.message("下载被接收端拒绝（\((downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0)）")
            }
            guard try ChunkStore.hash(location) == record.manifest.chunks[index] else { throw TransferError.message("分块校验失败，请重试") }
            let destination = RecordStore.part(id, index)
            if RecordStore.fm.fileExists(atPath: destination.path) { try RecordStore.fm.removeItem(at: destination) }
            try RecordStore.fm.moveItem(at: location, to: destination)
            try acknowledge(id, index: index, generation: generation)
        } catch { fail(id, generation: generation, text: error.localizedDescription) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let (id, index, generation) = identity(task) else { return }
        if let error { fail(id, generation: generation, text: error.localizedDescription); return }
        guard task is URLSessionUploadTask else { return }
        guard let response = task.response as? HTTPURLResponse, response.statusCode == 200 else {
            fail(id, generation: generation, text: "上传未被确认（\((task.response as? HTTPURLResponse)?.statusCode ?? 0)），可继续传输")
            return
        }
        do { try acknowledge(id, index: index, generation: generation) }
        catch { fail(id, generation: generation, text: error.localizedDescription) }
    }
}

final class EnginePool: @unchecked Sendable {
    static let shared = EnginePool()
    private let lock = NSLock()
    private var engines: [String: TransferEngine] = [:]
    private var foreground = false
    private var continuedProcessing = false
    func setForeground(_ value: Bool) async {
        let current = lock.withLock { foreground = value; return Array(engines.values) }
        for engine in current { await engine.setForeground(value) }
    }
    func setContinuedProcessing(_ value: Bool) async {
        let current = lock.withLock { continuedProcessing = value; return Array(engines.values) }
        for engine in current { await engine.setContinuedProcessing(value) }
    }
    func engine(peer: PeerDevice, identifier: String) -> TransferEngine {
        lock.lock(); defer { lock.unlock() }
        if let engine = engines[identifier] { return engine }
        let engine = TransferEngine(peer: peer, identifier: identifier, foreground: foreground, continuedProcessing: continuedProcessing)
        engines[identifier] = engine
        return engine
    }
    func engine(for record: TransferRecord) throws -> TransferEngine {
        guard let peer = RecordStore.peers().first(where: { $0.id == record.peerID }) else { throw TransferError.message("配对设备不存在") }
        return engine(peer: peer, identifier: record.sessionID)
    }
    func handleEvents(identifier: String, completion: @escaping () -> Void) {
        if let record = RecordStore.all().first(where: { $0.sessionID == identifier }), let engine = try? engine(for: record) {
            engine.onBackgroundEventsFinished(completion)
        } else { completion() }
    }
}
