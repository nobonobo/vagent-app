import Foundation
import IrodoriTTSV5

/// Irodori-TTS v5 Small MF（Core ML INT8）。
final class TTSEngine {
    private let engine: IrodoriV5Engine
    /// 話し方の指定。雨晴の標準に寄せる。
    var style = "感情豊かに、元気よく明るく、少し早口で。"
    var seed: UInt32 = 11
    /// バンドルした雨晴はうのリファレンス音声で声質を固定する。
    let referenceURL = Bundle.main.url(forResource: "hau-ref", withExtension: "wav")

    init(modelDir: URL) {
        let store = IrodoriV5ModelStore(directory: modelDir)
        let dir = store.installed(.int8)?.directory
            ?? store.location(for: .int8)
        // SE3(A15)ではwide decoderが重くワンテンポ待ちになるため通常デコーダーを使う
        engine = IrodoriV5Engine(modelDirectory: dir, useWideDecoder: false)
    }

    /// 初回のモデルロードを済ませておく。
    func preload() async throws {
        // 最初のチャンク（読点までの短い形）と通常文の形を温めておく。
        for text in ["ボス、", "はい、承知しました。"] {
            _ = try await engine.preloadFirstSegment(
                IrodoriV5Request(text: text, style: style, seed: seed, referenceURL: referenceURL)) { _ in }
        }
    }

    /// 省メモリ: モデルを手放す（次回合成で再ロード、遅くなる）。
    func unload() async { await engine.unload() }

    /// 合成して 48kHz mono Float と RTF を返す。
    func synthesize(_ text: String) async throws -> (samples: [Float], rtf: Double) {
        // 記号だけの文（「。」単体など）は合成器へ渡さず無音として扱う。
        // 長すぎる入力も念のため切り詰める（通常は文分割で120文字以下）。
        let trimmed = String(text.prefix(200))
        guard trimmed.unicodeScalars.contains(where: {
            CharacterSet.alphanumerics.contains($0)
        }) else {
            return ([], 0)
        }
        let result = try await engine.synthesize(
            IrodoriV5Request(text: trimmed, style: style, seed: seed, referenceURL: referenceURL))
        return (result.samples, result.metrics.rtf)
    }
}
