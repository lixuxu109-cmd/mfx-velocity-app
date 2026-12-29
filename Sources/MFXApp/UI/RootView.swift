import SwiftUI
import MFXCore
import OSLog
import AVFoundation

/// Root navigation: live training (instrument, dark) and the session log
/// (paper, light). The two screens deliberately live in different colour
/// schemes — the window follows the active tab so the status bar stays legible.
struct RootView: View {
    private static let lifecycleLog = Logger(subsystem: "com.mfx.velocityapp", category: "lifecycle")

    @EnvironmentObject private var bleClient: MFXBLEClient
    @EnvironmentObject private var session: MFXSessionRecorder
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var coachVoice = MFXCoachVoice()
    @AppStorage("mfx.coachVoiceMuted") private var isCoachVoiceMuted = false
    @State private var labelTarget: ArchiveLabelTarget?
    @State private var labelQueue: [URL] = []
    /// Sessions already offered the card during this app run; a still
    /// unlabeled session may be offered again on the next app launch.
    @State private var promptedLabelBaseNames: Set<String> = []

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
        .tint(tab == .training ? Instrument.accent : Paper.red)
        .preferredColorScheme(tab == .training ? .dark : .light)
        .task {
            // The demo stream starts only once the first frame is on screen:
            // starting it in App.init would feed frames while SwiftUI is still
            // building the scene.
            Self.lifecycleLog.notice("first-frame")
            // Default product behaviour: no exercise picker; recognize from
            // the first completed rep and keep per-set results in the archive.
            session.setAutomaticExerciseRecognitionEnabled(true)
            if ProcessInfo.processInfo.arguments.contains("-mfx-demo") {
                // The synthetic stream is a vertical squat: force the vertical
                // axis so a leftover horizontal preference cannot silently
                // show nothing (screenshots always want the squat demo).
                UserDefaults.standard.set(
                    MFXMotionMode.vertical.rawValue,
                    forKey: MFXMotionModePreference.key
                )
                session.engine.motionMode = .vertical
                session.startSimulation()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                presentNextLabelIfNeeded(scanDisk: true)
            }
        }
        .sheet(item: $labelTarget, onDismiss: {
            presentNextLabelIfNeeded(scanDisk: false)
        }) { target in
            ExerciseLabelSheet(jsonURL: target.url, onDone: {
                NotificationCenter.default.post(name: .mfxArchiveDidChange, object: nil)
            })
            .preferredColorScheme(.light)
        }
        .onChange(of: session.voiceCueBatch) { _, batch in
            playVoice(batch)
        }
        .onChange(of: session.lastClosedWorkoutArchiveURL) { _, url in
            guard let url else { return }
            labelQueue.append(url)
            session.acknowledgeClosedWorkoutArchiveURL()
            presentNextLabelIfNeeded(scanDisk: false)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                presentNextLabelIfNeeded(scanDisk: true)
            }
        }
        .onChange(of: isCoachVoiceMuted) { _, muted in
            if muted { coachVoice.stop() }
        }
    }

    /// No card during training or on set close. This only runs after a
    /// workout has been archived/ended, or when the app becomes active and
    /// finds an older unlabeled session on disk.
    private func presentNextLabelIfNeeded(scanDisk: Bool) {
        guard scenePhase == .active, labelTarget == nil else { return }
        while !labelQueue.isEmpty {
            let url = labelQueue.removeFirst()
            let baseName = url.deletingPathExtension().lastPathComponent
            if promptedLabelBaseNames.contains(baseName) { continue }
            guard let workout = MFXSessionArchive.trainingWorkout(in: url),
                  !workout.sets.isEmpty,
                  workout.exerciseLabelingStatus != .labeled else { continue }
            promptedLabelBaseNames.insert(baseName)
            labelTarget = ArchiveLabelTarget(url: url)
            return
        }
        guard scanDisk else { return }
        // Screenshot/demo hooks should stay deterministic; normal launches
        // still scan disk and offer the newest unlabeled workout.
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-mfx-demo")
            || args.contains("-mfx-show-archive-detail")
            || args.contains("-mfx-show-rep-detail") {
            return
        }
        let sessions = MFXSessionArchive.archivedSessions(in: session.archiveBaseDirectory)
        for entry in sessions where !promptedLabelBaseNames.contains(entry.baseName) {
            guard let url = entry.jsonURL,
                  let workout = MFXSessionArchive.trainingWorkout(in: url),
                  !workout.sets.isEmpty,
                  workout.exerciseLabelingStatus != .labeled else { continue }
            promptedLabelBaseNames.insert(entry.baseName)
            labelTarget = ArchiveLabelTarget(url: url)
            return
        }
    }

    private func playVoice(_ batch: MFXVoiceCueBatch?) {
        guard !isCoachVoiceMuted, let batch else { return }
        let cues = batch.cues.filter { cue in
            !cue.kind.isVLAdvice || MFXVLVoiceRelease.isVLAdviceVoiceEnabled
        }
        coachVoice.speak(cues)
    }
}

/// Small AVSpeechSynthesizer wrapper. The training state emits only explicit
/// cue events; this layer turns them into short Chinese announcements and can
/// stop immediately when the user mutes.
final class MFXCoachVoice: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()

    override init() {
        super.init()
        synthesizer.delegate = self
        synthesizer.usesApplicationAudioSession = true
    }

    func speak(_ cues: [MFXVoiceCue]) {
        guard !cues.isEmpty else { return }
        // Voice feedback is a training cue, so it must remain audible when the
        // iPhone ringer switch is silent. The app's own speaker button is the
        // explicit mute control. `.duckOthers` keeps external music running
        // at a lower volume for the short utterance and restores it afterward.
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playback,
                mode: .spokenAudio,
                options: [.duckOthers]
            )
            try session.setActive(true)
        } catch {
            // A failed audio-session activation must not interrupt training.
        }
        for cue in cues {
            let utterance = AVSpeechUtterance(string: cue.spokenText)
            utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
            utterance.rate = AVSpeechUtteranceDefaultSpeechRate
            synthesizer.speak(utterance)
        }
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        releaseAudioSessionIfIdle()
    }

    func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance
    ) {
        releaseAudioSessionIfIdle()
    }

    func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didCancel utterance: AVSpeechUtterance
    ) {
        releaseAudioSessionIfIdle()
    }

    private func releaseAudioSessionIfIdle() {
        guard !synthesizer.isSpeaking else { return }
        try? AVAudioSession.sharedInstance().setActive(
            false,
            options: [.notifyOthersOnDeactivation]
        )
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
    }
}
