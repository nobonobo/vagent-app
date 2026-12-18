import AVFoundation
import AVKit
import SwiftUI

/// アバターのモーションmp4をstatusに割り当ててループ表示する。
/// speaking: しゃべりかけ2パターンをランダムに切り替え。
/// idle: 基本idle、たまにwaking／片手振りを間に挟む。
struct AvatarView: View {
    let state: String
    /// 準備中は動画を止めてメモリを空ける（SE3対策）。
    var paused = false
    @State private var player = AVQueuePlayer()
    @State private var looper: AVPlayerLooper?
    @State private var current = ""
    @State private var idleTimer: Task<Void, Never>?

    var body: some View {
        ZStack {
            Color.white
            if paused {
                Image(uiImage: UIImage(named: "hau-avatar") ?? UIImage())
                    .resizable().scaledToFill()
            } else {
                VideoPlayer(player: player)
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
                    player.pause()
                    player.removeAllItems()
                    looper = nil
                    current = ""
                } else {
                    apply(state)
                }
            }
            .onDisappear { idleTimer?.cancel() }
    }

    private func apply(_ state: String) {
        idleTimer?.cancel()
        switch state {
        case "thinking", "busy":
            play("hau-working")
        case "speaking":
            play(["hau-speaking", "hau-fists"].randomElement() ?? "hau-speaking")
        case "waking":
            play("hau-waking")
        case "milestone":
            play("hau-milestone")
        default:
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
        guard name != current,
              let url = Bundle.main.url(forResource: name, withExtension: "mp4")
        else { return }
        current = name
        let item = AVPlayerItem(url: url)
        player.removeAllItems()
        looper = AVPlayerLooper(player: player, templateItem: item)
        player.isMuted = true
        player.play()
    }
}
