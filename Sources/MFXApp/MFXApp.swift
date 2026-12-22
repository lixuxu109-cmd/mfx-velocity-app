import SwiftUI
import MFXCore

/// The persisted action-direction preference, shared by the training screen
/// (`@AppStorage`) and the app launch path.
///
/// Stored as a String so an older build — or a launch argument such as
/// `-mfx.motionMode horizontal` — can set it without a migration.
enum MFXMotionModePreference {
    static let key = "mfx.motionMode"

    static var stored: MFXMotionMode {
        let raw = UserDefaults.standard.string(forKey: key)
        return raw.flatMap(MFXMotionMode.init(rawValue:)) ?? .vertical
    }
}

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
        // The engine must measure along the chosen axis from the very first
        // packet, even when the record tab is opened first and the training
        // screen never appeared.
        recorder.engine.motionMode = MFXMotionModePreference.stored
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
