import Foundation
import IrodoriTTSV5

/// Irodori-TTS v5 Small MF（Core ML INT8）。
final class TTSEngine {
    private let engine: IrodoriV5Engine
    /// 話し方の指定。雨晴の標準に寄せる。
    var style = "感情豊かに、元気よく明るく、少し早口で。"
    var seed: UInt32 = 11

    init(modelDir: URL) {
        let store = IrodoriV5ModelStore(directory: modelDir)
        let dir = store.installed(.int8)?.directory
            ?? store.location(for: .int8)
        engine = IrodoriV5Engine(modelDirectory: dir, useWideDecoder: true)
    }

    /// 初回のモデルロードを済ませておく。
    func preload() async throws {
        _ = try await engine.preloadFirstSegment(
            IrodoriV5Request(text: "はい。", style: style, seed: seed)) { _ in }
    }

    /// 合成して 48kHz mono Float と RTF を返す。
    func synthesize(_ text: String) async throws -> (samples: [Float], rtf: Double) {
        let result = try await engine.synthesize(
            IrodoriV5Request(text: text, style: style, seed: seed))
        return (result.samples, result.metrics.rtf)
    }
}
