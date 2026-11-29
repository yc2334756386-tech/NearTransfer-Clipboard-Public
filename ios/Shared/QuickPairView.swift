import SwiftUI
import UIKit

struct QuickPairView: View {
    let candidate: DiscoveredPeer
    let didPair: @MainActor (PeerDevice) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var message = "正在连接电脑…"
    @State private var failure: String?
    @State private var attempt = UUID()

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer()
                Image(systemName: "laptopcomputer.and.iphone").font(.system(size: 64, weight: .ultraLight)).foregroundStyle(.blue)
                Text(candidate.name).font(.title2.bold())
                Text("核对数字，轻点确认。").font(.title3)
                if !code.isEmpty {
                    Text(code).font(.system(size: 44, weight: .semibold, design: .monospaced)).tracking(7)
                        .padding(24).glassEffect(in: .rect(cornerRadius: 24))
                    Text("确认电脑上显示相同的六位数字，再在电脑端点击“确认配对”。")
                        .font(.body).multilineTextAlignment(.center).foregroundStyle(.secondary)
                }
                if let failure {
                    Text(failure).foregroundStyle(.orange).multilineTextAlignment(.center)
                    Button("重试") { attempt = UUID() }.buttonStyle(.glassProminent)
                } else {
                    HStack { ProgressView(); Text(message).font(.subheadline).foregroundStyle(.secondary) }
                }
                Spacer()
                Text("只需确认一次，之后会自动识别并连接。").font(.footnote).foregroundStyle(.secondary)
            }.padding(28).navigationTitle("连接电脑").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
                .task(id: attempt) { await pair() }
        }
    }
    @MainActor private func pair() async {
        failure = nil; code = ""; message = "正在连接电脑…"
        do {
            let deviceID = try Keychain.deviceID()
            let requestID = UUID().uuidString.lowercased()
            let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            let peer = PeerDevice(id: candidate.id, name: candidate.name, baseURL: candidate.address, fingerprint: candidate.fingerprint, platform: "windows")
            let api = PeerAPI(peer: peer)
            #if APP_EXTENSION
            let name = UIDevice.current.name + (AppConfig.hasSharedContainer ? "" : " · 分享")
            #else
            let name = UIDevice.current.name
            #endif
            let body = try JSONSerialization.data(withJSONObject: ["deviceId": deviceID, "name": name, "clientRole": AppConfig.clientRole, "requestId": requestID, "nonce": nonce])
            let request: PairRequestReply = try await api.call("pair/request", method: "POST", body: body, authenticated: false)
            guard request.requestId == requestID else { throw TransferError.message("配对响应不匹配，请重试") }
            code = PeerAPI.comparisonCode(fingerprint: candidate.fingerprint, deviceID: deviceID, requestID: requestID, nonce: nonce)
            message = "等待你在电脑确认"
            for _ in 0..<min(request.expiresIn, 120) {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                let result: PairDecisionReply = try await api.call("pair/result/\(requestID)", method: "POST",
                    body: JSONSerialization.data(withJSONObject: ["secret": request.secret]), authenticated: false)
                if result.status == "rejected" { throw TransferError.message("电脑已拒绝本次配对，可以重新连接") }
                if result.status == "approved" {
                    guard result.id == candidate.id, let token = result.token, !token.isEmpty else { throw TransferError.message("设备身份不匹配") }
                    try Task.checkCancellation()
                    try Keychain.put(Data(token.utf8), key: "token.\(candidate.id)")
                    try await didPair(peer)
                    dismiss(); return
                }
            }
            throw TransferError.message("配对已超时，请重试")
        } catch is CancellationError { }
        catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
}
