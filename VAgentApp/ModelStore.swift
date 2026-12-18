import Foundation
import IrodoriTTSV5

/// モデルの配置と取得。Documents/Models 以下に置く。
struct ModelStore {
    let root: URL
    var asrDir: URL { root.appendingPathComponent("asr", isDirectory: true) }
    var ttsDir: URL { root.appendingPathComponent("tts", isDirectory: true) }

    static let asrFiles = [
        "encoder-epoch-99-avg-1.int8.onnx",
        "decoder-epoch-99-avg-1.int8.onnx",
        "joiner-epoch-99-avg-1.int8.onnx",
        "tokens.txt",
    ]

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        root = docs.appendingPathComponent("Models-v2", isDirectory: true)
        for dir in [asrDir, ttsDir] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    var asrReady: Bool {
        Self.asrFiles.allSatisfy {
            FileManager.default.fileExists(atPath: asrDir.appendingPathComponent($0).path)
        }
    }
    var ttsReady: Bool {
        IrodoriV5ModelStore(directory: ttsDir).installed(.fp16) != nil
    }
    var allReady: Bool { asrReady && ttsReady }

    /// ASRをHugging Faceから取得する（TTSは別途ストア経由、LLMはMuse API）。
    func downloadASR(status: @escaping (String) -> Void) async throws {
        for name in Self.asrFiles {
            let dst = asrDir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: dst.path) { continue }
            status("ASR取得中: \(name)")
            let url = URL(string:
                "https://huggingface.co/reazon-research/reazonspeech-k2-v2/resolve/main/\(name)")!
            try await download(url, to: dst)
        }
    }

    func downloadTTS(status: @escaping (String) -> Void) async throws {
        let store = IrodoriV5ModelStore(directory: ttsDir)
        if store.installed(.fp16) != nil { return }
        status("TTS取得中: Irodori v5 FP16")
        _ = try await store.install(.fp16) { progress in
            let pct = Int(progress.fraction * 100)
            status("TTS取得中: \(pct)%")
        }
    }

    /// モデル一式を削除する（ASR/TTS全部）。
    func removeAll() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: root.path) { try fm.removeItem(at: root) }
        for dir in [asrDir, ttsDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    private func download(_ url: URL, to dst: URL) async throws {
        let (tmp, response) = try await URLSession.shared.download(from: url)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw NSError(domain: "ModelStore", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "ダウンロード失敗: \(url.lastPathComponent) (\(http.statusCode))"])
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
        try fm.moveItem(at: tmp, to: dst)
    }
}
