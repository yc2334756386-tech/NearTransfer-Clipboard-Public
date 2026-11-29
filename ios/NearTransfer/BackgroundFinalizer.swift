import BackgroundTasks
import Foundation

/// File bytes are already on disk. The system can finish a large merge later if its wake window ends.
enum BackgroundFinalizer {
    static let identifier = "dev.neartransfer.finalize"
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            guard let task = task as? BGProcessingTask else { task.setTaskCompleted(success: false); return }
            let work = Task.detached(priority: .utility) {
                var success = true
                for record in RecordStore.all() where record.direction == .receive && record.state != .completed && record.state != .paused {
                    if Task.isCancelled { success = false; break }
                    guard record.completedChunks.count == record.manifest.chunks.count else { continue }
                    do { try EnginePool.shared.engine(for: record).finalizeDownloadedFile(record.id) }
                    catch { success = false }
                }
                task.setTaskCompleted(success: success)
            }
            task.expirationHandler = { work.cancel() }
        }
    }
    static func schedule() {
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        try? BGTaskScheduler.shared.submit(request)
    }
}
