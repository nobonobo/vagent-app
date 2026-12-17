import AVFoundation
import AVKit
import SwiftUI

/// Museアバターのモーションmp4をstatusに割り当ててループ表示する。
/// idle/connecting→hau-idle, thinking/busy→hau-working,
/// speaking→hau-making, waking→hau-waking, milestone→hau-milestone
struct AvatarView: View {
    let state: String
    @State private var player = AVQueuePlayer()
    @State private var looper: AVPlayerLooper?

    private var resource: String {
        switch state {
        case "thinking", "busy": return "hau-working"
        case "speaking": return "hau-making"
        case "waking": return "hau-waking"
        case "milestone": return "hau-milestone"
        default: return "hau-idle"
        }
    }

    var body: some View {
        VideoPlayer(player: player)
            .frame(width: 96, height: 96)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .onAppear { play(resource) }
            .onChange(of: resource) { _, new in play(new) }
    }

    private func play(_ name: String) {
        guard let url = Bundle.main.url(forResource: name, withExtension: "mp4") else { return }
        let item = AVPlayerItem(url: url)
        player.removeAllItems()
        looper = AVPlayerLooper(player: player, templateItem: item)
        player.isMuted = true
        player.play()
    }
}
