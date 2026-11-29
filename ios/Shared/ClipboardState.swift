import Foundation

struct ManualClipboardPayload: Codable {
    var kind: String
    var text: String?
    var imageData: Data?
    var imageSHA256: String?
    var imageBytes: Int?
}
struct ManualClipboardCommand: Decodable {
    var id: String
    var type: String
    var payload: ManualClipboardPayload?
}
struct ManualClipboardCommands: Decodable { var commands: [ManualClipboardCommand] }
struct ManualClipboardReceipt: Codable {
    var id: String
    var ok: Bool
    var error: String?
}
struct ManualClipboardUpload: Encodable {
    var id: String
    var payload: ManualClipboardPayload
}
struct ManualClipboardLocalReceipt: Codable {
    var peerID: String
    var receipt: ManualClipboardReceipt
    var ackPending: Bool
    var key: String { peerID + ":" + receipt.id }
}

struct ClipboardPayload: Codable {
    var text: String
    var revision: Int
    var origin: String
    var updatedAt: Int64?
    var eventId: String?
    var serverTime: Int64?
    var sessionId: String?
    var syncVersion: Int?
    var conflict: Bool?
    var kind: String?
    var imageSHA256: String?
    var imageBytes: Int?
    var supportsImages: Bool?
    var isImage: Bool { kind == "image" }
    func matches(text: String, imageSHA256: String?) -> Bool {
        isImage ? imageSHA256 != nil && self.imageSHA256 == imageSHA256 : imageSHA256 == nil && self.text == text
    }
}

/// Copy events keep their identity and observation time across retries. A
/// clipboard first seen after suspension is never blindly dated "now".
struct ClipboardReplica {
    struct Copy {
        var text: String
        var id = UUID().uuidString.lowercased()
        var uptime: TimeInterval
        var fresh: Bool
        var explicit: Bool = false
        var base: ClipboardPayload?
        var stamp: Int64?
        var imageData: Data?
        var imageSHA256: String?
    }
    struct Upload: Encodable {
        var text: String
        var updatedAt: Int64
        var eventId: String
        var baseEventId: String?
        var sessionId: String?
        var kind: String?
        var imageData: Data?
        var imageSHA256: String?
    }
    private(set) var observed = -1
    private(set) var pending: Copy?
    private(set) var remote: ClipboardPayload?
    private(set) var conflict = false
    private var protectsNonText = false
    private var lastAcceptedEvent: String?
    private var conflictBaseline: ClipboardPayload?

    mutating func observe(text: String?, count: Int, uptime: TimeInterval, fresh: Bool, force: Bool = false,
                          imageData: Data? = nil, imageSHA256: String? = nil, isEmpty: Bool = false) {
        guard count != observed || force else { return }
        observed = count; conflict = false; conflictBaseline = nil
        if isEmpty && !force { pending = nil; protectsNonText = false; return }
        guard (text != nil && text!.utf8.count <= 65536) || (imageData != nil && imageData!.count <= 128 * 1024 * 1024 && imageSHA256 != nil) else {
            pending = nil; protectsNonText = true; conflict = true; return
        }
        protectsNonText = false
        let value = text ?? ""
        if !fresh, remote?.matches(text: value, imageSHA256: imageSHA256) == true { pending = nil; return }
        pending = Copy(text: value, uptime: uptime, fresh: fresh, explicit: force, base: remote,
                       imageData: imageData, imageSHA256: imageSHA256)
    }

    mutating func upload(to value: ClipboardPayload, before: TimeInterval, after: TimeInterval) -> Upload? {
        releaseConflict(for: value)
        guard var copy = pending, !conflict else { return nil }
        guard copy.imageData == nil || value.supportsImages == true else { return nil }
        if copy.stamp != nil, let previousSession = copy.base?.sessionId,
           previousSession != value.sessionId {
            conflict = true; conflictBaseline = value; remote = value; return nil
        }
        if !copy.fresh {
            let unchanged = copy.base?.eventId == value.eventId && copy.base?.sessionId == value.sessionId && copy.base != nil
            if value.matches(text: copy.text, imageSHA256: copy.imageSHA256) {
                pending = nil; remote = value; lastAcceptedEvent = value.eventId; return nil
            }
            guard unchanged || (value.eventId ?? "").isEmpty else {
                conflict = true; conflictBaseline = value; remote = value; return nil
            }
        }
        if copy.stamp == nil {
            let serverAtMidpoint = value.serverTime ?? Int64(Date().timeIntervalSince1970 * 1000)
            let estimate = serverAtMidpoint + Int64((copy.uptime - (before + after) / 2) * 1000)
            copy.stamp = copy.fresh && !copy.explicit ? max(0, estimate) : max(estimate, (value.updatedAt ?? 0) + 1)
            if copy.base == nil { copy.base = value }
            pending = copy
        }
        if copy.stamp! < (value.updatedAt ?? 0) { return nil }
        return Upload(text: copy.text, updatedAt: copy.stamp!, eventId: copy.id,
            baseEventId: value.syncVersion == 2 ? value.eventId : nil,
            sessionId: value.syncVersion == 2 ? value.sessionId : nil,
            kind: copy.imageData == nil ? nil : "image", imageData: copy.imageData, imageSHA256: copy.imageSHA256)
    }

    mutating func accept(_ value: ClipboardPayload, sent: String?) -> ClipboardPayload? {
        releaseConflict(for: value)
        remote = value
        guard !conflict, !protectsNonText else { return nil }
        if let copy = pending {
            if let sent, sent != copy.id { return nil }
            if value.conflict == true { conflict = true; conflictBaseline = value; return nil }
            if value.eventId == copy.id {
                pending = nil; lastAcceptedEvent = value.eventId; return nil
            }
            guard copy.fresh, let stamp = copy.stamp,
                  (value.updatedAt ?? 0) >= stamp else { return nil }
            pending = nil
        }
        guard let event = value.eventId, !event.isEmpty, event != lastAcceptedEvent else { return nil }
        lastAcceptedEvent = event
        return value
    }

    mutating func didApply(count: Int) { observed = count }
    mutating func chooseRemote() {
        pending = nil; protectsNonText = false; conflict = false; conflictBaseline = nil; lastAcceptedEvent = nil
    }

    private mutating func releaseConflict(for value: ClipboardPayload) {
        // The first response after resume cannot date a background phone copy.
        // A subsequent event from the same server session is a known new copy.
        // Replays, a server restart, and an older in-flight reply cannot clear it.
        guard conflict else { return }
        guard let baseline = conflictBaseline else { conflictBaseline = value; return }
        guard let session = baseline.sessionId, !session.isEmpty, value.sessionId == session,
              let event = value.eventId, !event.isEmpty, event != baseline.eventId,
              value.revision > baseline.revision,
              (value.updatedAt ?? 0) > (baseline.updatedAt ?? 0), value.conflict != true else { return }
        if let copy = pending, copy.fresh {
            guard let stamp = copy.stamp, (value.updatedAt ?? 0) >= stamp else { return }
        }
        pending = nil; protectsNonText = false; conflict = false; conflictBaseline = nil
    }
}
