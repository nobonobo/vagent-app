import Foundation

/// LLMのストリームを文単位に切り分けてTTSへ渡す。
/// 。！？改行で確定。長すぎる文は読点でも切る。
struct SentenceSplitter {
    private var buffer = ""
    private let enders: Set<Character> = ["。", "！", "？", "!", "?", "\n"]
    // SE3向け: 短めに切ってTTSの待ちを減らす
    private let maxLength = 30

    mutating func push(_ piece: String) -> [String] {
        buffer += piece
        var out: [String] = []
        while let cut = nextCut() {
            let raw = String(buffer.prefix(cut))
            buffer.removeFirst(cut)
            var sentence = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            // 改行で切れた文は末尾に改行を残し、連結側で区切りとして使う。
            if raw.contains("\n") { sentence += "\n" }
            if !sentence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(sentence)
            }
        }
        return out
    }

    /// 最初のチャンク用: 12字に達したら即切り出す。
    /// 読点だけの短いチャンクはdecoderの別形状を踏んでロード失敗するため切らない。
    mutating func flushFirst() -> String? {
        guard buffer.count >= 12 else { return nil }
        return flush()
    }

    mutating func flush() -> String? {
        let rest = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        buffer = ""
        return rest.isEmpty ? nil : rest
    }

    private func nextCut() -> Int? {
        var count = 0
        for ch in buffer {
            count += 1
            if enders.contains(ch) { return count }
            if count >= maxLength && (ch == "、" || ch == "，") { return count }
            if count >= maxLength * 2 { return count }
        }
        return nil
    }
}
