import Foundation
import Security

/// muse.irieda.com ガジェット窓口（Worker）へのクライアント。
/// POST /ingest -> NDJSONストリーム
/// （status / message_start / chunk / presentation / message_done /
///   done か error で切断）。
/// トークンはソースに埋めず、初回入力をKeychainに保存する。
enum MuseEvent {
    case status(activity: String?, state: String?)
    case chunk(String)
    case audio(Data)
    case done(reply: String)
    case failure(String)
}

struct MuseClient {
    static let endpoint = URL(string: "https://muse.irieda.com/chat")!

    static var token: String? {
        get {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: "muse-ingest-token",
                kSecReturnData as String: true,
            ]
            var item: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
                  let data = item as? Data else { return nil }
            return String(data: data, encoding: .utf8)
        }
        set {
            let base: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: "muse-ingest-token",
            ]
            SecItemDelete(base as CFDictionary)
            guard let newValue, !newValue.isEmpty else { return }
            var attrs = base
            attrs[kSecValueData as String] = Data(newValue.utf8)
            SecItemAdd(attrs as CFDictionary, nil)
        }
    }

    /// 問いを送り、NDJSONイベントを順に流す。
    func stream(text: String, waitSeconds: Int = 300) -> AsyncStream<MuseEvent> {
        AsyncStream { continuation in
            let task = Task {
                guard let token = Self.token, !token.isEmpty else {
                    continuation.yield(.failure("トークン未設定"))
                    continuation.finish()
                    return
                }
                var request = URLRequest(url: Self.endpoint)
                request.httpMethod = "POST"
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("vagent-app/0.2", forHTTPHeaderField: "User-Agent")
                request.httpBody = try? JSONSerialization.data(
                    withJSONObject: ["text": text, "wait": waitSeconds])
                request.timeoutInterval = TimeInterval(waitSeconds + 30)
                do {
                    let (bytes, response) = try await URLSession.shared.bytes(for: request)
                    if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                        continuation.yield(.failure("HTTP \(http.statusCode)"))
                        continuation.finish()
                        return
                    }
                    var sawTerminal = false
                    for try await line in bytes.lines {
                        guard let data = line.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: data)
                                as? [String: Any],
                              let type = obj["type"] as? String else { continue }
                        switch type {
                        case "status":
                            continuation.yield(.status(
                                activity: obj["activity"] as? String,
                                state: obj["state"] as? String))
                        case "chunk":
                            if let t = obj["text"] as? String { continuation.yield(.chunk(t)) }
                        case "presentation":
                            for att in (obj["attachments"] as? [[String: Any]]) ?? [] {
                                if let b64 = att["data_b64"] as? String,
                                   let data = Data(base64Encoded: b64) {
                                    continuation.yield(.audio(data))
                                }
                            }
                        case "done":
                            sawTerminal = true
                            continuation.yield(.done(reply: obj["reply"] as? String ?? ""))
                        case "error":
                            sawTerminal = true
                            let msg = (obj["error"] as? String) ?? "error"
                            let detail = (obj["detail"] as? String) ?? ""
                            continuation.yield(.failure(detail.isEmpty ? msg : "\(msg): \(detail)"))
                        default:
                            break  // message_start/done, presentation 等
                        }
                    }
                    if !sawTerminal {
                        continuation.yield(.failure("done/errorなしで切断されました"))
                    }
                } catch {
                    continuation.yield(.failure(error.localizedDescription))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
