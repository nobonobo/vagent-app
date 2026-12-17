import Foundation
import SwiftUI

struct ChatMessage: Identifiable {
    let id = UUID()
    let role: String  // "user" / "assistant"
    var text: String
}

struct TurnMetrics {
    var asrSeconds: Double?
    var firstTokenSeconds: Double?
    var firstPlaybackSeconds: Double?
    var ttsRTF: Double?
    var summary: String {
        func f(_ v: Double?) -> String { v.map { String(format: "%.2fs", $0) } ?? "-" }
        let rtf = ttsRTF.map { String(format: "%.3f", $0) } ?? "-"
        return "ASR \(f(asrSeconds)) / 初回トークン \(f(firstTokenSeconds)) / 再生開始 \(f(firstPlaybackSeconds)) / TTS RTF \(rtf)"
    }
}

@MainActor
final class ConversationViewModel: ObservableObject {
    @Published var messages: [ChatMessage] = []
    @Published var status = "モデル未取得"
    @Published var metrics = TurnMetrics()
    @Published var isBusy = false
    @Published var isRecording = false
    @Published var modelsReady = false
    @Published var enginesReady = false

    private let store = ModelStore()
    private let recorder = AudioRecorder()
    private let player = AudioPlayer()
    private var asr: ASREngine?
    private let llm = LLMEngine()
    private var tts: TTSEngine?

    private let systemPrompt = """
    あなたは雨晴はう。入江田昇（ボス）の秘書です。日本語で、短く自然に返事をしてください。\
    音声で読み上げられるので、記号や箇条書きは使わず、1〜3文で答えてください。
    """

    init() {
        modelsReady = store.allReady
        status = modelsReady ? "モデル取得済み。「準備」を押してください" : "モデル未取得"
    }

    func downloadModels() {
        guard !isBusy else { return }
        isBusy = true
        Task {
            do {
                try await store.downloadASRAndLLM { [weak self] s in
                    Task { @MainActor in self?.status = s }
                }
                try await store.downloadTTS { [weak self] s in
                    Task { @MainActor in self?.status = s }
                }
                modelsReady = store.allReady
                status = modelsReady ? "モデル取得完了。「準備」を押してください" : "取得が完了していません"
            } catch {
                status = "取得失敗: \(error.localizedDescription)"
            }
            isBusy = false
        }
    }

    func prepare() {
        guard !isBusy, modelsReady else { return }
        isBusy = true
        status = "モデル読み込み中…"
        Task {
            do {
                let asr = await Task.detached { ASREngine(modelDir: self.store.asrDir) }.value
                self.asr = asr
                try await llm.load(path: store.llmURL.path)
                let tts = TTSEngine(modelDir: store.ttsDir)
                self.tts = tts
                status = "TTS事前ロード中…（初回は時間がかかります）"
                try await tts.preload()
                enginesReady = true
                status = "準備完了。押し喋りで話してください"
            } catch {
                status = "準備失敗: \(error.localizedDescription)"
            }
            isBusy = false
        }
    }

    // MARK: - 押し喋り

    func pressBegan() {
        guard enginesReady, !isBusy, !isRecording else { return }
        player.stopAll()
        Task {
            guard await recorder.requestPermission() else {
                status = "マイクの許可が必要です"
                return
            }
            do {
                try recorder.start()
                isRecording = true
                status = "録音中… 指を離すと会話が始まります"
            } catch {
                status = "録音失敗: \(error.localizedDescription)"
            }
        }
    }

    func pressEnded() {
        guard isRecording else { return }
        let samples = recorder.stop()
        isRecording = false
        guard samples.count > 1600 else {
            status = "短すぎます。もう一度どうぞ"
            return
        }
        let t0 = Date()
        isBusy = true
        status = "認識中…"
        Task {
            let text = await Task.detached { [asr] in
                asr?.transcribe(samples: samples) ?? ""
            }.value
            metrics = TurnMetrics(asrSeconds: Date().timeIntervalSince(t0))
            if text.isEmpty {
                status = "聞き取れませんでした"
                isBusy = false
                return
            }
            await respond(to: text, t0: t0)
            isBusy = false
        }
    }

    func sendText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enginesReady, !isBusy, !trimmed.isEmpty else { return }
        isBusy = true
        metrics = TurnMetrics()
        Task {
            await respond(to: trimmed, t0: Date())
            isBusy = false
        }
    }

    // MARK: - 応答パイプライン

    private func respond(to userText: String, t0: Date) async {
        messages.append(ChatMessage(role: "user", text: userText))
        messages.append(ChatMessage(role: "assistant", text: ""))
        let assistantIndex = messages.count - 1
        status = "考え中…"
        player.reset()
        player.onFirstPlayback = { [weak self] in
            Task { @MainActor in
                self?.metrics.firstPlaybackSeconds = Date().timeIntervalSince(t0)
            }
        }

        let history: [(role: String, text: String)] = messages.dropLast(2).suffix(8)
            .map { ($0.role, $0.text) }
        let prompt = LLMEngine.buildPrompt(system: systemPrompt, history: history, user: userText)

        // 文キュー: LLM生成と並行してTTS合成・再生する
        let (stream, continuation) = AsyncStream<String>.makeStream()
        let ttsTask = Task { [weak self] in
            guard let self, let tts = self.tts else { return }
            for await sentence in stream {
                do {
                    let (samples, rtf) = try await tts.synthesize(sentence)
                    await MainActor.run {
                        self.metrics.ttsRTF = rtf
                        self.player.enqueue(samples: samples)
                    }
                } catch {
                    await MainActor.run {
                        self.status = "TTS失敗: \(error.localizedDescription)"
                    }
                }
            }
        }

        var splitter = SentenceSplitter()
        var firstTokenAt: Date?
        do {
            try await llm.generate(prompt: prompt) { piece in
                if firstTokenAt == nil { firstTokenAt = Date() }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.metrics.firstTokenSeconds == nil, let firstTokenAt {
                        self.metrics.firstTokenSeconds = firstTokenAt.timeIntervalSince(t0)
                    }
                    self.messages[assistantIndex].text += piece
                }
                for sentence in splitter.push(piece) {
                    continuation.yield(sentence)
                }
            }
            if let rest = splitter.flush() { continuation.yield(rest) }
        } catch {
            status = "LLM失敗: \(error.localizedDescription)"
        }
        continuation.finish()
        await ttsTask.value
        status = "準備完了。押し喋りで話してください"
    }
}
