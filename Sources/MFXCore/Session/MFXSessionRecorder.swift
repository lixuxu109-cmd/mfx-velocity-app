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
    /// Per-unit travel calibration (scale applied to velocity and displacement).
    @Published public private(set) var calibration: MFXCalibration
    /// Where the per-device calibration is stored (tests inject a scratch store).
    public var calibrationDefaults: UserDefaults = .standard
    /// Most recent auto-archived session file (nil before the first rep).
    @Published public private(set) var lastArchiveURL: URL?
    /// Set when the auto-archive could not be written.
    @Published public private(set) var archiveError: String?

    // MARK: Private state

    private var playback: MFXDemoPlayback?
    /// Device whose calibration is currently loaded.
    private var calibrationDevice: String?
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
        self.calibration = MFXCalibrationStore.load(device: nil, defaults: .standard)
        engine.scale = calibration.scale
        engine.scale = calibration.scale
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
        loadCalibrationIfNeeded()
        // Detection runs on the packet-level sample: the 3 samples a packet
        // carries are averaged here (66–100 Hz integration inside the engine
        // must not change when a rep triggers — that is validated behaviour).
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

    // MARK: - Calibration

    /// Median travel of the current session — the reference number a tape
    /// measurement is compared against.
    public var medianDistance: Double? {
        let values = reps.map(\.distance).sorted()
        guard !values.isEmpty else { return nil }
        return values[values.count / 2]
    }

    /// Reload when the connected device changes (one calibration per unit).
    private func loadCalibrationIfNeeded() {
        let device = bleClient.lastConnectedDeviceName
        guard device != calibrationDevice else { return }
        calibrationDevice = device
        calibration = MFXCalibrationStore.load(device: device, defaults: calibrationDefaults)
        engine.scale = calibration.scale
    }

    /// Calibrate the travel scale against a tape-measured distance.
    ///
    /// `measured` defaults to the session's median travel. The factor is
    /// persisted per device, applied immediately to the engine **and** to the
    /// reps already recorded in this session, so the ledger and the next rep
    /// are on the calibrated scale.
    @discardableResult
    public func calibrate(trueDistance: Double, measured: Double? = nil) -> MFXCalibration? {
        loadCalibrationIfNeeded()
        guard trueDistance > 0 else { return nil }
        guard let measured = measured ?? medianDistance, measured > 0.001 else { return nil }

        let factor = trueDistance / measured
        let oldScale = engine.scale > 0 ? engine.scale : 1
        let correction = factor / oldScale

        // Rescale what the session already recorded.
        reps = reps.map { rep in
            RepSummary(
                index: rep.index,
                startTime: rep.startTime,
                endTime: rep.endTime,
                peakVelocity: rep.peakVelocity * correction,
                meanVelocity: rep.meanVelocity * correction,
                distance: rep.distance * correction,
                duration: rep.duration,
                waveform: rep.waveform.map {
                    MFXRepSample(
                        id: $0.id,
                        timeOffset: $0.timeOffset,
                        velocity: $0.velocity * correction,
                        acceleration: $0.acceleration * correction
                    )
                },
                descentDriveCycles: rep.descentDriveCycles
            )
        }
        peakVelocity *= correction
        liveDisplacement *= correction

        engine.scale = factor
        calibration = MFXCalibration(
            scale: factor,
            trueDistance: trueDistance,
            measuredDistance: measured,
            calibratedAt: Date(),
            sampleCount: reps.count
        )
        MFXCalibrationStore.save(calibration, device: calibrationDevice, defaults: calibrationDefaults)
        archiveSession()
        return calibration
    }

    /// Back to the as-measured scale.
    public func resetCalibration() {
        loadCalibrationIfNeeded()
        let oldScale = engine.scale > 0 ? engine.scale : 1
        let correction = 1 / oldScale
        reps = reps.map { rep in
            RepSummary(
                index: rep.index,
                startTime: rep.startTime,
                endTime: rep.endTime,
                peakVelocity: rep.peakVelocity * correction,
                meanVelocity: rep.meanVelocity * correction,
                distance: rep.distance * correction,
                duration: rep.duration,
                waveform: rep.waveform.map {
                    MFXRepSample(
                        id: $0.id,
                        timeOffset: $0.timeOffset,
                        velocity: $0.velocity * correction,
                        acceleration: $0.acceleration * correction
                    )
                },
                descentDriveCycles: rep.descentDriveCycles
            )
        }
        peakVelocity *= correction

        engine.scale = 1
        calibration = MFXCalibration()
        MFXCalibrationStore.reset(device: calibrationDevice, defaults: calibrationDefaults)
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