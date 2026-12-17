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
    /// 指がボタンに触れている間 true。DragGesture の onChanged は連続で
    /// 呼ばれるため、録音開始（非同期の許可確認を挟む）前に同期的に
    /// 立てて二重開始を防ぐ。pressEnded で必ず下ろす。
    private var pressActive = false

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
                // 失敗後の再試行でエンジンを作り直すと、旧モデルと新モデルが
                // 一時的に同居してメモリを圧迫する。作成済みは再利用する。
                if asr == nil {
                    asr = await Task.detached { ASREngine(modelDir: self.store.asrDir) }.value
                }
                try await llm.load(path: store.llmURL.path)
                if tts == nil {
                    tts = TTSEngine(modelDir: store.ttsDir)
                }
                status = "TTS事前ロード中…（初回は時間がかかります）"
                if let tts { try await tts.preload() }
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
        // onChanged は指が動くたびに呼ばれる。pressActive を同期的に立て、
        // 許可確認待ちの間に二重に録音開始へ進まないようにする
        // （二重 installTap は AVFoundation の例外で落ちる）。
        guard enginesReady, !isBusy, !isRecording, !pressActive else { return }
        pressActive = true
        player.stopAll()
        Task {
            guard await recorder.requestPermission() else {
                status = "マイクの許可が必要です"
                return
            }
            // 許可確認の間に指が離れていたら録音を始めない。
            guard pressActive, !isRecording else { return }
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
        pressActive = false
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
        // 履歴が際限なく伸びると表示とメモリの負担になるため上限を設ける。
        if messages.count > 100 {
            messages.removeFirst(messages.count - 100)
        }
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

        // 長い発話が履歴に残るとプロンプトが膨らみ、コンテキスト超過や
        // 初回トークン遅延の原因になるため1件あたりの長さを制限する。
        let history: [(role: String, text: String)] = messages.dropLast(2).suffix(8)
            .map { ($0.role, String($0.text.prefix(500))) }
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

        // 生成片はストリームで受け、表示更新と文分割を MainActor 上で
        // 順序通りに処理する。以前は生成スレッドから var（splitter 等）を
        // 直接触り、表示更新も片ごとに Task を投げていたため、競合と
        // 順序の入れ替わりが起きうる形だった。
        let (pieceStream, pieceContinuation) = AsyncStream<(Date, String)>.makeStream()
        let pieceTask = Task { @MainActor [weak self] in
            var splitter = SentenceSplitter()
            var isFirstPiece = true
            for await (at, piece) in pieceStream {
                guard let self else { break }
                if isFirstPiece {
                    isFirstPiece = false
                    self.metrics.firstTokenSeconds = at.timeIntervalSince(t0)
                }
                if self.messages.indices.contains(assistantIndex) {
                    self.messages[assistantIndex].text += piece
                }
                for sentence in splitter.push(piece) {
                    continuation.yield(sentence)
                }
            }
            if let rest = splitter.flush() { continuation.yield(rest) }
        }
        do {
            try await llm.generate(prompt: prompt) { piece in
                pieceContinuation.yield((Date(), piece))
            }
        } catch {
            status = "LLM失敗: \(error.localizedDescription)"
        }
        pieceContinuation.finish()
        await pieceTask.value
        continuation.finish()
        await ttsTask.value
        status = "準備完了。押し喋りで話してください"
    }
}
