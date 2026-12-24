import SwiftUI

/// MuseDive home (fork): Muse is the only cloud agent. The upstream
/// ChatGPT/OpenAI live-session home (GlideHome) is not reachable from here.
struct MuseDiveHome: View {
    @State private var model = ProbeModel()
    @State private var setup = false
    @Environment(\.scenePhase) private var phase
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("MuseDive").font(.largeTitle.bold()).foregroundStyle(.primary)
                    Text("Muse sees your screen and taps for you.")
                        .foregroundStyle(.secondary)
                    Button {
                        setup = true
                    } label: {
                        Label(model.phoneReady ? "Phone connected — setup" : "Set up phone control",
                              systemImage: model.phoneReady ? "checkmark.circle.fill" : "iphone")
                            .frame(maxWidth: .infinity)
                    }.buttonStyle(.bordered).controlSize(.large)
                    GlidePanel(model: model)
                    Text("Relay URL + token are saved on this iPhone after first setup. Screenshots go only to your Muse relay when you start a task.")
                        .font(.footnote).foregroundStyle(.secondary)
                }.padding()
            }
            .navigationTitle("MuseDive").navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $setup) {
                NavigationStack { PhoneSetup(model: model) }
            }
            // Required: starts the armed agent run + background lease when
            // the user switches to the target app (upstream GlideHome did
            // this; without it Start task never runs).
            .onChange(of: phase) { _, phase in
                model.sceneChanged(isBackground: phase == .background)
            }
            // musedive://config?url=<https relay>&token=<token>[&goal=…]
            // musedive://start?goal=…[&app=<url scheme>]
            // One tapped link replaces copy-pasting URL + token every time
            // the tunnel rotates.
            .onOpenURL { url in
                guard url.scheme == "musedive",
                      let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                else { return }
                func value(_ name: String) -> String? {
                    items.first { $0.name == name }?.value
                }
                let defaults = UserDefaults.standard
                if let relay = value("url"), URL(string: relay)?.scheme == "https" {
                    defaults.set(relay, forKey: "muse.relayURL")
                }
                if let token = value("token"), !token.isEmpty {
                    RelayTokenVault.write(token)
                }
                if let goal = value("goal"), !goal.isEmpty {
                    defaults.set(goal, forKey: "muse.goal")
                    if url.host == "start" {
                        defaults.set(value("app") ?? "", forKey: "muse.pendingApp")
                        defaults.set(goal, forKey: "muse.pendingGoal")
                    }
                }
            }
        }
        // Design is light (hard-coded light gradients/cards in PhoneSetup);
        // without this, dark mode renders adaptive text white-on-white.
        .preferredColorScheme(.light)
    }
}
