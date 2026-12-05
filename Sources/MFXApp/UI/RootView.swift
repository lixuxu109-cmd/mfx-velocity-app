import SwiftUI
import MFXCore

/// Root navigation: training view (live feedback) and session view (history + export).
struct RootView: View {
    @EnvironmentObject private var bleClient: MFXBLEClient
    @EnvironmentObject private var session: MFXSessionRecorder

    enum Tab: Hashable { case training, session }

    @State private var tab: Tab = .training

    var body: some View {
        TabView(selection: $tab) {
            TrainingView()
                .tabItem { Label("训练", systemImage: "figure.strong") }
                .tag(Tab.training)

            SessionView(session: session, bleClient: bleClient)
                .tabItem { Label("记录", systemImage: "list.clipboard") }
                .tag(Tab.session)
        }
        .tint(Color.accent)
    }
}
