import SwiftUI
import Security
import ReplayKit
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
        // Delete-then-add: SecItemUpdate silently failed when the item was
        // created under a previous signing identity, losing the token.
        SecItemDelete(query as CFDictionary)
        guard !token.isEmpty else { return }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        SecItemAdd(query.merging(attributes) { _, v in v } as CFDictionary, nil)
    }
}

/// Relay config shared with the MuseBroadcast ReplayKit extension via
/// app-group defaults (the extension is a separate process and cannot
/// read the host's Keychain/AppStorage). Token therefore also lives in
/// the group container — same device, same signer, supervised use only.
enum BroadcastConfig {
    static let groupID = "group.com.raynan.celluse"
    /// Reuses the old Live Activity bundle ID: no extra App ID burned.
    static let extensionBundleID = "com.raynan.celluse.activity"
    static var groupAvailable: Bool {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupID) != nil
    }
    static func save(relayURL: String, token: String) {
        guard let defaults = UserDefaults(suiteName: groupID) else { return }
        defaults.set(relayURL, forKey: "muse.relayURL")
        defaults.set(token, forKey: "muse.relayToken")
    }
}

/// System broadcast picker (ReplayKit). Tapping it shows the iOS sheet;
/// choose MuseDive, Start Broadcast. Frames then stream to the relay
/// live page at video-ish rates instead of screenshot-per-step.
struct BroadcastPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(
            frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        picker.preferredExtension = BroadcastConfig.extensionBundleID
        picker.showsMicrophoneButton = false
        return picker
    }
    func updateUIView(_ view: RPSystemBroadcastPickerView, context: Context) {}
}

/// One-tap goal preset. `appURL` opens the target app right after arming,
/// so there is no manual app-switch race.
struct GoalPreset: Identifiable {
    let id = UUID()
    let title: String
    let goal: String
    let appURL: String?
}

struct GlidePanel: View {
    let model: ProbeModel
    enum Mode: String, CaseIterable { case muse = "Muse", local = "Local" }
    // Everything persists across launches: configure once, then one tap.
    @AppStorage("muse.mode") private var modeRaw = Mode.muse.rawValue
    @AppStorage("muse.goal") private var command = ""
    @AppStorage("muse.relayURL") private var relayURLText = ""
    @AppStorage("muse.recentGoals") private var recentGoalsJSON = "[]"
    @AppStorage("muse.pendingGoal") private var pendingGoal = ""
    @AppStorage("muse.pendingApp") private var pendingApp = ""
    @State private var relayToken = RelayTokenVault.read()
    @State private var showConfig = false
    @StateObject private var screenShare = ScreenShareHost()
    @FocusState private var editing: Bool
    @Environment(\.openURL) private var openURL

