# vagent-app

iPhone単体で ASR → LLM → TTS を回す音声会話アプリの試作。
virtual-agent（PC版）のiOS版にあたる。アバター表示は後回し。

**これは Muse スペースではない。** ネイティブiOSアプリ（SwiftUI + Xcodeプロジェクト）で、
ビルドには Mac + Xcode が必要。実機iPhone（iOS 18以降）で動かす前提
（llama.cpp の公式XCFrameworkにシミュレータ用スライスが無いため、シミュレータではビルドできない）。

## 構成

| 段 | 実装 | モデル |
|---|---|---|
| ASR | sherpa-onnx（Swift Package `sherpa-onnx`） | ReazonSpeech-k2-v2 INT8（encoder/decoder/joiner + tokens） |
| LLM | llama.cpp（Swift Package `mattt/llama.swift` 3.0.0 = llama.cpp b12359、Metal） | LFM3-1.7B QAD Q4_0 GGUF、思考オフ（`<think></think>`） |
| TTS | IrodoriTTSV5（Swift Package `Corvelis/irodori-tts-coreml` 0.3.1、Core ML） | Irodori-TTS v5 Small MF INT8 |

- 押し喋り（push-to-talk）：ボタンを押している間だけ録音し、離した瞬間から計測開始。
  VADの無音待ちが無いぶん速い。
- LLMはトークンをストリーミングし、文が切れたところでTTSへ渡す。
  TTS合成と再生はキューで直列化し、LLM生成と並行する。
- 画面に計測値を出す：ASR時間 / LLM初回トークン / 再生開始まで / TTS RTF。

## 使い方

1. Macで `VAgentApp.xcodeproj` を開く。
2. Signing & Capabilities で自分の Team を選び、Bundle Identifier を一意の値に変える。
3. 実機iPhoneを選んで Run。
4. アプリ内の「モデル取得」で3モデルをダウンロードする（合計 約2.7GB、Wi-Fi推奨）。
   - ASR: Hugging Face `reazon-research/reazonspeech-k2-v2`（INT8、約150MB）
   - LLM: Hugging Face `LiquidAI/LFM3-1.7B-GGUF` の `LFM3-1.7B-QAD-Q4_0.gguf`（約1.05GB）
   - TTS: IrodoriTTSV5 のモデルストア経由（INT8、約1.46GiB）
5. 「準備」でモデルを読み込み（初回はTTSの事前ロードに数十秒かかることがある）、
   押し喋りボタンで話す。テキスト入力でも試せる。

モデルはアプリの Documents/Models 以下に置かれ、取得後はオフラインで動く。

## 状態と注意

- 2026-12-17 試作初版。**未ビルド・未実機検証**（作成環境にMac/Xcodeが無いため）。
  コンパイルエラーが出たらログを雨晴へ渡すこと。
- 会話履歴は直近数往復だけプロンプトに入れる。KVキャッシュの再利用は未実装
  （毎回プロンプト全体を処理する）。
- TTSの参照音声（声の指定）は未対応。既定の声で合成する。
- アバター表示、ウェイクワード、割り込み（バージイン）は後回し。

## ライセンス

各モデル・ライブラリのライセンスに従うこと。
ReazonSpeech は Apache-2.0、LFM3 は LFM License、Irodori-TTS は元モデルの利用条件、
sherpa-onnx / llama.cpp は Apache-2.0 / MIT。
