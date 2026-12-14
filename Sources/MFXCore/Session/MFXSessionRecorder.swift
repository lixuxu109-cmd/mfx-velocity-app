import Foundation
import Combine

/// Turns the MFX accelerometer stream into live values and completed reps.
///
/// Packet decoding lives in `MFXProtocol`, the physics and rep detection in
/// `MFXMotionEngine`; this class is the wiring plus the session-facing state
/// (wall-clock timestamps, session peak, rep list, CSV export).
///
/// The reason this exists as a separate layer: the previous version expected a
/// 16-byte frame of doubles that the hardware never sends, so a connected
/// sensor produced readings of ~0 and no reps. Everything now derives from the
/// 20-byte accelerometer packets the device actually pushes.
public final class MFXSessionRecorder: ObservableObject {

    /// Live history retained for the sparkline / debugging (≈10 s at 25 Hz).
    private let historyLimit = 300

    // MARK: Dependencies

    public let bleClient: MFXBLEClient
    public let engine: MFXMotionEngine

    // MARK: Live state (published for SwiftUI)

    /// Latest instantaneous velocity in m/s (signed: + concentric, − eccentric).
    @Published public private(set) var liveVelocity: Double = 0
    /// Latest displacement in metres, relative to the rep start position.
    @Published public private(set) var liveDisplacement: Double = 0
    /// Fastest concentric velocity seen in this session.
    @Published public private(set) var peakVelocity: Double = 0
    /// Completed reps, oldest first.
    @Published public private(set) var reps: [RepSummary] = []
    /// True while synthetic packets are being played back.
    @Published public private(set) var isSimulating = false
    /// Accelerometer packets ingested (from the device or the demo playback).
    @Published public private(set) var frameCount: Int = 0
    /// Recent velocity samples for the live sparkline.
    @Published public private(set) var recentVelocities: [Double] = []
    /// True once the gravity reference has been learned.
    @Published public private(set) var isCalibrated = false
    /// True once the sensor has been still long enough for a rep to trigger.
    @Published public private(set) var isArmed = false
    /// True while a movement is being captured.
    @Published public private(set) var isCapturingRep = false
    /// Why the most recent movement was thrown away (diagnostic hint).
    @Published public private(set) var lastDiscardMessage: String?
    /// Where the automatic CSV archive is written. Defaults to
    /// `<Documents>/sessions`; tests point it at a temporary directory.
    public var archiveBaseDirectory: URL = MFXSessionArchive.appDocumentsDirectory
    /// Most recent auto-archived session file (nil before the first rep).
    @Published public private(set) var lastArchiveURL: URL?
    /// Set when the auto-archive could not be written.
    @Published public private(set) var archiveError: String?

    // MARK: Private state

    private var playback: MFXDemoPlayback?
    private var timeOrigin: TimeInterval?
    private var originDate = Date()
    /// Wall-clock start of the current session; names the archive file.
    private var sessionStartedAt = Date()
    private var backgroundObservers: [NSObjectProtocol] = []

    /// Time source for incoming frames. Defaults to the wall clock; replay
    /// tools and tests substitute a deterministic clock so a capture can be
    /// driven at its true sample rate instead of as fast as the CPU allows.
    public var clock: () -> TimeInterval = { Date().timeIntervalSinceReferenceDate }

    public init(bleClient: MFXBLEClient) {
        self.bleClient = bleClient
        self.engine = MFXMotionEngine()
        engine.onRep = { [weak self] record in self?.handleRep(record) }
        engine.onDiscard = { [weak self] reason in
            self?.lastDiscardMessage = reason.message
        }
        bleClient.onFrame = { [weak self] uuid, data in
            self?.ingest(uuid: uuid, data: data)
        }
        observeAppLifecycle()
    }

    deinit {
        playback?.stop()
        for observer in backgroundObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Archive the session when the app leaves the foreground, so a session is
    /// already on disk even if iOS kills the process later.
    private func observeAppLifecycle() {
        let names = [
            Notification.Name("UIApplicationDidEnterBackgroundNotification"),
            Notification.Name("UIApplicationWillTerminateNotification")
        ]
        for name in names {
            let observer = NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.archiveSession()
            }
            backgroundObservers.append(observer)
        }
    }

