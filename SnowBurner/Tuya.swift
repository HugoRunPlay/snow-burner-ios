import CryptoKit
import Foundation

/// Controls one Tuya (涂鸦) smart plug through the Tuya Cloud Open API, so the phone and the plug do
/// not have to share a LAN. Signing is Tuya's v2 scheme: HMAC-SHA256 over client_id[+access_token]+t+
/// stringToSign, where stringToSign is method\nSHA256(body)\n\n path. A fresh token is fetched for each
/// toggle (we switch rarely), which avoids tracking token expiry.
struct TuyaCloud {
    let clientId: String
    let secret: String
    let deviceId: String
    let host: String
    let switchCode: String

    enum Region: String, CaseIterable, Identifiable {
        case cn, us, eu, india
        var id: String { rawValue }
        var label: String {
            switch self {
            case .cn: "中国"
            case .us: "美国"
            case .eu: "欧洲"
            case .india: "印度"
            }
        }
        var host: String {
            switch self {
            case .cn: "https://openapi.tuyacn.com"
            case .us: "https://openapi.tuyaus.com"
            case .eu: "https://openapi.tuyaeu.com"
            case .india: "https://openapi.tuyain.com"
            }
        }
    }

    enum Failure: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
    }

    /// Turns the plug on or off. Throws with a readable message on any Tuya error.
    func setSwitch(_ on: Bool) async throws {
        let token = try await fetchToken()
        let body = try JSONSerialization.data(withJSONObject: ["commands": [["code": switchCode, "value": on]]])
        let request = signed(method: "POST", path: "/v1.0/devices/\(deviceId)/commands", body: body, token: token)
        let (data, _) = try await URLSession.shared.data(for: request)
        try check(data)
    }

    private func fetchToken() async throws -> String {
        let request = signed(method: "GET", path: "/v1.0/token?grant_type=1", body: nil, token: nil)
        let (data, _) = try await URLSession.shared.data(for: request)
        try check(data)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = obj["result"] as? [String: Any],
              let token = result["access_token"] as? String else { throw Failure.message("拿不到 access_token") }
        return token
    }

    private func signed(method: String, path: String, body: Data?, token: String?) -> URLRequest {
        let t = String(Int(Date().timeIntervalSince1970 * 1000))
        let bodyHash = sha256(body ?? Data())
        let stringToSign = "\(method)\n\(bodyHash)\n\n\(path)"
        let signStr = (token.map { clientId + $0 } ?? clientId) + t + stringToSign
        var request = URLRequest(url: URL(string: host + path)!)
        request.httpMethod = method
        request.timeoutInterval = 15
        request.setValue(clientId, forHTTPHeaderField: "client_id")
        request.setValue(t, forHTTPHeaderField: "t")
        request.setValue("HMAC-SHA256", forHTTPHeaderField: "sign_method")
        request.setValue(hmac(signStr), forHTTPHeaderField: "sign")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { request.setValue(token, forHTTPHeaderField: "access_token") }
        request.httpBody = body
        return request
    }

    private func check(_ data: Data) throws {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.message("返回不是 JSON") }
        if obj["success"] as? Bool == true { return }
        let msg = obj["msg"] as? String ?? "未知错误"
        let code = obj["code"].map { "（\($0)）" } ?? ""
        throw Failure.message("涂鸦云\(code)：\(msg)")
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func hmac(_ text: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: Data(secret.utf8)))
        return mac.map { String(format: "%02X", $0) }.joined() // Tuya wants the signature upper-case
    }
}
