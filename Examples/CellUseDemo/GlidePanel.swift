import SwiftUI
import Security
import CellUse

/// Muse relay token in Keychain (fork addition). URL is not secret and
/// lives in AppStorage; the token never does.
enum RelayTokenVault {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "Glide") + ".muse-relay",
         kSecAttrAccount as String: "token"]
    }
    static func read() -> String {
        var q = query
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
    static func write(_ token: String) {
        let attributes: [String: Any] = [
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        if SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecItemNotFound {
            SecItemAdd(query.merging(attributes) { _, v in v } as CFDictionary, nil)
        }
    }
}

struct GlidePanel: View {
    let model: ProbeModel
    enum Mode: String, CaseIterable { case local = "Local", muse = "Muse", openAI = "OpenAI Vision" }
    @State private var mode: Mode = .muse
    @State private var command = "Scroll down"
    @State private var key = ""
    @AppStorage("muse.relayURL") private var relayURLText = ""
    @State private var relayToken = RelayTokenVault.read()
    @State private var confirm = false
    @FocusState private var editing: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Control mode", selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            Text("What should I do?").font(.title2.bold())
            TextField("Type or dictate a command", text: $command, axis: .vertical)
                .lineLimit(1...4).focused($editing).textFieldStyle(.roundedBorder)
            if mode == .muse {
                TextField("Muse relay URL (https://…)", text: $relayURLText)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .textFieldStyle(.roundedBorder).focused($editing)
                SecureField("Muse relay token", text: $relayToken)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .textFieldStyle(.roundedBorder).privacySensitive().focused($editing)
                Text("Up to 12 actions. Each step sends your command and a full screenshot to your Muse relay. Decisions can take up to a minute. No ChatGPT account needed. Use only non-sensitive screens; Muse will not send, buy, delete or enter passwords. Taps can miss.")
            } else if mode == .openAI {
                SecureField("OpenAI API key", text: $key)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .textFieldStyle(.roundedBorder).privacySensitive().focused($editing)
                Text("Up to 3 actions. Each step sends your command and a full screenshot to OpenAI. API charges apply. Use only non-sensitive test screens. Taps can miss.")
            } else {
                HStack {
                    ForEach(["Scroll down", "Tap General", "Type Hello"], id: \.self) { sample in
                        Button(sample) { command = sample }.buttonStyle(.bordered).controlSize(.small)
                    }
                }
                Text("Dictate Scroll up or down, Tap followed by a unique visible label, or Type followed by text. Type accepts up to 32 printable ASCII characters. Skydive keeps screen images on this phone in Local mode.")
            }
            Text("Prepare the target app first. After starting, switch to it within 4 seconds. Return here to stop.")
                .font(.callout.bold())
            if let run = model.agentRun {
                Text("\(run.report.runner.status.rawValue.capitalized) · \(run.report.runner.acceptedInputCount) inputs accepted").bold()
                if let reason = run.report.runner.stopReason { Text(reason) }
                Text(model.glideStatus)
                Text("Close this sheet and reconnect to run another task.")
            } else {
                Button {
                    editing = false
                    confirm = true
                } label: {
                    Label("Start task", systemImage: "play.fill").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!model.canArmControlDemo || command.isEmpty || (mode == .openAI && key.isEmpty) || (mode == .muse && (URL(string: relayURLText.trimmingCharacters(in: .whitespaces))?.scheme != "https" || relayToken.isEmpty)) || (mode == .local && GlideCommand.local(command) == nil && LabelAgent.label(command) == nil))
                if !model.canArmControlDemo { Text("Return to phone setup to connect.").foregroundStyle(.secondary) }
            }
        }
        .font(.subheadline)
        .padding().background(.indigo.opacity(0.07), in: RoundedRectangle(cornerRadius: 22))
        .confirmationDialog(mode == .muse ? "Send screenshots to Muse and allow up to 12 actions?" : mode == .openAI ? "Send screenshots to OpenAI and allow up to 3 actions?" : "Allow one action in the next app?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Start and switch apps") {
                switch mode {
                case .muse:
                    RelayTokenVault.write(relayToken.trimmingCharacters(in: .whitespacesAndNewlines))
                    model.armGlide(goal: command, key: nil,
                                   relayURL: URL(string: relayURLText.trimmingCharacters(in: .whitespaces)),
                                   relayToken: relayToken.trimmingCharacters(in: .whitespacesAndNewlines))
                case .openAI:
                    model.armGlide(goal: command, key: key.trimmingCharacters(in: .whitespacesAndNewlines))
                    key = ""
                case .local:
                    model.armGlide(goal: command, key: nil)
                }
            }
        }
    }
}
