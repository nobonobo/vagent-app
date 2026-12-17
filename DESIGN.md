# vagent-app 設計メモ

## 目的

AILogDev氏のデモ（2026-12-17、iPhone単体でASR/LLM/TTS、再生開始0.36秒）と同系統の構成を、
virtual-agent のiOS版として試作する。まず「指を離してから声が出るまで」を詰める。

## パイプライン

```
押し喋り録音 (16kHz mono Float)
  → ASR: sherpa-onnx offline transducer (ReazonSpeech-k2-v2 INT8)
  → LLM: Muse API (Worker NDJSON: status/chunk/done), activity/state表示
  → 文分割 (。！？改行、長すぎる文は読点でも切る)
  → TTS: IrodoriTTSV5 Core ML INT8 (文ごとに合成)
  → 再生: AVAudioEngine + AVAudioPlayerNode キュー (48kHz)
```

- LLM生成とTTS合成・再生は並行。文が確定した順にTTSキューへ入れる。
- 計測点: 録音終了(t0) / ASR完了 / LLM初回トークン / 最初の音声再生開始 / TTS RTF。

## 既知の割り切り（v0.1）

- KVキャッシュ再利用なし。毎ターン、システムプロンプト＋直近履歴＋発話を丸ごと処理。
  履歴が伸びると初回トークンが遅くなる。次段でプレフィックス再利用を検討。
- ASRはoffline一括認識。録音中の部分結果表示なし。
- TTS参照音声なし。声の固定はseed＋style指定のみ。
- モデルダウンロードは再開なし（TTSのみストア側で再開対応）。
- アバター、ウェイクワード、バージイン、バックグラウンド動作は後回し。

## 次の候補

1. 実機でビルド・計測し、0.36秒級に届くか確認。ボトルネック特定。
2. KVキャッシュのプレフィックス再利用（システムプロンプト固定分）。
3. TTS参照音声で雨晴の声に寄せる。
4. アバター表示（口パクは再生音量から）。
5. virtual-agent（PC版）とプロンプト・人格設定を共有する。
