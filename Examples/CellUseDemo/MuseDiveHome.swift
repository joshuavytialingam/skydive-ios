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
                    Text("Paste the Muse relay URL and token Muse gives you. They stay on this iPhone; screenshots go only to your Muse relay when you start a task.")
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
        }
        // Design is light (hard-coded light gradients/cards in PhoneSetup);
        // without this, dark mode renders adaptive text white-on-white.
        .preferredColorScheme(.light)
    }
}
