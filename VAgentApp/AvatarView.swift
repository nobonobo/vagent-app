import AVFoundation
import AVKit
import SwiftUI

/// アバターのモーションmp4をstatusに割り当ててループ表示する。
/// idle: 基本idle、たまにwaking／片手振りを間に挟む。
/// speakingはモーション変更せずスルー。
/// 切り替え時の黒挟み回避のため2プレイヤーを重ね、新しい方が
/// 再生可能になってから前面に出す。
struct AvatarView: View {
    let state: String
    /// 準備中は動画を止めてメモリを空ける（SE3対策）。
    var paused = false
    @State private var players = [AVQueuePlayer(), AVQueuePlayer()]
    @State private var loopers: [AVPlayerLooper?] = [nil, nil]
    @State private var front = 0
    @State private var current = ""
    @State private var idleTimer: Task<Void, Never>?
    @State private var swapTask: Task<Void, Never>?
    @State private var pendingName: String?

    var body: some View {
        ZStack {
            Color.white
            if paused {
                Image(uiImage: UIImage(named: "hau-avatar") ?? UIImage())
                    .resizable().scaledToFill()
            } else {
                ForEach(0..<2, id: \.self) { i in
                    VideoPlayer(player: players[i])
                        .opacity(front == i ? 1 : 0)
                }
            }
        }
        .frame(width: 96, height: 96)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 12))
            .onAppear { if !paused { apply(state) } }
            .onChange(of: state) { _, new in if !paused { apply(new) } }
            .onChange(of: paused) { _, p in
                if p {
                    idleTimer?.cancel()
                    swapTask?.cancel()
                    for player in players {
                        player.pause()
                        player.removeAllItems()
                    }
                    loopers = [nil, nil]
                    current = ""
                } else {
                    apply(state)
                }
            }
            .onDisappear { idleTimer?.cancel(); swapTask?.cancel() }
    }

    private func apply(_ state: String) {
        switch state {
        case "speaking":
            idleTimer?.cancel()
            play(["hau-speaking", "hau-fists"].randomElement() ?? "hau-speaking")
        case "thinking", "busy":
            idleTimer?.cancel()
            play("hau-working")
        case "waking":
            idleTimer?.cancel()
            play("hau-waking")
        case "milestone":
            idleTimer?.cancel()
            play("hau-milestone")
        default:
            idleTimer?.cancel()
            play("hau-idle")
            scheduleIdleInsert()
        }
    }

    /// idle中、20〜45秒に一度、wakingか片手振りを1回挟んでidleに戻る。
    private func scheduleIdleInsert() {
        idleTimer = Task {
            while !Task.isCancelled {
                try? await Task.sleep(
                    nanoseconds: UInt64.random(in: 20_000_000_000...45_000_000_000))
                guard !Task.isCancelled else { return }
                if Bool.random() {
                    // wakingは順再生→逆再生→idleに戻る。
                    play("hau-waking")
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    guard !Task.isCancelled else { return }
                    play("hau-waking-rev")
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                } else {
                    play("hau-wave")
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
                guard !Task.isCancelled else { return }
                play("hau-idle")
            }
        }
    }

    private func play(_ name: String) {
        guard name != current else { pendingName = nil; return }
        // モーションの末尾で切り替える。再生中なら末尾まで待つ。
        if !current.isEmpty, let item = players[front].currentItem {
            let duration = CMTimeGetSeconds(item.duration)
            let elapsed = CMTimeGetSeconds(players[front].currentTime())
            if duration.isFinite, elapsed.isFinite {
                let remain = duration - elapsed
                if remain > 0.25 {
                    pendingName = name
                    swapTask?.cancel()
                    swapTask = Task {
                        try? await Task.sleep(nanoseconds: UInt64(remain * 1_000_000_000))
                        guard !Task.isCancelled, pendingName == name else { return }
                        pendingName = nil
                        playNow(name)
                    }
                    return
                }
            }
        }
        playNow(name)
    }

    private func playNow(_ name: String) {
        guard name != current,
              let url = Bundle.main.url(forResource: name, withExtension: "mp4")
        else { return }
        current = name
        let back = 1 - front
        let player = players[back]
        let item = AVPlayerItem(url: url)
        player.removeAllItems()
        loopers[back] = AVPlayerLooper(player: player, templateItem: item)
        player.isMuted = true
        player.play()
        swapTask?.cancel()
        swapTask = Task {
            // 新しい方が再生可能になるまで前面を維持し、黒挟みを避ける。
            for _ in 0..<100 {
                if Task.isCancelled { return }
                if item.status == .readyToPlay { break }
                try? await Task.sleep(nanoseconds: 30_000_000)
            }
            guard !Task.isCancelled else { return }
            let old = front
            front = back
            players[old].pause()
            players[old].removeAllItems()
            loopers[old] = nil
        }
    }
}