    // MARK: - Frame ingestion

    /// Inject a raw accelerometer packet (tests / external tools). Also
    /// available via the client.
    public func simulate(_ data: Data) {
        bleClient.simulate(data)
    }

    private func ingest(uuid: String, data: Data) {
        guard MFXProtocol.isAccelerometer(uuid) else { return }
        guard let packet = MFXProtocol.decodeAccelerometer(data) else { return }

        let now = clock()
        if timeOrigin == nil {
            timeOrigin = now
            originDate = Date()
            sessionStartedAt = originDate
        }
        let relative = now - (timeOrigin ?? now)

        engine.ingest(packet, at: relative)

        frameCount += 1
        liveVelocity = engine.velocity
        liveDisplacement = engine.displacement
        isCalibrated = engine.isCalibrated
        isArmed = engine.isArmed
        isCapturingRep = engine.isCapturingRep
        recentVelocities.append(engine.velocity)
        if recentVelocities.count > historyLimit {
            recentVelocities.removeFirst(recentVelocities.count - historyLimit)
        }
        if engine.velocity > peakVelocity {
            peakVelocity = engine.velocity
        }
    }

    private func handleRep(_ record: MFXRepRecord) {
        let summary = RepSummary(
            index: record.index,
            startTime: originDate.addingTimeInterval(record.startTime),
            endTime: originDate.addingTimeInterval(record.endTime),
            peakVelocity: record.peakVelocity,
            meanVelocity: record.meanVelocity,
            distance: record.distance,
            duration: record.duration,
            waveform: record.waveform,
            descentDriveCycles: record.descentDriveCycles
        )
        reps.append(summary)
        lastDiscardMessage = nil
        peakVelocity = max(peakVelocity, record.peakVelocity)
        liveDisplacement = record.distance
        liveVelocity = 0
        archiveSession()
    }

    /// Write the current session to `<Documents>/sessions/` (no-op before the
    /// first rep). Runs after every rep and when the app goes to background.
    public func archiveSession() {
        guard !reps.isEmpty else { return }
        do {
            let device = bleClient.lastConnectedDeviceName
                ?? (isSimulating ? "simulated" : nil)
            lastArchiveURL = try MFXSessionArchive.save(
                reps,
                startedAt: sessionStartedAt,
                in: archiveBaseDirectory,
                deviceName: device
            )
            archiveError = nil
        } catch {
            archiveError = error.localizedDescription
        }
    }

    // MARK: - Demo playback

    /// Start synthesising squat packets (used when no sensor is at hand).
    public func startSimulation() {
        guard !isSimulating else { return }
        reset()
        isSimulating = true
        let playback = MFXDemoPlayback { [weak self] frame in
            self?.bleClient.simulate(frame)
        }
        self.playback = playback
        playback.start()
    }

    /// Stop the synthetic stream; live values keep their last sample.
    public func stopSimulation() {
        guard isSimulating else { return }
        isSimulating = false
        playback?.stop()
        playback = nil
        liveVelocity = 0
    }

    // MARK: - Session management

    /// Clear the session (reps, live values, counters).
    public func reset() {
        stopSimulation()
        engine.reset()
        reps.removeAll()
        frameCount = 0
        peakVelocity = 0
        liveVelocity = 0
        liveDisplacement = 0
        recentVelocities.removeAll()
        timeOrigin = nil
        originDate = Date()
        sessionStartedAt = originDate
        lastArchiveURL = nil
        archiveError = nil
        isCalibrated = false
        isArmed = false
        isCapturingRep = false
        lastDiscardMessage = nil
    }

    // MARK: - Export

    /// Columns: rep, timestamp, peak_velocity_mps, mean_velocity_mps,
    /// distance_m, duration_s.
    public func exportCSV(to directory: URL) throws -> URL {
        let data = Data(MFXSessionArchive.csvText(for: reps).utf8)
        let fileURL = directory.appendingPathComponent(
            "mfx_session_\(Int(Date().timeIntervalSince1970)).csv"
        )
        try data.write(to: fileURL, options: .atomic)
        return fileURL
    }

    /// Export into the app's Documents directory (visible in Files app).
    public func exportCSV() throws -> URL {
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return try exportCSV(to: directory)
    }
}