import Foundation
import Combine
import OSLog

public enum MFXArmingState: String, Sendable {
    case calibrating
    case unarmed
    case armed
    case recording
}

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

    /// Auto-boundary defaults: a set closes after 20 s without a new rep; an
    /// entire workout closes after 15 min without a rep.
    public static let defaultAutoSetGapSeconds: TimeInterval = 20.0
    public static let defaultAutoWorkoutEndGapSeconds: TimeInterval = 900.0
    /// Effective gaps for subsequent auto workouts. Tests may shorten these;
    /// the production app keeps the defaults above.
    public var autoSetGapSeconds: TimeInterval = defaultAutoSetGapSeconds
    public var autoWorkoutEndGapSeconds: TimeInterval = defaultAutoWorkoutEndGapSeconds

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
    /// Raw packets (accelerometer + gyroscope) buffered for the current session.
    /// Shown on the record page while a capture has not produced a rep yet.
    @Published public private(set) var rawPacketCount: Int = 0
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
    /// Internal replay paths (history re-analysis) feed raw packets at CPU
    /// speed and do not need intermediate archive files; skip disk I/O there.
    var archiveWritesSuppressed = false
    /// Per-unit travel calibration (scale applied to velocity and displacement).
    @Published public private(set) var calibration: MFXCalibration
    /// Per-device gyroscope attitude calibration (EA04).
    @Published public private(set) var gyroCalibration: MFXGyroCalibrationResult?
    /// Training context stored with the session archive (schema 3).
    /// Retained across `reset()` for the athlete/exercise, while per-set fields
    /// (load, set index, notes) are cleared for the new set.
    @Published public private(set) var metadata: MFXSessionMetadata = MFXSessionMetadata()
    /// Current workout (one training session) with its explicitly started and
    /// ended sets. `nil` until the first set starts; derived from the training
    /// tracker, never from rep-count heuristics.
    @Published public private(set) var trainingWorkout: MFXTrainingWorkout?
    /// Advanced fallback: explicit start/end set buttons and no automatic set
    /// splitting. It only takes effect for the next new workout.
    @Published public private(set) var manualSetBoundariesEnabled = false
    /// App-level default: recognize the exercise from the first completed rep
    /// instead of asking the athlete to pick one. Off for the legacy replay
    /// CLI / old tests; the app enables it at launch.
    @Published public private(set) var automaticExerciseRecognitionEnabled = false
    /// Latest per-workout recognition result (also mirrored into
    /// `metadata.exerciseRecognition` and `provenance.exerciseRecognition`).
    @Published public private(set) var exerciseRecognition: MFXExerciseRecognition?
    /// Advanced manual type selection. `nil` means automatic recognition.
    /// A value applies to sets started after it is set (queued while a set is
    /// still active), until the user selects automatic again.
    @Published public private(set) var manualExerciseOverride: String?
    /// The latest batch of coach voice cues. A batch is emitted only when a
    /// rep completes or a set changes state; live velocity never appears here.
    @Published public private(set) var voiceCueBatch: MFXVoiceCueBatch?
    /// Guided-tilt capture driven by the calibration screen.
    public let gyroCalibrator = MFXGyroCalibrator()
    /// Where the per-device calibration is stored (tests inject a scratch store).
    public var calibrationDefaults: UserDefaults = .standard
    /// Most recent auto-archived session file (nil before the first rep).
    @Published public private(set) var lastArchiveURL: URL?
    /// Set when the auto-archive could not be written.
    @Published public private(set) var archiveError: String?
    /// Bumped after every archive write / reset so the record page can reload
    /// the on-disk session list even when `lastArchiveURL` ends up unchanged.
    @Published public private(set) var archiveRevision: Int = 0
    /// JSON archive URL of a workout that just ended and still needs the
    /// post-hoc exercise labeling card. `nil` until a workout with sets ends;
    /// the UI acknowledges it after queueing/presenting the card.
    @Published public private(set) var lastClosedWorkoutArchiveURL: URL?
    @Published public private(set) var labelPromptRevision: Int = 0
    /// User-facing arming/calibration state. `unarmed` means the engine has
    /// learned a gravity reference but is not yet still enough to capture;
    /// raw packets are still retained and rolling re-calibration is running.
    @Published public private(set) var armingState: MFXArmingState = .calibrating
    /// Number of automatic rolling calibration retries in this session.
    @Published public private(set) var calibrationRetryCount: Int = 0
    /// Number of in-flight captures forcibly aborted because the capture
    /// state itself became implausible (too long, velocity/displacement
    /// runaway, or a large attitude change). Diagnostic only; recovery goes
    /// through the same quiet re-calibration + raw backfill path.
    @Published public private(set) var captureAbortCount: Int = 0
    /// Machine-readable reason of the most recent abnormal-capture abort.
    public private(set) var lastCaptureAbortReason: String?
    /// Set when large posture/mount changes or calibration retries may make
    /// measurements less trustworthy. Also written into provenance.
    @Published public private(set) var installationWarning: String?
    /// Wall-clock start of the current session (first packet or reset).
    public var sessionStartDate: Date { sessionStartedAt }

    public func acknowledgeClosedWorkoutArchiveURL() {
        lastClosedWorkoutArchiveURL = nil
    }

    // MARK: Private state

    private static let engineLog = Logger(subsystem: "com.mfx.velocityapp", category: "engine")
    private var playback: MFXDemoPlayback?
    /// Device whose calibration is currently loaded.
    private var calibrationDevice: String?
    private var timeOrigin: TimeInterval?
    private var originDate = Date()
    /// Wall-clock start of the current session; names the archive file.
    private var sessionStartedAt = Date()
    private var backgroundObservers: [NSObjectProtocol] = []
    /// Uniform sample clock reconstructed from the packet counter.
    private let packetClock = MFXPacketClock()
    /// Separate counter clock for the gyroscope stream (EA04 has its own 16-bit counter).
    private let gyroscopeClock = MFXPacketClock()
    /// Offset that puts the gyroscope clock on the accelerometer time base.
    private var gyroscopeTimeOffset: TimeInterval?
    /// Raw packets of the current session, stored in the JSON sidecar.
    private var rawPackets: [MFXSessionArchive.RawPacket] = []
    private static let rawPacketLimit = 60_000
    /// 上次写 capture sidecar 的时刻（节流用；没有 rep 的会话也要落盘）。
    private var lastCaptureArchive: TimeInterval = 0
    /// capture sidecar 的重写间隔（秒）。
    private static let captureArchiveInterval: TimeInterval = 5
    /// Flushes the outgoing session's tail when the link goes down.
    private var connectionStateCancellable: AnyCancellable?
    /// Wall-clock arrival of the last packet from either stream. The packet
    /// counter can resume as if no time passed after a long silent break (the
    /// 2026-12-28 deadlift take paused 537 s while the device clock advanced
    /// only 0.06 s), so this is the only reliable way to notice that the bar
    /// was re-racked/re-aimed and the frozen gravity reference is stale.
    private var lastPacketWallTime: TimeInterval?
    /// Monotonic count of wall-clock stream gaps observed by the recorder.
    /// A set records this at start and fails its VL gate if it increases.
    public private(set) var streamGapCount = 0
    private var trainingTracker = MFXTrainingWorkoutTracker()
    /// Second engine run in horizontal mode purely to detect horizontal
    /// pushes without asking the athlete to switch the axis. It never changes
    /// the measurement kernel; it is only an observation source. Accepted
    /// horizontal reps switch the primary engine to the horizontal config.
    private let horizontalShadowEngine = MFXMotionEngine()
    /// Primary-engine vertical speed samples over the last few seconds. Used
    /// to reject horizontal shadow candidates that are really vertical reps.
    private var verticalVelocityMonitor: [(t: TimeInterval, speed: Double)] = []
    private var lastVerticalRepWindow: (start: TimeInterval, end: TimeInterval)?
    private struct PendingHorizontalCandidate {
        let record: MFXRepRecord
        let maxVerticalSpeed: Double
        let shadowPeak: Double
    }
    private var pendingHorizontalCandidate: PendingHorizontalCandidate?
    /// First strict horizontal candidate while waiting for a second qualifying
    /// horizontal rep to confirm that this is really a horizontal set rather
    /// than warm-up/setup handling. One isolated candidate never opens a set.
    private var tentativeHorizontalFirst: PendingHorizontalCandidate?
    private static let horizontalMinimumDistance = 0.20
    private static let horizontalMinimumPeak = 0.20
    private static let horizontalMinimumDominance = 0.70
    private static let horizontalConfirmWindow = 25.0
    /// Time since the engine was last armed/capturing; used to retry a
    /// polluted or stale gravity calibration while idle.
    private var unarmedSince: TimeInterval?
    private static let armingRetryInterval: TimeInterval = 2.5
    private struct BufferedAccelSample {
        let t: TimeInterval
        let axes: [Double]
    }
    private struct BufferedGyroSample {
        let t: TimeInterval
        let axes: [Double]
    }
    private struct QuietAccelSample {
        let t: TimeInterval
        let axes: [Double]
        let velocity: Double
    }
    /// Rolling raw/decode window used to backfill reps that started while the
    /// engine was unarmed (normal bar axial rotation before a set).
    private var recoveryAccelBuffer: [BufferedAccelSample] = []
    private var recoveryGyroBuffer: [BufferedGyroSample] = []
    /// Per-packet averaged raw accelerometer samples used only by the
    /// recorder's still-bar/drift guard (individual in-packet samples are
    /// too noisy for a LSB deviation threshold).
    private var quietAccelBuffer: [QuietAccelSample] = []
    private static let recoveryBufferWindow: TimeInterval = 10.0
    private static let normalRecoveryWindow: TimeInterval = 8.0
    /// Raw accel is "still" when the last 0.50 s of packet averages scatter
    /// by at most 300 LSB around their mean. Observed still real traces are
    /// ~150–285 LSB; motion/rotation is 1000s. The window spans ≥0.44 s.
    private static let quietStillWindow: TimeInterval = 0.50
    private static let quietStillMinimumSpan: TimeInterval = 0.44
    private static let quietStillMaxDeviationLSB: Double = 300
    private static let quietStillMinimumSamples = 8
    /// While raw accel stays still, the capture-frame velocity must stay
    /// closed. A drift of 0.30 m/s from the still-window start is ~0.5 m/s²
    /// residual over ~0.6 s: the 2026-12-30 14:26 rerack capture drifted
    /// +0.49 m/s² to +1.1 m/s in its quiet tail while normal slow reps keep
    /// their coast velocity closed.
    private static let quietStillVelocityDriftLimit: Double = 0.30
    private var quietStillBaselineVelocity: Double?
    /// Latest stable gravity direction seen while armed and before a set has
    /// opened. This is the per-set baseline; it never uses the session opening
    /// orientation as a warning reference.
    private var preSetStableAttitude: [Double]?
    /// Stable attitude used for per-rep quality checks. It only advances after
    /// a real re-arm (unarmed/calibrating → armed), not on transient motion
    /// inside a rep.
    private var currentStableAttitude: [Double]?
    private var backfillPending = false
    private var hasArmedOnce = false
    private var unarmedRecoveryStart: TimeInterval?
    /// True when the pending recovery window was opened by an abnormal-capture
    /// abort (which needs the longer ring window + gyro-anchored replay).
    private var recoveryOriginWasAbnormal = false
    /// In-flight motion anomaly tracking. It starts in the candidate phase
    /// (window origin at the last quiet sample) and continues across the
    /// candidate→capturing promotion, so a long rerack candidate cannot hide
    /// its drift/attitude change before promotion.
    private var motionStartedAt: TimeInterval?
    /// Promotion time of the current capture only; used as the recovery
    /// window start so a rerack candidate before promotion is not replayed
    /// as a fake rep.
    private var captureStartedAt: TimeInterval?
    private var motionAttitudeStart: [Double]?
    private var motionAnomalySampleTime: TimeInterval?
    private var motionVelocityOverLimit = 0.0
    private var motionDisplacementOverLimit = 0.0
    private var motionAttitudeOverLimit = 0.0
    /// Runaway thresholds are deliberately far outside human barbell motion:
    /// observed real reps peak at ~2.3 m/s and stay under ~5 m of transient
    /// integrated displacement, while a drifting capture accelerates without
    /// bound. A condition must persist for the confirmation window so a single
    /// noisy sample/impact cannot abort a usable rep.
    private static let captureVelocityRunawayLimit = 5.0
    private static let captureDisplacementRunawayLimit = 8.0
    private static let captureAttitudeChangeLimitDegrees = 60.0
    private static let captureAnomalyConfirmTime: TimeInterval = 0.10
    /// An accepted rep may still be in the 1.2 s settle tail when its measured
    /// window is shorter than `maximumRepDuration`. Abort only after that
    /// valid rep could already have settled; the engine would discard any
    /// window longer than `maximumRepDuration` anyway.
    private static let captureDurationGrace: TimeInterval = 0.50
    private var voiceCueSequence = 0
    private var autoBoundaryTimer: DispatchSourceTimer?
    /// VL threshold used for automatically opened sets. The UI mirrors its
    /// persisted preference here; manual set start still accepts an explicit
    /// value.
    public private(set) var vlThresholdPercent: Double = MFXVLPolicy.defaultThresholdPercent
    /// Silence longer than this means a new live segment, not a dropped packet.
    private static let streamGapThreshold: TimeInterval = 2.0

    /// Time source for incoming frames. Defaults to the wall clock; replay
    /// tools and tests substitute a deterministic clock so a capture can be
    /// driven at its true sample rate instead of as fast as the CPU allows.
    public var clock: () -> TimeInterval = { Date().timeIntervalSinceReferenceDate }

    public init(bleClient: MFXBLEClient, calibrationDefaults: UserDefaults = .standard) {
        self.bleClient = bleClient
        self.engine = MFXMotionEngine()
        self.calibrationDefaults = calibrationDefaults
        self.calibration = MFXCalibrationStore.load(device: nil, defaults: calibrationDefaults)
        self.gyroCalibration = MFXGyroCalibrationStore.load(device: nil, defaults: calibrationDefaults)
        engine.scale = calibration.scale
        if let gyroCalibration {
            apply(gyroCalibration)
        }
        horizontalShadowEngine.motionMode = .horizontal
        engine.onRep = { [weak self] record in self?.handleRep(record) }
        horizontalShadowEngine.onRep = { [weak self] record in
            self?.handleHorizontalShadowRep(record)
        }
        engine.onDiscard = { [weak self] reason in
            self?.lastDiscardMessage = reason.message
            Self.engineLog.notice("discard: \(reason.message, privacy: .public)")
        }
        bleClient.onFrame = { [weak self] uuid, data in
            self?.ingest(uuid: uuid, data: data)
        }
        connectionStateCancellable = bleClient.$state
            .dropFirst() // the initial .idle emission is not a session end
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                switch state {
                case .idle, .disconnected, .failed:
                    // A short take may end before the 5 s throttle fires; save
                    // its last packets and close an active workout before the
                    // link goes away.
                    self?.finishWorkoutForConnectionEnd()
                default:
                    break
                }
            }
        observeAppLifecycle()
        startAutoBoundaryTimer()
    }

    deinit {
        playback?.stop()
        autoBoundaryTimer?.cancel()
        connectionStateCancellable?.cancel()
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
                // Force the write: the 5 s capture throttle could otherwise
                // drop the last few seconds of a take that produced no rep.
                // A locked/backgrounded foreground-only session ends here too;
                // the next rep starts a fresh workout.
                self?.finishWorkoutForAppLifecycle()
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

    /// Inject a raw gyroscope packet for tests / replay.
    public func simulateGyroscope(_ data: Data) {
        ingest(uuid: MFXProtocol.gyroscopeCharacteristicUUID, data: data)
    }

    private func ingest(uuid: String, data: Data) {
        // Gyroscope samples feed the engine's rolling gravity reference (EA04).
        if MFXProtocol.isGyroscope(uuid) {
            let samples = MFXProtocol.decodeAccelerometerSamples(data)
            guard let packet = samples.first else { return }
            let now = clock()
            resumeEngineIfStreamPaused(at: now)
            if timeOrigin == nil {
                timeOrigin = now
                originDate = Date()
                sessionStartedAt = originDate
            }
            let relativeArrival = now - (timeOrigin ?? now)
            guard let deviceTime = gyroscopeClock.step(
                counter: packet.counter,
                arrival: now
            ) else { return }
            if gyroscopeTimeOffset == nil {
                gyroscopeTimeOffset = relativeArrival - deviceTime
            }
            if gyroCalibrator.isCapturing, !samples.isEmpty {
                var averaged = [0.0, 0.0, 0.0]
                for sample in samples {
                    for i in 0..<3 { averaged[i] += sample.axes[i] }
                }
                gyroCalibrator.ingestGyro(
                    axes: averaged.map { $0 / Double(samples.count) },
                    at: now
                )
            }
            let relative = deviceTime + (gyroscopeTimeOffset ?? 0)
            appendRaw(
                t: relative,
                arrival: relativeArrival,
                kind: "g",
                counter: Int(packet.counter),
                data: data
            )
            let spacing = gyroscopeClock.packetInterval / Double(max(samples.count, 1))
            for (index, sample) in samples.enumerated() {
                let offset = spacing * Double(samples.count - 1 - index)
                let sampleTime = relative - offset
                appendRecoveryGyro(axes: sample.axes, at: sampleTime)
                engine.ingestGyro(axes: sample.axes, at: sampleTime)
                if shouldFeedHorizontalShadow {
                    horizontalShadowEngine.ingestGyro(axes: sample.axes, at: sampleTime)
                }
            }
            trimRecoveryBuffer(relative: relative)
            return
        }
        guard MFXProtocol.isAccelerometer(uuid) else { return }
        loadCalibrationIfNeeded()
        // Each 20-byte packet carries three consecutive accelerometer
        // samples. Feed all three (≈100 Hz) instead of averaging them; the
        // averaged path silently threw away two thirds of the timing
        // resolution before this.
        let samples = MFXProtocol.decodeAccelerometerSamples(data)
        guard let packet = samples.first else { return }

        let now = clock()
        resumeEngineIfStreamPaused(at: now)
        if gyroCalibrator.isCapturing, !samples.isEmpty {
            var averaged = [0.0, 0.0, 0.0]
            for sample in samples {
                for i in 0..<3 { averaged[i] += sample.axes[i] }
            }
            gyroCalibrator.ingestAccelerometer(
                axes: averaged.map { $0 / Double(samples.count) },
                at: now
            )
        }
        if timeOrigin == nil {
            timeOrigin = now
            originDate = Date()
            sessionStartedAt = originDate
        }
        // The device clock (packet counter) is the integration time base:
        // CoreBluetooth arrival timestamps are bursty and would distort dt.
        guard let relative = packetClock.step(counter: packet.counter, arrival: now) else {
            return
        }
        let arrival = now - (timeOrigin ?? now)
        appendRaw(t: relative, arrival: arrival, kind: "a", counter: Int(packet.counter), data: data)

        let interval = packetClock.packetInterval
        let sampleSpacing = interval / Double(max(samples.count, 1))
        if shouldFeedHorizontalShadow {
            syncHorizontalShadowConfiguration()
        }
        for (index, sample) in samples.enumerated() {
            let offset = sampleSpacing * Double(samples.count - 1 - index)
            let sampleTime = relative - offset
            appendRecoveryAccel(axes: sample.axes, at: sampleTime)
            engine.ingest(sample, at: sampleTime)
            if shouldFeedHorizontalShadow {
                horizontalShadowEngine.ingest(sample, at: sampleTime)
            }
        }
        trimRecoveryBuffer(relative: relative)
        appendQuietAccelObservation(
            axes: averagedAxes(samples),
            at: relative,
            velocity: engine.velocity
        )
        recordVerticalActivity(relative: relative)
        advancePendingHorizontalCandidate(now: relative)
        updateArmingStateAndRetry(relative: relative)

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

    /// Long wall-clock silence: let the engine forget its frozen reference and
    /// re-learn gravity from the resumed packets, while keeping the session
    /// alive (rep numbering, metadata and engine configuration survive).
    private func resumeEngineIfStreamPaused(at now: TimeInterval) {
        if let last = lastPacketWallTime, now - last > Self.streamGapThreshold {
            streamGapCount &+= 1
            engine.resumeAfterStreamGap()
            unarmedSince = nil
            pendingHorizontalCandidate = nil
        }
        lastPacketWallTime = now
    }

    private func appendRaw(
        t: Double,
        arrival: Double,
        kind: String,
        counter: Int,
        data: Data
    ) {
        guard rawPackets.count < Self.rawPacketLimit else { return }
        let hex = data.map { String(format: "%02x", $0) }.joined()
        rawPackets.append(MFXSessionArchive.RawPacket(
            t: t,
            arrival: arrival,
            kind: kind,
            counter: counter,
            hex: hex
        ))
        rawPacketCount = rawPackets.count
        // 每 32 个包摸一次；archiveSession() 内部按 5 s 节流。
        if rawPackets.count % 32 == 0 {
            archiveSession()
        }
    }

    private func normalizedRecord(_ record: MFXRepRecord, index: Int) -> MFXRepRecord {
        MFXRepRecord(
            index: index,
            startTime: record.startTime,
            endTime: record.endTime,
            meanVelocity: record.meanVelocity,
            distance: record.distance,
            peakVelocity: record.peakVelocity,
            sampleCount: record.sampleCount,
            waveform: record.waveform,
            descentDriveCycles: record.descentDriveCycles,
            direction: record.direction,
            meanPropulsiveVelocity: record.meanPropulsiveVelocity,
            propulsiveTime: record.propulsiveTime,
            concentricFirst: record.concentricFirst
        )
    }

    private func handleRep(
        _ rawRecord: MFXRepRecord,
        recognitionOverride: MFXExerciseRecognition? = nil,
        eventDateOverride: Date? = nil
    ) {
        let record = normalizedRecord(rawRecord, index: reps.count + 1)
        let mode = engine.motionMode
        if mode == .vertical {
            lastVerticalRepWindow = (record.startTime, record.endTime)
        }
        if let pending = pendingHorizontalCandidate,
           windowsOverlap(
               pending.record.startTime, pending.record.endTime,
               record.startTime, record.endTime
           ) {
            pendingHorizontalCandidate = nil
        }
        if mode == .vertical, let tentative = tentativeHorizontalFirst,
           windowsOverlap(
               tentative.record.startTime, tentative.record.endTime,
               record.startTime, record.endTime
           ) {
            tentativeHorizontalFirst = nil
        }
        let summary = RepSummary(
            index: record.index,
            startTime: originDate.addingTimeInterval(record.startTime),
            endTime: originDate.addingTimeInterval(record.endTime),
            peakVelocity: record.peakVelocity,
            meanVelocity: record.meanVelocity,
            distance: record.distance,
            duration: record.duration,
            waveform: record.waveform,
            descentDriveCycles: record.descentDriveCycles,
            meanPropulsiveVelocity: record.meanPropulsiveVelocity,
            propulsiveTime: record.propulsiveTime,
            concentricFirst: record.concentricFirst
        )
        reps.append(summary)
        let eventDate = eventDateOverride ?? trainingWallDate()
        var recognition: MFXExerciseRecognition?
        var exerciseForSet: String?
        let isAutomaticRecognition = automaticExerciseRecognitionEnabled
            && boundaryModeForCurrentWorkout == .automatic
        if isAutomaticRecognition, trainingTracker.activeSet == nil,
           trainingTracker.workout?.endedAt == nil {
            if let recognitionOverride {
                recognition = recognitionOverride
                exerciseForSet = recognitionOverride.exercise
            } else if let override = manualExerciseOverride {
                let manual = MFXExerciseRecognitionRule.suggestion(
                    exercise: override,
                    source: .manualOverride,
                    basis: "高级设置预填建议（自动识别关闭，待用户标注确认）",
                    at: eventDate
                )
                recognition = manual
                exerciseForSet = manual.exercise
            } else {
                let classified = MFXExerciseRecognitionRule.classify(
                    record: record,
                    motionMode: mode,
                    at: eventDate
                )
                recognition = classified
                exerciseForSet = classified.exercise
            }
            if let exerciseForSet {
                configureEngineForProfile(exerciseForSet)
            }
        } else if trainingTracker.activeSet == nil {
            exerciseForSet = metadata.exercise
        }
        if boundaryModeForCurrentWorkout == .automatic,
           trainingTracker.activeSet == nil {
            openAutomaticSetIfNeeded(
                at: eventDate,
                exercise: isAutomaticRecognition ? nil : exerciseForSet,
                recognition: recognition
            )
        }
        if isAutomaticRecognition, let recognition {
            var newMetadata = metadata
            // Suggestion only: the final action label arrives from the
            // post-hoc labeling card, never from live recognition.
            newMetadata.exercise = nil
            newMetadata.exerciseRecognition = recognition
            metadata = newMetadata
            exerciseRecognition = recognition
        }
        if trainingTracker.activeSet != nil {
            let reading = MFXTrainingRepReading(
                repIndex: record.index,
                completedAt: eventDate,
                mcv: mode == .vertical ? record.meanVelocity : nil,
                configuration: measurementConfiguration,
                attitudeDirection: currentStableAttitude
                    ?? (engine.isCalibrated ? engine.gravityDirection : nil),
                streamGapCount: streamGapCount
            )
            let cues = trainingTracker.recordRep(reading)
            syncTrainingState()
            if let warning = trainingTracker.activeSet?.installationWarning {
                installationWarning = warning
            }
            emitVoiceCues(cues)
        }
        Self.engineLog.notice("rep \(record.index, privacy: .public) dist \(record.distance, privacy: .public) mean \(record.meanVelocity, privacy: .public) peak \(record.peakVelocity, privacy: .public) n \(record.sampleCount, privacy: .public)")
        lastDiscardMessage = nil
        peakVelocity = max(peakVelocity, record.peakVelocity)
        liveDisplacement = record.distance
        liveVelocity = 0
        clearMotionAnomalyTracking()
        quietStillBaselineVelocity = nil
        archiveSession()
    }

    // MARK: - Automatic exercise recognition

    /// Keep a truthful arming state visible and retry calibration when the
    /// engine is stuck unarmed (the 2026-12-29 16:30 capture learned gravity
    /// during the first 4 s of handling and then never saw a quiet sample
    /// again). Calls the same reset path as a stream gap: configuration and
    /// rep numbering are preserved, raw packets are already retained, and the
    /// next quiet window re-learns gravity and arms.
    private func updateArmingStateAndRetry(relative: TimeInterval) {
        let previousState = armingState
        if engine.isCapturingRep {
            armingState = .recording
            unarmedSince = nil
            if let reason = abnormalMotionReason(at: relative, capturing: true) {
                abortAbnormalCapture(at: relative, reason: reason)
            }
            return
        }
        if captureStartedAt != nil {
            // The previous capture ended without a rep (or was just settled);
            // start a fresh anomaly window for any following candidate.
            clearMotionAnomalyTracking()
            quietStillBaselineVelocity = nil
        }
        if isCandidateMotion {
            if let reason = abnormalMotionReason(at: relative, capturing: false) {
                abortAbnormalCapture(at: relative, reason: reason)
                return
            }
        } else {
            clearMotionAnomalyTracking()
            quietStillBaselineVelocity = nil
        }
        if !engine.isCalibrated {
            armingState = .calibrating
        } else if engine.isArmed {
            armingState = .armed
        } else {
            armingState = .unarmed
        }

        if engine.isCalibrated, engine.isArmed, !engine.isCapturingRep {
            unarmedSince = nil
            if let stable = engine.gravityDirection {
                if trainingTracker.activeSet == nil {
                    preSetStableAttitude = stable
                    currentStableAttitude = stable
                } else if previousState == .unarmed || previousState == .calibrating {
                    currentStableAttitude = stable
                }
            }
            let recoveryStart = unarmedRecoveryStart
            unarmedRecoveryStart = nil
            if backfillPending, hasArmedOnce, let recoveryStart {
                backfillPending = false
                recoverUnarmedWindow(
                    armedAt: relative,
                    from: recoveryStart,
                    abnormalCapture: recoveryOriginWasAbnormal
                )
            }
            recoveryOriginWasAbnormal = false
            hasArmedOnce = true
            backfillPending = false
            return
        }
        if hasArmedOnce {
            if unarmedRecoveryStart == nil {
                unarmedRecoveryStart = relative
                recoveryOriginWasAbnormal = false
            }
            backfillPending = true
        }
        let start = unarmedSince ?? relative
        unarmedSince = start
        guard relative - start >= Self.armingRetryInterval else { return }

        engine.resumeAfterStreamGap()
        if shouldFeedHorizontalShadow {
            horizontalShadowEngine.resumeAfterStreamGap()
            horizontalShadowEngine.motionMode = .horizontal
        }
        calibrationRetryCount += 1
        unarmedSince = relative
        armingState = .calibrating
        verticalVelocityMonitor.removeAll()
        lastVerticalRepWindow = nil
        pendingHorizontalCandidate = nil
        tentativeHorizontalFirst = nil
    }

    // MARK: - Abnormal capture guard

    /// Detect a capture that can no longer settle into a plausible rep. The
    /// 2026-12-30 13:26 capture kept `isCapturingRep=true` from 5.3 s to the
    /// end of the take (57.7 s) while velocity drifted to -107 m/s; because the
    /// old retry path skipped capturing states, rolling re-calibration and
    /// raw backfill never ran. Returns a reason once a condition has held for
    /// the confirmation window.
    ///
    /// 0.5.4 also tracks the candidate phase (rep window origin) and a
    /// raw-still/capture-drift guard: the 14:26 rerack capture looked still
    /// to the accelerometer while the frozen capture reference accelerated
    /// the capture velocity by ~0.5 m/s² until it emitted a fake rep.
    private func abnormalMotionReason(
        at relative: TimeInterval,
        capturing: Bool
    ) -> String? {
        if capturing, captureStartedAt == nil {
            captureStartedAt = relative
        }
        if motionStartedAt == nil {
            motionStartedAt = relative
            motionAttitudeStart = engine.gravityDirection
            motionAnomalySampleTime = relative
            motionVelocityOverLimit = 0
            motionDisplacementOverLimit = 0
            motionAttitudeOverLimit = 0
        }
        let last = motionAnomalySampleTime ?? relative
        let dt = max(0.002, relative - last)
        motionAnomalySampleTime = relative

        let captureDuration = relative - (motionStartedAt ?? relative)
        let maximumUprightCapture = engine.maximumRepDuration
            + engine.settleQuietTime
            + Self.captureDurationGrace
        if captureDuration > maximumUprightCapture {
            return "capture-too-long"
        }

        let velocityOver = abs(engine.velocity) >= Self.captureVelocityRunawayLimit
        motionVelocityOverLimit = velocityOver
            ? motionVelocityOverLimit + dt
            : 0
        if motionVelocityOverLimit >= Self.captureAnomalyConfirmTime {
            return "velocity-runaway"
        }

        let displacementOver =
            abs(engine.displacement) >= Self.captureDisplacementRunawayLimit
        motionDisplacementOverLimit = displacementOver
            ? motionDisplacementOverLimit + dt
            : 0
        if motionDisplacementOverLimit >= Self.captureAnomalyConfirmTime {
            return "displacement-runaway"
        }

        if let startAttitude = motionAttitudeStart,
           let current = engine.gravityDirection {
            let dot = min(max(
                startAttitude[0] * current[0]
                    + startAttitude[1] * current[1]
                    + startAttitude[2] * current[2],
                -1
            ), 1)
            let changeDegrees = acos(dot) * 180 / Double.pi
            motionAttitudeOverLimit =
                changeDegrees >= Self.captureAttitudeChangeLimitDegrees
                ? motionAttitudeOverLimit + dt
                : 0
            if motionAttitudeOverLimit >= Self.captureAnomalyConfirmTime {
                return "attitude-change"
            }
        }
        if updateQuietStillDrift(at: relative) {
            return "quiet-tail-drift"
        }
        return nil
    }

    private var isCandidateMotion: Bool {
        guard engine.isCalibrated,
              !engine.isArmed,
              !engine.isCapturingRep else { return false }
        return abs(engine.velocity) > 1e-4 || abs(engine.displacement) > 1e-4
    }

    private func clearMotionAnomalyTracking() {
        captureStartedAt = nil
        motionStartedAt = nil
        motionAttitudeStart = nil
        motionAnomalySampleTime = nil
        motionVelocityOverLimit = 0
        motionDisplacementOverLimit = 0
        motionAttitudeOverLimit = 0
    }

    private func appendQuietAccelObservation(
        axes: [Double],
        at time: TimeInterval,
        velocity: Double
    ) {
        quietAccelBuffer.append(
            QuietAccelSample(t: time, axes: axes, velocity: velocity)
        )
        let cutoff = time - 2.0
        while let first = quietAccelBuffer.first, first.t < cutoff {
            quietAccelBuffer.removeFirst()
        }
    }

    private func averagedAxes(
        _ samples: [MFXProtocol.AccelerometerPacket]
    ) -> [Double] {
        guard !samples.isEmpty else { return [0, 0, 0] }
        var sum = [0.0, 0.0, 0.0]
        for sample in samples {
            for i in 0..<3 { sum[i] += sample.axes[i] }
        }
        let count = Double(samples.count)
        return sum.map { $0 / count }
    }

    /// The accelerometer sees the bar as still when the recent packet-average
    /// acceleration vector is stable in the sensor frame. While still, a
    /// frozen capture reference that no longer matches live gravity shows up
    /// as a continuing capture-frame velocity drift, which is what makes the
    /// rerack/quiet tail absurd. Requiring the drift from the still-window
    /// baseline (not merely a high velocity) keeps a normal slow rep's
    /// constant-velocity coast safe.
    private func updateQuietStillDrift(at relative: TimeInterval) -> Bool {
        let windowStart = relative - Self.quietStillWindow
        let window = quietAccelBuffer.filter {
            $0.t >= windowStart && $0.t <= relative + 1e-6
        }
        guard window.count >= Self.quietStillMinimumSamples,
              let first = window.first,
              let last = window.last,
              last.t - first.t >= Self.quietStillMinimumSpan else {
            quietStillBaselineVelocity = nil
            return false
        }
        var mean = [0.0, 0.0, 0.0]
        for sample in window {
            for i in 0..<3 { mean[i] += sample.axes[i] }
        }
        mean = mean.map { $0 / Double(window.count) }
        var maxDeviation = 0.0
        for sample in window {
            let dx = sample.axes[0] - mean[0]
            let dy = sample.axes[1] - mean[1]
            let dz = sample.axes[2] - mean[2]
            let deviation = (dx * dx + dy * dy + dz * dz).squareRoot()
            if deviation > maxDeviation { maxDeviation = deviation }
        }
        guard maxDeviation <= Self.quietStillMaxDeviationLSB else {
            quietStillBaselineVelocity = nil
            return false
        }
        if quietStillBaselineVelocity == nil {
            quietStillBaselineVelocity = engine.velocity
        }
        let baseline = quietStillBaselineVelocity ?? engine.velocity
        return abs(engine.velocity - baseline)
            >= Self.quietStillVelocityDriftLimit
    }

    /// Force the measurement engine out of an implausible in-flight capture.
    /// This uses the same state reset as a stream gap / rolling re-calibration
    /// (gravity, capture and arming state cleared; rep numbering and every
    /// measurement parameter kept), then marks the original capture window as
    /// pending raw backfill so the quiet re-arm can replay it.
    private func abortAbnormalCapture(at relative: TimeInterval, reason: String) {
        let recoveryStart = captureStartedAt ?? relative
        Self.engineLog.notice(
            "abort abnormal capture reason=\(reason, privacy: .public) at=\(relative, privacy: .public)"
        )
        lastCaptureAbortReason = reason
        captureAbortCount += 1
        calibrationRetryCount += 1
        engine.resumeAfterStreamGap()
        if shouldFeedHorizontalShadow {
            horizontalShadowEngine.resumeAfterStreamGap()
            horizontalShadowEngine.motionMode = .horizontal
        }
        clearMotionAnomalyTracking()
        quietStillBaselineVelocity = nil
        unarmedSince = relative
        armingState = .calibrating
        if hasArmedOnce {
            if reason == "quiet-tail-drift" {
                // Start the backfill at the capture promotion (or the abort
                // time for a candidate-only anomaly), not at a candidate
                // window origin that contains the rerack handling itself.
                unarmedRecoveryStart = recoveryStart
            } else if let existing = unarmedRecoveryStart {
                unarmedRecoveryStart = min(existing, recoveryStart)
            } else {
                unarmedRecoveryStart = recoveryStart
            }
            recoveryOriginWasAbnormal = true
            backfillPending = true
        }
        verticalVelocityMonitor.removeAll()
        lastVerticalRepWindow = nil
        pendingHorizontalCandidate = nil
        tentativeHorizontalFirst = nil
    }

    private func appendRecoveryAccel(axes: [Double], at time: TimeInterval) {
        recoveryAccelBuffer.append(BufferedAccelSample(t: time, axes: axes))
        if recoveryAccelBuffer.count > 2_400 {
            recoveryAccelBuffer.removeFirst(recoveryAccelBuffer.count - 2_400)
        }
    }

    private func appendRecoveryGyro(axes: [Double], at time: TimeInterval) {
        recoveryGyroBuffer.append(BufferedGyroSample(t: time, axes: axes))
        if recoveryGyroBuffer.count > 2_400 {
            recoveryGyroBuffer.removeFirst(recoveryGyroBuffer.count - 2_400)
        }
    }

    private func trimRecoveryBuffer(relative: TimeInterval) {
        let cutoff = relative - Self.recoveryBufferWindow
        while let first = recoveryAccelBuffer.first, first.t < cutoff {
            recoveryAccelBuffer.removeFirst()
        }
        while let first = recoveryGyroBuffer.first, first.t < cutoff {
            recoveryGyroBuffer.removeFirst()
        }
    }

    /// When the engine re-arms after an unarmed window, replay the retained
    /// raw window (prepended with a short quiet anchor in the newly learned
    /// orientation) to recover reps that began before the live engine was
    /// armed. This is recorder-level backfill; the measurement kernel and its
    /// configuration ID are untouched.
    private func recoverUnarmedWindow(
        armedAt: TimeInterval,
        from recoveryStart: TimeInterval,
        abnormalCapture: Bool
    ) {
        guard let bufferStart = recoveryAccelBuffer.first?.t,
              let anchorRaw = recoveryAccelBuffer.last?.axes else { return }
        let windowStart = abnormalCapture
            ? max(bufferStart, recoveryStart)
            : max(bufferStart, recoveryStart, armedAt - Self.normalRecoveryWindow)
        // The live engine has just re-armed in the post-movement attitude.
        // Replay starts at `windowStart`, which may be seconds earlier and in
        // a different (bar-roll) orientation. Starting the replay with the
        // final attitude made every earlier sample project against a rotated
        // gravity (2026-12-30 13:26: ~14° error after re-racking, drifting the
        // replayed reps). Rotate the final anchor back through the same gyro
        // rotation the engine will apply during the replay, and seed the
        // replay's gyro bias from the quiet tail so it matches the live pass.
        let gains = engine.accelerometerAxisGains.count == 3
            ? engine.accelerometerAxisGains
            : [1, 1, 1]
        let anchorCorrected = [
            anchorRaw[0] * gains[0],
            anchorRaw[1] * gains[1],
            anchorRaw[2] * gains[2]
        ]
        let anchorMagnitude = vectorMagnitude(anchorCorrected)
        let anchorUnit = engine.gravityDirection
            ?? (anchorMagnitude > 1e-9
                ? anchorCorrected.map { $0 / anchorMagnitude }
                : [0, 0, 1])
        let gyroBias = recoveryGyroBiasEstimate(until: armedAt)
        let gyroEvents = recoveryGyroBuffer.filter {
            $0.t >= windowStart && $0.t <= armedAt + 0.05
        }
        let startUnit: [Double]
        if abnormalCapture, engine.gyroscopeEnabled {
            startUnit = recoveryStartAttitude(
                anchor: anchorUnit,
                gyroEvents: gyroEvents,
                bias: gyroBias,
                previousTime: windowStart - 0.01
            )
        } else {
            startUnit = anchorUnit
        }
        // `recovery.ingest(axes:)` applies accelerometerAxisGains internally;
        // undo the gains so the synthetic quiet anchor is learned as
        // `startUnit` in corrected gravity space.
        let syntheticAxes = [
            startUnit[0] * anchorMagnitude / gains[0],
            startUnit[1] * anchorMagnitude / gains[1],
            startUnit[2] * anchorMagnitude / gains[2]
        ]
        let configuration = MFXMeasurementConfiguration(
            engine: engine,
            calibration: gyroCalibration
        )
        let recovery = MFXMotionEngine()
        do {
            try recovery.apply(configuration)
        } catch {
            return
        }
        // Recovery replay may begin right after an unarmed disturbance with
        // less than the live 0.6 s arming quiet. Keep the same calibration and
        // rep gates, but let the recovery pass re-arm as soon as it is quiet
        // again; live measurements always keep the configured arming time.
        recovery.armingQuietTime = 0.0
        var recovered: [MFXRepRecord] = []
        recovery.onRep = { record in recovered.append(record) }
        let prefix = max(1.8, engine.calibrationDuration + engine.armingQuietTime + 0.1)
        var syntheticTime = windowStart - prefix - 0.05
        while syntheticTime < windowStart {
            recovery.ingest(axes: syntheticAxes, at: syntheticTime)
            if abnormalCapture, engine.gyroscopeEnabled {
                // Seeds `gyroBias` on the first quiet sample and keeps the
                // synthetic prefix itself rotation-free.
                recovery.ingestGyro(axes: gyroBias, at: syntheticTime)
            }
            syntheticTime += 0.01
        }
        struct RecoveryEvent {
            let t: TimeInterval
            let axes: [Double]
            let isGyro: Bool
        }
        var events: [RecoveryEvent] = []
        events.reserveCapacity(recoveryAccelBuffer.count + recoveryGyroBuffer.count)
        for sample in recoveryAccelBuffer
        where sample.t >= windowStart && sample.t <= armedAt + 0.05 {
            events.append(RecoveryEvent(t: sample.t, axes: sample.axes, isGyro: false))
        }
        for sample in recoveryGyroBuffer
        where sample.t >= windowStart && sample.t <= armedAt + 0.05 {
            events.append(RecoveryEvent(t: sample.t, axes: sample.axes, isGyro: true))
        }
        events.sort {
            if $0.t != $1.t { return $0.t < $1.t }
            return !$0.isGyro && $1.isGyro
        }
        for event in events {
            if event.isGyro {
                recovery.ingestGyro(axes: event.axes, at: event.t)
            } else {
                recovery.ingest(axes: event.axes, at: event.t)
            }
        }
        let existingRanges: [(start: TimeInterval, end: TimeInterval)] = reps.map {
            (
                start: $0.startTime.timeIntervalSince(originDate),
                end: $0.endTime.timeIntervalSince(originDate)
            )
        }
        var lastExistingEnd = existingRanges.map(\.end).max() ?? -Double.infinity
        for record in recovered.sorted(by: { $0.startTime < $1.startTime }) {
            guard record.startTime < armedAt - 0.02 else { continue }
            guard record.startTime >= lastExistingEnd - 0.05 else { continue }
            let overlapsExisting = existingRanges.contains { range in
                record.startTime <= range.end && range.start <= record.endTime
            }
            guard !overlapsExisting else { continue }
            lastExistingEnd = max(lastExistingEnd, record.endTime)
            let eventDate = originDate.addingTimeInterval(
                record.endTime + engine.settleQuietTime
            )
            handleRep(record, eventDateOverride: eventDate)
        }
    }

    private func vectorMagnitude(_ vector: [Double]) -> Double {
        vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
    }

    private func rotateVector(_ vector: [Double], by rotation: [Double]) -> [Double] {
        guard vector.count == 3, rotation.count == 3 else { return vector }
        let angle = vectorMagnitude(rotation)
        guard angle > 1e-12 else { return vector }
        let axis = rotation.map { $0 / angle }
        let c = cos(angle)
        let s = sin(angle)
        let dot = axis[0] * vector[0] + axis[1] * vector[1] + axis[2] * vector[2]
        let cross = [
            axis[1] * vector[2] - axis[2] * vector[1],
            axis[2] * vector[0] - axis[0] * vector[2],
            axis[0] * vector[1] - axis[1] * vector[0]
        ]
        return [
            vector[0] * c + cross[0] * s + axis[0] * dot * (1 - c),
            vector[1] * c + cross[1] * s + axis[1] * dot * (1 - c),
            vector[2] * c + cross[2] * s + axis[2] * dot * (1 - c)
        ]
    }

    /// Starting gravity for the recovery replay: rotate the final anchor
    /// backwards through the gyro rotation that the replay will integrate.
    /// `rotate(gravity, by: r)` is an orthogonal rotation R, so Rᵀ·anchor is
    /// built from the rotated basis vectors' dot products with the anchor.
    private func recoveryStartAttitude(
        anchor: [Double],
        gyroEvents: [BufferedGyroSample],
        bias: [Double],
        previousTime: TimeInterval
    ) -> [Double] {
        let scale = engine.gyroscopeScale * Double.pi / 180
        let signs = engine.gyroscopeAxisSigns.count == 3
            ? engine.gyroscopeAxisSigns
            : [1, 1, 1]
        var basis: [[Double]] = [
            [1, 0, 0],
            [0, 1, 0],
            [0, 0, 1]
        ]
        var previous = previousTime
        for sample in gyroEvents {
            let dt = min(max(sample.t - previous, 0.002), 0.1)
            previous = sample.t
            let corrected = [
                (sample.axes[0] - bias[0]) * signs[0],
                (sample.axes[1] - bias[1]) * signs[1],
                (sample.axes[2] - bias[2]) * signs[2]
            ]
            let rotation = [
                -corrected[0] * scale * dt,
                -corrected[1] * scale * dt,
                -corrected[2] * scale * dt
            ]
            for index in 0..<3 {
                basis[index] = rotateVector(basis[index], by: rotation)
            }
        }
        return [
            basis[0][0] * anchor[0] + basis[0][1] * anchor[1] + basis[0][2] * anchor[2],
            basis[1][0] * anchor[0] + basis[1][1] * anchor[1] + basis[1][2] * anchor[2],
            basis[2][0] * anchor[0] + basis[2][1] * anchor[1] + basis[2][2] * anchor[2]
        ]
    }

    private func recoveryGyroBiasEstimate(until armedAt: TimeInterval) -> [Double] {
        let stillGate = engine.gyroscopeStillGate
        let recent = recoveryGyroBuffer.filter {
            $0.t >= armedAt - 1.5 && $0.t <= armedAt + 0.05
                && vectorMagnitude($0.axes) < stillGate
        }
        if recent.count >= 3 {
            var sum = [0.0, 0.0, 0.0]
            for sample in recent {
                sum[0] += sample.axes[0]
                sum[1] += sample.axes[1]
                sum[2] += sample.axes[2]
            }
            let count = Double(recent.count)
            return sum.map { $0 / count }
        }
        if let bias = gyroCalibration?.biasLSB, bias.count == 3 {
            return bias
        }
        return [0, 0, 0]
    }

    private var shouldFeedHorizontalShadow: Bool {
        automaticExerciseRecognitionEnabled
            && boundaryModeForCurrentWorkout == .automatic
            && manualExerciseOverride == nil
            && engine.motionMode == .vertical
    }

    private func syncHorizontalShadowConfiguration() {
        let source = engine
        let shadow = horizontalShadowEngine
        shadow.scale = source.scale
        shadow.gyroscopeEnabled = source.gyroscopeEnabled
        shadow.gyroscopeScale = source.gyroscopeScale
        shadow.gyroscopeAxisSigns = source.gyroscopeAxisSigns
        shadow.gyroscopeBiasTimeConstant = source.gyroscopeBiasTimeConstant
        shadow.gyroscopeStillGate = source.gyroscopeStillGate
        shadow.accelerometerAxisGains = source.accelerometerAxisGains
        shadow.quietThreshold = source.quietThreshold
        shadow.triggerThreshold = source.triggerThreshold
        shadow.velocityTrigger = source.velocityTrigger
        shadow.gravityTimeConstant = source.gravityTimeConstant
        shadow.calibrationDuration = source.calibrationDuration
        shadow.armingQuietTime = source.armingQuietTime
        shadow.gravityUpdateDelay = source.gravityUpdateDelay
        shadow.settleQuietTime = source.settleQuietTime
        shadow.candidateQuietTimeout = source.candidateQuietTimeout
        shadow.biasTimeConstant = source.biasTimeConstant
        shadow.smoothingTimeConstant = source.smoothingTimeConstant
        shadow.maximumRepDuration = source.maximumRepDuration
        shadow.minimumRepSamples = source.minimumRepSamples
        shadow.minimumDistance = source.minimumDistance
        shadow.minimumPeakVelocity = source.minimumPeakVelocity
        shadow.plausibleGravityRange = source.plausibleGravityRange
        shadow.gravityConstant = source.gravityConstant
        shadow.horizontalAxisLearnWindow = source.horizontalAxisLearnWindow
        shadow.horizontalAxisLearnTimeout = source.horizontalAxisLearnTimeout
        shadow.horizontalAxisLearnMinimum = source.horizontalAxisLearnMinimum
    }

    private func recordVerticalActivity(relative: TimeInterval) {
        guard engine.motionMode == .vertical else { return }
        verticalVelocityMonitor.append((relative, abs(engine.velocity)))
        while let first = verticalVelocityMonitor.first,
              relative - first.t > 12.0 {
            verticalVelocityMonitor.removeFirst()
        }
    }

    private func windowsOverlap(
        _ aStart: TimeInterval,
        _ aEnd: TimeInterval,
        _ bStart: TimeInterval,
        _ bEnd: TimeInterval
    ) -> Bool {
        aStart <= bEnd + 0.15 && bStart <= aEnd + 0.15
    }

    private func maxVerticalSpeed(from start: TimeInterval, to end: TimeInterval) -> Double {
        var maximum = 0.0
        for entry in verticalVelocityMonitor where entry.t >= start && entry.t <= end {
            maximum = max(maximum, entry.speed)
        }
        return maximum
    }

    /// Horizontal shadow engine produced a candidate. Only accept it when the
    /// primary vertical engine saw no meaningful vertical motion in the same
    /// window; otherwise the vertical engine owns the rep.
    private func handleHorizontalShadowRep(_ record: MFXRepRecord) {
        guard automaticExerciseRecognitionEnabled,
              boundaryModeForCurrentWorkout == .automatic,
              manualExerciseOverride == nil,
              engine.motionMode == .vertical else { return }
        if let last = lastVerticalRepWindow,
           windowsOverlap(last.start, last.end, record.startTime, record.endTime) {
            return
        }
        if engine.isCapturingRep { return }
        let maxVertical = maxVerticalSpeed(
            from: record.startTime - 0.20,
            to: record.endTime + 0.30
        )
        let shadowPeak = record.peakVelocity
        // A real vertical rep (squat/deadlift) easily exceeds both bounds;
        // pure horizontal motion leaves the vertical projection near zero.
        if maxVertical >= max(0.25, 0.5 * shadowPeak) { return }
        if maxVertical >= 0.12 {
            pendingHorizontalCandidate = PendingHorizontalCandidate(
                record: record,
                maxVerticalSpeed: maxVertical,
                shadowPeak: shadowPeak
            )
            return
        }
        considerHorizontalCandidate(
            record,
            maxVerticalSpeed: maxVertical,
            shadowPeak: shadowPeak
        )
    }

    private func advancePendingHorizontalCandidate(now: TimeInterval) {
        guard let pending = pendingHorizontalCandidate else { return }
        if let last = lastVerticalRepWindow,
           windowsOverlap(
               last.start, last.end,
               pending.record.startTime, pending.record.endTime
           ) {
            pendingHorizontalCandidate = nil
            return
        }
        guard engine.motionMode == .vertical, !engine.isCapturingRep else { return }
        // The vertical engine settles at 1.2 s; give it another 0.6 s to emit
        // before committing an ambiguous horizontal candidate.
        guard now - pending.record.endTime >= 1.8 else { return }
        pendingHorizontalCandidate = nil
        considerHorizontalCandidate(
            pending.record,
            maxVerticalSpeed: pending.maxVerticalSpeed,
            shadowPeak: pending.shadowPeak
        )
    }

    /// Apply strict warm-up guards and require a second qualifying horizontal
    /// rep before opening a formal horizontal set. Small setup motions
    /// (0.19 m / 0.59 m warm-up fragments) stay raw-only and never become a
    /// formal set.
    private func considerHorizontalCandidate(
        _ record: MFXRepRecord,
        maxVerticalSpeed: Double,
        shadowPeak: Double
    ) {
        guard engine.motionMode == .vertical else { return }
        let dominance: Double? = shadowPeak > 0
            ? shadowPeak / (shadowPeak + maxVerticalSpeed)
            : nil
        guard record.distance >= Self.horizontalMinimumDistance,
              shadowPeak >= Self.horizontalMinimumPeak,
              let dominance,
              dominance >= Self.horizontalMinimumDominance,
              maxVerticalSpeed <= max(0.15, 0.25 * shadowPeak) else { return }
        let candidate = PendingHorizontalCandidate(
            record: record,
            maxVerticalSpeed: maxVerticalSpeed,
            shadowPeak: shadowPeak
        )
        guard let first = tentativeHorizontalFirst,
              record.startTime - first.record.endTime <= Self.horizontalConfirmWindow,
            record.direction == first.record.direction else {
            tentativeHorizontalFirst = candidate
            return
        }
        tentativeHorizontalFirst = nil
        acceptHorizontalPair(first: first, second: candidate)
    }

    private func acceptHorizontalPair(
        first: PendingHorizontalCandidate,
        second: PendingHorizontalCandidate
    ) {
        guard engine.motionMode == .vertical else { return }
        let firstDominance = first.shadowPeak / (first.shadowPeak + first.maxVerticalSpeed)
        let secondDominance = second.shadowPeak / (second.shadowPeak + second.maxVerticalSpeed)
        let firstRecognition = MFXExerciseRecognitionRule.classify(
            record: first.record,
            motionMode: .horizontal,
            horizontalDominance: firstDominance,
            at: trainingWallDate()
        )
        let secondRecognition = MFXExerciseRecognitionRule.classify(
            record: second.record,
            motionMode: .horizontal,
            horizontalDominance: secondDominance,
            at: trainingWallDate()
        )
        // Switch the primary engine to the corresponding horizontal config so
        // the set/archive carries the right configID, then record the shadow's
        // already-computed first rep.
        configureEngineForProfile(firstRecognition.exercise)
        horizontalShadowEngine.reset()
        horizontalShadowEngine.motionMode = .horizontal
        pendingHorizontalCandidate = nil
        tentativeHorizontalFirst = nil
        handleRep(first.record, recognitionOverride: firstRecognition)
        handleRep(second.record, recognitionOverride: secondRecognition)
    }

    /// Configure the primary engine for a recognized/overridden exercise.
    /// Only existing public switches are touched; no measurement-kernel code.
    private func configureEngineForProfile(_ exercise: String?) {
        let mode = MFXExerciseProfile.motionMode(for: exercise)
        if engine.motionMode != mode {
            engine.motionMode = mode
        }
        engine.continuousRepsEnabled = MFXExerciseProfile.continuousRepsEnabled(
            for: exercise,
            boundaryMode: boundaryModeForCurrentWorkout
        )
        engine.concentricFirstAllowed = MFXExerciseProfile.concentricFirstAllowed(
            for: exercise
        )
    }

    /// Before the first rep of a set the direction family is unknown, so the
    /// vertical engine runs the dual-direction identification configuration:
    /// both descent-first and ascent-first reps can promote.
    private func configureDualDirectionIdentification() {
        if engine.motionMode != .vertical {
            engine.motionMode = .vertical
        }
        engine.continuousRepsEnabled = true
        engine.concentricFirstAllowed = true
    }

    /// After an automatic set closes, return to identification mode so the
    /// next set (possibly a different exercise in the same workout) is
    /// classified afresh.
    private func restoreAutomaticRecognitionBaseline() {
        guard automaticExerciseRecognitionEnabled,
              boundaryModeForCurrentWorkout == .automatic else { return }
        if let override = manualExerciseOverride {
            configureEngineForProfile(override)
            return
        }
        configureDualDirectionIdentification()
        horizontalShadowEngine.reset()
        horizontalShadowEngine.motionMode = .horizontal
        verticalVelocityMonitor.removeAll()
        lastVerticalRepWindow = nil
        pendingHorizontalCandidate = nil
        tentativeHorizontalFirst = nil
        installationWarning = nil
        preSetStableAttitude = nil
        backfillPending = false
        unarmedRecoveryStart = nil
        recoveryOriginWasAbnormal = false
        clearMotionAnomalyTracking()
        quietStillBaselineVelocity = nil
    }

    /// Write the current session to `<Documents>/sessions/` (no-op before the
    /// first rep). Runs after every rep and when the app goes to background.
    @discardableResult
    public func archiveSession() -> Bool {
        writeArchive(force: false)
    }

    /// Same as `archiveSession()`, but bypasses the 5 s capture throttle.
    /// Used when the user asks to export while a capture is still running.
    @discardableResult
    public func flushArchive() -> Bool {
        writeArchive(force: true)
    }

    @discardableResult
    private func writeArchive(force: Bool) -> Bool {
        guard !archiveWritesSuppressed else { return false }
        do {
            let device = bleClient.lastConnectedDeviceName
                ?? (isSimulating ? "simulated" : nil)
            let provenance = makeProvenance()
            if reps.isEmpty {
                // 没有识别出 rep 也要落盘（原始包 sidecar），否则整条素材丢失、
                // 视频无法与传感器对齐。节流到 5 s 一次，避免频繁重写大文件。
                guard !rawPackets.isEmpty else { return false }
                let now = clock()
                if !force {
                    guard now - lastCaptureArchive >= Self.captureArchiveInterval else { return false }
                }
                lastCaptureArchive = now
                lastArchiveURL = try MFXSessionArchive.saveCapture(
                    startedAt: sessionStartedAt,
                    in: archiveBaseDirectory,
                    deviceName: device,
                    raw: rawPackets,
                    motionMode: engine.motionMode,
                    metadata: metadata,
                    provenance: provenance,
                    training: trainingWorkout
                )
            } else {
                lastArchiveURL = try MFXSessionArchive.save(
                    reps,
                    startedAt: sessionStartedAt,
                    in: archiveBaseDirectory,
                    deviceName: device,
                    raw: rawPackets,
                    motionMode: engine.motionMode,
                    metadata: metadata,
                    provenance: provenance,
                    training: trainingWorkout
                )
            }
            archiveError = nil
            archiveRevision &+= 1
            return true
        } catch {
            archiveError = error.localizedDescription
            return false
        }
    }

    // MARK: - Session metadata

    /// Apply training context. A *different* non-empty exercise means the
    /// athlete has moved on to another lift; archive the finished session under
    /// its old metadata and start a fresh one. Without this, choosing 硬拉 after
    /// a squat set rewrote the squat archive as a deadlift session, mixed both
    /// exercises' reps under one label, and let the engine keep a stale gravity
    /// reference across the break. Setting the first exercise (nil → squat) or
    /// editing load/notes still updates the current session in place.
    public func setMetadata(_ newValue: MFXSessionMetadata) {
        var newValue = newValue
        if automaticExerciseRecognitionEnabled,
           newValue.exercise == metadata.exercise,
           newValue.exerciseRecognition == nil {
            newValue.exerciseRecognition = metadata.exerciseRecognition
        }
        let oldExercise = metadata.exercise?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let newExercise = newValue.exercise?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let changesExercise = !oldExercise.isEmpty && oldExercise != newExercise
        let hasSessionData = !reps.isEmpty || !rawPackets.isEmpty
        if changesExercise, hasSessionData {
            if automaticExerciseRecognitionEnabled {
                // Automatic recording keeps the workout together (sets can
                // change exercise); an explicit different label becomes the
                // advanced manual override for future sets.
                manualExerciseOverride = newExercise.isEmpty ? nil : newExercise
            } else {
                // reset() flushes the outgoing session first (with the old
                // metadata), then clears reps/packets/raw history for the new set.
                reset()
            }
        }
        metadata = newValue
        if automaticExerciseRecognitionEnabled {
            if let active = trainingTracker.activeSet {
                metadata.exercise = active.exercise
                metadata.exerciseRecognition = active.exerciseRecognition
            } else if let override = manualExerciseOverride {
                let suggestion = MFXExerciseRecognitionRule.suggestion(
                    exercise: override,
                    source: .manualOverride,
                    basis: "高级设置预填建议（自动识别关闭，待用户标注确认）"
                )
                metadata.exercise = nil
                metadata.exerciseRecognition = suggestion
                exerciseRecognition = suggestion
            } else if changesExercise {
                metadata.exercise = nil
                metadata.exerciseRecognition = nil
                exerciseRecognition = nil
            }
            if trainingTracker.activeSet == nil {
                applyExerciseConfiguration()
            }
        } else {
            applyExerciseConfiguration()
        }
        archiveAfterMetadataChange()
    }

    /// In-place convenience, e.g. `updateMetadata { $0.loadKg = 100 }`.
    public func updateMetadata(_ transform: (inout MFXSessionMetadata) -> Void) {
        var newValue = metadata
        transform(&newValue)
        setMetadata(newValue)
    }

    private func archiveAfterMetadataChange() {
        if !reps.isEmpty {
            archiveSession()
        } else if !rawPackets.isEmpty {
            // A capture-only session is throttled on the normal path; metadata
            // is an explicit user edit, so bypass the 5 s throttle here.
            flushArchive()
        }
    }

    /// Start a new set/session: athlete and exercise survive, while the
    /// per-set fields are cleared (setIndex should not silently increment;
    /// the caller decides the next set number). reps target usually stays.
    private func carryMetadataToNewSet() {
        let exercise = automaticExerciseRecognitionEnabled
            ? nil
            : metadata.exercise
        let recognition = automaticExerciseRecognitionEnabled
            ? nil
            : metadata.exerciseRecognition
        metadata = MFXSessionMetadata(
            athlete: metadata.athlete,
            exercise: exercise,
            exerciseRecognition: recognition,
            repsTarget: metadata.repsTarget
        )
        if automaticExerciseRecognitionEnabled {
            exerciseRecognition = nil
        }
    }

    // MARK: - Provenance

    private func makeProvenance() -> MFXSessionProvenance {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = (info["CFBundleShortVersionString"] as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "1.0"
        let build = (info["CFBundleVersion"] as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "0"
        let commit = (info["MFXAppCommit"] as? String ?? info["GitCommit"] as? String)
            .flatMap { $0.isEmpty ? nil : $0 }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let device = bleClient.deviceInfo
        return MFXSessionProvenance(
            appVersion: version,
            appBuild: build,
            appCommit: commit,
            deviceModel: device?.model,
            deviceFirmware: device?.firmware,
            deviceSerial: device?.serial,
            travelScale: engine.scale,
            motionMode: engine.motionMode.rawValue,
            gyroscopeEnabled: engine.gyroscopeEnabled,
            gyroscopeScale: engine.gyroscopeScale,
            gyroscopeAxisSigns: engine.gyroscopeAxisSigns,
            settleQuietTime: engine.settleQuietTime,
            armingQuietTime: engine.armingQuietTime,
            continuousRepsEnabled: engine.continuousRepsEnabled,
            concentricFirstAllowed: engine.concentricFirstAllowed,
            recordedAt: formatter.string(from: Date()),
            exerciseRecognition: exerciseRecognition
                ?? trainingWorkout?.sets.last?.exerciseRecognition,
            installationWarning: installationWarning,
            calibrationRetryCount: calibrationRetryCount,
            captureAbortCount: captureAbortCount,
            lastCaptureAbortReason: lastCaptureAbortReason,
            measurementConfig: MFXMeasurementConfiguration(
                engine: engine,
                calibration: gyroCalibration
            )
        )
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
        gyroCalibration = MFXGyroCalibrationStore.load(device: device, defaults: calibrationDefaults)
        if let gyroCalibration {
            apply(gyroCalibration)
        } else {
            engine.gyroscopeEnabled = false
            engine.gyroscopeAxisSigns = [1, 1, 1]
            engine.accelerometerAxisGains = [1, 1, 1]
        }
    }

    /// Apply a stored/imported calibration to the engine: scale, the per-axis
    /// signs the offline fit resolved, and the attitude propagation toggle.
    private func apply(_ calibration: MFXGyroCalibrationResult) {
        engine.gyroscopeScale = calibration.scale
        engine.gyroscopeAxisSigns = calibration.axisSigns ?? [1, 1, 1]
        engine.accelerometerAxisGains = calibration.accelerometerAxisGains ?? [1, 1, 1]
        engine.gyroscopeEnabled = true
    }

    // MARK: - Gyroscope calibration

    /// Start a guided 5-second tilt capture (the calibration screen drives it).
    public func startGyroscopeCalibration() {
        loadCalibrationIfNeeded()
        gyroCalibrator.start(at: clock())
    }

    public func cancelGyroscopeCalibration() {
        gyroCalibrator.cancel()
    }

    /// Finish the capture, apply it and persist it per device when valid.
    @discardableResult
    public func finishGyroscopeCalibration() -> MFXGyroCalibrationResult? {
        guard let fitted = gyroCalibrator.finish(at: clock()) else { return nil }
        let result = MFXGyroCalibrationResult(
            scale: fitted.scale,
            residualDegrees: fitted.residualDegrees,
            angleDegrees: fitted.angleDegrees,
            calibratedAt: fitted.calibratedAt,
            sampleCount: fitted.sampleCount,
            axisSigns: fitted.axisSigns,
            biasLSB: fitted.biasLSB,
            source: fitted.source ?? "app-5s"
        )
        if result.isValid {
            gyroCalibration = result
            apply(result)
            MFXGyroCalibrationStore.save(
                result,
                device: bleClient.lastConnectedDeviceName,
                defaults: calibrationDefaults
            )
        }
        return result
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
                descentDriveCycles: rep.descentDriveCycles,
                meanPropulsiveVelocity: rep.meanPropulsiveVelocity * correction,
                propulsiveTime: rep.propulsiveTime,
                concentricFirst: rep.concentricFirst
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
                descentDriveCycles: rep.descentDriveCycles,
                meanPropulsiveVelocity: rep.meanPropulsiveVelocity * correction,
                propulsiveTime: rep.propulsiveTime,
                concentricFirst: rep.concentricFirst
            )
        }
        peakVelocity *= correction

        engine.scale = 1
        calibration = MFXCalibration()
        MFXCalibrationStore.reset(device: calibrationDevice, defaults: calibrationDefaults)
    }

    // MARK: - Training sets (1B)

    /// Snapshot of the effective measurement configuration right now. This is
    /// the same object written into `provenance.measurementConfig`.
    public var measurementConfiguration: MFXMeasurementConfiguration {
        MFXMeasurementConfiguration(engine: engine, calibration: gyroCalibration)
    }

    /// Automatic boundaries are the default. Turning on the advanced manual
    /// mode affects the next workout; an already-started workout keeps the
    /// boundary mode it was created with.
    public var boundaryModeForCurrentWorkout: MFXTrainingBoundaryMode {
        trainingWorkout?.effectiveBoundaryMode
            ?? (manualSetBoundariesEnabled ? .manual : .automatic)
    }

    public func setManualSetBoundariesEnabled(_ enabled: Bool) {
        guard manualSetBoundariesEnabled != enabled else { return }
        manualSetBoundariesEnabled = enabled
        // If no workout exists yet, the new mode can take effect immediately.
        // An active workout keeps its frozen boundary mode and engine flags.
        if trainingWorkout == nil {
            applyExerciseConfiguration()
        }
    }

    public func setVLThresholdPercent(_ percent: Double) {
        vlThresholdPercent = MFXVLPolicy(thresholdPercent: percent).thresholdPercent
    }

    /// Turn the automatic exercise recognizer on/off. The app enables it at
    /// launch; legacy replay tools leave it off so explicit flags keep their
    /// previous meaning.
    public func setAutomaticExerciseRecognitionEnabled(_ enabled: Bool) {
        guard automaticExerciseRecognitionEnabled != enabled else { return }
        automaticExerciseRecognitionEnabled = enabled
        if enabled, manualExerciseOverride == nil, trainingTracker.activeSet == nil {
            var newMetadata = metadata
            newMetadata.exercise = nil
            newMetadata.exerciseRecognition = nil
            metadata = newMetadata
            exerciseRecognition = nil
        }
        if trainingTracker.activeSet == nil {
            applyExerciseConfiguration()
        }
        horizontalShadowEngine.reset()
        horizontalShadowEngine.motionMode = .horizontal
        pendingHorizontalCandidate = nil
    }

    /// Advanced manual type override. `nil` returns to automatic recognition;
    /// the choice applies to sets started after it is set (queued while a set
    /// is active) and never re-labels an already-open set.
    public func setManualExerciseOverride(_ exercise: String?) {
        let normalized = exercise?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let value = normalized.isEmpty ? nil : normalized
        guard value != manualExerciseOverride else { return }
        manualExerciseOverride = value
        guard trainingTracker.activeSet == nil else { return }
        var newMetadata = metadata
        if let value {
            newMetadata.exercise = nil
            newMetadata.exerciseRecognition = MFXExerciseRecognitionRule.suggestion(
                exercise: value,
                source: .manualOverride,
                basis: "高级设置预填建议（自动识别关闭，待用户标注确认）"
            )
        } else {
            newMetadata.exercise = nil
            newMetadata.exerciseRecognition = nil
        }
        metadata = newMetadata
        exerciseRecognition = newMetadata.exerciseRecognition
        applyExerciseConfiguration()
        archiveAfterMetadataChange()
    }

    /// Keep the exercise-driven engine switches aligned with the stored
    /// exercise and the boundary mode the current/new workout is using.
    /// Standard squat gets the existing continuous-splitting configuration only
    /// in automatic recording mode; deadlift keeps its existing opt-in.
    public func applyExerciseConfiguration() {
        if automaticExerciseRecognitionEnabled,
           boundaryModeForCurrentWorkout == .automatic {
            if let override = manualExerciseOverride {
                configureEngineForProfile(override)
                return
            }
            if let active = trainingTracker.activeSet,
               let exercise = active.exercise ?? active.exerciseRecognition?.exercise {
                configureEngineForProfile(exercise)
                return
            }
            configureDualDirectionIdentification()
            return
        }
        let exercise = metadata.exercise?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        let deadlift = exercise == "deadlift" || exercise == "硬拉"
        let squat = exercise == "squat" || exercise == "深蹲"
        engine.concentricFirstAllowed = deadlift
        engine.continuousRepsEnabled =
            deadlift || (boundaryModeForCurrentWorkout == .automatic && squat)
    }

    public var activeTrainingSet: MFXTrainingSet? {
        trainingWorkout?.activeSet
    }

    public var lastEndedTrainingSet: MFXTrainingSet? {
        trainingWorkout?.lastEndedSet
    }

    /// Explicit set boundary. It never starts automatically after a rep, and
    /// it never cuts through a rep that the measurement engine is still
    /// capturing.
    @discardableResult
    public func beginTrainingSet(
        vlThresholdPercent: Double = MFXVLPolicy.defaultThresholdPercent
    ) -> Bool {
        guard boundaryModeForCurrentWorkout == .manual,
              !engine.isCapturingRep else { return false }
        let threshold = MFXVLPolicy(thresholdPercent: vlThresholdPercent).thresholdPercent
        self.vlThresholdPercent = threshold
        let attitude = engine.isCalibrated ? engine.gravityDirection : nil
        let started = trainingTracker.beginSet(
            at: trainingWallDate(),
            exercise: metadata.exercise,
            targetReps: metadata.repsTarget,
            configuration: measurementConfiguration,
            attitudeBaseline: attitude,
            streamGapCount: streamGapCount,
            policy: MFXVLPolicy(thresholdPercent: threshold),
            boundaryMode: .manual
        )
        guard started else { return false }
        syncTrainingState()
        flushArchive()
        return true
    }

    /// Explicitly end the active set. This is the only place (besides a whole
    /// workout reset) that closes a set; reaching a target rep count or the VL
    /// threshold only suggests, never ends it.
    @discardableResult
    public func endTrainingSet() -> Bool {
        guard boundaryModeForCurrentWorkout == .manual,
              !engine.isCapturingRep,
              trainingTracker.activeSet != nil else { return false }
        let date = trainingWallDate()
        let cues = trainingTracker.endSet(
            at: date,
            detectedAt: date,
            reason: .manual
        )
        syncTrainingState()
        if flushArchive() {
            emitVoiceCues(cues)
        }
        return true
    }

    private func syncTrainingState() {
        trainingWorkout = trainingTracker.workout
    }

    private func emitVoiceCues(_ cues: [MFXVoiceCue]) {
        guard !cues.isEmpty else { return }
        voiceCueSequence += 1
        voiceCueBatch = MFXVoiceCueBatch(sequence: voiceCueSequence, cues: cues)
    }

    // MARK: - Automatic workout / set boundaries

    /// Monotonic wall date mapped onto the same epoch as measured reps. Tests
    /// inject a fake `clock`; production uses the wall clock.
    private func trainingWallDate(at time: TimeInterval? = nil) -> Date {
        let now = time ?? clock()
        if let timeOrigin {
            return originDate.addingTimeInterval(now - timeOrigin)
        }
        return originDate
    }

    private func openAutomaticSetIfNeeded(
        at date: Date,
        exercise: String?,
        recognition: MFXExerciseRecognition?
    ) {
        guard boundaryModeForCurrentWorkout == .automatic,
              trainingTracker.activeSet == nil,
              trainingTracker.workout?.endedAt == nil else { return }
        _ = trainingTracker.beginSet(
            at: date,
            exercise: exercise,
            recognition: recognition,
            targetReps: metadata.repsTarget,
            configuration: measurementConfiguration,
            attitudeBaseline: preSetStableAttitude
                ?? (engine.isCalibrated ? engine.gravityDirection : nil),
            streamGapCount: streamGapCount,
            policy: MFXVLPolicy(thresholdPercent: vlThresholdPercent),
            boundaryMode: .automatic,
            autoSetGapSeconds: autoSetGapSeconds,
            autoWorkoutEndGapSeconds: autoWorkoutEndGapSeconds
        )
        syncTrainingState()
        preSetStableAttitude = nil
        installationWarning = nil
    }

    /// Called once per second by the foreground timer and callable directly by
    /// deterministic tests. It never cuts through a rep currently being
    /// captured, and it only closes automatic sets when the set timer expires.
    func evaluateAutoBoundaries(at date: Date? = nil) {
        guard let workout = trainingTracker.workout,
              let lastRepDate = workout.lastRepDate else { return }
        let now = date ?? trainingWallDate()
        let idle = now.timeIntervalSince(lastRepDate)

        if idle >= autoWorkoutEndGapSeconds, !engine.isCapturingRep {
            _ = resetSession(
                preserveTrainingMetadata: true,
                requireSuccessfulArchive: true
            )
            return
        }

        guard workout.effectiveBoundaryMode == .automatic,
              let active = trainingTracker.activeSet,
              idle >= autoSetGapSeconds,
              !engine.isCapturingRep else { return }

        let endDate = active.lastRepDate ?? lastRepDate
        let cues = trainingTracker.endSet(
            at: endDate,
            detectedAt: now,
            reason: .inactivity
        )
        syncTrainingState()
        if flushArchive() {
            emitVoiceCues(cues)
        }
        restoreAutomaticRecognitionBaseline()
    }

    private func startAutoBoundaryTimer() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + 1.0,
            repeating: 1.0,
            leeway: .milliseconds(100)
        )
        timer.setEventHandler { [weak self] in
            self?.evaluateAutoBoundaries()
        }
        timer.resume()
        autoBoundaryTimer = timer
    }

    /// Device gone: archive the current workout (and its open set) before the
    /// stream can resume. The next rep after reconnect starts a new workout.
    func finishWorkoutForConnectionEnd() {
        if trainingTracker.workout != nil {
            _ = resetSession(
                preserveTrainingMetadata: true,
                requireSuccessfulArchive: true
            )
        } else {
            _ = flushArchive()
        }
    }

    /// The app is going to background/terminate. Screen-awake foreground use is
    /// the supported mode; ending here prevents a later action from being
    /// attached to an old workout. Voice summary is deliberately suppressed.
    func finishWorkoutForAppLifecycle() {
        if trainingTracker.workout != nil {
            _ = resetSession(
                preserveTrainingMetadata: true,
                requireSuccessfulArchive: true
            )
        } else {
            _ = flushArchive()
        }
    }

    // MARK: - Demo playback

    /// Start synthesising squat packets (used when no sensor is at hand).
    public func startSimulation() {
        guard !isSimulating else { return }
        reset()
        packetClock.setFixedInterval(1.0 / MFXDemoPlayback.sampleRate)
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
        flushArchive()
        isSimulating = false
        playback?.stop()
        playback = nil
        packetClock.setFixedInterval(nil)
        liveVelocity = 0
    }

    // MARK: - Session management

    /// Clear the session (reps, live values, counters) and start a fresh
    /// measurement session. The public reset retains the old per-set metadata
    /// behavior; automatic rollover uses the private preserving variant.
    public func reset() {
        _ = resetSession(
            preserveTrainingMetadata: false,
            requireSuccessfulArchive: false
        )
    }

    @discardableResult
    private func resetSession(
        preserveTrainingMetadata: Bool,
        requireSuccessfulArchive: Bool
    ) -> Bool {
        let endedWorkoutHasSets = !(trainingTracker.workout?.sets.isEmpty ?? true)
        // Archiving a workout boundary: close an active set in the record but
        // do not speak a set-end cue.
        if trainingTracker.workout != nil {
            trainingTracker.finishWorkout(at: trainingWallDate())
            syncTrainingState()
        }
        // Save the tail of the outgoing session before its packets are cleared.
        let saved = flushArchive()
        if requireSuccessfulArchive, !saved {
            // Preserve the in-memory workout/session for a later retry rather
            // than clearing archived data on a failed write.
            return false
        }
        let outgoingArchiveURL = saved ? lastArchiveURL : nil
        stopSimulation()
        gyroCalibrator.cancel()
        engine.reset()
        reps.removeAll()
        frameCount = 0
        rawPacketCount = 0
        peakVelocity = 0
        liveVelocity = 0
        liveDisplacement = 0
        recentVelocities.removeAll()
        timeOrigin = nil
        originDate = Date()
        sessionStartedAt = originDate
        packetClock.reset()
        gyroscopeClock.reset()
        gyroscopeTimeOffset = nil
        lastPacketWallTime = nil
        rawPackets.removeAll()
        lastCaptureArchive = 0
        lastArchiveURL = nil
        archiveError = nil
        archiveRevision &+= 1
        if !preserveTrainingMetadata {
            carryMetadataToNewSet()
        }
        isCalibrated = false
        isArmed = false
        isCapturingRep = false
        lastDiscardMessage = nil
        trainingTracker.reset()
        trainingWorkout = nil
        voiceCueBatch = nil
        streamGapCount = 0
        horizontalShadowEngine.reset()
        horizontalShadowEngine.motionMode = .horizontal
        verticalVelocityMonitor.removeAll()
        lastVerticalRepWindow = nil
        pendingHorizontalCandidate = nil
        exerciseRecognition = nil
        unarmedSince = nil
        preSetStableAttitude = nil
        currentStableAttitude = nil
        hasArmedOnce = false
        unarmedRecoveryStart = nil
        recoveryOriginWasAbnormal = false
        backfillPending = false
        recoveryAccelBuffer.removeAll()
        recoveryGyroBuffer.removeAll()
        quietAccelBuffer.removeAll()
        clearMotionAnomalyTracking()
        quietStillBaselineVelocity = nil
        armingState = .calibrating
        calibrationRetryCount = 0
        captureAbortCount = 0
        lastCaptureAbortReason = nil
        installationWarning = nil
        tentativeHorizontalFirst = nil
        if endedWorkoutHasSets, let outgoingArchiveURL {
            lastClosedWorkoutArchiveURL = outgoingArchiveURL.pathExtension.lowercased() == "json"
                ? outgoingArchiveURL
                : outgoingArchiveURL.deletingPathExtension().appendingPathExtension("json")
            labelPromptRevision &+= 1
        }
        applyExerciseConfiguration()
        return saved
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
