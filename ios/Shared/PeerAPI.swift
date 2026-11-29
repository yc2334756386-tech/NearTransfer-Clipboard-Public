import Foundation
import Security
import CryptoKit

final class PinDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    let fingerprint: String
    init(fingerprint: String) { self.fingerprint = fingerprint.lowercased() }
    static func authenticate(_ challenge: URLAuthenticationChallenge, pin: String,
        completion: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let cert = chain.first else {
            completion(.performDefaultHandling, nil); return
        }
        let hash = SHA256.hash(data: SecCertificateCopyData(cert) as Data).map { String(format: "%02x", $0) }.joined()
        // Pin chosen by manual verification or certificate-bound number comparison.
        guard !pin.isEmpty, hash == pin else { completion(.cancelAuthenticationChallenge, nil); return }
        completion(.useCredential, URLCredential(trust: trust))
    }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        Self.authenticate(challenge, pin: fingerprint, completion: completionHandler)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil) // Never forward pairing credentials to a redirected host.
    }
}

final class PeerAPI: @unchecked Sendable {
    let peer: PeerDevice
    private let session: URLSession
    init(peer: PeerDevice) {
        self.peer = peer
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.allowsCellularAccess = false
        session = URLSession(configuration: config, delegate: PinDelegate(fingerprint: peer.fingerprint), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }
    func sendClipboard(_ value: ManualClipboardPayload, id: String) async throws -> ManualClipboardReceipt {
        guard let image = value.imageData, value.kind == "image" else {
            return try await call("clipboard/manual/send", method: "POST",
                body: JSONEncoder().encode(ManualClipboardUpload(id: id, payload: value)))
        }
        // Upload a file without constructing a second, Base64-expanded JSON copy.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("clipboard-\(UUID().uuidString).png")
        try image.write(to: file, options: .atomic)
        defer { try? FileManager.default.removeItem(at: file) }
        var query = try request("clipboard/manual/upload-image/\(id)", method: "POST")
        query.setValue("image/png", forHTTPHeaderField: "Content-Type")
        query.setValue(value.imageSHA256, forHTTPHeaderField: "X-Image-SHA256")
        query.timeoutInterval = 90
        let (data, response) = try await session.upload(for: query, fromFile: file)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 {
            guard image.count <= 32 * 1024 * 1024 else {
                throw TransferError.message("请将电脑近传更新至 0.7.3.1，以接收超过 32 MB 的图片")
            }
            return try await call("clipboard/manual/send", method: "POST",
                body: JSONEncoder().encode(ManualClipboardUpload(id: id, payload: value)))
        }
        guard status == 200 else {
            let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: String])?["error"]
            throw TransferError.message(detail ?? "图片发送失败（\(status)），请确认电脑已更新并保持运行")
        }
        let receipt = try JSONDecoder().decode(ManualClipboardReceipt.self, from: data)
        guard receipt.id == id else { throw TransferError.message("图片接收回执不匹配") }
        return receipt
    }
    func clipboardImage(_ event: String, sha256: String, bytes: Int, manual: Bool = false) async throws -> Data {
        guard UUID(uuidString: event) != nil, (1...128 * 1024 * 1024).contains(bytes) else {
            throw TransferError.message("剪贴板图片信息无效")
        }
        let (file, response) = try await session.download(for: request("clipboard/\(manual ? "manual/" : "")image/\(event)"))
        defer { try? FileManager.default.removeItem(at: file) }
        let size = (try file.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
        guard (response as? HTTPURLResponse)?.statusCode == 200, size == bytes else {
            throw TransferError.message("剪贴板已变化，正在获取最新内容")
        }
        let data = try Data(contentsOf: file)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha256 else {
            throw TransferError.message("剪贴板图片校验失败")
        }
        return data
    }
    func thumbnail(_ id: String) async throws -> Data {
        let (data, response) = try await session.data(for: request("outgoing/\(id)/thumbnail"))
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 512 * 1024 else {
            throw TransferError.message("预览暂不可用")
        }
        return data
    }
    static func endpoint(_ text: String) throws -> String {
        guard let parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/", let url = parts.url else {
            throw TransferError.message("请填写完整的 HTTPS 地址，例如 https://192.168.1.8:53319")
        }
        return url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
    func request(_ path: String, method: String = "GET", body: Data? = nil, authenticated: Bool = true) throws -> URLRequest {
        guard let url = URL(string: peer.baseURL + "/v1/" + path), url.scheme == "https" else { throw TransferError.message("需要 HTTPS 地址") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if authenticated { request.setValue("Bearer \(try Keychain.token(peer.id))", forHTTPHeaderField: "Authorization") }
        if let body { request.httpBody = body; request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return request
    }
    func fileTransport(_ record: TransferRecord) async throws -> FileTransportGrant? {
        let kind = record.direction == .send ? "transfers" : "outgoing"
        let body = try JSONSerialization.data(withJSONObject: ["transferId": record.id, "kind": kind])
        let (data, response) = try await session.data(for: request("file-transport", method: "POST", body: body))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { return nil } // Older desktop: keep resumable HTTPS compatibility.
        guard status == 200 else { throw TransferError.message("无法建立文件直传（\(status)）") }
        let grant = try JSONDecoder().decode(FileTransportGrant.self, from: data)
        guard grant.version == 1, grant.transferId == record.id, grant.kind == kind,
              grant.expiresAt > Date().timeIntervalSince1970, !grant.ticket.isEmpty else {
            throw TransferError.message("文件直传凭证无效")
        }
        return grant
    }
    func chunkRequest(_ path: String, method: String, grant: FileTransportGrant?) throws -> URLRequest {
        guard let grant else { return try request(path, method: method) }
        // Derive the plain URL from the already verified peer. No advertised
        // host or redirect can receive the permanent pairing credential.
        guard path.hasPrefix("\(grant.kind)/\(grant.transferId)/chunks/"),
              var parts = URLComponents(string: peer.baseURL), parts.scheme == "https" else {
            throw TransferError.message("文件直传地址无效")
        }
        parts.scheme = "http"; parts.path = "/v1/" + path
        guard let url = parts.url else { throw TransferError.message("文件直传地址无效") }
        var result = URLRequest(url: url); result.httpMethod = method
        result.setValue("Transfer \(grant.ticket)", forHTTPHeaderField: "Authorization")
        result.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        return result
    }
    func call<T: Decodable>(_ path: String, method: String = "GET", body: Data? = nil, authenticated: Bool = true, timeout: TimeInterval? = nil) async throws -> T {
        var query = try request(path, method: method, body: body, authenticated: authenticated)
        if let timeout { query.timeoutInterval = timeout }
        let (data, response) = try await session.data(for: query)
        guard let response = response as? HTTPURLResponse, (200...299).contains(response.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 { throw TransferError.message("配对已失效，请重新配对") }
            if status == 403 { throw TransferError.message("验证码错误或已过期") }
            if status == 429 { throw TransferError.message("尝试过多，请稍后重试") }
            let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: String])?["error"] ?? "连接失败"
            throw TransferError.message("\(detail)（\(status)）")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
    static func pair(address: String, fingerprint: String, code: String, deviceName: String) async throws -> PeerDevice {
        let pin = fingerprint.lowercased().filter { !$0.isWhitespace && $0 != ":" }
        guard pin.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { throw TransferError.message("请输入电脑显示的完整 SHA-256 指纹") }
        let candidate = PeerDevice(id: "", name: "", baseURL: try endpoint(address), fingerprint: pin, platform: "windows")
        let api = PeerAPI(peer: candidate)
        let body = try JSONSerialization.data(withJSONObject: ["deviceId": Keychain.deviceID(), "name": deviceName, "clientRole": AppConfig.clientRole, "code": code])
        let reply: PairReply = try await api.call("pair", method: "POST", body: body, authenticated: false)
        guard UUID(uuidString: reply.id) != nil else { throw TransferError.message("设备身份无效") }
        try Keychain.put(Data(reply.token.utf8), key: "token.\(reply.id)")
        return PeerDevice(id: reply.id, name: reply.name, baseURL: candidate.baseURL, fingerprint: pin, platform: reply.platform)
    }
}

struct FileTransportGrant: Decodable {
    var version: Int
    var transferId: String
    var kind: String
    var expiresAt: TimeInterval
    var ticket: String
}

struct PairRequestReply: Decodable { var requestId: String; var secret: String; var expiresIn: Int }
struct PairDecisionReply: Decodable {
    var status: String
    var id: String?
    var name: String?
    var platform: String?
    var token: String?
}
struct PeerInfo: Decodable { var id: String; var name: String; var platform: String; var fingerprint: String }

extension PeerAPI {
    static func comparisonCode(fingerprint: String, deviceID: String, requestID: String, nonce: String) -> String {
        let text = ["neartransfer-pair-v1", fingerprint, deviceID, requestID, nonce].joined(separator: "\n")
        let digest = SHA256.hash(data: Data(text.utf8))
        let value = digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return String(format: "%06u", value % 1_000_000)
    }
}
