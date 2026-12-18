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
    private var lastTTSError: String?
    /// 無音診断用カウンタ（1ターン分）。エラー表示なしで無音になる経路
    /// （事前ロード失敗の握りつぶし・空/無音サンプル・再生投入失敗）を切り分ける。
    private var diagOffered = 0
    private var diagSynthesized = 0
    private var diagSamples = 0
    private var diagMaxAmplitude: Float = 0
    private var diagEnqueued = 0
    @Published var metrics = TurnMetrics()
    @Published var isBusy = false
    @Published var isRecording = false
    @Published var modelsReady = false
    @Published var enginesReady = false
    @Published var activityText = ""
    @Published var avatarState = "idle"  // idle/thinking/speaking
    @Published var eventState = "idle"
    @Published var isPlayingAudio = false
    @Published var ttsQueueEmpty = true
    private var ttsPending = 0 {
        didSet { ttsQueueEmpty = ttsPending == 0 }
    }
    /// speakingはイベントでなく音声再生系の再生中フラグで判定する。
    private func updateAvatarState() {
        avatarState = isPlayingAudio ? "speaking" : eventState
    }
    @Published var lowMemory = UserDefaults.standard.bool(forKey: "lowMemory")
    @Published var hasToken = MuseClient.token != nil

    private let store = ModelStore()
    private let recorder = AudioRecorder()
    private let player = AudioPlayer()
    private var asr: ASREngine?
    private let muse = MuseClient()
    private var tts: TTSEngine?
    /// 指がボタンに触れている間 true。DragGesture の onChanged は連続で
    /// 呼ばれるため、録音開始（非同期の許可確認を挟む）前に同期的に
    /// 立てて二重開始を防ぐ。pressEnded で必ず下ろす。
    private var pressActive = false

    init() {
        modelsReady = store.allReady
        status = modelsReady ? "モデル取得済み。「準備」を押してください" : "モデル未取得"
    }

    func saveToken(_ token: String) {
        MuseClient.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        hasToken = MuseClient.token != nil
        if hasToken { status = "トークンを保存しました" }
    }

    func setLowMemory(_ on: Bool) {
        lowMemory = on
        UserDefaults.standard.set(on, forKey: "lowMemory")
    }

    func testConnection() async -> String {
        for await event in muse.stream(
            text: "接続テストです。「OK」とだけ返信してください。", waitSeconds: 60) {
            switch event {
            case .done(let reply): return "接続OK: \(reply)"
            case .failure(let message): return "接続失敗: \(message)"
            default: continue
            }
        }
        return "接続失敗: 応答なし"
    }

    func removeAllModels() {
        guard !isBusy else { return }
        do { try store.removeAll() } catch {
            status = "モデル削除失敗: \(error.localizedDescription)"
            return
        }
        enginesReady = false
        tts = nil
        asr = nil
        modelsReady = store.allReady
        status = "モデル一式を削除しました"
    }

    func downloadModels() {
        guard !isBusy else { return }
        isBusy = true
        Task {
            do {
                try await store.downloadASR { [weak self] s in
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
                if tts == nil {
                    tts = TTSEngine(modelDir: store.ttsDir)
                }
                status = "TTS事前ロード中…（初回は時間がかかります）"
                // 事前ロード失敗は致命的にしないが、無言で握りつぶすと
                // 「準備完了なのに無音」の原因が見えなくなるので表示に残す。
                var preloadError: String?
                if let tts {
                    do { try await tts.preload() }
                    catch { preloadError = error.localizedDescription }
                }
                enginesReady = true
                status = preloadError.map {
                    "準備完了（TTS事前ロード失敗: \($0)）"
                } ?? "準備完了。押し喋りで話してください"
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
        activityText = ""
        diagOffered = 0; diagSynthesized = 0; diagSamples = 0
        diagMaxAmplitude = 0; diagEnqueued = 0
        player.reset()
        player.onPlayingChanged = { [weak self] playing in
            Task { @MainActor in
                self?.isPlayingAudio = playing
                self?.updateAvatarState()
            }
        }
        player.onFirstPlayback = { [weak self] in
            Task { @MainActor in
                self?.metrics.firstPlaybackSeconds = Date().timeIntervalSince(t0)
            }
        }

        // 応答はMuse API（Worker NDJSON）から受ける。履歴はサーバー側が保持。

        // 文キュー: 受信と並行してTTS合成・再生する
        let (stream, continuation) = AsyncStream<String>.makeStream()
        let ttsTask = Task { [weak self] in
            guard let self else { return }
            guard let tts = self.tts else {
                await MainActor.run {
                    self.lastTTSError = "TTS失敗: エンジン未初期化"
                    self.status = self.lastTTSError!
                }
                return
            }
            for await sentence in stream {
                defer { Task { @MainActor in self.ttsPending -= 1 } }
                do {
                    let (samples, rtf) = try await tts.synthesize(sentence)
                    await MainActor.run {
                        self.metrics.ttsRTF = rtf
                        self.diagSynthesized += 1
                        self.diagSamples += samples.count
                        if let peak = samples.lazy.map({ abs($0) })
                            .filter({ $0.isFinite }).max() {
                            self.diagMaxAmplitude = max(self.diagMaxAmplitude, peak)
                        }
                        if self.player.enqueue(samples: samples) {
                            self.diagEnqueued += 1
                        }
                    }
                } catch {
                    await MainActor.run {
                        self.lastTTSError = "TTS失敗: \(error.localizedDescription)"
                        self.status = self.lastTTSError!
                    }
                }
            }
        }

        var splitter = SentenceSplitter()
        var isFirstPiece = true
        var sentFirstChunk = false
        var pendingChunk = ""
        func clean(_ text: String) -> String {
            var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            while let first = t.first, !(first.isLetter || first.isNumber) {
                t.removeFirst()
                t = t.trimmingCharacters(in: .whitespaces)
            }
            return t
        }
        func offer(_ sentence: String) {
            return // 音声は中継デーモンが合成しpresentationで届く
            // swiftlint:disable:next unreachable_code
            // 最初のチャンクは即合成へ。以降は読点・改行まで、または連結長15字超で投げる。
            // 行頭の記号は読みをスキップする。
            if !sentFirstChunk {
                sentFirstChunk = true
                let c = clean(sentence)
                if !c.isEmpty { ttsPending += 1; diagOffered += 1; continuation.yield(c) }
                return
            }
            pendingChunk += sentence
            if pendingChunk.contains("、") || pendingChunk.contains("\n")
                || pendingChunk.count > 15 {
                let c = clean(pendingChunk)
                if !c.isEmpty { ttsPending += 1; diagOffered += 1; continuation.yield(c) }
                pendingChunk = ""
            }
        }
        for await event in muse.stream(text: userText) {
            switch event {
            case .status(let activity, let state):
                activityText = [activity, state].compactMap { $0 }.joined(separator: " / ")
                if let state { eventState = state; updateAvatarState() }
            case .audio(let data):
                diagOffered += 1
                do {
                    let samples = try TTSEngine.decodeAudio(data)
                    diagSynthesized += 1
                    diagSamples += samples.count
                    if let peak = samples.lazy.map({ abs($0) })
                        .filter({ $0.isFinite }).max() {
                        diagMaxAmplitude = max(diagMaxAmplitude, peak)
                    }
                    if player.enqueue(samples: samples) { diagEnqueued += 1 }
                } catch {
                    lastTTSError = "TTS失敗: \(error.localizedDescription)"
                    status = lastTTSError!
                }
            case .chunk(let piece):
                if isFirstPiece {
                    isFirstPiece = false
                    metrics.firstTokenSeconds = Date().timeIntervalSince(t0)
                }
                if messages.indices.contains(assistantIndex) {
                    messages[assistantIndex].text += piece
                }
                for sentence in splitter.push(piece) { offer(sentence) }
                if !sentFirstChunk, let early = splitter.flushFirst() { offer(early) }
            case .done(let reply):
                if messages.indices.contains(assistantIndex),
                   messages[assistantIndex].text.isEmpty, !reply.isEmpty {
                    messages[assistantIndex].text = reply
                    for sentence in splitter.push(reply) { offer(sentence) }
                }
            case .failure(let message):
                status = "Muse API失敗: \(message)"
            }
        }
        if let rest = splitter.flush() { offer(rest) }
        if !pendingChunk.isEmpty {
            let c = clean(pendingChunk)
            if !c.isEmpty { ttsPending += 1; diagOffered += 1; continuation.yield(c) }
            pendingChunk = ""
        }
        continuation.finish()
        await ttsTask.value
        eventState = "idle"; updateAvatarState()
        if lowMemory { await tts?.unload() }
        if let lastTTSError {
            status = lastTTSError
        } else if diagOffered > 0 && (diagEnqueued == 0 || diagMaxAmplitude < 0.001) {
            // エラーなし無音の切り分け: 合成まで行ったか、サンプルはあるか、
            // 振幅はあるか、再生へ投入できたかを表示に残す。
            let amp = String(format: "%.4f", diagMaxAmplitude)
            let reason = player.lastEnqueueFailure.map { "／\($0)" } ?? ""
            status = "TTS無音: 投入\(diagOffered)件 合成\(diagSynthesized)件 "
                + "サンプル\(diagSamples) 最大振幅\(amp) 再生投入\(diagEnqueued)件\(reason)"
        } else {
            status = "準備完了。押し喋りで話してください"
        }
        lastTTSError = nil
    }
}
