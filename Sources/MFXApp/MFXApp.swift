import SwiftUI
import MFXCore

@main
struct MFXApp: App {
    @StateObject private var bleClient: MFXBLEClient
    @StateObject private var session: MFXSessionRecorder

    init() {
        let client = MFXBLEClient()
        let recorder = MFXSessionRecorder(bleClient: client)
        _bleClient = StateObject(wrappedValue: client)
        _session = StateObject(wrappedValue: recorder)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(bleClient)
                .environmentObject(session)
                .preferredColorScheme(.dark)
        }
    }
}
