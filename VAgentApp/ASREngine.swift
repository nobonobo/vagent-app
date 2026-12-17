import Foundation
import SherpaOnnx

/// sherpa-onnx offline transducer（ReazonSpeech-k2-v2 INT8）。
final class ASREngine {
    private let recognizer: SherpaOnnxOfflineRecognizer

    init(modelDir: URL) {
        func p(_ name: String) -> String { modelDir.appendingPathComponent(name).path }
        let transducer = sherpaOnnxOfflineTransducerModelConfig(
            encoder: p("encoder-epoch-99-avg-1.int8.onnx"),
            decoder: p("decoder-epoch-99-avg-1.int8.onnx"),
            joiner: p("joiner-epoch-99-avg-1.int8.onnx"))
        let modelConfig = sherpaOnnxOfflineModelConfig(
            tokens: p("tokens.txt"),
            transducer: transducer,
            // スレッド数ぶん ONNX Runtime の作業領域が増える。LLM・TTS と
            // 同居するためメモリ圧回避を優先して 2 に抑える。
            numThreads: 2,
            provider: "cpu",
            modelType: "transducer")
        let featConfig = sherpaOnnxFeatureConfig(sampleRate: 16_000, featureDim: 80)
        var config = sherpaOnnxOfflineRecognizerConfig(
            featConfig: featConfig, modelConfig: modelConfig)
        recognizer = SherpaOnnxOfflineRecognizer(config: &config)
    }

    /// 16kHz mono Float [-1, 1] を文字起こしする。
    func transcribe(samples: [Float]) -> String {
        // 短すぎる入力や非有限値混じりの入力を認識器へ渡さない。
        guard samples.count >= 1600 else { return "" }
        let clean = samples.allSatisfy { $0.isFinite }
            ? samples
            : samples.map { $0.isFinite ? $0 : 0 }
        let result = recognizer.decode(samples: clean, sampleRate: 16_000)
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
