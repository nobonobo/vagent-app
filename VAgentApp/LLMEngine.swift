import Foundation
import LlamaSwift

enum LLMError: LocalizedError {
    case loadFailed(String)
    case decodeFailed(Int32)
    var errorDescription: String? {
        switch self {
        case .loadFailed(let what): return "LLMの読み込みに失敗: \(what)"
        case .decodeFailed(let code): return "LLMの推論に失敗 (code \(code))"
        }
    }
}

/// llama.cpp（Metal）で LFM3-1.7B QAD Q4_0 を回す。思考オフ。
actor LLMEngine {
    /// KVキャッシュの大きさに直結する。ASR・TTS と同居する端末では
    /// メモリ圧（jetsam）回避を優先し 2048 に抑える（履歴8件＋256生成には十分）。
    private static let contextSize = 2048
    private static let batchSize = 256

    private var model: OpaquePointer?
    private var context: OpaquePointer?
    private var sampler: UnsafeMutablePointer<llama_sampler>?

    var isLoaded: Bool { context != nil }

    func load(path: String) throws {
        guard context == nil else { return }
        llama_backend_init()
        var modelParams = llama_model_default_params()
        modelParams.n_gpu_layers = -1  // 全層Metalへ
        guard let model = llama_model_load_from_file(path, modelParams) else {
            throw LLMError.loadFailed("model")
        }
        var ctxParams = llama_context_default_params()
        ctxParams.n_ctx = UInt32(Self.contextSize)
        ctxParams.n_batch = UInt32(Self.batchSize)
        ctxParams.n_ubatch = UInt32(Self.batchSize)
        let threads = Int32(max(2, min(6, ProcessInfo.processInfo.processorCount - 2)))
        ctxParams.n_threads = threads
        ctxParams.n_threads_batch = threads
        guard let context = llama_init_from_model(model, ctxParams) else {
            llama_model_free(model)
            throw LLMError.loadFailed("context")
        }
        let chainOrNil: UnsafeMutablePointer<llama_sampler>? =
            llama_sampler_chain_init(llama_sampler_chain_default_params())
        guard let chain = chainOrNil else {
            llama_free(context)
            llama_model_free(model)
            throw LLMError.loadFailed("sampler")
        }
        llama_sampler_chain_add(chain, llama_sampler_init_top_k(40))
        llama_sampler_chain_add(chain, llama_sampler_init_top_p(0.9, 1))
        llama_sampler_chain_add(chain, llama_sampler_init_temp(0.7))
        llama_sampler_chain_add(chain, llama_sampler_init_dist(1234))
        self.model = model
        self.context = context
        self.sampler = chain
    }

    /// プロンプト全体を処理し、生成テキスト片をストリーミングする。
    /// KVキャッシュは毎回クリアする（プレフィックス再利用は未実装）。
    func generate(prompt: String, maxTokens: Int = 256,
                  onPiece: @escaping (String) -> Void) throws {
        guard let model, let context, let sampler else {
            throw LLMError.loadFailed("not loaded")
        }
        let vocab = llama_model_get_vocab(model)
        let memory: OpaquePointer? = llama_get_memory(context)
        if let memory { llama_memory_clear(memory, true) }
        llama_sampler_reset(sampler)

        var tokens = tokenize(vocab: vocab, text: prompt)
        guard !tokens.isEmpty else { throw LLMError.loadFailed("tokenize") }

        // プロンプト＋生成がコンテキストを超えると llama_decode が
        // エラーではなく abort することがある。生成分を残して切り詰める。
        // 先頭（システム指示）と末尾（直近の発話・assistant開始）を残す。
        let maxPromptTokens = Self.contextSize - maxTokens - 8
        if tokens.count > maxPromptTokens {
            let headCount = 128
            tokens = Array(tokens.prefix(headCount))
                + Array(tokens.suffix(maxPromptTokens - headCount))
        }
        let generationLimit = min(maxTokens, Self.contextSize - tokens.count - 1)
        guard generationLimit > 0 else { throw LLMError.loadFailed("context full") }

        // プロンプトを一括処理（n_batch ごとに分割）
        var offset = 0
        while offset < tokens.count {
            let chunk = Array(tokens[offset..<min(offset + Self.batchSize, tokens.count)])
            var batchTokens = chunk
            let batch = llama_batch_get_one(&batchTokens, Int32(chunk.count))
            let code = llama_decode(context, batch)
            guard code == 0 else { throw LLMError.decodeFailed(code) }
            offset += chunk.count
        }

        var pendingBytes: [UInt8] = []
        for _ in 0..<generationLimit {
            let token = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocab, token) { break }
            pendingBytes.append(contentsOf: pieceBytes(vocab: vocab, token: token))
            // UTF-8として確定した分だけ流す
            if let text = String(bytes: pendingBytes, encoding: .utf8) {
                if !text.isEmpty { onPiece(text) }
                pendingBytes.removeAll()
            }
            var next = [token]
            let batch = llama_batch_get_one(&next, 1)
            let code = llama_decode(context, batch)
            guard code == 0 else { throw LLMError.decodeFailed(code) }
        }
        if !pendingBytes.isEmpty, let text = String(bytes: pendingBytes, encoding: .utf8) {
            onPiece(text)
        }
        _ = tokens
    }

    private func tokenize(vocab: OpaquePointer?, text: String) -> [llama_token] {
        // 容量不足時は必要数が負値で返る。その分を確保して再試行する。
        var capacity = text.utf8.count + 16
        for _ in 0..<2 {
            var tokens = [llama_token](repeating: 0, count: capacity)
            let count = text.withCString { cstr in
                llama_tokenize(vocab, cstr, Int32(text.utf8.count),
                               &tokens, Int32(capacity), true, true)
            }
            if count > 0 {
                return Array(tokens.prefix(min(Int(count), capacity)))
            }
            guard count < 0 else { return [] }
            capacity = Int(-count) + 16
        }
        return []
    }

    private func pieceBytes(vocab: OpaquePointer?, token: llama_token) -> [UInt8] {
        // 容量不足時は必要数が負値で返る。その分を確保して再試行する。
        var capacity = 256
        for _ in 0..<2 {
            var buf = [CChar](repeating: 0, count: capacity)
            let count = llama_token_to_piece(vocab, token, &buf, Int32(buf.count), 0, false)
            if count > 0 {
                return buf.prefix(min(Int(count), capacity)).map { UInt8(bitPattern: $0) }
            }
            guard count < 0 else { return [] }
            capacity = Int(-count) + 16
        }
        return []
    }

    /// LFM3 のチャット形式。思考オフは空の think ブロックで指定する。
    static func buildPrompt(system: String, history: [(role: String, text: String)],
                            user: String) -> String {
        var prompt = "<|im_start|>system\n\(system)<|im_end|>\n"
        for turn in history {
            prompt += "<|im_start|>\(turn.role)\n\(turn.text)<|im_end|>\n"
        }
        prompt += "<|im_start|>user\n\(user)<|im_end|>\n"
        prompt += "<|im_start|>assistant\n<think></think>"
        return prompt
    }
}
