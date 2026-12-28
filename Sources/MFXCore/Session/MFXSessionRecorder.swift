import Foundation
import Combine
import OSLog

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
    /// Wall-clock start of the current session (first packet or reset).
    public var sessionStartDate: Date { sessionStartedAt }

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
    private var voiceCueSequence = 0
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
        engine.onRep = { [weak self] record in self?.handleRep(record) }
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
                    // its last packets before the user opens the record page.
                    self?.flushArchive()
                default:
                    break
                }
            }
        observeAppLifecycle()
    }

    deinit {
        playback?.stop()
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
                self?.flushArchive()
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
                engine.ingestGyro(axes: sample.axes, at: relative - offset)
            }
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
        for (index, sample) in samples.enumerated() {
            let offset = sampleSpacing * Double(samples.count - 1 - index)
            engine.ingest(sample, at: relative - offset)
        }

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
            descentDriveCycles: record.descentDriveCycles,
            meanPropulsiveVelocity: record.meanPropulsiveVelocity,
            propulsiveTime: record.propulsiveTime,
            concentricFirst: record.concentricFirst
        )
        reps.append(summary)
        if trainingTracker.activeSet != nil {
            let reading = MFXTrainingRepReading(
                repIndex: record.index,
                completedAt: originDate.addingTimeInterval(record.endTime),
                mcv: engine.motionMode == .vertical ? record.meanVelocity : nil,
                configuration: measurementConfiguration,
                attitudeDirection: engine.isCalibrated ? engine.gravityDirection : nil,
                streamGapCount: streamGapCount
            )
            let cues = trainingTracker.recordRep(reading)
            syncTrainingState()
            emitVoiceCues(cues)
        }
        Self.engineLog.notice("rep \(record.index, privacy: .public) dist \(record.distance, privacy: .public) mean \(record.meanVelocity, privacy: .public) peak \(record.peakVelocity, privacy: .public) n \(record.sampleCount, privacy: .public)")
        lastDiscardMessage = nil
        peakVelocity = max(peakVelocity, record.peakVelocity)
        liveDisplacement = record.distance
        liveVelocity = 0
        archiveSession()
    }

    /// Write the current session to `<Documents>/sessions/` (no-op before the
    /// first rep). Runs after every rep and when the app goes to background.
    public func archiveSession() {
        writeArchive(force: false)
    }

    /// Same as `archiveSession()`, but bypasses the 5 s capture throttle.
    /// Used when the user asks to export while a capture is still running.
    public func flushArchive() {
        writeArchive(force: true)
    }

    private func writeArchive(force: Bool) {
        do {
            let device = bleClient.lastConnectedDeviceName
                ?? (isSimulating ? "simulated" : nil)
            let provenance = makeProvenance()
            if reps.isEmpty {
                // 没有识别出 rep 也要落盘（原始包 sidecar），否则整条素材丢失、
                // 视频无法与传感器对齐。节流到 5 s 一次，避免频繁重写大文件。
                guard !rawPackets.isEmpty else { return }
                let now = clock()
                if !force {
                    guard now - lastCaptureArchive >= Self.captureArchiveInterval else { return }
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
        } catch {
            archiveError = error.localizedDescription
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
        let oldExercise = metadata.exercise?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let newExercise = newValue.exercise?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let changesExercise = !oldExercise.isEmpty && oldExercise != newExercise
        let hasSessionData = !reps.isEmpty || !rawPackets.isEmpty
        if changesExercise, hasSessionData {
            // reset() flushes the outgoing session first (with the old
            // metadata), then clears reps/packets/raw history for the new set.
            reset()
        }
        metadata = newValue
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
        metadata = MFXSessionMetadata(
            athlete: metadata.athlete,
            exercise: metadata.exercise,
            repsTarget: metadata.repsTarget
        )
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
        guard !engine.isCapturingRep else { return false }
        let attitude = engine.isCalibrated ? engine.gravityDirection : nil
        let started = trainingTracker.beginSet(
            at: Date(),
            exercise: metadata.exercise,
            targetReps: metadata.repsTarget,
            configuration: measurementConfiguration,
            attitudeBaseline: attitude,
            streamGapCount: streamGapCount,
            policy: MFXVLPolicy(thresholdPercent: vlThresholdPercent)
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
        guard !engine.isCapturingRep else { return false }
        let cues = trainingTracker.endSet(at: Date())
        guard !cues.isEmpty else { return false }
        syncTrainingState()
        emitVoiceCues(cues)
        flushArchive()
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

    /// Clear the session (reps, live values, counters).
    public func reset() {
        // Archiving a whole workout is an explicit boundary: close an active
        // set in the archived record, but do not speak a set-end cue or treat
        // this as an automatic target/VL stop.
        if trainingTracker.workout != nil {
            trainingTracker.finishWorkout(at: Date())
            syncTrainingState()
        }
        // Save the tail of the outgoing session before its packets are cleared.
        flushArchive()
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
        carryMetadataToNewSet()
        isCalibrated = false
        isArmed = false
        isCapturingRep = false
        lastDiscardMessage = nil
        trainingTracker.reset()
        trainingWorkout = nil
        voiceCueBatch = nil
        streamGapCount = 0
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
