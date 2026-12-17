import SwiftUI

struct ContentView: View {
    @StateObject private var vm = ConversationViewModel()
    @State private var inputText = ""
    @State private var tokenText = ""

    var body: some View {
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
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("VAgent").font(.headline)
            Text("ASR: ReazonSpeech / LLM: Muse API / TTS: Irodori v5 INT8（はう声）")
                .font(.caption).foregroundStyle(.secondary)
            Text(vm.status).font(.subheadline)
            if !vm.activityText.isEmpty {
                Text(vm.activityText).font(.caption2.monospaced()).foregroundStyle(.secondary)
            }
            if vm.hasToken {
                Button("トークン削除") { vm.saveToken("") }
                    .font(.caption)
            } else {
                HStack {
                    SecureField("Muse APIトークン", text: $tokenText)
                        .textFieldStyle(.roundedBorder)
                    Button("保存") { vm.saveToken(tokenText); tokenText = "" }
                }
            }
            HStack {
                Button("モデル取得") { vm.downloadModels() }
                    .disabled(vm.isBusy || vm.modelsReady)
                Button("準備") { vm.prepare() }
                    .disabled(vm.isBusy || !vm.modelsReady || vm.enginesReady)
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