    private var mode: Mode { Mode(rawValue: modeRaw) ?? .muse }
    private var configured: Bool {
        URL(string: relayURLText.trimmingCharacters(in: .whitespaces))?.scheme == "https"
            && !relayToken.isEmpty
    }
    private var canStart: Bool {
        // Muse mode: goal may be blank — Muse sets it relay-side from
        // chat (current-goal.txt), Joshua only taps Start.
        model.canArmControlDemo
            && (mode == .local
                ? !command.trimmingCharacters(in: .whitespaces).isEmpty
                    && (GlideCommand.local(command) != nil || LabelAgent.label(command) != nil)
                : configured)
    }
    private var recentGoals: [String] {
        (try? JSONDecoder().decode([String].self, from: Data(recentGoalsJSON.utf8))) ?? []
    }
    private let presets: [GoalPreset] = [
        .init(title: "▶ Scroll down", goal: "Scroll down", appURL: nil),
        .init(title: "▶ Calculator 7+7",
              goal: "Tap 7, then tap +, then tap 7, then tap =", appURL: nil),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Control mode", selection: $modeRaw) {
                ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0.rawValue) }
            }.pickerStyle(.segmented)
            Text("What should I do?").font(.title2.bold())
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(presets) { preset in
                        Button(preset.title) { start(goal: preset.goal, appURL: preset.appURL) }
                            .buttonStyle(.bordered).controlSize(.small)
                            .disabled(!model.canArmControlDemo || (mode == .muse && !configured))
                    }
                    ForEach(recentGoals, id: \.self) { goal in
                        Button(goal) { command = goal }
                            .buttonStyle(.bordered).controlSize(.small).lineLimit(1)
                    }
                }
            }
            TextField("Type or dictate a command", text: $command, axis: .vertical)
                .lineLimit(1...4).focused($editing).textFieldStyle(.roundedBorder)
            if mode == .muse {
                if configured && !showConfig {
                    HStack {
                        Label("Relay saved", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Spacer()
                        Button("Change") { showConfig = true }
                    }
                } else {
                    TextField("Muse relay URL (https://…)", text: $relayURLText)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .textFieldStyle(.roundedBorder).focused($editing)
                    SecureField("Muse relay token", text: $relayToken)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .textFieldStyle(.roundedBorder).privacySensitive().focused($editing)
                        .onChange(of: relayToken) { _, value in
                            RelayTokenVault.write(value.trimmingCharacters(in: .whitespacesAndNewlines))
                        }
                    Text("Saved on this phone — paste once. Or tap the musedive:// config link Muse sends to fill both automatically.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Button {
                            screenShare.configure(
                                relayURL: URL(string: relayURLText.trimmingCharacters(in: .whitespaces)),
                                token: relayToken.trimmingCharacters(in: .whitespacesAndNewlines))
                            if screenShare.isLive {
                                screenShare.stop()
                            } else {
                                screenShare.presentPicker()
                            }
                        } label: {
                            Label(screenShare.isLive ? "Stop live screen share"
                                                     : "Start live screen share",
                                  systemImage: "dot.radiowaves.left.and.right")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!configured)
                    }
                    Text(screenShare.status)
                        .font(.footnote).foregroundStyle(.secondary)
                    Text("Tap Start, choose Entire Screen in the system picker — then Start task below. Frames stream live to Muse; no broadcast extension needed.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    BroadcastPicker().frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Broadcast fallback").bold()
                        Text("Only if live screen share above fails: tap the broadcast icon, choose MuseDive (not Screen Recording), Start Broadcast.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Text("Each step sends your command and a screenshot to your Muse relay. Use only non-sensitive screens; Muse will not send, buy, delete or enter passwords. Taps can miss.")
            } else {
                Text("Dictate Scroll up or down, Tap followed by a unique visible label, or Type followed by text. MuseDive keeps screen images on this phone in Local mode.")
            }
            if let run = model.agentRun {
                Text("\(run.report.runner.status.rawValue.capitalized) · \(run.report.runner.acceptedInputCount) inputs accepted").bold()
                if let reason = run.report.runner.stopReason { Text(reason) }
                Text(model.glideStatus)
                Text("Return here to stop. Reconnect to run another task.")
            } else {
                // One tap: no confirmation dialog. Tapping Start (or a ▶
                // preset) is the consent; returning here stops the run.
                Button {
                    start(goal: command, appURL: nil)
                } label: {
                    Label("Start task", systemImage: "play.fill").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!canStart)
                if !model.canArmControlDemo {
                    Text("Return to phone setup to connect.").foregroundStyle(.secondary)
                } else if mode == .muse && !configured {
                    Text("Paste relay URL + token once, or tap Muse's config link.").foregroundStyle(.secondary)
                } else {
                    Text("Starts immediately — switch to the target app. Return here to stop.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .font(.subheadline)
        .foregroundStyle(.primary)
        .preferredColorScheme(.light)
        .padding().background(.indigo.opacity(0.07), in: RoundedRectangle(cornerRadius: 22))
        .onAppear {
            if configured {
                BroadcastConfig.save(
                    relayURL: relayURLText.trimmingCharacters(in: .whitespaces),
                    token: relayToken.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            consumePendingStart()
        }
        .onChange(of: pendingGoal) { _, _ in consumePendingStart() }
        .onChange(of: relayURLText) { _, _ in
            // Deep-link config may have just landed; refresh token field.
            let saved = RelayTokenVault.read()
            if !saved.isEmpty { relayToken = saved }
            if configured {
                showConfig = false
                BroadcastConfig.save(
                    relayURL: relayURLText.trimmingCharacters(in: .whitespaces),
                    token: relayToken.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        .onChange(of: relayToken) { _, _ in
            if configured {
                BroadcastConfig.save(
                    relayURL: relayURLText.trimmingCharacters(in: .whitespaces),
                    token: relayToken.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
    }

    private func start(goal: String, appURL: String?) {
        let goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard model.canArmControlDemo, mode == .muse || !goal.isEmpty else { return }
        editing = false
        command = goal
        if !goal.isEmpty {
            var recent = recentGoals.filter { $0 != goal }
            recent.insert(goal, at: 0)
            recentGoalsJSON = String(data: (try? JSONEncoder().encode(Array(recent.prefix(5)))) ?? Data("[]".utf8),
                                     encoding: .utf8) ?? "[]"
        }
        switch mode {
        case .muse:
            guard configured else { showConfig = true; return }
            RelayTokenVault.write(relayToken.trimmingCharacters(in: .whitespacesAndNewlines))
            BroadcastConfig.save(
                relayURL: relayURLText.trimmingCharacters(in: .whitespaces),
                token: relayToken.trimmingCharacters(in: .whitespacesAndNewlines))
            model.armGlide(goal: goal, key: nil,
                           relayURL: URL(string: relayURLText.trimmingCharacters(in: .whitespaces)),
                           relayToken: relayToken.trimmingCharacters(in: .whitespacesAndNewlines))
        case .local:
            model.armGlide(goal: goal, key: nil)
        }
        if let appURL, let url = URL(string: appURL) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { openURL(url) }
        }
    }

    /// musedive://start?goal=…&app=… — auto-start once armed-ready.
    private func consumePendingStart() {
        guard !pendingGoal.isEmpty else { return }
        let goal = pendingGoal
        let app = pendingApp.isEmpty ? nil : pendingApp
        pendingGoal = ""
        pendingApp = ""
        command = goal
        if model.canArmControlDemo && (mode == .local || configured) {
            start(goal: goal, appURL: app)
        }
    }
}
