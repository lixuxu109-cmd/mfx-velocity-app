import SwiftUI
import MFXCore

@main
struct MFXApp: App {
    @StateObject private var bleClient: MFXBLEClient
    @StateObject private var session: MFXSessionRecorder

    init() {
        // Import a gyroscope calibration fitted offline (Tools/gyro_calibrate.py)
        // before the recorder reads the stored per-device values.
        MFXGyroCalibrationStore.importFromDocuments()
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
        }
    }
}
