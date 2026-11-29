import BackgroundTasks
import Foundation
import UIKit

/// iOS owns the Live Activity and its cancel control. No remote push service is
/// needed: the continued task keeps real transfer callbacks and the meter alive.
@MainActor final class TransferActivity {
    static let shared = TransferActivity()
    private var task: BGContinuedProcessingTask?
    private var submitted = false
    private var recordIDs = Set<String>()
    private var timer: Timer?
    private var meter = TransferRateMeter()
    private var meteredRecordIDs = Set<String>()

    func include(_ id: String) {
        guard UIApplication.shared.applicationState == .active || task != nil else { return }
        recordIDs.insert(id)
        guard !submitted else { return }
        let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        guard let wildcard = permitted.first(where: { $0.hasSuffix(".transfer.*") }) else { return }
        let identifier = String(wildcard.dropLast()) + UUID().uuidString.lowercased()
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            guard let continued = task as? BGContinuedProcessingTask else { task.setTaskCompleted(success: false); return }
            Task { @MainActor in await self.begin(continued) }
        }
        guard registered else { return }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: "近传 · 文件传输", subtitle: "正在连接设备…")
        request.strategy = .fail
        submitted = true
        do { try BGTaskScheduler.shared.submit(request) }
        catch {
            // A denied continuous task must never interrupt normal background
            // URLSession delivery. A later foreground transfer can try again.
            submitted = false
        }
    }

    private func begin(_ continued: BGContinuedProcessingTask) async {
        task = continued; meter = TransferRateMeter()
        continued.expirationHandler = {
            Task { @MainActor in await self.expire(continued) }
        }
        await EnginePool.shared.setContinuedProcessing(true)
        tick()
        guard task != nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Task { @MainActor in self.tick() }
        }
    }

    private func tick() {
        guard let task else { return }
        let records = RecordStore.all().filter { recordIDs.contains($0.id) }
        let running = records.filter { $0.state == .queued || $0.state == .transferring || $0.state == .verifying }
        let bytes = records.reduce(Int64(0)) { $0 + $1.transferredBytes }
        let total = records.reduce(Int64(0)) { $0 + $1.manifest.size }
        let sampleIDs = Set(records.map(\.id))
        if sampleIDs != meteredRecordIDs {
            // A resumed file brings already-confirmed bytes into the batch;
            // those bytes must not be displayed as fresh network throughput.
            meter = TransferRateMeter(); meteredRecordIDs = sampleIDs
        }
        let speed = meter.sample(bytes: bytes, uptime: ProcessInfo.processInfo.systemUptime)
        // One final unit per file represents checksum/assembly completion.
        task.progress.totalUnitCount = max(1, total + Int64(records.count))
        task.progress.completedUnitCount = bytes + Int64(records.filter { $0.state == .completed }.count)
        let percent = Int(task.progress.fractionCompleted * 100)
        let rate = ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file) + "/s"
        let title = running.count == 1 ? (running[0].direction == .send ? "正在发送 · " : "正在接收 · ") + running[0].manifest.name
            : "近传 · \(running.count) 个文件"
        let subtitle = running.contains(where: { $0.state == .verifying }) && speed == 0
            ? "正在校验文件 · \(percent)%" : "\(percent)% · \(rate) · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))"
        task.updateTitle(title, subtitle: subtitle)
        if running.isEmpty {
            let success = !records.isEmpty && records.allSatisfy { $0.state == .completed }
            task.updateTitle(success ? "近传 · 传输完成" : "近传 · 传输已暂停", subtitle: success ? "文件已校验，可返回近传查看" : "返回近传可继续断点传输")
            finish(task, success: success)
        }
    }

    private func expire(_ expiring: BGContinuedProcessingTask) async {
        guard task === expiring else { return }
        timer?.invalidate(); timer = nil
        // Respect the system Live Activity's cancel action. Pause checkpoints
        // before releasing execution time; don't silently keep sending.
        for record in RecordStore.all() where recordIDs.contains(record.id) && (record.state == .queued || record.state == .transferring) {
            try? await EnginePool.shared.engine(for: record).pause(record.id)
        }
        finish(expiring, success: false)
    }

    private func finish(_ ending: BGContinuedProcessingTask, success: Bool) {
        guard task === ending else { return }
        timer?.invalidate(); timer = nil; task = nil
        submitted = false; recordIDs.removeAll(); meteredRecordIDs.removeAll()
        ending.setTaskCompleted(success: success)
        Task { await EnginePool.shared.setContinuedProcessing(false) }
    }
}
