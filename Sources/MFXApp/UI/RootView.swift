import SwiftUI
import MFXCore
import OSLog

/// Root navigation: live training feedback and the completed session.
struct RootView: View {
    private static let lifecycleLog = Logger(subsystem: "com.mfx.velocityapp", category: "lifecycle")

    @EnvironmentObject private var bleClient: MFXBLEClient
    @EnvironmentObject private var session: MFXSessionRecorder

    enum Tab: Hashable { case training, session }

    @State private var tab: Tab

    init() {
        // Screenshot / demo hook: open the history tab directly.
        let args = ProcessInfo.processInfo.arguments
        _tab = State(initialValue: args.contains("-mfx-tab-session") ? .session : .training)
    }

    var body: some View {
        TabView(selection: $tab) {
            TrainingView()
                .tabItem { Label("训练", systemImage: "figure.strengthtraining.traditional") }
                .tag(Tab.training)

            SessionView()
                .tabItem { Label("记录", systemImage: "list.clipboard") }
                .tag(Tab.session)
        }
        .tint(Theme.accent)
        .task {
            // The demo stream starts only once the first frame is on screen:
            // starting it in App.init would feed frames while SwiftUI is still
            // building the scene.
            Self.lifecycleLog.notice("first-frame")
            if ProcessInfo.processInfo.arguments.contains("-mfx-demo") {
                session.startSimulation()
            }
        }
    }
}

/// PreviewProvider (instead of the #Preview macro) so the same stub works
/// with the SwiftPM-free preview engine on every Xcode version.
struct RootView_Previews: PreviewProvider {
    static var previews: some View {
        let client = MFXBLEClient()
        let recorder = MFXSessionRecorder(bleClient: client)
        return RootView()
            .environmentObject(client)
            .environmentObject(recorder)
            .preferredColorScheme(.dark)
    }
}
