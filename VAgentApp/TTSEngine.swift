import Foundation
import AVFoundation
import Security

/// サーバーTTS（VM irodori-cpu、PC voicevox-proxy Funnel経由）。
final class TTSEngine {
    private let endpoint = URL(string: "https://nobo-windows.tail1fee7b.ts.net/tts")!

    init(modelDir: URL) {}

    func preload() async throws {}

    func unload() async {}

    /// 合成して 48kHz mono Float と RTF を返す。
    func synthesize(_ text: String) async throws -> (samples: [Float], rtf: Double) {
        let trimmed = String(text.prefix(200))
        guard trimmed.unicodeScalars.contains(where: {
            CharacterSet.alphanumerics.contains($0)
        }) else {
            return ([], 0)
        }
        let start = Date()
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = Keychain.load(account: "tts-token") {
            req.setValue(token, forHTTPHeaderField: "X-TTS-Token")
        }
        req.httpBody = try JSONSerialization.data(
            withJSONObject: ["text": trimmed, "speaker": 0])
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw NSError(domain: "TTSEngine", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "サーバーTTS失敗 (\(http.statusCode))"])
        }
        let samples = try Self.decodeMP3(data)
        let seconds = Double(samples.count) / 48000.0
        let rtf = seconds > 0 ? Date().timeIntervalSince(start) / seconds : 0
        return (samples, rtf)
    }

    private static func decodeMP3(_ data: Data) throws -> [Float] {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".mp3")
        try data.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let file = try AVAudioFile(forReading: tmp)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                   sampleRate: 48000, channels: 1,
                                   interleaved: false)!
        let converter = AVAudioConverter(from: file.processingFormat, to: format)!
        let capacity = AVAudioFrameCount(
            Double(file.length) * 48000.0 / file.processingFormat.sampleRate) + 4096
        let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)!
        var error: NSError?
        var done = false
        converter.convert(to: out, error: &error) { _, status in
            if done { status.pointee = .endOfStream; return nil }
            done = true
            let inBuf = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat,
                frameCapacity: AVAudioFrameCount(file.length))!
            try? file.read(into: inBuf)
            status.pointee = .haveData
            return inBuf
        }
        if let error { throw error }
        guard let channel = out.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
    }
}

enum Keychain {
    static func load(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    static func save(account: String, value: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty else { return }
        var attrs = base
        attrs[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(attrs as CFDictionary, nil)
    }
}
