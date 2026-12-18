import AVFoundation
import Foundation

/// 押し喋り録音。16kHz mono Float で蓄積する。
final class AudioRecorder {
    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private let lock = NSLock()
    private var samples: [Float] = []
    /// タップのコールバックが古い録音セッションのものか判別する世代番号。
    /// removeTap 後も実行中のコールバックが残りうるため、世代が違う
    /// コールバックのサンプルは捨てる（次回録音への混入と競合防止）。
    private var generation = 0
    private(set) var isRecording = false
    /// 長時間押しっぱなしでもメモリとASR負荷が際限なく増えないよう上限を設ける。
    private static let maxSamples = 16_000 * 90

    func requestPermission() async -> Bool {
        await withCheckedContinuation { cont in
            AVAudioApplication.requestRecordPermission { cont.resume(returning: $0) }
        }
    }

    func start() throws {
        // 二重開始で installTap が例外（クラッシュ）にならないよう冪等にする。
        guard !isRecording else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)

        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        // 経路変更直後などは sampleRate / channels が 0 のことがある。
        // そのまま容量計算すると Double→UInt32 変換でトラップする。
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else {
            throw NSError(domain: "AudioRecorder", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "入力フォーマットが不正です"])
        }
        let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                      sampleRate: 16_000, channels: 1, interleaved: false)!
        guard let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw NSError(domain: "AudioRecorder", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "コンバータを作成できません"])
        }
        self.converter = converter
        lock.lock()
        samples.removeAll()
        generation += 1
        let gen = generation
        lock.unlock()

        // 前回のタップが残っていたら外してから付ける（二重 installTap は例外）。
        input.removeTap(onBus: 0)
        // converter とフォーマットはローカルに捕捉する。プロパティ経由だと
        // 次回録音の converter を古いバッファに使う競合が起きうる。
        input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let ratio = 16_000 / inFormat.sampleRate
            let scaled = Double(buffer.frameLength) * ratio + 1024
            guard scaled.isFinite, scaled > 0 else { return }
            let capacity = AVAudioFrameCount(min(scaled, 262_144))
            guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity)
            else { return }
            var error: NSError?
            var consumed = false
            converter.convert(to: out, error: &error) { _, status in
                if consumed {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, let channel = out.floatChannelData?[0] else { return }
            let chunk = Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
            self.lock.lock()
            if gen == self.generation, self.samples.count < Self.maxSamples {
                let room = Self.maxSamples - self.samples.count
                self.samples.append(contentsOf: chunk.prefix(room))
            }
            self.lock.unlock()
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            // 失敗時にタップを残すと次回開始で二重 installTap になる。
            input.removeTap(onBus: 0)
            engine.stop()
            self.converter = nil
            throw error
        }
        isRecording = true
    }

    func stop() -> [Float] {
        guard isRecording else { return [] }
        isRecording = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        converter = nil
        lock.lock()
        generation += 1  // 実行中コールバックの追記を無効化
        let result = samples
        samples.removeAll()
        lock.unlock()
        return result
    }
}

/// TTS音声（48kHz mono Float）のキュー再生。
final class AudioPlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                       sampleRate: 48_000, channels: 1, interleaved: false)!
    private var started = false
    var onFirstPlayback: (() -> Void)?
    /// 再生中フラグの変化通知（speaking状態はこれで判定する）。
    var onPlayingChanged: ((Bool) -> Void)?
    private var playedAny = false
    private var pendingBuffers = 0
    private let lock = NSLock()
    var isPlaying: Bool { lock.lock(); defer { lock.unlock() }; return pendingBuffers > 0 }

    func reset() { playedAny = false }

    /// 直近の投入失敗理由（無音診断用）。成功したら nil に戻す。
    private(set) var lastEnqueueFailure: String?

    @discardableResult
    func enqueue(samples: [Float]) -> Bool {
        guard !samples.isEmpty else {
            lastEnqueueFailure = "合成サンプルが空"
            return false
        }
        if !started {
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            started = true
        }
        if !engine.isRunning {
            try? AVAudioSession.sharedInstance().setCategory(
                .playAndRecord, mode: .default,
                options: [.defaultToSpeaker, .allowBluetoothHFP])
            try? AVAudioSession.sharedInstance().setActive(true)
            try? engine.start()
        }
        // 割り込み・経路変更でエンジンが止まったまま scheduleBuffer / play
        // すると例外になりうる。起動できなければこの文は捨てる。
        guard engine.isRunning else {
            lastEnqueueFailure = "再生エンジンが起動しない"
            return false
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else {
            lastEnqueueFailure = "再生バッファを作れない"
            return false
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        // NaN / Inf / 過大振幅が混ざっても再生系を壊さないよう整える。
        for i in samples.indices {
            let v = samples[i]
            channel[i] = v.isFinite ? min(max(v, -1), 1) : 0
        }
        lock.lock(); pendingBuffers += 1; let first = pendingBuffers == 1; lock.unlock()
        if first { onPlayingChanged?(true) }
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            lock.lock(); pendingBuffers = max(0, pendingBuffers - 1)
            let stopped = pendingBuffers == 0; lock.unlock()
            if stopped { onPlayingChanged?(false) }
        }
        if !node.isPlaying { node.play() }
        if !playedAny {
            playedAny = true
            onFirstPlayback?()
        }
        lastEnqueueFailure = nil
        return true
    }

    func stopAll() {
        lock.lock(); pendingBuffers = 0; lock.unlock()
        onPlayingChanged?(false)
        // 未接続・未再生のノードへの stop は避ける。
        guard started, node.isPlaying else { return }
        node.stop()
    }
}
