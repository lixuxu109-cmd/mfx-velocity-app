import SwiftUI
import MFXCore

@main
struct MFXApp: App {
    @StateObject private var bleClient: MFXBLEClient
    @StateObject private var session: MFXSessionRecorder

    init() {
        let bleClient = MFXBLEClient()
        _bleClient = StateObject(wrappedValue: bleClient)
        _session = StateObject(wrappedValue: MFXSessionRecorder(bleClient: bleClient))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(bleClient)
                .environmentObject(session)
        }
    }
}
