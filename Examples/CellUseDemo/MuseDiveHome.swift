import SwiftUI

/// MuseDive home (fork): Muse is the only cloud agent. The upstream
/// ChatGPT/OpenAI live-session home (GlideHome) is not reachable from here.
struct MuseDiveHome: View {
    @State private var model = ProbeModel()
    @State private var setup = false
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("MuseDive").font(.largeTitle.bold())
                    Text("Muse sees your screen and taps for you. No ChatGPT account.")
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
        }
    }
}
