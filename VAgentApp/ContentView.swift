import SwiftUI

struct ContentView: View {
    @StateObject private var vm = ConversationViewModel()
    @State private var inputText = ""
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                header
                messageList
                Text(vm.metrics.summary)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                controls
                textInput
            }
            .padding()
            .navigationTitle("VAgent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: {
                        Image(systemName: "gearshape")
                    }
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(vm: vm)
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            avatar
            VStack(alignment: .leading, spacing: 4) {
                Text("ASR: ReazonSpeech / LLM: Muse API / TTS: Irodori v5 INT8（はう声）")
                    .font(.caption).foregroundStyle(.secondary)
                Text(vm.status).font(.subheadline)
                if !vm.activityText.isEmpty {
                    Text(vm.activityText).font(.caption2.monospaced()).foregroundStyle(.secondary)
                }
                HStack {
                    Button("モデル取得") { vm.downloadModels() }
                        .disabled(vm.isBusy || vm.modelsReady)
                    Button("準備") { vm.prepare() }
                        .disabled(vm.isBusy || !vm.modelsReady || vm.enginesReady)
                }
                .buttonStyle(.bordered)
            }
            Spacer()
        }
    }

    /// status別モーション: thinking=傾き＋上下、speaking=脈動、idle=ゆっくり呼吸。
    private var avatar: some View {
        Image("hau-avatar")
            .resizable()
            .scaledToFill()
            .frame(width: 72, height: 72)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .rotationEffect(.degrees(vm.avatarState == "thinking" ? -4 : 0))
            .scaleEffect(vm.avatarState == "speaking" ? 1.05
                         : vm.avatarState == "idle" ? 1.015 : 1.0)
            .offset(y: vm.avatarState == "idle" ? -2 : vm.avatarState == "thinking" ? -3 : 0)
            .animation(
                vm.avatarState == "idle"
                    ? .easeInOut(duration: 1.8).repeatForever(autoreverses: true)
                    : .easeInOut(duration: 0.6).repeatForever(autoreverses: true),
                value: vm.avatarState)
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(vm.messages) { message in
                        HStack {
                            if message.role == "user" { Spacer() }
                            Text(message.text.isEmpty ? "…" : message.text)
                                .padding(8)
                                .background(message.role == "user"
                                            ? Color.accentColor.opacity(0.2)
                                            : Color.secondary.opacity(0.15))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            if message.role != "user" { Spacer() }
                        }
                        .id(message.id)
                    }
                }
            }
            .onChange(of: vm.messages.last?.text) { _, _ in
                if let last = vm.messages.last {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            }
        }
    }

    private var controls: some View {
        Button(action: {}) {
            Text(vm.isRecording ? "録音中… 指を離すと会話が始まります" : "押しながら話す")
                .font(.title3.bold())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
        }
        .buttonStyle(.borderedProminent)
        .tint(vm.isRecording ? .red : .accentColor)
        .disabled(!vm.enginesReady || vm.isBusy)
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in vm.pressBegan() }
                .onEnded { _ in vm.pressEnded() }
        )
    }

    private var textInput: some View {
        HStack {
            TextField("テキストでも試せます", text: $inputText)
                .textFieldStyle(.roundedBorder)
                .onSubmit(send)
            Button("送信", action: send)
                .disabled(!vm.enginesReady || vm.isBusy)
        }
    }

    private func send() {
        vm.sendText(inputText)
        inputText = ""
    }
}

struct SettingsView: View {
    @ObservedObject var vm: ConversationViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var tokenText = ""
    @State private var testResult = ""
    @State private var testing = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Muse APIトークン") {
                    if vm.hasToken {
                        Text("保存済み")
                        Button("トークン削除", role: .destructive) { vm.saveToken("") }
                    } else {
                        SecureField("Bearerトークン", text: $tokenText)
                        Button("保存") { vm.saveToken(tokenText); tokenText = "" }
                            .disabled(tokenText.isEmpty)
                    }
                    Button(testing ? "テスト中…" : "テスト接続") {
                        testing = true
                        Task {
                            testResult = await vm.testConnection()
                            testing = false
                        }
                    }
                    .disabled(testing || !vm.hasToken)
                    if !testResult.isEmpty {
                        Text(testResult).font(.caption)
                    }
                }
                Section("TTS") {
                    Toggle("省メモリ（ターン後にモデル解放）", isOn: Binding(
                        get: { vm.lowMemory },
                        set: { vm.setLowMemory($0) }))
                    Text("irodori-cpuの--low-memory相当。メモリは減りますが、次の発話の開始が遅くなります。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("設定")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("閉じる") { dismiss() }
                }
            }
        }
    }
}
