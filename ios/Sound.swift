import Foundation
import AVFoundation
import NitroModules
import SoundAnalysis
import FluidAudio
import Speech
import MediaPlayer
import UIKit

final class HybridSound: HybridSoundSpec_base, HybridSoundSpec_protocol, SNResultsObserving {
    private var audioEngine: AVAudioEngine?
    private var audioEngineInitialized = false
    private let engineInitLock = NSLock() // Thread-safe initialization guard

    // MARK: - Route-change recovery (DUS-1714)
    // Serializes handleEngineConfigurationChange's recovery against the two paths that
    // destroy the engine (endEngineSession, releaseEngineAfterSleepCaptureIfIdle) — see
    // recoverEngineLocked below, which must only ever run while already on this queue.
    private let engineControlQueue = DispatchQueue(label: "com.hypnos.engineControl")
    /// Bumped every time `audioEngine` is created (end of setupAudioEngine) or destroyed (end
    /// of either teardown path). A recovery attempt captured against a stale generation is a
    /// no-op — teardown or a fresh setup happened in between.
    private var engineGeneration: Int = 0
    /// True only while a teardown path is inside its engineControlQueue-serialized destroy
    /// block. Recovery skips rather than racing a destroy already in flight.
    private var teardownInFlight = false
    /// Set when recoverEngineLocked's ObjC-exception-boundary attempt fails. ensureEngineRunning
    /// retries through the same boundary before falling back to restartAudioEngine().
    private var engineRecoveryFailed = false

    // MARK: - Session mode (playback-only journey, DUS-1956)
    /// Which AVAudioSession category the next setupAudioEngine() opens.
    /// .playAndRecord is today's engine (input, tap, sleep talking, voice
    /// commands). .playback opens no input at all: no orange microphone
    /// indicator, Bluetooth buds stay on A2DP. JS chooses it once per night via
    /// setSessionMode before the first play; both teardown paths
    /// (performFullEngineTeardown, releaseEngineAfterSleepCaptureIfIdle) reset
    /// it to .playAndRecord.
    ///
    /// setSessionMode reads and writes it under engineInitLock, the lock
    /// setupAudioEngine holds while it reads it, so a mode change and an
    /// engine build never interleave. The two teardown resets run under
    /// engineControlQueue instead (taking engineInitLock there would invert
    /// the lock order), which is the same window a teardown racing a setup
    /// already had before this mode existed.
    private enum EngineSessionMode: String {
        case playAndRecord
        case playback
    }
    private var sessionMode: EngineSessionMode = .playAndRecord

    // MARK: - Alarm speaker route (DUS-2238)
    /// While true, playAndRecordOptions omits .allowBluetoothA2DP, so Bluetooth
    /// buds are not an eligible output and .defaultToSpeaker puts the morning
    /// alarm on the iPhone speaker. JS flips it through setAlarmSpeakerOnly once
    /// per ring; every engine build goes through configurePlayAndRecordSession,
    /// so an engine built or rebuilt while it is true comes up on the speaker
    /// too. Read and written under engineInitLock like sessionMode; both
    /// teardown paths reset it under engineControlQueue. Never touched on a
    /// .playback session.
    private var alarmSpeakerOnly = false

    // MARK: - Alarm takes over audio (DUS-2998)
    /// While true, the session options omit .mixWithOthers (playAndRecordOptions
    /// and playbackOptions), so activating the session interrupts other apps'
    /// audio while the morning wake flow runs. JS flips it through
    /// setAlarmTakesOverAudio. Same resets as alarmSpeakerOnly: written by
    /// setAlarmTakesOverAudio (under engineInitLock, its activation on
    /// engineControlQueue), handed back on engineControlQueue by both teardown
    /// paths and by an interruption, and cleared by setSessionMode, so it can
    /// never outlive the night that set it.
    private var alarmTakesOverAudio = false

    // Dual player nodes for crossfading support
    private var audioPlayerNodeA: AVAudioPlayerNode?
    private var audioPlayerNodeB: AVAudioPlayerNode?
    private var currentPlayerNode: AVAudioPlayerNode?
    private var currentAudioFile: AVAudioFile?

    // Third crossfade player (part of A/B/C rotation)
    private var audioPlayerNodeC: AVAudioPlayerNode?

    // Ambient loop player (dedicated, independent layer - never used for crossfade)
    private var audioPlayerNodeD: AVAudioPlayerNode?
    private var isAmbientLoopPlaying: Bool = false
    private var currentAmbientFile: AVAudioFile?
    // Node D's target volume and ramps (DUS-2094) — see AmbientVolume.swift
    private let ambientVolume = AmbientVolumeController()
    // Main track pause/resume micro-fades (DUS-3349) — see MainTrackFade.swift
    private let mainTrackFade = MainTrackFadeController()
    private var currentLoopingFileURI: String?

    // Track which player is active (for future crossfading)
    private enum ActivePlayer {
        case playerA, playerB, playerC, none
    }
    private var activePlayer: ActivePlayer = .none

    // =============================================================================
    // DISABLED: VAD/Mode System (2025-02-02)
    // Reason: Simplified to fixed-duration recording (90s max) for reliability.
    // The mode system (idle/manual/vad) and silence detection added complexity
    // that caused bugs. Keeping code for potential future use.
    // =============================================================================

    // Fixed-duration recording state (replaces mode system)
    private var fixedDurationTimer: DispatchSourceTimer?
    private var recordingStartTime: Date?
    private var maxRecordingDuration: Double = 90.0  // Default 90 seconds
    /// Silence reading for the app (DUS-2556): speech, not loudness, since
    /// DUS-3437; see SpeechClassifierTracker.swift.
    private let speechClassifier = SpeechClassifierTracker()

    // Crossfade state management
    private var crossfadeTimer: Timer?
    private var isCrossfading: Bool = false

    // Loop playback for overnight recording
    private var shouldLoopPlayback: Bool = false
    private var currentPlaybackURI: String?

    // Seamless looping with crossfade
    private var loopCrossfadeTimer: DispatchSourceTimer?
    private var loopCrossfadeDuration: TimeInterval = 1.0  // 1 second crossfade
    private var isLoopCrossfadeActive: Bool = false
    private var playbackVolume: Float = 1.0  // Track desired playback volume for crossfades

    // Track starting frame offset for getCurrentPosition after seek
    private var startingFrameOffset: AVAudioFramePosition = 0

    // MARK: - Seek serialization & coalescing
    // All player-node mutations from seeks run on this serial queue so two
    // seeks can never thrash the same node concurrently.
    private let playerMutationQueue = DispatchQueue(label: "com.dust.nitrosound.playerMutation")
    private let seekStateLock = NSLock()
    // Incremented synchronously per seekToPlayer call. A queued seek whose
    // generation is stale bails without touching the node (last-wins).
    private var seekGeneration: UInt64 = 0
    // True from seekToPlayer call until the winning seek finishes; makes
    // getCurrentPosition report the optimistic target during the window.
    private var isSeekInFlight: Bool = false
    // In-flight loop-crossfade fade timers. A seek cancels these so a
    // fade-out completion can't stop() the node the seek just rescheduled.
    private var loopFadeTimers: [DispatchSourceTimer] = []

    // Cache last valid position to avoid returning 0 during player state transitions
    private var lastValidPosition: Double = 0.0

    private var playTimer: Timer?

    // Removed recordBackListener - only used with AVAudioRecorder
    private var playBackListener: ((PlayBackType) -> Void)?
    private var playbackEndListener: ((PlaybackEndType) -> Void)?
    private var didEmitPlaybackEnd = false

    private var subscriptionDuration: TimeInterval = 0.06
    private var playbackRate: Double = 1.0 // default 1x

    // Buffer recording properties - removed, now using native file events

    // Speech detection properties
    private var audioAnalyzer: SNAudioStreamAnalyzer?
    private var soundClassifier: SNClassifySoundRequest?
    private var isSpeechActive: Bool = false
    // DISABLED: Silence detection state
    // private var silenceFrameCount: Int = 0
    // private var audioLevelThreshold: Float = -25.0 // COMMENTED OUT - using VAD instead
    private var workerChunkCounter: Int = 0  // Debug counter for worker thread logging
    private var tapCallbackCounter: Int = 0  // Tap callback counter (incremented RT-safely, logged from worker)
    private var lastLoggedTapCount: Int = 0  // Track what we last logged to detect tap activity
    private var tapMonitorTimer: DispatchSourceTimer?  // Logs tap activity periodically (fires on tapControlQueue, not RT)
    private var tapInstallTime: Date?  // When tap was installed (for throttling after 30 minutes)
    private var isTapLoggingThrottled: Bool = false  // Whether we've switched to 15-minute logging intervals

    // DISABLED: VAD properties
    // private var vadManager: VadManager?
    // private var vadStreamState: VadStreamState?
    // private var vadThreshold: Float = 0.10  // 10% confidence - optimized for whisper detection (FluidAudio recommended 0.05-0.15)

    // Audio format conversion (48kHz → 16kHz) lives in `tapPipeline` (TapPipeline.swift).

    // Now Playing Info (lock screen controls)
    private var currentTrackTitle: String = "Hypnos"
    private var currentTrackArtist: String = "Sleep Journey"
    private var currentTrackDuration: Double = 0.0
    private var nowPlayingArtwork: MPMediaItemArtwork?

    // DISABLED: Manual mode silence detection (default 15 seconds at ~14 fps = 210 frames)
    // private var manualSilenceFrameCount: Int = 0
    // private var manualSilenceThreshold: Int = 210  // Configurable, defaults to ~15 seconds at observed 14 fps

    // MARK: - RT-Safe Audio Pipeline (Phase 1: Session Recording)
    // Tap does copy-only to SPSC buffer, worker does all processing
    /// The recorder's ring buffer, formats and converter, replaced as one
    /// immutable object (DUS-3299). Written only on tapControlQueue (installTap
    /// builds a fresh one; a sleep-capture tap reinstall replaces it when the
    /// input format changed, DUS-3366; stopRecorder and full teardown clear
    /// it), always through setTapPipeline. Non-real-time readers take one snapshot per pass
    /// with currentTapPipeline(); a snapshot keeps its pipeline alive, so a swap
    /// can never free a converter or ring in use. The real-time tap never reads
    /// this property: its block captures its own ring at install time.
    private var tapPipeline: TapPipeline?
    private let tapPipelineLock = NSLock()
    /// The ring's overflow count when the current recording started, so the
    /// stop log reports only this recording's drops (the ring is no longer
    /// reset per recording, DUS-3299).
    private var recordingOverflowBaseline: Int = 0
    /// The worker's queue. One queue for the object's whole life, so no caller
    /// can read it half-written (DUS-3305).
    private let processingQueue = DispatchQueue(label: "com.hypnos.audioProcessing", qos: .userInitiated)
    /// Written only on recordingControlQueue.
    private var processingTimer: DispatchSourceTimer?
    /// Written only on recordingControlQueue, inside a processingQueue.sync so
    /// the worker sees each change before its next pass.
    private var isRecordingSession: Bool = false
    /// Serializes recording-session start/stop, the fixed-duration timer and
    /// worker start/stop (DUS-3305). Before this, beginRecording, endRecording
    /// and the duration timer ran on DispatchQueue.global, so two of them could
    /// cancel and release processingTimer at once and crash in stopWorkerIfIdle.
    /// Lock order: commandControlQueue, then recordingControlQueue, then
    /// processingQueue or tapControlQueue. Blocks on processingQueue and
    /// tapControlQueue never sync onto this queue or commandControlQueue, and
    /// the real-time tap never touches any of them.
    private let recordingControlQueue = DispatchQueue(label: "com.hypnos.recordingControl")

    // MARK: - Sleep-Capture Tap Fan-Out (third consumer of the ONE input tap)
    // Sleep-talking capture consumes the same persistent input tap as dream
    // recording and voice commands — never a second AVAudioEngine (see
    // docs/architecture/audio/investigations/voice-command-audio-engine-conflict.md).
    /// RT-read armed flag (C11 atomic — the tap callback must not take Swift
    /// locks). Non-zero while SleepCapture wants tap buffers; cost when
    /// disarmed is one relaxed load + branch.
    private let sleepCaptureFanOutArmed: OpaquePointer = spsc_atomic_i64_create(0)!
    /// Whether the persistent input tap is currently installed on the engine's
    /// input node (by any owner). Maintained at every install/remove site.
    private var isInputTapInstalled: Bool = false
    /// True while the recorder path (startRecorder → installTap) owns the tap.
    /// Sleep-capture disarm may only remove the tap when this is false — the
    /// recorder installs the tap at Start Journey and expects it to survive
    /// until stopRecorder/endEngineSession even while no segment is recording.
    private var tapOwnedByRecorder: Bool = false
    /// True while engine recovery has taken the input tap off because the input's hardware
    /// format changed under it, and has not put it back yet (DUS-4316). On tapControlQueue.
    /// Cleared wherever the tap is removed on purpose, so recovery never revives a tap that
    /// stopRecorder, a sleep-capture disarm or the teardown meant to remove.
    private var inputTapDroppedByRecovery: Bool = false
    /// Serializes every tap install/remove decision and the two ownership
    /// flags above. Recorder start/stop run on global queues while sleep
    /// capture arms/disarms from its own serial queue — without this, a
    /// concurrent stopRecorder could remove the tap in the window between
    /// capture's ensure and its arm (review round 1 #3). Leaf-only: blocks on
    /// this queue never dispatch sync onto any other queue (bridgedLog is
    /// async-to-main).
    private let tapControlQueue = DispatchQueue(label: "com.hypnos.tapControl")
    /// True when sleep capture's ensure hook is the party that STARTED the
    /// engine (a test capture with nothing else running, or an alarm-only
    /// night, where nothing else would have). Cleared on the sleep-capture
    /// release below and on endEngineSession. Guards the disarm-time engine
    /// release so capture never stops an engine someone else started; the
    /// release also leaves a running night's engine alone (DUS-4160).
    private var engineStartedForSleepCapture = false
    /// True from a night's setSessionMode (every night calls it once, before
    /// anything plays, alarm-only nights included) until endEngineSession ends
    /// that night (DUS-4160). The sleep-capture release never stops an engine
    /// while it is true: on an alarm-only night the capture's engine is what
    /// keeps Dust running until the alarm. Written and read on
    /// engineControlQueue.
    private var nightEngineSessionOpen = false

    // Pre-allocated conversion buffer for worker (reused every chunk)
    private var workerConversionBuffer: AVAudioPCMBuffer?

    // MARK: - Live Voice-Command Recognition (single-engine, fed by the worker)
    // SFSpeechRecognizer runs INSIDE this engine, consuming the same 16kHz buffers
    // the worker already produces — no second AVAudioEngine, no microphone conflict.
    // See docs/voice-command-dual-engine-fix-implementation-plan.md.
    private var commandRecognizer: SFSpeechRecognizer?
    private var commandRequest: SFSpeechAudioBufferRecognitionRequest?
    private var commandTask: SFSpeechRecognitionTask?
    /// Which recognition task is current, so a cancelled one cannot restart it.
    private let commandTaskGate = CommandTaskGate()
    private var commandResultCallback: ((String, Bool) -> Void)?
    private var isCommandRecognitionActive: Bool = false
    // Serializes command start/stop/restart so they don't race the worker thread.
    private let commandControlQueue = DispatchQueue(label: "com.hypnos.commandRecognition")
    private var commandRestartWorkItem: DispatchWorkItem?
    /// Wait before a restart: grows while tasks keep failing (DUS-2925).
    /// Touched only on commandControlQueue.
    private var commandRestartBackoff = CommandRestartBackoff()

    // MARK: - Live Journal Dictation (SpeechAnalyzer, iOS 26+)
    // Implementation lives in LiveTranscriber.swift; it runs its OWN small
    // AVAudioEngine beside the expo-audio recorder and never touches this
    // class's overnight engine. Stored type-erased because the class itself
    // is @available(iOS 26).
    private var liveTranscriberStorage: Any?
    private var liveTranscriptionResultCallback: ((String, Bool) -> Void)?
    private var liveTranscriptionErrorCallback: ((String, String) -> Void)?

    // File writing
    private var currentSegmentFile: AVAudioFile?
    private var currentSegmentIsManual: Bool = false
    private var segmentCounter = 0
    private var sessionTimestamp: Int64 = 0  // Unix timestamp for unique filenames across restarts
    private var silenceCounter = 0
    private let silenceThreshold = 25  // ~0.5 second of silence before ending segment
    private var segmentStartTime: Date?  // Track when segment started for duration calculation

    // Output directory for segments
    private var outputDirectory: URL?

    // Files are written to documents/speech_segments/ for JavaScript polling

    // Log callback to bridge Swift logs to JavaScript
    private var logCallback: ((String) -> Void)?

    // Engine lifecycle event callback (route-change recovery outcome — DUS-1714). Distinct
    // from logCallback: only "engineRecoveryFailed" / "engineRecovered" ever fire here.
    private var engineEventCallback: ((String, String) -> Void)?

    // Interruption tracking
    private var currentInterruptionId: String?
    private var interruptionStartTime: Date?

    // Restart-refusal diagnostics (DUS-2819 follow-up). Observation only: what the app and
    // the audio session looked like when iOS refused to start the engine again. All four are
    // read and written under restartDiagnosticsLock (main thread, the interruption
    // notification's thread and engineControlQueue all touch them).
    private let restartDiagnosticsLock = NSLock()
    private var appStateForDiagnostics = "unknown"
    private var lastInterruptionEndedAt: Date?
    private var restartRefusalsSinceInterruption = 0
    private var appStateObservers: [NSObjectProtocol] = []
    /// Refusals after this many since the last interruption are logged but not sent to the
    /// night trail: the recovery retries up to 30 times and each one fails twice.
    private static let restartRefusalTrailLimit = 6

    // Segment callback to notify JavaScript when a new file is written
    private var segmentCallback: ((String, String, Bool, Double) -> Void)?

    // DISABLED: Manual silence timeout callback - notifies JS when 15s of silence detected in manual mode
    // private var manualSilenceCallback: (() -> Void)?

    // Lock screen track navigation callbacks
    private var nextTrackCallback: (() -> Void)?
    private var previousTrackCallback: (() -> Void)?

    // Lock screen pause/play callbacks (to sync UI with lock screen controls)
    private var pauseCallback: (() -> Void)?
    private var playCallback: (() -> Void)?

    // MARK: - Initialization

    override init() {
        super.init()
        ambientVolume.log = { [weak self] message in
            self?.bridgedLog(message)
        }
        mainTrackFade.log = { [weak self] message in
            self?.bridgedLog(message)
        }
        speechClassifier.log = { [weak self] message in
            self?.bridgedLog(message)
        }
        commandTaskGate.log = { [weak self] message in
            self?.bridgedLog(message)
        }
        setupAudioInterruptionHandling()
        setupAppStateTrackingForDiagnostics()
    }

    /// Returns true when this call built (and started) the engine, false when
    /// one was already initialized; decided under engineInitLock (DUS-4160).
    @discardableResult
    private func setupAudioEngine() throws -> Bool {
        // Thread-safe initialization: serialize access to guard check and initialization
        engineInitLock.lock()
        defer { engineInitLock.unlock() }

        guard !audioEngineInitialized else {
            return false
        }

        // Setup the audio session. One mode for the whole setup (DUS-1956),
        // read under engineInitLock; setSessionMode writes it under the same lock.
        let audioSession = AVAudioSession.sharedInstance()
        let mode = sessionMode
        if mode == .playback {
            try configurePlaybackSession(audioSession)
        } else {
            try configurePlayAndRecordSession(audioSession)
        }

        do {
            try audioSession.setActive(true)
        } catch {
            let nsError = error as NSError
            bridgedLog("❌ Session activation failed: \(error.localizedDescription) (code: \(nsError.code))")
            throw RuntimeError.error(withMessage: "Audio session activation failed - app may be suspended. Retry when app wakes: \(error.localizedDescription)")
        }

        // Logged assertion of the category in force (DUS-1956). This library
        // has no XCTest target, so this line is the proof in a simulator or
        // device log: grep "AUDIO SESSION CATEGORY". MISMATCH is a failure.
        let expectedCategory: AVAudioSession.Category = (mode == .playback) ? .playback : .playAndRecord
        let actualCategory = audioSession.category
        bridgedLog("🔈 AUDIO SESSION CATEGORY requested=\(mode.rawValue) actual=\(actualCategory.rawValue) \(actualCategory == expectedCategory ? "OK" : "MISMATCH")")

        // Create engine and player nodes
        audioEngine = AVAudioEngine()
        guard let engine = audioEngine else {
            throw RuntimeError.error(withMessage: "Failed to create audio engine")
        }

        audioPlayerNodeA = AVAudioPlayerNode()
        audioPlayerNodeB = AVAudioPlayerNode()
        audioPlayerNodeC = AVAudioPlayerNode()
        audioPlayerNodeD = AVAudioPlayerNode()  // Dedicated ambient loop player

        guard let playerA = audioPlayerNodeA,
            let playerB = audioPlayerNodeB,
            let playerC = audioPlayerNodeC,
            let playerD = audioPlayerNodeD else {
            throw RuntimeError.error(withMessage: "Failed to create audio engine components")
        }

        engine.attach(playerA)
        engine.attach(playerB)
        engine.attach(playerC)
        engine.attach(playerD)

        let mainMixer = engine.mainMixerNode
        engine.connect(playerA, to: mainMixer, format: nil)
        engine.connect(playerB, to: mainMixer, format: nil)
        engine.connect(playerC, to: mainMixer, format: nil)
        engine.connect(playerD, to: mainMixer, format: nil)

        // Initialize input node (required for .playAndRecord). Never on a
        // playback session: creating the input node is what opens the mic.
        if mode == .playAndRecord {
            let _ = engine.inputNode
        }

        do {
            // Through the ObjC exception boundary, not a bare `try engine.start()`: with no
            // microphone format (0 Hz, 0 channels) on a play-and-record graph, start raises
            // an NSException that Swift cannot catch and the app aborts (DUS-4019). Caught,
            // it lands in the catch below like any other start failure.
            try ObjCExceptionCatcher.start(engine)
            audioEngineInitialized = true
            // A fresh engine has a fresh graph — any stale failure flag from a torn-down
            // engine must not leak forward (review finding, DUS-1714).
            engineControlQueue.sync { engineGeneration += 1; engineRecoveryFailed = false }

            // Log hardware sample rate. A playback session has no input node,
            // so it logs the output side and names its mode (DUS-1956).
            if mode == .playback {
                let outputFormat = engine.outputNode.outputFormat(forBus: 0)
                bridgedLog("🟦🟦🟦  AUDIO ENGINE: PLAYBACK MODE (no input)  🟦🟦🟦")
                bridgedLog("📊 Hardware: \(Int(outputFormat.sampleRate))Hz, \(outputFormat.channelCount) channel(s) out")
            } else {
                let inputFormat = engine.inputNode.outputFormat(forBus: 0)
                let hwSampleRate = inputFormat.sampleRate
                let hwChannels = inputFormat.channelCount
                bridgedLog("🟩🟩🟩  🎙️ AUDIO ENGINE: PLAY+RECORD MODE 🎙️  🟩🟩🟩")
                bridgedLog("📊 Hardware: \(Int(hwSampleRate))Hz, \(hwChannels) channel(s)")
            }
            // Clean baseline: engine is now RUNNING, so in/out/mixer report their real
            // settled formats (not the 44.1kHz default an unconnected mixer reports).
            // This is the reference point to compare every later route-change snapshot against.
            logStateSnapshot(context: "engine-setup-complete")
        } catch {
            let nsError = error as NSError
            bridgedLog("❌ Engine start failed: \(error.localizedDescription) (code: \(nsError.code))")
            audioEngineInitialized = false
            throw error
        }
        return true
    }

    /// Today's session, unchanged (DUS-1956 moved these lines here verbatim):
    /// .playAndRecord for the overnight tap, output to A2DP buds, input pinned
    /// to the built-in mic. See the comments inside for why each line exists.
    private func configurePlayAndRecordSession(_ audioSession: AVAudioSession) throws {
        // Output routing: .allowBluetoothA2DP lets .playAndRecord route output to A2DP
        // buds (AirPods, Ozlo). We deliberately DO NOT set .allowBluetooth (HFP). HFP
        // forces a Bluetooth headset into the low-rate bidirectional voice profile
        // (~24kHz) so iOS can use the bud's mic — and that mic-driven downgrade is the
        // root of the route-change engine death: the input node binds to 24kHz (AirPods
        // HFP) and then can't reconcile to 48kHz when the route flips to the iPhone
        // speaker, killing the engine with -10868 and never recovering in place.
        // (See docs/bluetooth-killing-engine.md — full investigation, instances 1–6.)
        // Dropping HFP keeps buds in A2DP (high-rate output only), and we take INPUT
        // from the built-in mic instead (pinned below). Sleep buds have no usable mic
        // and AirPods' mic is unhelpful at sleep, so we lose nothing.
        // DUS-2238: the options (with or without A2DP) come from playAndRecordOptions.
        try setPlayAndRecordCategory(audioSession)
        if audioSession.maximumInputNumberOfChannels >= 1 {
            try? audioSession.setPreferredInputNumberOfChannels(1)
        }
        try audioSession.setPreferredIOBufferDuration(0.0232)

        // Pin INPUT to the built-in mic. This is the fix for the route-change engine
        // death: the input node binds to one device/format at setup and AVAudioEngine
        // does NOT re-read the input hardware in place (Apple-documented; recreating the
        // engine is the only in-place refresh, and that crashes playback — see the doc).
        // By pinning to the built-in mic, the input never changes when buds connect/
        // disconnect, so the tap stays valid and only the OUTPUT side needs re-stamping
        // on a route change. Must be set while the category is .playAndRecord.
        if let inputs = audioSession.availableInputs,
           let builtInMic = inputs.first(where: { $0.portType == .builtInMic }) {
            do {
                try audioSession.setPreferredInput(builtInMic)
                bridgedLog("🎙️ Pinned input to built-in mic")
            } catch {
                bridgedLog("⚠️ setPreferredInput(builtInMic) failed: \(error.localizedDescription)")
            }
        } else {
            bridgedLog("⚠️ Built-in mic not found in availableInputs — input not pinned")
        }
    }

    /// The .playAndRecord options (DUS-2238). While the alarm is pinned to the
    /// speaker, A2DP outputs are not offered as routes at all (Apple: clearing
    /// the option removes paired A2DP devices from the available outputs).
    /// .defaultToSpeaker stays in every case, or output falls to the earpiece.
    private func playAndRecordOptions() -> AVAudioSession.CategoryOptions {
        var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker]
        // DUS-2998: the one place .mixWithOthers leaves the play-and-record options.
        if !alarmTakesOverAudio {
            options.insert(.mixWithOthers)
        }
        if !alarmSpeakerOnly {
            options.insert(.allowBluetoothA2DP)
        }
        return options
    }

    /// The .playback options (DUS-1956): today's .mixWithOthers, dropped only
    /// while the alarm takes over audio (DUS-2998).
    private func playbackOptions() -> AVAudioSession.CategoryOptions {
        alarmTakesOverAudio ? [] : [.mixWithOthers]
    }

    /// DUS-2998: the teardown paths call this just before they deactivate, and
    /// an interruption calls it when it begins. The
    /// options outlive the session's activation, so without it the next user of
    /// the shared session (dictation joining the existing category) would start
    /// non-mixable and interrupt other apps' audio. Category options only, and
    /// only while the takeover is on; the deactivation that follows (with
    /// notifyOthersOnDeactivation) lets the interrupted app resume.
    private func handBackAlarmTakeover(_ audioSession: AVAudioSession) {
        guard alarmTakesOverAudio else { return }
        alarmTakesOverAudio = false
        do {
            try setCategoryForSessionMode(audioSession)
            bridgedLog("🔊 ALARM TAKEOVER handed back (teardown or interruption): mixWithOthers=\(audioSession.categoryOptions.contains(.mixWithOthers))")
        } catch {
            bridgedLog("⚠️ ALARM TAKEOVER: restoring today's options failed: \(error.localizedDescription)")
        }
    }

    /// The category of the current session mode with its current options, and
    /// nothing else (DUS-2998): no mode change, no input pin, no buffer duration.
    private func setCategoryForSessionMode(_ audioSession: AVAudioSession) throws {
        if sessionMode == .playback {
            try audioSession.setCategory(.playback, mode: .default, options: playbackOptions())
        } else {
            try setPlayAndRecordCategory(audioSession)
        }
    }

    /// Sets the .playAndRecord category with playAndRecordOptions and nothing
    /// else (DUS-2238). The only session call setAlarmSpeakerOnly makes.
    private func setPlayAndRecordCategory(_ audioSession: AVAudioSession) throws {
        try audioSession.setCategory(.playAndRecord, mode: .default, options: playAndRecordOptions())
    }

    /// Playback-only night (DUS-1956): no input at all, so iOS shows no orange
    /// microphone indicator and Bluetooth buds stay on the stereo A2DP route.
    /// .playback reaches A2DP by itself; .defaultToSpeaker and
    /// .allowBluetoothA2DP only apply to .playAndRecord (.defaultToSpeaker is
    /// an error with any other category). No preferred input channels and no
    /// built-in-mic pin: both are input settings.
    private func configurePlaybackSession(_ audioSession: AVAudioSession) throws {
        try audioSession.setCategory(.playback, mode: .default, options: playbackOptions())
        try audioSession.setPreferredIOBufferDuration(0.0232)
        bridgedLog("🔈 Playback session: no input, input not pinned")
    }

    // MARK: - Engine Lifecycle

    /// Retries the route-change recovery (through the ObjC exception boundary) if the last
    /// attempt failed, then falls back to the plain restart. Callers must NOT already be on
    /// engineControlQueue (see the precondition below) — today the only caller is startPlayer's
    /// diagnostic branch, which runs on DispatchQueue.global (DUS-1714).
    private func ensureEngineRunning() throws {
        dispatchPrecondition(condition: .notOnQueue(engineControlQueue))
        guard let engine = audioEngine else {
            throw RuntimeError.error(withMessage: "Audio engine not initialized")
        }

        // Attempt the guarded reconnect whenever the engine isn't running — not only on a
        // *repeat* failure. The common case (a route change stopped it and recovery hasn't run
        // yet) must go through recoverEngineLocked too, or it falls straight through to the
        // bare restartAudioEngine() below and never re-stamps the graph (review finding,
        // DUS-1714). recoverEngineLocked itself no-ops if the engine turns out to already be
        // running by the time it's dequeued.
        if engineRecoveryFailed || !engine.isRunning {
            engineControlQueue.sync { self.recoverEngineLocked(generation: self.engineGeneration) }
        }

        if engineRecoveryFailed {
            bridgedLog("⚠️ ENGINE: recovery retry still failed, falling back to restartAudioEngine()")
            try restartAudioEngine()
        } else if !engine.isRunning {
            bridgedLog("⚠️ ENGINE: Restarting stopped engine")
            try restartAudioEngine()
        }

        // DUS-4316: a fallback restart that worked runs without the input tap recovery took off.
        // No-op unless recovery took it off and it is still off.
        if sessionMode == .playAndRecord, engine.isRunning {
            engineControlQueue.sync { self.reinstallInputTapAfterRecovery(engine) }
        }
    }

    /// The recovery body — reconnects the player→mixer graph at the current hardware format and
    /// restarts the engine, through an ObjC exception boundary. MUST only run while already on
    /// engineControlQueue: there is no lock inside this function, the queue IS the lock. Called
    /// from recoverEngineAfterConfigChange's `.async` (notification path) and from
    /// ensureEngineRunning's `.sync` (retry-before-play path).
    private func recoverEngineLocked(generation: Int) {
        guard generation == engineGeneration else {
            bridgedLog("   ↳ recovery skip: stale generation (\(generation) != \(engineGeneration))")
            return
        }
        guard !teardownInFlight else {
            bridgedLog("   ↳ recovery skip: teardown in flight")
            return
        }
        guard audioEngineInitialized, let engine = audioEngine else {
            bridgedLog("   ↳ recovery skip: engine not initialized")
            return
        }
        // A prior attempt that failed mid-reconnect can leave the engine running again (started
        // by some other path, e.g. the sleep-capture keep-alive) with a still-dangling player
        // node — engineRecoveryFailed being true is the signal that "running" doesn't mean
        // "healthy" here, so the repair must run anyway (review finding, DUS-1714).
        // ObjCExceptionCatcher.reconnectPlayers stops the engine first when needed.
        guard !engine.isRunning || engineRecoveryFailed else {
            bridgedLog("   ↳ recovery skip: engine already running, no known failure")
            return
        }
        // A playback session has no input node; probe the output side instead.
        // Reading engine.inputNode would create one (DUS-1956), and this guard
        // would then skip every recovery on a playback night.
        if sessionMode == .playback {
            guard engine.outputNode.outputFormat(forBus: 0).sampleRate > 0 else {
                bridgedLog("   ↳ recovery skip: no output format (playback session)")
                return
            }
        } else {
            guard engine.inputNode.outputFormat(forBus: 0).sampleRate > 0 else {
                bridgedLog("   ↳ recovery skip: no input format")
                return
            }
        }

        // DUS-4316: on a play-and-record night the input tap holds the input node at the format
        // it was installed with. When the hardware input format changes (headphones connect or
        // disconnect, another output takes over), the engine cannot start against that tap
        // (-10868, format not supported) and every recovery fails. Take it off first; it goes
        // back at the new format once the engine runs (reinstallInputTapAfterRecovery).
        if sessionMode == .playAndRecord {
            dropInputTapIfFormatChanged(engine)
        }

        let players = [audioPlayerNodeA, audioPlayerNodeB, audioPlayerNodeC, audioPlayerNodeD].compactMap { $0 }
        // The entire reconnect/prepare/start sequence runs in pure Objective-C
        // (ObjCExceptionCatcher.reconnectPlayers(_:engine:)) — an ObjC exception raised by
        // AVFoundation is NOT safely catchable by an @try/@catch wrapping a Swift closure, at
        // any nesting depth (confirmed by three live crash reproductions building this ticket:
        // a two-layer Swift wrapper and a one-layer direct closure both trapped identically to
        // the production crash, EXC_BREAKPOINT, this exists to fix). Zero Swift frames between
        // the @try and the risky calls is the only shape that actually works.
        do {
            try ObjCExceptionCatcher.reconnectPlayers(players, engine: engine)
            engineRecoveryFailed = false
            if sessionMode == .playAndRecord {
                reinstallInputTapAfterRecovery(engine)
            }
            let mixHz = Int(engine.mainMixerNode.outputFormat(forBus: 0).sampleRate)
            let inHz = inputSampleRateForLog(engine)
            bridgedLog("   ↳ ✅ recovery succeeded — mixer=\(mixHz)Hz input=\(inHz)Hz")
            noteRestartSucceeded()
            emitEngineEvent("engineRecovered", "mixer=\(mixHz)Hz input=\(inHz)Hz")
        } catch {
            engineRecoveryFailed = true
            let ns = error as NSError
            let reason = "\(ns.domain) code=\(ns.code): \(ns.localizedDescription)"
            bridgedLog("   ↳ ❌ recovery FAILED — \(reason)")
            emitEngineEvent("engineRecoveryFailed", reason)
            noteRestartRefused(site: "recover", error: ns)
        }
    }

    /// Takes the input tap off when the input's hardware format no longer matches the format the
    /// tap holds the input node at (DUS-4316). Runs on engineControlQueue, inside
    /// recoverEngineLocked; it takes tapControlQueue, and no code waits on engineControlQueue
    /// while holding tapControlQueue, so the nesting cannot deadlock. A matching format leaves
    /// the tap alone, as before.
    private func dropInputTapIfFormatChanged(_ engine: AVAudioEngine) {
        let input = engine.inputNode
        let hardware = input.inputFormat(forBus: 0)
        let tapSide = input.outputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0,
              hardware.sampleRate != tapSide.sampleRate || hardware.channelCount != tapSide.channelCount else {
            return
        }
        tapControlQueue.sync {
            guard isInputTapInstalled else { return }
            do {
                try ObjCExceptionCatcher.removeTap(on: input, bus: 0)
                isInputTapInstalled = false
                inputTapDroppedByRecovery = true
                bridgedLog("   ↳ 🎙️ input format changed \(Int(tapSide.sampleRate))Hz/\(tapSide.channelCount)ch → \(Int(hardware.sampleRate))Hz/\(hardware.channelCount)ch: tap taken off for the restart")
            } catch {
                bridgedLog("   ↳ ⚠️ could not take the stale input tap off: \(error.localizedDescription)")
            }
        }
    }

    /// Puts the tap dropInputTapIfFormatChanged took off back on, at the format the input has now,
    /// with a recorder pipeline rebuilt for it (the DUS-3366 reinstall path). Runs on
    /// engineControlQueue after a successful restart. Skips when nothing was taken off or another
    /// path already put a tap back. A failure goes to the night trail (`inputTapReinstallFailed`).
    private func reinstallInputTapAfterRecovery(_ engine: AVAudioEngine) {
        var reinstalledFormat: AVAudioFormat?
        tapControlQueue.sync {
            guard inputTapDroppedByRecovery else { return }
            inputTapDroppedByRecovery = false
            guard !isInputTapInstalled else { return }
            // Only for a consumer that still wants the input; otherwise the microphone would come
            // back on for nothing.
            guard tapOwnedByRecorder || spsc_load_acquire_i64(sleepCaptureFanOutArmed) != 0 || isCommandRecognitionActive else {
                bridgedLog("   ↳ input tap not reinstalled: nothing uses it any more")
                return
            }
            // The hardware side, not outputFormat: after the restart the input node's output side
            // can still report the old rate, and installTap requires the hardware rate
            // ("format.sampleRate == inputHWFormat.sampleRate", seen in the simulator).
            let input = engine.inputNode
            let format = input.inputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                bridgedLog("   ↳ ❌ input tap not reinstalled: no input format")
                emitEngineEvent("inputTapReinstallFailed", "reason=no_input_format")
                return
            }
            let reinstall = resolveTapReinstall(format: format)
            do {
                try ObjCExceptionCatcher.installTap(
                    on: input,
                    bus: 0,
                    bufferSize: 1024,
                    format: format,
                    block: makeInputTapBlock(ring: reinstall.pipeline?.ring),
                    removeFirst: false
                )
                isInputTapInstalled = true
                publishTapReinstall(reinstall)
                reinstalledFormat = format
                bridgedLog("   ↳ 🎙️🟠 TAP REINSTALLED after recovery at \(Int(format.sampleRate))Hz/\(format.channelCount)ch")
                emitEngineEvent("inputTapReinstalled", "input=\(Int(format.sampleRate))Hz")
            } catch {
                let ns = error as NSError
                bridgedLog("   ↳ ❌ input tap reinstall after recovery failed: \(ns.localizedDescription)")
                emitEngineEvent("inputTapReinstallFailed", "\(ns.domain) code=\(ns.code)")
            }
        }
        // Sleep capture (a third consumer of this tap) built its converter for the old rate.
        // Async on its own queue, so nothing here waits on it.
        if let reinstalledFormat {
            SleepCapture.shared.inputFormatChanged(to: reinstalledFormat)
        }
    }

    /// Async wrapper for the notification-handler call site (an arbitrary AVAudioEngine worker
    /// thread, never engineControlQueue).
    private func recoverEngineAfterConfigChange(generation: Int) {
        engineControlQueue.async { [weak self] in
            self?.recoverEngineLocked(generation: generation)
        }
    }

    private func restartAudioEngine() throws {
        guard let engine = audioEngine else {
            bridgedLog("❌ Cannot restart engine - engine is nil")
            throw RuntimeError.error(withMessage: "No engine to restart")
        }

        bridgedLog("🔧 Restarting audio engine (no reassertions)...")

        if !engine.isRunning {
            do {
                // Through the ObjC exception boundary (DUS-4019): recoverEngineLocked skips
                // when the input has no format ("recovery skip: no input format"), and this
                // fallback then starts the same graph; a bare `try engine.start()` aborted the
                // app on the NSException that start raises there.
                try ObjCExceptionCatcher.start(engine)
                bridgedLog("✅ Audio engine restarted")
                noteRestartSucceeded()
            } catch {
                let nsError = error as NSError
                bridgedLog("❌ Engine restart failed: \(error.localizedDescription) (code: \(nsError.code))")
                noteRestartRefused(site: "restart", error: nsError)
                throw error
            }
        } else {
            bridgedLog("✅ Audio engine already running")
        }
    }

    // MARK: - Restart-refusal diagnostics (DUS-2819 follow-up)

    /// Caches the app's state for the diagnostics below: UIApplication.applicationState may
    /// only be read on the main thread, and a refusal is logged from whichever thread tried
    /// the restart. Idempotent.
    private func setupAppStateTrackingForDiagnostics() {
        restartDiagnosticsLock.lock()
        let alreadyObserving = !appStateObservers.isEmpty
        restartDiagnosticsLock.unlock()
        guard !alreadyObserving else { return }

        let center = NotificationCenter.default
        let states: [(Notification.Name, String)] = [
            (UIApplication.didBecomeActiveNotification, "active"),
            (UIApplication.willResignActiveNotification, "inactive"),
            (UIApplication.didEnterBackgroundNotification, "background"),
            (UIApplication.willEnterForegroundNotification, "inactive"),
        ]
        var observers: [NSObjectProtocol] = []
        for (name, state) in states {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.setAppStateForDiagnostics(state)
            })
        }
        restartDiagnosticsLock.lock()
        appStateObservers = observers
        restartDiagnosticsLock.unlock()

        DispatchQueue.main.async { [weak self] in
            let state: String
            switch UIApplication.shared.applicationState {
            case .active: state = "active"
            case .inactive: state = "inactive"
            case .background: state = "background"
            @unknown default: state = "unknown"
            }
            self?.setAppStateForDiagnostics(state)
        }
    }

    private func setAppStateForDiagnostics(_ state: String) {
        restartDiagnosticsLock.lock()
        appStateForDiagnostics = state
        restartDiagnosticsLock.unlock()
    }

    /// What the app and the audio session look like right now, as `key=value;` pairs. Read-only:
    /// nothing here activates, configures or touches the session or the engine.
    /// - `app`: active / inactive / background, as last reported to the app.
    /// - `other_audio`: AVAudioSession.isOtherAudioPlaying (any other audio, ambient included).
    /// - `silence_hint`: secondaryAudioShouldBeSilencedHint (another app's nonmixable session plays).
    /// - `options`: the category options' raw value (mixWithOthers 1, allowBluetoothA2DP 32,
    ///   defaultToSpeaker 8).
    /// - `since_end_ms`: since the last interruption ended, -1 when none has. `interrupted`:
    ///   an interruption is open right now.
    private func sessionContextForDiagnostics() -> String {
        let session = AVAudioSession.sharedInstance()
        restartDiagnosticsLock.lock()
        let app = appStateForDiagnostics
        let endedAt = lastInterruptionEndedAt
        restartDiagnosticsLock.unlock()
        let sinceEndMs = endedAt.map { Int((Date().timeIntervalSince($0) * 1000).rounded()) } ?? -1
        let category = session.category.rawValue.replacingOccurrences(of: "AVAudioSessionCategory", with: "")
        let mode = session.mode.rawValue.replacingOccurrences(of: "AVAudioSessionMode", with: "")
        let routeIn = session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ",")
        let routeOut = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        return [
            "app=\(app)",
            "other_audio=\(session.isOtherAudioPlaying)",
            "silence_hint=\(session.secondaryAudioShouldBeSilencedHint)",
            "category=\(category)",
            "options=\(session.categoryOptions.rawValue)",
            "mode=\(mode)",
            "input_available=\(session.isInputAvailable)",
            "inputs=\(session.availableInputs?.count ?? 0)",
            "route_in=\(routeIn.isEmpty ? "none" : routeIn)",
            "route_out=\(routeOut.isEmpty ? "none" : routeOut)",
            "interrupted=\(interruptionStartTime != nil)",
            "since_end_ms=\(sinceEndMs)",
        ].joined(separator: ";")
    }

    /// iOS refused to start the engine: log what the session looked like, and send the first
    /// few refusals after an interruption to the night trail (`engine_event engineRestartRefused`).
    /// `site` is `recover` (the guarded reconnect) or `restart` (the engine start in restartAudioEngine).
    private func noteRestartRefused(site: String, error: NSError) {
        restartDiagnosticsLock.lock()
        restartRefusalsSinceInterruption += 1
        let attempt = restartRefusalsSinceInterruption
        restartDiagnosticsLock.unlock()
        let detail = "site=\(site);attempt=\(attempt);code=\(error.code);\(sessionContextForDiagnostics())"
        bridgedLog("   ↳ 🔎 restart refused: \(detail)")
        if attempt <= HybridSound.restartRefusalTrailLimit {
            emitEngineEvent("engineRestartRefused", detail)
        }
    }

    /// The engine runs again: the next refusal starts a new count.
    private func noteRestartSucceeded() {
        restartDiagnosticsLock.lock()
        restartRefusalsSinceInterruption = 0
        restartDiagnosticsLock.unlock()
    }

    // MARK: - Audio Interruption Handling

    private func formattedTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter.string(from: Date())
    }

    private func setupAudioInterruptionHandling() {
        // Handle audio interruptions (phone calls, other apps, etc.)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioInterruption),
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance()
        )

        // Handle audio engine configuration changes (route changes, hardware changes, etc.)
        // This notification fires AFTER interruptionNotification when hardware config changes
        // Note: Using nil for object since audioEngine may not exist yet at init() time
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleEngineConfigurationChange),
            name: .AVAudioEngineConfigurationChange,
            object: nil
        )

        // Diagnostic-only: log a state snapshot on every route change (headphones
        // plug/unplug, AirPlay, Bluetooth switch). Crucial for triaging
        // "audio stopped suddenly" reports where the user changed output mid-play
        // (DUS-41 / DUS-37) — pairs with the existing interruption snapshots.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance()
        )

        // Diagnostic-only: media services reset means iOS killed and restarted
        // the audio subsystem (rare but fatal — all session/category state is
        // lost). Capture it so we know whether silent-audio reports correlate
        // with a reset event.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMediaServicesReset),
            name: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance()
        )
    }

    @objc private func handleRouteChange(notification: Notification) {
        let timestamp = formattedTimestamp()

        // Decode reason (which audio-routing event triggered this)
        var reasonString = "unknown"
        var routeChangeReason: AVAudioSession.RouteChangeReason?
        if let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
           let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) {
            routeChangeReason = reason
            switch reason {
            case .unknown:                      reasonString = "unknown"
            case .newDeviceAvailable:           reasonString = "newDeviceAvailable (e.g. headphones plugged in)"
            case .oldDeviceUnavailable:         reasonString = "oldDeviceUnavailable (e.g. headphones unplugged)"
            case .categoryChange:               reasonString = "categoryChange"
            case .override:                     reasonString = "override"
            case .wakeFromSleep:                reasonString = "wakeFromSleep"
            case .noSuitableRouteForCategory:   reasonString = "noSuitableRouteForCategory"
            case .routeConfigurationChange:     reasonString = "routeConfigurationChange"
            @unknown default:                   reasonString = "unknown (\(reasonValue))"
            }
        }

        // Decode the previous route from the notification payload so we can see the
        // before → after transition in a single line (the missing piece for triaging
        // "engine died on Bluetooth disconnect" reports).
        var prevOut = "unknown"
        var prevIn = "unknown"
        let previousRoute = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
        if let prev = previousRoute {
            prevOut = prev.outputs.map { $0.portName }.joined(separator: ", ")
            prevIn = prev.inputs.map { $0.portName }.joined(separator: ", ")
        }
        let session = AVAudioSession.sharedInstance()
        let newOut = session.currentRoute.outputs.map { $0.portName }.joined(separator: ", ")
        let newIn = session.currentRoute.inputs.map { $0.portName }.joined(separator: ", ")
        let newRate = Int(session.sampleRate)

        bridgedLog("")
        bridgedLog("🎧 ═══ AUDIO ROUTE CHANGE ═══════════════════")
        bridgedLog("   time     \(timestamp)")
        bridgedLog("   reason   \(reasonString)")
        bridgedLog("   before   out=[\(prevOut)]   in=[\(prevIn)]")
        bridgedLog("   after    out=[\(newOut)]   in=[\(newIn)]  @ \(newRate)Hz")
        bridgedLog("   engine   running=\(audioEngine?.isRunning ?? false)   initialized=\(audioEngineInitialized)")
        logStateSnapshot(context: "route-change")

        // DUS-3075: headphones went away (AirPods out of the ear or out of battery, a cable
        // pulled) and iOS fell back to a route with no headphones, so the sound now plays out
        // loud. Report it; JS decides what to quiet (the night mutes, a meditation pauses, an
        // alarm keeps ringing). Port types, not names: the names carry the owner's name.
        if routeChangeReason == .oldDeviceUnavailable,
           let prev = previousRoute,
           prev.outputs.contains(where: { Self.isHeadphonesPort($0.portType) }),
           !session.currentRoute.outputs.contains(where: { Self.isHeadphonesPort($0.portType) }) {
            let fromTypes = prev.outputs.map { $0.portType.rawValue }.joined(separator: ",")
            let toTypes = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
            bridgedLog("   🎧 headphones disconnected → reporting to JS")
            emitEngineEvent("headphonesDisconnected", "from=\(fromTypes);to=\(toTypes)")
        } else {
            // DUS-1799: every other route change goes to the night trail too. Forwarding
            // only: nothing here reacts to it.
            emitEngineEvent(RouteChangeEvent.name, RouteChangeEvent.detail(
                reason: routeChangeReason,
                rawReason: notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                from: previousRoute,
                to: session.currentRoute
            ))
        }
    }

    /// Outputs that only the wearer hears: wired headphones and Bluetooth audio.
    private static func isHeadphonesPort(_ portType: AVAudioSession.Port) -> Bool {
        switch portType {
        case .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE:
            return true
        default:
            return false
        }
    }

    @objc private func handleMediaServicesReset(notification: Notification) {
        let timestamp = formattedTimestamp()

        bridgedLog("╔════════════════════════════════════════════════════════════════╗")
        bridgedLog("║  💥 MEDIA SERVICES RESET                                       ║")
        bridgedLog("╠════════════════════════════════════════════════════════════════╣")
        bridgedLog("║  Time:    \(timestamp)")
        bridgedLog("║  Impact:  Session/category state lost; audio handles invalid.")
        bridgedLog("╚════════════════════════════════════════════════════════════════╝")
        logStateSnapshot(context: "media-services-reset")
        // DUS-1799: a reset ends the night's audio, so the night trail needs it. Forwarding only.
        emitEngineEvent("mediaServicesReset", "at_ms=\(Int64(Date().timeIntervalSince1970 * 1000))")
    }

    @objc private func handleEngineConfigurationChange(notification: Notification) {
        let timestamp = formattedTimestamp()

        // Get engine state
        let engineRunning = audioEngine?.isRunning ?? false
        let engineInitialized = audioEngineInitialized

        bridgedLog("")
        bridgedLog("⚙️ ═══ ENGINE CONFIG CHANGE ═══════════════════")
        bridgedLog("   time     \(timestamp)")
        bridgedLog("   engine   running=\(engineRunning)   initialized=\(engineInitialized)")
        logStateSnapshot(context: "engine-config-change")

        // Only recover if we're in an active session and the engine stopped
        guard engineInitialized, let engine = audioEngine, !engine.isRunning else {
            if !engineInitialized {
                bridgedLog("   ↳ engine not initialized yet — no recovery needed")
            } else if audioEngine?.isRunning == true {
                bridgedLog("   ↳ engine still running — iOS did not stop it for this event")
            }
            return
        }

        bridgedLog("")
        bridgedLog("🔧 ─── RECOVERY: engine stopped, scheduling recovery on engineControlQueue ───")

        // Output-side recovery ONLY. With the input pinned to the built-in mic (see
        // setupAudioEngine), the input never changes when buds connect/disconnect, so the
        // input node + tap stay valid and need no surgery. Only the OUTPUT changed (e.g.
        // AirPods → speaker), so we re-stamp the player→mixer connections at the current
        // hardware format and restart. This is the proven fix — full investigation and
        // why every input-recovery approach was rejected is in docs/bluetooth-killing-engine.md.
        //
        // The actual graph mutation + restart happens in recoverEngineLocked, serialized on
        // engineControlQueue against the two teardown paths and wrapped in an ObjC exception
        // boundary (DUS-1714 — this used to run inline here with no boundary and no
        // serialization, and could trap the process: Sentry DUST-APP-QV). `gen` is captured
        // now, synchronously, on this notification-delivery thread.
        let gen = engineGeneration
        recoverEngineAfterConfigChange(generation: gen)
        bridgedLog("───────────────────────────────────────────────")
    }

    @objc private func handleAudioInterruption(notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            bridgedLog("⚠️ [\(formattedTimestamp())] Audio interruption notification missing required keys")
            return
        }

        // Extract interruption reason (iOS 14.5+)
        var reasonString = "unknown"
        // The same reason as a stable token for the JS trail step (never the prose above).
        var reasonCode = "unknown"
        if #available(iOS 14.5, *) {
            if let reasonValue = userInfo[AVAudioSessionInterruptionReasonKey] as? UInt,
               let reason = AVAudioSession.InterruptionReason(rawValue: reasonValue) {
                switch reason {
                case .default:
                    reasonString = "default (another audio session)"
                    reasonCode = "other_session"
                case .appWasSuspended:
                    reasonString = "app was suspended by system"
                    reasonCode = "app_suspended"
                case .builtInMicMuted:
                    reasonString = "built-in mic muted (iPad)"
                    reasonCode = "mic_muted"
                @unknown default:
                    reasonString = "unknown (\(reasonValue))"
                    reasonCode = "unknown"
                }
            }
        }

        let timestamp = formattedTimestamp()
        // Wall-clock ms for the JS trail step: the engine event hops the main queue and the JS
        // thread, so the receive time can land after the audible check this interruption explains.
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000).rounded())

        if type == .began {
            // Generate new interruption ID and record start time
            currentInterruptionId = String(UUID().uuidString.prefix(8)).lowercased()
            interruptionStartTime = Date()
            restartDiagnosticsLock.lock()
            restartRefusalsSinceInterruption = 0
            restartDiagnosticsLock.unlock()

            bridgedLog("╔════════════════════════════════════════════════════════════════╗")
            bridgedLog("║  🔇 AUDIO INTERRUPTION BEGAN                                   ║")
            bridgedLog("╠════════════════════════════════════════════════════════════════╣")
            bridgedLog("║  ID:        \(currentInterruptionId ?? "n/a")")
            bridgedLog("║  Time:      \(timestamp)")
            bridgedLog("║  Reason:    \(reasonString)")
            bridgedLog("╚════════════════════════════════════════════════════════════════╝")
            logStateSnapshot(context: "interruption-began")
            // Night outcome evidence: JS records this as the `audio_interrupted` trail step, so
            // a ring that another session cut off at the alarm minute is classified, not guessed.
            emitEngineEvent("audioInterruptionBegan", "reason=\(reasonCode);at_ms=\(nowMs)")
            // DUS-2998 (review finding): something else now holds the speaker. Mix
            // again before anything re-activates the session, so the recovery
            // (and a background restart) asks for today's mixable session, which
            // iOS allows, and is not refused as a non-mixable one. The next ring
            // takes over again. Same queue as the teardown resets.
            engineControlQueue.async { [weak self] in
                self?.handBackAlarmTakeover(AVAudioSession.sharedInstance())
            }

        } else if type == .ended {
            let shouldResume = (userInfo[AVAudioSessionInterruptionOptionKey] as? UInt) == AVAudioSession.InterruptionOptions.shouldResume.rawValue

            // Calculate duration
            var durationString = "unknown"
            var durationMs = -1
            if let startTime = interruptionStartTime {
                let duration = Date().timeIntervalSince(startTime)
                durationString = String(format: "%.2fs", duration)
                durationMs = Int((duration * 1000).rounded())
            }

            bridgedLog("╔════════════════════════════════════════════════════════════════╗")
            bridgedLog("║  🔊 AUDIO INTERRUPTION ENDED                                   ║")
            bridgedLog("╠════════════════════════════════════════════════════════════════╣")
            bridgedLog("║  ID:            \(currentInterruptionId ?? "n/a")")
            bridgedLog("║  Time:          \(timestamp)")
            bridgedLog("║  Duration:      \(durationString)")
            bridgedLog("║  Reason:        \(reasonString)")
            bridgedLog("║  Should Resume: \(shouldResume)")
            bridgedLog("╚════════════════════════════════════════════════════════════════╝")
            logStateSnapshot(context: "interruption-ended")
            restartDiagnosticsLock.lock()
            lastInterruptionEndedAt = Date()
            restartRefusalsSinceInterruption = 0
            restartDiagnosticsLock.unlock()
            // Logged on every end, so a restart that works can be read beside one that is refused.
            bridgedLog("   ↳ 🔎 session at interruption end: \(sessionContextForDiagnostics())")
            // Night outcome evidence: the `audio_interruption_ended` trail step. The duration is how
            // long the other session held the speaker (an AlarmKit alert, a call, a Clock alarm).
            // iOS sends the reason only with `began`, so the ended event carries none.
            emitEngineEvent(
                "audioInterruptionEnded",
                "duration_ms=\(durationMs);should_resume=\(shouldResume);at_ms=\(nowMs)"
            )

            // Attempt engine restart if shouldResume is true. Routes through
            // ensureEngineRunning() — the shared repair-or-start entry point (DUS-1714 review) —
            // rather than a bare engine.start(), so a graph a prior route-change recovery left
            // partially reconnected gets repaired here too, not just skipped.
            if audioEngineInitialized, let engine = audioEngine, !engine.isRunning || engineRecoveryFailed {
                if shouldResume {
                    bridgedLog("🔄 shouldResume=true, attempting ensureEngineRunning()...")
                    do {
                        try ensureEngineRunning()
                        bridgedLog("✅ Engine restarted after interruption (running=\(engine.isRunning))")
                    } catch {
                        let ns = error as NSError
                        bridgedLog("❌ Engine restart after interruption FAILED — code: \(ns.code), domain: \(ns.domain), msg: \(error.localizedDescription)")
                        switch ns.code {
                        case -10868:
                            bridgedLog("   → -10868 = kAudioUnitErr_FormatNotSupported (graph baked to old hardware format)")
                        case 561145187:
                            bridgedLog("   → 561145187 = '!rec' = AVAudioSession cannotStartRecording (mic not grantable)")
                        case 2003329396:
                            bridgedLog("   → 2003329396 = 'what' = AVAudioSession unspecified failure")
                        default:
                            bridgedLog("   → unrecognized code")
                        }
                    }
                } else {
                    bridgedLog("⏸️ shouldResume=false, not auto-restarting engine")
                }
            }

            // Clear tracking state
            currentInterruptionId = nil
            interruptionStartTime = nil
        }
    }

    // MARK: - Recording Methods

    public func startRecorder() throws -> Promise<Void> {
        // Playback-only night (DUS-1956): refuse before setupAudioEngine, so a
        // mistaken call fails loudly and never reconfigures the session.
        if sessionMode == .playback {
            return Promise<Void>.rejected(withError: playbackSessionInputError("startRecorder"))
        }
        let promise = Promise<Void>()

        // Return immediately and process in background
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                promise.reject(withError: RuntimeError.error(withMessage: "Self is nil"))
                return
            }

            do {
                try self.setupAudioEngine()
                // DUS-1956 defence: a setSessionMode(playback) that took
                // engineInitLock while this call waited on it built a playback
                // engine; never install a tap on it.
                if self.sessionMode == .playback {
                    promise.reject(withError: self.playbackSessionInputError("startRecorder"))
                    return
                }

                // Remote command center disabled - no lock screen widget needed
                // self.setupRemoteCommandCenter()

                let audioSession = AVAudioSession.sharedInstance()
                let currentPermission = audioSession.recordPermission

                // Optimize: If permission already granted, skip async callback
                if currentPermission == .granted {
                    DispatchQueue.global(qos: .userInitiated).async {
                        self.installTap(promise: promise)
                    }
                } else {
                    audioSession.requestRecordPermission { [weak self] allowed in
                        guard let self = self else { return }

                        if allowed {
                            DispatchQueue.global(qos: .userInitiated).async {
                                self.installTap(promise: promise)
                            }
                        } else {
                            self.bridgedLog("❌ RECORDING: Microphone permission denied")
                            promise.reject(withError: RuntimeError.error(withMessage: "Microphone permission denied. Please enable microphone access in Settings > Dust."))
                        }
                    }
                }

            } catch {
                self.bridgedLog("❌ RECORDING: Failed - \(error.localizedDescription)")
                promise.reject(withError: RuntimeError.error(withMessage: "Audio engine initialization failed: \(error.localizedDescription)"))
            }
        }

        return promise
    }

    private func installTap(promise: Promise<Void>) {
        do {
            guard let engine = self.audioEngine else {
                bridgedLog("❌ installTap: Audio engine is nil")
                promise.reject(withError: RuntimeError.error(withMessage: "Audio engine not initialized"))
                return
            }

            if !engine.isRunning {
                throw RuntimeError.error(withMessage: "Audio engine is not running")
            }

            let inputNode = engine.inputNode
            let hwFormat = inputNode.outputFormat(forBus: 0)
            // Sleep-capture already refuses a zero-rate/zero-channel format
            // before touching the tap (ensureEngineAndTapForSleepCapture).
            // The recorder path did not, so a mid-setup route change that
            // left sampleRate 0 reached AVFoundation and trapped (DUS-1753).
            guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
                throw RuntimeError.error(withMessage: "Audio input unavailable (format \(hwFormat))")
            }

            // Set default output directory if needed
            if outputDirectory == nil {
                let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                outputDirectory = documentsURL.appendingPathComponent("recordings")
            }
            if let outputDir = outputDirectory {
                try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
            }

            // Install tap - RT-SAFE: copy-only, no processing, NO LOGGING
            // (Logging from RT audio thread can cause glitches via memory allocation & GCD locks)
            // Only RT-safe operations: increment counter + buffer writes.
            // Under tapControlQueue the recorder always removes then installs,
            // so a previous recorder tap or keep-alive is replaced with the
            // same shared block. Both AVFoundation calls run inside
            // ObjCExceptionCatcher (an NSException is not catchable from
            // Swift, DUS-1714 / DUS-1753), and because removal does not depend
            // on isInputTapInstalled, a stale flag cannot wedge recording.
            var installError: Error?
            tapControlQueue.sync {
                // A fresh pipeline per install, never a reset of the old ring: the
                // old tap may still be producing into it and a worker may still
                // hold it (DUS-3299). Published on tapControlQueue, so overlapping
                // startRecorder calls cannot swap it concurrently (DUS-3296).
                let pipeline = TapPipeline(inputFormat: hwFormat)
                if let pipeline {
                    bridgedLog("🎤 Audio converter initialized: \(hwFormat.sampleRate)Hz → \(pipeline.targetFormat.sampleRate)Hz")
                } else {
                    bridgedLog("❌ Audio converter init failed for \(hwFormat); the tap runs without a recorder pipeline")
                }
                setTapPipeline(pipeline)

                do {
                    try ObjCExceptionCatcher.installTap(
                        on: inputNode,
                        bus: 0,
                        bufferSize: 1024,
                        format: hwFormat,
                        block: makeInputTapBlock(ring: pipeline?.ring),
                        removeFirst: true
                    )
                    isInputTapInstalled = true
                    tapOwnedByRecorder = true

                    // Start the tap monitor here, on tapControlQueue, so it is
                    // serialized with every stopTapMonitor() (stopRecorder,
                    // endEngineSession, sleep-capture disarm). It logs every
                    // 5 s that the tap is receiving data, then every 15 min.
                    tapCallbackCounter = 0
                    lastLoggedTapCount = 0
                    tapInstallTime = Date()
                    startTapMonitor()
                } catch {
                    isInputTapInstalled = false
                    tapOwnedByRecorder = false
                    // No tap writes this pipeline's ring, so drop it: recording and
                    // command recognition then refuse instead of reading silence.
                    setTapPipeline(nil)
                    installError = error
                }
            }
            if let installError {
                throw installError
            }

            self.bridgedLog("🎙️🟠 TAP INSTALLED")
            promise.resolve(withResult: ())

        } catch {
            bridgedLog("❌ installTap failed: \(error.localizedDescription)")
            promise.reject(withError: RuntimeError.error(withMessage: "Tap installation failed: \(error.localizedDescription)"))
        }
    }

    /// The ONE input-tap callback, shared by every install site. RT-SAFE:
    /// copy-only, no allocation, no locks, no logging.
    /// Fan-out order: recorder/voice-command SPSC ring first (worker drains it),
    /// then sleep capture's own SPSC ring when armed. Each consumer that is
    /// inactive costs a single branch.
    ///
    /// `ring` is the current pipeline's ring at install time, or nil when no
    /// recorder pipeline exists. The block holds it strongly and never reads
    /// `tapPipeline`, so the real-time thread takes no lock and a pipeline swap
    /// cannot free the ring under it (DUS-3299). Every install site runs on
    /// tapControlQueue, where the pipeline is written.
    private func makeInputTapBlock(ring: SPSCRingBuffer?) -> (AVAudioPCMBuffer, AVAudioTime) -> Void {
        return { [weak self] buffer, _ in
            guard let self = self else { return }
            self.tapCallbackCounter += 1  // RT-safe: simple int increment
            if let ring {
                _ = ring.write(buffer)
            }
            // Acquire load pairs with the release store in
            // setSleepCaptureFanOutArmed, so an RT thread that observes
            // armed==1 also observes SleepCapture's freshly-reset SPSC ring
            // (review round 1 #4). ldar on arm64 — still RT-safe.
            if spsc_load_acquire_i64(self.sleepCaptureFanOutArmed) != 0 {
                SleepCapture.shared.ingestTapBuffer(buffer)
            }
        }
    }

    // MARK: - Tap Monitor (logs tap activity from non-RT thread)

    /// Must run on tapControlQueue. The timer fires on tapControlQueue too, so
    /// the timer property, the throttle flag and the logged-count baseline are
    /// only ever touched on that one serial queue (DUS-3296).
    ///
    /// The timer is created, scheduled and resumed in a local before it is
    /// stored: libdispatch traps when the last reference to a never-resumed
    /// source is released, so an inactive timer must never be reachable from
    /// the property, where a stop could drop it (DUS-3296).
    private func startTapMonitor() {
        stopTapMonitor()  // Cancel any existing timer

        let timer = DispatchSource.makeTimerSource(queue: tapControlQueue)
        timer.schedule(deadline: .now() + 5.0, repeating: 5.0)  // Log every 5 seconds initially
        timer.setEventHandler { [weak self, weak timer] in
            guard let self = self, let timer = timer else { return }
            let currentCount = self.tapCallbackCounter
            let delta = currentCount - self.lastLoggedTapCount
            self.lastLoggedTapCount = currentCount

            // Calculate elapsed time since tap was installed
            let elapsedMinutes = self.tapInstallTime.map {
                Date().timeIntervalSince($0) / 60.0
            } ?? 0

            if delta > 0 {
                self.bridgedLog("🎤 TAP ACTIVE | callbacks: \(currentCount) (+\(delta)) | elapsed: \(Int(elapsedMinutes))min | recording: \(self.isRecordingSession)")
            } else {
                self.bridgedLog("⚠️ TAP STALLED | callbacks: \(currentCount) (no new data) | elapsed: \(Int(elapsedMinutes))min | recording: \(self.isRecordingSession)")
            }

            // After 15 minutes, switch to 15-minute logging intervals to reduce log noise during overnight sessions
            let fifteenMinutes: TimeInterval = 15 * 60
            if !self.isTapLoggingThrottled,
               let startTime = self.tapInstallTime,
               Date().timeIntervalSince(startTime) >= fifteenMinutes {
                self.isTapLoggingThrottled = true
                timer.schedule(deadline: .now() + fifteenMinutes, repeating: fifteenMinutes)
                self.bridgedLog("🎤 Switching to 15-minute logging intervals")
            }
        }
        timer.resume()
        tapMonitorTimer = timer
    }

    /// Runs on tapControlQueue, except from deinit, where no other reference
    /// to self exists (a sync there could deadlock if the last release happens
    /// on tapControlQueue).
    private func stopTapMonitor() {
        tapMonitorTimer?.cancel()
        tapMonitorTimer = nil
        // DO NOT reset tapInstallTime here - it's set by installTap() and should persist
        // until the next installTap() call to track elapsed time correctly
        isTapLoggingThrottled = false
    }

    // MARK: - Tap Pipeline (DUS-3299)

    /// The only writer of `tapPipeline`. Must run on tapControlQueue. The old
    /// pipeline is released after the lock (or later, by whoever drops the last
    /// snapshot).
    private func setTapPipeline(_ pipeline: TapPipeline?) {
        tapPipelineLock.lock()
        let old = tapPipeline
        tapPipeline = pipeline
        tapPipelineLock.unlock()
        withExtendedLifetime(old) {}
    }

    /// One snapshot for a non-real-time reader. Never call on the RT thread.
    private func currentTapPipeline() -> TapPipeline? {
        tapPipelineLock.lock()
        defer { tapPipelineLock.unlock() }
        return tapPipeline
    }

    /// Discards everything queued in `pipeline`'s ring, consumer side, so a new
    /// sink starts from "now". The worker drains on processingQueue, so the
    /// discard runs there too: it can never overlap a drain, which keeps the
    /// ring single-consumer. Callers are never on processingQueue.
    private func discardQueuedChunks(in pipeline: TapPipeline) {
        processingQueue.sync { pipeline.discardQueuedChunks() }
    }

    /// The pipeline a sleep-capture tap reinstall hands its block (DUS-3366).
    /// Must run on tapControlQueue. When the input format has changed since the
    /// pipeline was built (an audio route change), the outcome carries a fresh
    /// pipeline for the new format; a failed build or an invalid format keeps
    /// the current one, never nil, so the next dream recording still starts
    /// (the nil version was dropped from DUS-3305). Publishes nothing: the
    /// caller hands the outcome to publishTapReinstall once the tap is in, so
    /// a failed install leaves the current pipeline as it was.
    private func resolveTapReinstall(format: AVAudioFormat) -> TapReinstallPipeline.Outcome {
        let outcome = TapReinstallPipeline.resolve(current: currentTapPipeline(), hardwareFormat: format)
        if case .kept(let current, let reason) = outcome {
            bridgedLog("❌ Tap reinstall: \(reason); keeping the \(current.inputFormat.sampleRate)Hz/\(current.inputFormat.channelCount)ch pipeline; recordings are converted from that format until the next startRecorder")
        }
        return outcome
    }

    /// Publishes a rebuilt pipeline after its tap installed. Must run on
    /// tapControlQueue. A no-op unless the format changed and the build worked.
    private func publishTapReinstall(_ outcome: TapReinstallPipeline.Outcome) {
        guard case .rebuilt(let old, let fresh) = outcome else { return }
        setTapPipeline(fresh)
        bridgedLog("🎤 Tap reinstall: input format changed \(old.inputFormat.sampleRate)Hz/\(old.inputFormat.channelCount)ch → \(fresh.inputFormat.sampleRate)Hz/\(fresh.inputFormat.channelCount)ch, pipeline rebuilt")
    }

    // MARK: - Debug Helpers

    /// Input sample rate for diagnostics. A playback session (DUS-1956) has no
    /// input node, and reading engine.inputNode would create one, so it
    /// reports 0.
    private func inputSampleRateForLog(_ engine: AVAudioEngine) -> Int {
        guard sessionMode == .playAndRecord else { return 0 }
        return Int(engine.inputNode.outputFormat(forBus: 0).sampleRate)
    }

    private func logStateSnapshot(context: String) {
        let session = AVAudioSession.sharedInstance()

        // Recording state (note: no API to check if tap is installed - only buffer flow confirms it)
        let hasSegment = currentSegmentFile != nil
        let bufferCount = currentTapPipeline()?.ring.availableChunks ?? 0

        // Engine state
        let engineInit = audioEngineInitialized
        let engineRun = audioEngine?.isRunning ?? false

        // Session state. Strip the verbose "AVAudioSessionCategory" prefix for readability.
        let category = session.category.rawValue.replacingOccurrences(of: "AVAudioSessionCategory", with: "")
        let route = session.currentRoute.outputs.map { $0.portName }.joined(separator: ", ")
        let inputRoute = session.currentRoute.inputs.map { $0.portName }.joined(separator: ", ")
        let sampleRate = Int(session.sampleRate)

        bridgedLog("")
        bridgedLog("┌─ 📊 STATE · \(context)")
        bridgedLog("│   engine     init=\(engineInit)   running=\(engineRun)")
        bridgedLog("│   recording  segment=\(hasSegment)   buffer=\(bufferCount) chunks")
        bridgedLog("│   playback   loop=\(shouldLoopPlayback)   ambient=\(isAmbientLoopPlaying)")
        bridgedLog("│   session    \(category) @ \(sampleRate) Hz   mode=\(sessionMode.rawValue) speakerOnly=\(alarmSpeakerOnly) takeover=\(alarmTakesOverAudio)")
        bridgedLog("│   route out  \(route.isEmpty ? "—" : route)")
        bridgedLog("│   route in   \(inputRoute.isEmpty ? "—" : inputRoute)")

        // Per-node engine formats. Logged on EVERY snapshot so we can watch
        // input/output/mixer diverge during a route transition — input and output are
        // SEPARATE hardware paths, not guaranteed equal (e.g. input 24kHz stale vs
        // output 48kHz after a disconnect). Flag the divergence inline — it's the bug.
        if let engine = audioEngine {
            let inHz = inputSampleRateForLog(engine)
            let outHz = Int(engine.outputNode.outputFormat(forBus: 0).sampleRate)
            let mixHz = Int(engine.mainMixerNode.outputFormat(forBus: 0).sampleRate)
            // The mismatch flag is only meaningful while the engine is RUNNING. When
            // it's stopped/uninitialized, unconnected nodes report defaults (e.g. the
            // mixer returns 44100Hz before it's wired into the graph), which would
            // trip a false "mismatch". So only judge alignment when running.
            let suffix: String
            if engineRun {
                suffix = ((inHz == outHz || sessionMode == .playback) && outHz == mixHz) ? "✓ aligned" : "⚠️ MISMATCH"
            } else {
                suffix = "(engine stopped — values may be defaults)"
            }
            bridgedLog("│   format     in=\(inHz)Hz   out=\(outHz)Hz   mixer=\(mixHz)Hz   \(suffix)")
        } else {
            bridgedLog("│   format     (engine not initialized)")
        }
        bridgedLog("└────────────────────────────────────────")
    }



    public func stopRecorder() throws -> Promise<Void> {
        let promise = Promise<Void>()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                promise.reject(withError: RuntimeError.error(withMessage: "Self is nil"))
                return
            }

            // Stop recording session if active. This block runs on
            // DispatchQueue.global, so the sync is safe (DUS-3305).
            self.recordingControlQueue.sync {
                if self.isRecordingSession {
                    self.stopRecordingSession()
                }
            }

            // DISABLED: Stop VAD monitoring if active (autoVAD mode)
            // if self.currentMode == .autoVAD {
            //     self.stopVADMonitoring()
            // }

            // Remove tap from unified engine's input node — UNLESS sleep capture
            // is still armed and consuming it (keep-alive: the recorder gives up
            // ownership, capture's disarm removes the tap once IT is done too).
            // Serialized with capture's arm/disarm via tapControlQueue.
            self.tapControlQueue.sync {
                // A playback session has no tap and no input node (DUS-1956):
                // it takes the else branch, which only drops the ring buffer.
                if let engine = self.audioEngine, self.sessionMode == .playAndRecord {
                    if spsc_load_acquire_i64(self.sleepCaptureFanOutArmed) != 0 {
                        self.tapOwnedByRecorder = false
                        self.bridgedLog("🎙️🟡 RECORDING TAP RETAINED - sleep capture still consuming it")
                        // The pipeline stays: the live tap still writes its ring and
                        // command recognition may still need it. The ring just fills
                        // and rejects writes (cheap); the next startRecorder installs
                        // a fresh pipeline.
                    } else {
                        engine.inputNode.removeTap(onBus: 0)
                        self.speechClassifier.stop()  // DUS-3437: no tap, no speech to classify
                        self.isInputTapInstalled = false
                        self.inputTapDroppedByRecovery = false
                        self.tapOwnedByRecorder = false
                        self.stopTapMonitor()
                        self.bridgedLog("🎙️⚪ RECORDING TAP REMOVED - mic indicator should disappear if tap was the cause")
                        // Drop the pipeline (only when the tap is actually gone).
                        self.setTapPipeline(nil)
                    }
                } else {
                    self.setTapPipeline(nil)
                }
            }

            // DISABLED: Clean up VAD resources
            // self.vadManager = nil
            // self.vadStreamState = nil

            // DISABLED: Reset mode to idle
            // self.currentMode = .idle

            // No callback to clear - using event emitting

            // Keep the unified engine running for potential playback or quick restart
            promise.resolve(withResult: ())
        }

        return promise
    }

    /**
     * End the engine session and completely destroy all audio resources.
     * This method performs a full teardown:
     * - Ends any active recording segments
     * - Stops all playback
     * - Stops the audio engine
     * - Deactivates the audio session (removes microphone indicator)
     * - Destroys the engine instance (forces clean re-initialization)
     *
     * Call this when stopping a sleep session to ensure the microphone
     * indicator disappears and all audio resources are released.
     */
    public func endEngineSession() throws -> Promise<Void> {
        let promise = Promise<Void>()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                promise.reject(withError: RuntimeError.error(withMessage: "Self is nil"))
                return
            }
            // DUS-4160: the night is over. Cleared before the teardown, so a
            // capture stop racing it can only stop an engine about to be
            // destroyed anyway. Not in performFullEngineTeardown, which
            // setSessionMode also runs at the start of a night.
            self.engineControlQueue.sync { self.nightEngineSessionOpen = false }
            self.performFullEngineTeardown()
            promise.resolve(withResult: ())
        }

        return promise
    }

    /// The full teardown behind endEngineSession(), also run by setSessionMode
    /// when a live engine has the other category (DUS-1956). The body moved
    /// verbatim out of endEngineSession's closure. It .syncs onto
    /// engineControlQueue, tapControlQueue and commandControlQueue, so it must
    /// never run on any of them; both callers run it on DispatchQueue.global.
    private func performFullEngineTeardown() {
        self.bridgedLog("🔚 endEngineSession() - full teardown")

        // Mark teardown in flight BEFORE any engine work so a route-change recovery
        // dequeued from engineControlQueue in the meantime skips instead of "fixing" an
        // engine that's about to be destroyed a few lines below (DUS-1714). This block
        // runs on DispatchQueue.global — never engineControlQueue — so .sync is safe.
        self.engineControlQueue.sync { self.teardownInFlight = true }

        // Step 1: Stop recording session if active
        // Step 1b: Stop fixed duration timer if active
        // Both on recordingControlQueue, like every recording start/stop (DUS-3305).
        self.recordingControlQueue.sync {
            if self.isRecordingSession {
                self.stopRecordingSession()
            }
            self.fixedDurationTimer?.cancel()
            self.fixedDurationTimer = nil
        }

        // Step 1c: Stop live command recognition if active (defensive — the
        // alarm flow normally calls stopCommandRecognition() on its own).
        self.commandControlQueue.sync {
            guard self.isCommandRecognitionActive else { return }
            self.recordingControlQueue.sync { self.isCommandRecognitionActive = false }
            self.commandRestartWorkItem?.cancel()
            self.commandRestartWorkItem = nil
            self.commandTaskGate.end()
            self.commandRequest?.endAudio()
            self.commandTask?.cancel()
            self.commandTask = nil
            self.commandRequest = nil
            self.commandRecognizer = nil
            self.bridgedLog("🎙️🔴 [VC] command recognition stopped (endEngineSession)")
        }

        // DISABLED: Stop VAD monitoring if active (autoVAD mode)
        // if self.currentMode == .autoVAD {
        //     self.stopVADMonitoring()
        // }

        // Step 2: Stop all playback
        self.currentPlayerNode?.stop()
        self.audioPlayerNodeA?.stop()
        self.audioPlayerNodeB?.stop()
        self.audioPlayerNodeC?.stop()
        self.audioPlayerNodeD?.stop()

        // Step 3: Remove microphone tap. Deliberately unconditional — this
        // is the full-teardown path and its semantics are unchanged. If
        // sleep capture is still armed, its 30 s watchdog notices the
        // silent tap and re-arms engine+tap via its ensure hook; if the JS
        // layer stopped capture first (the normal order), nothing revives.
        self.tapControlQueue.sync {
            if let engine = self.audioEngine {
                // A playback session never created an input node, and touching
                // engine.inputNode would create one (DUS-1956).
                if self.sessionMode == .playAndRecord {
                    engine.inputNode.removeTap(onBus: 0)
                    self.speechClassifier.stop()  // DUS-3437: no tap, no speech to classify
                }
                self.isInputTapInstalled = false
                self.inputTapDroppedByRecovery = false
                self.tapOwnedByRecorder = false
                self.stopTapMonitor()
                self.bridgedLog("🎙️⚪ RECORDING TAP REMOVED (endEngineSession)")
            }
            // Recording resources (was step 7): the pipeline is cleared here, on
            // tapControlQueue after the tap is gone, like every pipeline write (DUS-3299).
            self.setTapPipeline(nil)
        }

        // Steps 4-6: stop, deactivate, and destroy the engine — serialized on
        // engineControlQueue against any in-flight route-change recovery (DUS-1714).
        self.engineControlQueue.sync {
            // Step 4: Stop the audio engine
            self.engineStartedForSleepCapture = false
            if let engine = self.audioEngine, engine.isRunning {
                engine.stop()
                self.bridgedLog("🔴 AUDIO ENGINE STOPPED")
            }

            // Step 5: Deactivate audio session (critical for removing mic indicator)
            let audioSession = AVAudioSession.sharedInstance()
            self.handBackAlarmTakeover(audioSession)
            do {
                try audioSession.setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
                self.bridgedLog("⚠️ Failed to deactivate session: \(error.localizedDescription)")
            }

            // Step 6: Destroy engine instance (forces re-initialization on next session)
            self.audioEngine = nil
            self.audioPlayerNodeA = nil
            self.audioPlayerNodeB = nil
            self.audioPlayerNodeC = nil
            self.audioPlayerNodeD = nil
            self.audioEngineInitialized = false
            self.engineGeneration += 1
            self.engineRecoveryFailed = false
            // DUS-1956: the next engine opens as today's play-and-record
            // unless JS chooses again. Reset with the engine it described.
            self.sessionMode = .playAndRecord
            // DUS-2238: the next engine rings on today's route unless JS asks again.
            self.alarmSpeakerOnly = false
            // DUS-2998: and mixes with other apps again.
            self.alarmTakesOverAudio = false
            self.teardownInFlight = false
        }

        // Step 7: Clean up recording resources
        // (the tap pipeline was cleared in step 3). The worker timer is
        // cancelled, not just released, on recordingControlQueue (DUS-3305).
        self.recordingControlQueue.sync {
            self.processingTimer?.cancel()
            self.processingTimer = nil
            self.currentSegmentFile = nil
            self.processingQueue.sync { self.isRecordingSession = false }
            self.speechClassifier.stop()  // DUS-3437: release the classifier with the recording
        }
        // DISABLED: VAD cleanup
        // self.vadManager = nil
        // self.vadStreamState = nil

        // Step 8: Reset playback state
        self.mainTrackFade.cancel()
        self.currentPlayerNode = nil
        self.currentAudioFile = nil
        self.currentAmbientFile = nil
        self.isAmbientLoopPlaying = false
        self.ambientVolume.reset()
        self.shouldLoopPlayback = false
        self.currentPlaybackURI = nil

        // Step 9: Reset recording state
        // DISABLED: self.currentMode = .idle
        // (isRecordingSession was reset in step 7)

        self.bridgedLog("✅ endEngineSession() completed")
    }

    /// Chooses the category the next setupAudioEngine() opens (DUS-1956).
    /// Called by JS once per night before the first play. The same mode again
    /// is a no-op. A different mode with a live engine tears that engine down
    /// first through performFullEngineTeardown (never silently reused); the
    /// next startPlayer or startAmbientLoop rebuilds it with the new category.
    public func setSessionMode(mode: AudioSessionMode) throws -> Promise<Void> {
        let promise = Promise<Void>()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                promise.reject(withError: RuntimeError.error(withMessage: "Self is nil"))
                return
            }
            guard let requested = EngineSessionMode(rawValue: mode.stringValue) else {
                promise.reject(withError: RuntimeError.error(
                    withMessage: "Unknown audio session mode: \(mode.stringValue)"))
                return
            }

            // Held across the teardown and the write, so no setupAudioEngine()
            // can build an engine in between with the old mode (the note
            // on sessionMode). Lock order is engineInitLock, then
            // engineControlQueue: the order setupAudioEngine already uses, and
            // no block on engineControlQueue, tapControlQueue or
            // commandControlQueue takes engineInitLock. This closure runs on
            // DispatchQueue.global, never on engineControlQueue, so the
            // teardown's .sync calls are safe (DUS-1714).
            self.engineInitLock.lock()
            defer { self.engineInitLock.unlock() }

            // DUS-2238: setSessionMode runs once per night before any play, so a
            // teardown that raced a ring switch can never leak speaker-only into
            // the next night. A live engine keeps its configured session until
            // the next reconfigure; JS never sets the mode mid-ring.
            self.alarmSpeakerOnly = false
            self.alarmTakesOverAudio = false  // DUS-2998, same reason
            // DUS-4160: a night is starting; the sleep-capture release leaves
            // its engine alone until endEngineSession.
            self.engineControlQueue.sync { self.nightEngineSessionOpen = true }

            let previous = self.sessionMode
            if previous == requested {
                self.bridgedLog("🎚️ SESSION MODE \(requested.rawValue): unchanged (engine initialized=\(self.audioEngineInitialized))")
                promise.resolve(withResult: ())
                return
            }
            if self.audioEngineInitialized {
                self.bridgedLog("🎚️ SESSION MODE \(previous.rawValue) -> \(requested.rawValue): tearing the live engine down first")
                self.performFullEngineTeardown()
            }
            self.sessionMode = requested
            self.bridgedLog("🎚️ SESSION MODE \(requested.rawValue): set, the next engine opens with it")
            promise.resolve(withResult: ())
        }

        return promise
    }

    /// Output port types of the current route, for the alarm_route trail
    /// (DUS-2238). Empty string when the session reports no outputs.
    private func currentOutputPortTypes() -> String {
        AVAudioSession.sharedInstance().currentRoute.outputs
            .map { $0.portType.rawValue }
            .joined(separator: "+")
    }

    /// The JSON setAlarmSpeakerOnly resolves with. `notes` lists the steps that
    /// threw on the way (for example `category_refused:560557684`), so the trail
    /// shows how the route landed even when the outcome is `speaker`. Falls back
    /// to a hand-built string if JSONSerialization refuses (it never should).
    private func alarmRouteJSON(outcome: String, before: String, after: String, error: String?, notes: [String] = []) -> String {
        var payload: [String: String] = ["outcome": outcome, "before": before, "after": after]
        if let error = error { payload["error"] = error }
        if !notes.isEmpty { payload["notes"] = notes.joined(separator: ",") }
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let json = String(data: data, encoding: .utf8) {
            return json
        }
        return "{\"outcome\":\"\(outcome)\",\"before\":\"\",\"after\":\"\"}"
    }

    /// Short note for a step that threw: `<step>:<OSStatus or NSError code>`.
    private func alarmRouteNote(_ step: String, _ error: Error) -> String {
        "\(step):\((error as NSError).code)"
    }

    /// True when the current route is the built-in speaker with no Bluetooth
    /// A2DP output (DUS-2238). The only test of whether the alarm switch worked.
    private func routeIsSpeakerWithoutA2DP(_ session: AVAudioSession) -> Bool {
        let outputs = session.currentRoute.outputs.map { $0.portType }
        return outputs.contains(.builtInSpeaker) && !outputs.contains(.bluetoothA2DP)
    }

    /// The route nudge (DUS-2238). overrideOutputAudioPort(.none) is what made
    /// iOS re-evaluate the route in the background on 2026-10-01 (iPhone 17
    /// Pro, iOS 26, AirPods Pro, app backgrounded and locked): both setCategory
    /// calls threw '!int' (560557684), this call succeeded, and a route change
    /// (reason categoryChange) moved the output from the AirPods to the speaker.
    /// The build without it left the alarm in the buds with no route change.
    /// We do not fully understand why; do not remove it without a device test.
    /// Returns the note for the error, or nil on success.
    private func nudgeOutputRoute(_ session: AVAudioSession) -> String? {
        do {
            try session.overrideOutputAudioPort(.none)
            bridgedLog("🔈 ALARM SPEAKER: route nudge (override none) ok")
            return nil
        } catch {
            bridgedLog("⚠️ ALARM SPEAKER: route nudge (override none) failed: \(error.localizedDescription)")
            return alarmRouteNote("nudge_refused", error)
        }
    }

    /// Polls every 50 ms, at most 1500 ms, until the built-in speaker is in
    /// the current route (DUS-2238). Logs the wait and its result.
    private func waitForSpeakerRoute(_ session: AVAudioSession) {
        let start = Date()
        let limit: TimeInterval = 1.5
        var landed = session.currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
        while !landed && Date().timeIntervalSince(start) < limit {
            Thread.sleep(forTimeInterval: 0.05)
            landed = session.currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
        }
        let waitedMs = Int(Date().timeIntervalSince(start) * 1000)
        bridgedLog("🔈 ALARM SPEAKER route wait: \(landed ? "landed" : "timed_out") after \(waitedMs) ms (outputs=\(currentOutputPortTypes()))")
    }

    /// Pins the morning alarm to the speaker, or restores the buds (DUS-2238).
    /// Same shape as setSessionMode: runs on DispatchQueue.global and holds
    /// engineInitLock so no setupAudioEngine can interleave (lock order
    /// engineInitLock then engineControlQueue, the order setupAudioEngine
    /// uses; ensureEngineRunning's engineControlQueue.sync is safe here
    /// because this closure never runs on engineControlQueue). Never rejects.
    ///
    /// Enabling: category without A2DP, then a route nudge via
    /// overrideOutputAudioPort(.none), judged by the ACTUAL route, not by
    /// whether setCategory threw. In the background iOS refused both
    /// setCategory calls with '!int' and still moved the output to the
    /// speaker after the nudge (device run, 2026-10-01).
    public func setAlarmSpeakerOnly(enabled: Bool) throws -> Promise<String> {
        let promise = Promise<String>()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                promise.resolve(withResult: "{\"outcome\":\"failed\",\"before\":\"\",\"after\":\"\",\"error\":\"Self is nil\"}")
                return
            }
            let session = AVAudioSession.sharedInstance()
            let before = self.currentOutputPortTypes()
            let beforeOutputs = session.currentRoute.outputs.map { $0.portType }
            let beforeSpeakerOnly = !beforeOutputs.isEmpty && beforeOutputs.allSatisfy { $0 == .builtInSpeaker }

            self.engineInitLock.lock()
            defer { self.engineInitLock.unlock() }

            // A playback-only night keeps today's routing (spec: out of scope).
            if self.sessionMode == .playback {
                self.bridgedLog("🔈 ALARM SPEAKER skipped_playback_session: route unchanged (\(before))")
                promise.resolve(withResult: self.alarmRouteJSON(
                    outcome: "skipped_playback_session", before: before, after: before, error: nil))
                return
            }

            // Step errors, in order, for the log and the JSON `notes`.
            var notes: [String] = []

            if !enabled {
                // Restore: today's options (with A2DP), then the same nudge so
                // iOS re-evaluates the route and can offer the buds again.
                self.alarmSpeakerOnly = false
                do {
                    try self.setPlayAndRecordCategory(session)
                } catch {
                    self.bridgedLog("⚠️ ALARM SPEAKER: restore category (A2DP) failed: \(error.localizedDescription)")
                    notes.append(self.alarmRouteNote("a2dp_category_refused", error))
                }
                if let note = self.nudgeOutputRoute(session) { notes.append(note) }

                var engineStopped = false
                if let engine = self.audioEngine {
                    do {
                        try self.ensureEngineRunning()
                    } catch {
                        self.bridgedLog("⚠️ ALARM SPEAKER: ensureEngineRunning after restore failed: \(error.localizedDescription)")
                        notes.append("engine_restart_failed")
                    }
                    engineStopped = !engine.isRunning
                }

                let after = self.currentOutputPortTypes()
                if engineStopped {
                    self.bridgedLog("❌ ALARM SPEAKER failed: engine stopped after restore before=\(before) after=\(after) notes=\(notes)")
                    promise.resolve(withResult: self.alarmRouteJSON(
                        outcome: "failed", before: before, after: after,
                        error: "Engine not running after the restore", notes: notes))
                } else {
                    self.bridgedLog("🔈 ALARM SPEAKER buds_restored: before=\(before) after=\(after) notes=\(notes)")
                    promise.resolve(withResult: self.alarmRouteJSON(
                        outcome: "buds_restored", before: before, after: after, error: nil, notes: notes))
                }
                return
            }

            // Step 1: the bool and the category without A2DP. Category only,
            // never configurePlayAndRecordSession: on a device, re-applying
            // setPreferredIOBufferDuration mid-alarm threw '!int'. A refusal is
            // remembered, not a failure: the route decides (Step 5).
            self.alarmSpeakerOnly = true
            var categoryRefused = false
            do {
                try self.setPlayAndRecordCategory(session)
            } catch {
                categoryRefused = true
                self.bridgedLog("⚠️ ALARM SPEAKER: category without A2DP refused: \(error.localizedDescription)")
                notes.append(self.alarmRouteNote("category_refused", error))
            }

            // Step 2: only when Step 1 threw, try the category WITH A2DP. This
            // replicates the on-device sequence that produced the speaker route
            // in the background (2026-10-01); it must not be removed without a
            // device test. The bool goes back to true straight after.
            if categoryRefused {
                self.alarmSpeakerOnly = false
                do {
                    try self.setPlayAndRecordCategory(session)
                } catch {
                    self.bridgedLog("⚠️ ALARM SPEAKER: category with A2DP refused: \(error.localizedDescription)")
                    notes.append(self.alarmRouteNote("a2dp_category_refused", error))
                }
                self.alarmSpeakerOnly = true
            }

            // Step 3: always nudge the route (see nudgeOutputRoute).
            if let note = self.nudgeOutputRoute(session) { notes.append(note) }

            // Step 4: the route change is asynchronous, and the engine config
            // change it triggers stops the engine AFTER this call would
            // otherwise return. startPlayer does not reject on a stopped engine
            // (it logs SKIPPED PLAY and resolves), so wait, bounded, for the
            // speaker, then drain any recovery the config change queued.
            // Skipped when the output already was only the speaker.
            if !beforeSpeakerOnly {
                self.waitForSpeakerRoute(session)
                // Recovery runs on engineControlQueue and never takes
                // engineInitLock, so this sync under the lock is safe.
                self.engineControlQueue.sync {}
            }
            // The alarm-only night has no engine yet; the next startPlayer
            // builds it with the bool already honoured.
            var engineStopped = false
            if let engine = self.audioEngine {
                do {
                    try self.ensureEngineRunning()
                } catch {
                    self.bridgedLog("⚠️ ALARM SPEAKER: ensureEngineRunning failed: \(error.localizedDescription)")
                    notes.append("engine_restart_failed")
                }
                engineStopped = !engine.isRunning
            } else {
                self.bridgedLog("🔈 ALARM SPEAKER: no engine yet, the next startPlayer builds it with speakerOnly=true")
            }

            // Step 5: judge by the actual route.
            if self.routeIsSpeakerWithoutA2DP(session) && !engineStopped {
                let after = self.currentOutputPortTypes()
                self.bridgedLog("🔈 ALARM SPEAKER speaker: before=\(before) after=\(after) notes=\(notes)")
                promise.resolve(withResult: self.alarmRouteJSON(
                    outcome: "speaker", before: before, after: after, error: nil, notes: notes))
                return
            }

            // Not on the speaker (or the engine stayed stopped): back to
            // today's options (with A2DP) so the alarm can at least ring in
            // the buds. Category only, for the same reason as Step 1.
            let reason = engineStopped ? "Engine not running after the speaker switch" : "Route is not the speaker"
            self.alarmSpeakerOnly = false
            var restoreState = "A2DP restored"
            do {
                try self.setPlayAndRecordCategory(session)
            } catch {
                self.bridgedLog("⚠️ ALARM SPEAKER: restoring today's session options also failed: \(error.localizedDescription)")
                notes.append(self.alarmRouteNote("fallback_category_refused", error))
                restoreState = "A2DP restore refused"
            }
            // The real route after the fallback, so the outcome is honest.
            let after = self.currentOutputPortTypes()
            self.bridgedLog("❌ ALARM SPEAKER failed: \(reason) (\(restoreState)) before=\(before) after=\(after) notes=\(notes)")
            promise.resolve(withResult: self.alarmRouteJSON(
                outcome: "failed", before: before, after: after, error: reason, notes: notes))
        }

        return promise
    }

    /// Lets the morning alarm take over audio from other apps, or hands it
    /// back (DUS-2998). Same shape as setAlarmSpeakerOnly: runs on
    /// DispatchQueue.global under engineInitLock, never rejects.
    ///
    /// Enabling: the current category without .mixWithOthers, then
    /// setActive(true), which is what makes iOS interrupt other apps' audio.
    /// A refusal (for example '!int' in the background) restores today's
    /// options, so the alarm still rings as it does today. Disabling: today's
    /// options back, no deactivation (the engine keeps running; the
    /// endEngineSession deactivation with notifyOthersOnDeactivation is what
    /// lets the other app resume later). Only category options change, as in
    /// setAlarmSpeakerOnly: re-applying the buffer duration mid-alarm threw.
    public func setAlarmTakesOverAudio(enabled: Bool) throws -> Promise<String> {
        let promise = Promise<String>()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                promise.resolve(withResult: "{\"outcome\":\"refused\",\"notes\":\"self_nil\"}")
                return
            }
            let session = AVAudioSession.sharedInstance()
            let otherAudioBefore = session.isOtherAudioPlaying

            self.engineInitLock.lock()
            defer { self.engineInitLock.unlock() }

            var notes: [String] = []
            func finish(_ outcome: String) {
                let mixing = session.categoryOptions.contains(.mixWithOthers)
                let otherAudioAfter = session.isOtherAudioPlaying
                self.bridgedLog("🔊 ALARM TAKEOVER \(outcome): category=\(session.category.rawValue) mixWithOthers=\(mixing) otherAudio \(otherAudioBefore)->\(otherAudioAfter) notes=\(notes)")
                var payload: [String: Any] = [
                    "outcome": outcome,
                    "category": session.category.rawValue,
                    "mixWithOthers": mixing,
                    "otherAudioBefore": otherAudioBefore,
                    "otherAudioAfter": otherAudioAfter,
                ]
                if !notes.isEmpty { payload["notes"] = notes.joined(separator: ",") }
                if let data = try? JSONSerialization.data(withJSONObject: payload),
                   let json = String(data: data, encoding: .utf8) {
                    promise.resolve(withResult: json)
                } else {
                    promise.resolve(withResult: "{\"outcome\":\"\(outcome)\"}")
                }
            }

            // No engine: the wake flow is over or never built one, and the
            // shared session may belong to expo-audio now. Touch nothing.
            guard self.audioEngineInitialized, self.audioEngine != nil else {
                self.alarmTakesOverAudio = false
                finish("no_engine")
                return
            }

            // A category change can stop the engine after the call returns, as
            // in setAlarmSpeakerOnly: drain the queued recovery, then make sure
            // it runs. engineControlQueue.sync is safe under engineInitLock (the
            // recovery never takes it) and this closure is not on that queue.
            func keepEngineRunning() {
                self.engineControlQueue.sync {}
                do {
                    try self.ensureEngineRunning()
                } catch {
                    self.bridgedLog("⚠️ ALARM TAKEOVER: ensureEngineRunning failed: \(error.localizedDescription)")
                    notes.append("engine_restart_failed")
                }
            }

            if !enabled {
                self.alarmTakesOverAudio = false
                do {
                    try self.setCategoryForSessionMode(session)
                } catch {
                    notes.append(self.alarmRouteNote("release_category_refused", error))
                }
                keepEngineRunning()
                finish("released")
                return
            }

            // On engineControlQueue, so a teardown cannot deactivate the session
            // between the engine check above and the activation below (review
            // finding): endEngineSession does not take engineInitLock.
            var takeoverError: Error?
            var tornDown = false
            self.engineControlQueue.sync {
                if self.teardownInFlight || !self.audioEngineInitialized {
                    tornDown = true
                    return
                }
                self.alarmTakesOverAudio = true
                do {
                    try self.setCategoryForSessionMode(session)
                    try session.setActive(true)
                } catch {
                    takeoverError = error
                }
            }
            if tornDown {
                finish("no_engine")
                return
            }
            if let error = takeoverError {
                notes.append(self.alarmRouteNote("takeover_refused", error))
                self.alarmTakesOverAudio = false
                do {
                    try self.setCategoryForSessionMode(session)
                } catch {
                    notes.append(self.alarmRouteNote("fallback_category_refused", error))
                }
                keepEngineRunning()
                finish("refused")
                return
            }
            keepEngineRunning()
            finish("took_over")
        }

        return promise
    }

    /// The loud refusal for any input path on a playback session (DUS-1956).
    /// Nothing is reconfigured: the category stays .playback. The message
    /// starts with PLAYBACK_SESSION_NO_INPUT so JS and logs can match it.
    private func playbackSessionInputError(_ caller: String) -> Error {
        bridgedLog("🚫 \(caller) refused: this audio session is playback-only (no input) until endEngineSession")
        return RuntimeError.error(
            withMessage: "PLAYBACK_SESSION_NO_INPUT: \(caller) refused, the audio session is playback-only until endEngineSession")
    }

    // MARK: - Simple Recording API (Fixed Duration)
    // New simplified recording: start with max duration, auto-stops when timer fires

    /**
     * Begin recording with a maximum duration. Recording will automatically stop
     * when the duration is reached, or can be stopped early with endRecording().
     *
     * @param maxDurationSeconds Maximum recording duration (e.g., 90 seconds)
     */
    public func beginRecording(maxDurationSeconds: Double) throws -> Promise<Void> {
        // Playback-only night (DUS-1956): there is no tap to record from.
        if sessionMode == .playback {
            return Promise<Void>.rejected(withError: playbackSessionInputError("beginRecording"))
        }
        // A dream dictation is a deliberate act — sleep capture pauses for its
        // duration so the dictation can't be filed as sleep-talking clips.
        SleepCapture.shared.pauseForDreamRecording()
        let promise = Promise<Void>()

        // On recordingControlQueue, so an overlapping endRecording, duration
        // timer or teardown cannot run the same start/stop at once (DUS-3305).
        recordingControlQueue.async { [weak self] in
            guard let self = self else {
                promise.reject(withError: RuntimeError.error(withMessage: "Self is nil"))
                return
            }

            // If already recording, stop first
            if self.isRecordingSession {
                self.bridgedLog("⚠️ Stopping existing recording session before starting new one")
                self.stopRecordingSession()
            }

            // Cancel any existing timer
            self.fixedDurationTimer?.cancel()
            self.fixedDurationTimer = nil

            // Verify the recorder pipeline (and so the target format) is available
            guard self.currentTapPipeline() != nil else {
                promise.reject(withError: RuntimeError.error(withMessage: "Target format not initialized"))
                return
            }

            // Generate file URL for this segment
            guard let outputDir = self.outputDirectory else {
                promise.reject(withError: RuntimeError.error(withMessage: "Output directory not set"))
                return
            }

            self.segmentCounter += 1
            let filename = String(format: "speech_%lld_%03d.wav", self.sessionTimestamp, self.segmentCounter)
            let fileURL = outputDir.appendingPathComponent(filename)

            // Store max duration for reference
            self.maxRecordingDuration = maxDurationSeconds
            self.recordingStartTime = Date()

            // Mark as manual segment (all simple recordings are manual)
            self.currentSegmentIsManual = true

            // Start the RT-safe recording session (worker queue + SPSC buffer)
            self.startRecordingSession(fileURL: fileURL)

            let now = Date()
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss.SSS"
            self.bridgedLog("🎙️ Recording started at \(formatter.string(from: now)) (max duration: \(Int(maxDurationSeconds))s)")

            // Start fixed duration timer. It fires on recordingControlQueue, so
            // its stop is serialized with every other start/stop (DUS-3305).
            let timer = DispatchSource.makeTimerSource(queue: self.recordingControlQueue)
            timer.schedule(deadline: .now() + maxDurationSeconds)
            timer.setEventHandler { [weak self] in
                guard let self = self else { return }
                self.bridgedLog("🛑 Recording auto-stopped (duration: \(Int(maxDurationSeconds))s reached)")
                self.stopRecordingInternal(wasManualStop: false)
            }
            timer.resume()
            self.fixedDurationTimer = timer

            promise.resolve(withResult: ())
        }

        return promise
    }

    /**
     * End recording early (before max duration is reached).
     * If no recording is active, this is a no-op.
     */
    public func endRecording() throws -> Promise<Void> {
        SleepCapture.shared.resumeAfterDreamRecording()
        let promise = Promise<Void>()

        recordingControlQueue.async { [weak self] in
            guard let self = self else {
                promise.reject(withError: RuntimeError.error(withMessage: "Self is nil"))
                return
            }

            if self.isRecordingSession {
                self.bridgedLog("🛑 Recording ended manually")
                self.stopRecordingInternal(wasManualStop: true)
            } else {
                self.bridgedLog("⚠️ endRecording called but no recording is active")
            }

            promise.resolve(withResult: ())
        }

        return promise
    }

    /**
     * Internal method to stop recording and fire callback
     * Must run on recordingControlQueue (DUS-3305).
     */
    private func stopRecordingInternal(wasManualStop: Bool) {
        // Cancel the timer
        self.fixedDurationTimer?.cancel()
        self.fixedDurationTimer = nil

        // Calculate actual duration
        var duration: Double = 0
        if let startTime = self.recordingStartTime {
            duration = Date().timeIntervalSince(startTime)
        }

        // Stop the recording session
        guard self.isRecordingSession else { return }
        processingQueue.sync { self.isRecordingSession = false }
        speechClassifier.stop()  // DUS-3437: release the classifier with the recording

        // Drain remaining samples synchronously
        processingQueue.sync { [weak self] in
            self?.drainAndProcess()
        }

        // Stop worker only if command recognition isn't also using it
        stopWorkerIfIdle()

        // Close file and get metadata
        guard let metadata = endCurrentSegmentWithoutCallback() else {
            self.bridgedLog("⚠️ No segment to close in stopRecordingInternal")
            return
        }

        // Process file and fire callback (no trimming for simple recording)
        processAndFireSegmentCallback(metadata: metadata, trimSeconds: 0)

        let endTime = Date()
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        self.bridgedLog("🛑 Recording ended at \(formatter.string(from: endTime)) (duration: \(String(format: "%.1f", duration))s, manual: \(wasManualStop))")
    }

    /**
     * Check if recording is currently active
     */
    public func isSegmentRecording() throws -> Promise<Bool> {
        let promise = Promise<Bool>()
        promise.resolve(withResult: self.isRecordingSession)
        return promise
    }

    /// Milliseconds since the current recording last heard speech; -1 when no
    /// recording is active or the speech classifier failed (DUS-2556). The
    /// first call of a recording starts the classifier (DUS-3437), so a
    /// recording nobody watches never runs it.
    public func getRecordingSilenceMs() throws -> Promise<Double> {
        let promise = Promise<Double>()
        if self.isRecordingSession {
            speechClassifier.activate()
        }
        if self.isRecordingSession, let ms = speechClassifier.silenceMs() {
            promise.resolve(withResult: ms)
        } else {
            promise.resolve(withResult: -1)
        }
        return promise
    }

    // MARK: - Worker Queue (RT-Safe Audio Processing)

    /// Start the recording session - activates worker to drain SPSC buffer and write to file
    /// Called when user starts recording (dream recording, day residue, etc.)
    /// Must run on recordingControlQueue (DUS-3305).
    private func startRecordingSession(fileURL: URL) {
        // The ring belongs to installTap's pipeline; recording never creates or
        // resets it (a reset while the tap is producing breaks the SPSC contract).
        // No pipeline means no tap to record from (DUS-3299).
        guard let pipeline = currentTapPipeline() else {
            bridgedLog("❌ Cannot start recording session: no recorder pipeline (targetFormat is nil)")
            return
        }
        // Start from "now": drop what queued up while nothing drained the ring.
        discardQueuedChunks(in: pipeline)
        recordingOverflowBaseline = pipeline.ring.overflows
        workerChunkCounter = 0  // Reset debug counters for new session
        // Reset the tap monitor's baseline with the counter, or its next tick compares the
        // fresh count against the pre-recording total and logs a false TAP STALLED (DUS-1861).
        // On tapControlQueue, where the monitor reads them (DUS-3296). Callers run on
        // recordingControlQueue, never on tapControlQueue (DUS-3305).
        tapControlQueue.sync {
            tapCallbackCounter = 0
            lastLoggedTapCount = 0
        }

        // Open file for writing at 16kHz format
        do {
            let segmentFile = try AVAudioFile(forWriting: fileURL, settings: pipeline.targetFormat.settings)
            segmentStartTime = Date()
            // Before the flag, so the worker never measures against a stale start.
            speechClassifier.reset(at: segmentStartTime ?? Date())
            // Published on processingQueue, so a worker that is already running
            // for command recognition sees the file before the flag (DUS-3305).
            processingQueue.sync {
                currentSegmentFile = segmentFile
                isRecordingSession = true
            }
            bridgedLog("🎙️ Recording session started: \(fileURL.lastPathComponent)")
        } catch {
            bridgedLog("❌ Failed to create segment file: \(error.localizedDescription)")
            return
        }

        // Start worker queue (shared between recording + command recognition)
        ensureWorkerRunning()
    }

    /// Start the SPSC-draining worker if it isn't already running. Idempotent —
    /// shared by recording sessions and live command recognition, so the worker
    /// stays up as long as EITHER sink is active. Must run on
    /// recordingControlQueue (DUS-3305).
    private func ensureWorkerRunning() {
        guard processingTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: processingQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            self?.drainAndProcess()
        }
        timer.resume()
        processingTimer = timer
    }

    /// Tear down the worker only when no sink needs it (neither recording nor
    /// command recognition active). Leaves the engine, tap, and SPSC buffer intact.
    /// Must run on recordingControlQueue (DUS-3305).
    private func stopWorkerIfIdle() {
        guard !isRecordingSession, !isCommandRecognitionActive else { return }
        processingTimer?.cancel()
        processingTimer = nil
    }

    /// Stop the recording session - drains remaining audio and closes file
    /// Must run on recordingControlQueue (DUS-3305).
    private func stopRecordingSession() {
        guard isRecordingSession else { return }

        processingQueue.sync { isRecordingSession = false }
        speechClassifier.stop()  // DUS-3437: release the classifier with the recording

        // Drain remaining samples synchronously
        processingQueue.sync { [weak self] in
            self?.drainAndProcess()
        }

        // Stop worker only if command recognition isn't also using it
        stopWorkerIfIdle()

        // Close file and get metadata
        guard let metadata = endCurrentSegmentWithoutCallback() else {
            bridgedLog("⚠️ No segment to close in stopRecordingSession")
            return
        }

        // Check for overflow during session
        if let pipeline = currentTapPipeline() {
            // A pipeline swapped mid-recording has its own count; clamp, don't go negative.
            let overflows = max(0, pipeline.ring.overflows - recordingOverflowBaseline)
            if overflows > 0 {
                bridgedLog("⚠️ Recording had \(overflows) buffer overflows (dropped audio)")
            }
        }

        // Process file (resample) and fire callback - no trim for explicit stop
        processAndFireSegmentCallback(metadata: metadata, trimSeconds: 0)
        bridgedLog("🛑 Recording session stopped")
    }

    /// Worker loop - drain SPSC ring buffer, resample, write to file
    /// Called every 10ms by the worker timer
    /// SIMPLIFIED: No VAD or silence detection - just resample and write
    private func drainAndProcess() {
        // Worker runs while EITHER sink needs audio: file recording or live command recognition.
        // One pipeline snapshot per pass: ring and converter stay consistent and
        // alive for the whole pass even if installTap swaps them (DUS-3299).
        guard isRecordingSession || isCommandRecognitionActive, let pipeline = currentTapPipeline() else { return }
        let spsc = pipeline.ring

        // Process all available chunks
        while let (samples48k, frameLength) = spsc.read() {
            // Skip empty chunks
            guard frameLength > 0 else { continue }

            // Log every ~1 second (10 chunks at ~100ms each)
            // Safe here: worker thread is NOT RT-constrained
            workerChunkCounter += 1
            if workerChunkCounter % 10 == 1 {
                bridgedLog("🎤 Tap→Worker | tap callbacks: \(tapCallbackCounter) | worker chunks: \(workerChunkCounter) | frames: \(frameLength) | queued: \(spsc.availableChunks)")
            }

            // 1. Resample 48kHz → 16kHz
            guard let samples16k = resampleOnWorker(samples48k, frameLength: frameLength, pipeline: pipeline) else {
                continue
            }

            // DISABLED: VAD/silence detection
            // let audioIsLoud = runVADOnWorker(samples16k)
            // handleSilenceDetectionOnWorker(audioIsLoud: audioIsLoud)

            // Silence reading for the app (DUS-2556/DUS-3437): copies the chunk
            // to the classifier's own queue, never waits, never stops anything.
            if isRecordingSession {
                speechClassifier.track(samples16k)
            }

            // 2. Write to file (recording sink)
            if isRecordingSession, let segmentFile = currentSegmentFile {
                do {
                    try segmentFile.write(from: samples16k)
                } catch {
                    // Silent fail to avoid log spam
                }
            }

            // 3. Feed live command recognition (speech sink) — same 16kHz buffer.
            if isCommandRecognitionActive {
                commandRequest?.append(samples16k)
            }
        }
    }

    /// Resample raw 48kHz samples to 16kHz on worker queue
    /// - Parameters:
    ///   - samples48k: Pointer to 48kHz float samples from SPSC buffer
    ///   - frameLength: Number of frames in the buffer
    ///   - pipeline: The caller's snapshot; its formats match the ring the samples came from
    /// - Returns: AVAudioPCMBuffer at 16kHz or nil on failure
    private func resampleOnWorker(_ samples48k: UnsafePointer<Float>, frameLength: Int, pipeline: TapPipeline) -> AVAudioPCMBuffer? {
        let inputFormat = pipeline.inputFormat
        let converter = pipeline.converter
        let targetFormat = pipeline.targetFormat

        // Create input buffer wrapper around the raw samples
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(frameLength)) else {
            return nil
        }
        inputBuffer.frameLength = AVAudioFrameCount(frameLength)

        // Copy samples into input buffer
        if let destPtr = inputBuffer.floatChannelData?[0] {
            memcpy(destPtr, samples48k, frameLength * MemoryLayout<Float>.size)
        }

        // Calculate output frame capacity based on sample rate ratio
        let sampleRateRatio = targetFormat.sampleRate / inputFormat.sampleRate
        let outputFrameCapacity = AVAudioFrameCount(Double(frameLength) * sampleRateRatio)

        // Create output buffer at target format (16kHz)
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputFrameCapacity) else {
            return nil
        }

        var error: NSError?
        var inputConsumed = false
        let inputBlock: AVAudioConverterInputBlock = { inNumPackets, outStatus in
            if inputConsumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            inputConsumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        converter.convert(to: outputBuffer, error: &error, withInputFrom: inputBlock)

        if let error = error {
            bridgedLog("⚠️ Worker resample error: \(error.localizedDescription)")
            return nil
        }

        return outputBuffer
    }

    // MARK: - Player Node Helpers

    private func getCurrentPlayerNode() -> AVAudioPlayerNode? {
        // For now, always use player A. Later we can implement switching for crossfading
        switch activePlayer {
        case .playerA:
            return audioPlayerNodeA
        case .playerB:
            return audioPlayerNodeB
        case .playerC:
            return audioPlayerNodeC
        case .none:
            // Default to player A for first use
            activePlayer = .playerA
            return audioPlayerNodeA
        }
    }

    private func getPlayerEnum(for node: AVAudioPlayerNode?) -> ActivePlayer {
        guard let node = node else { return .none }
        if node === audioPlayerNodeA { return .playerA }
        if node === audioPlayerNodeB { return .playerB }
        if node === audioPlayerNodeC { return .playerC }
        return .none
    }

    private func getNodeName(for node: AVAudioPlayerNode?) -> String {
        guard let node = node else { return "NONE" }
        if node === audioPlayerNodeA { return "A" }
        if node === audioPlayerNodeB { return "B" }
        if node === audioPlayerNodeC { return "C" }
        if node === audioPlayerNodeD { return "D (Ambient)" }
        return "UNKNOWN"
    }

    /// `play()` through the ObjC exception boundary (DUS-4305). After a failed engine recovery
    /// the engine stays stopped, and on iOS 17 `play()` on a node whose engine is not running
    /// raises an NSException (`required condition is false: _engine->IsRunning()`) that no Swift
    /// do/catch can see, so the app traps. Caught here, it becomes an ordinary thrown error the
    /// caller handles like any other playback failure.
    private func playThroughBoundary(_ node: AVAudioPlayerNode, site: String) throws {
        do {
            try ObjCExceptionCatcher.play(node)
        } catch {
            bridgedLog("⚠️ SKIPPED PLAY — play() raised at \(site) (Node \(getNodeName(for: node))): \(error.localizedDescription)")
            throw error
        }
    }

    private func scheduleMoreLoops(audioFile: AVAudioFile, playerNode: AVAudioPlayerNode) {
        guard self.shouldLoopPlayback else {
            return
        }

        // Schedule 3 more iterations
        playerNode.scheduleFile(audioFile, at: nil, completionHandler: nil)
        playerNode.scheduleFile(audioFile, at: nil, completionHandler: nil)
        playerNode.scheduleFile(audioFile, at: nil) { [weak self] in
            // Recursive scheduling for continuous looping
            self?.scheduleMoreLoops(audioFile: audioFile, playerNode: playerNode)
        }
    }

    private func scheduleMoreAmbientLoops(audioFile: AVAudioFile, playerNode: AVAudioPlayerNode) {
        guard self.isAmbientLoopPlaying else {
            return
        }

        // Schedule 3 more iterations
        playerNode.scheduleFile(audioFile, at: nil, completionHandler: nil)
        playerNode.scheduleFile(audioFile, at: nil, completionHandler: nil)
        playerNode.scheduleFile(audioFile, at: nil) { [weak self] in
            // Recursive scheduling for continuous looping
            self?.scheduleMoreAmbientLoops(audioFile: audioFile, playerNode: playerNode)
        }
    }

    // MARK: - Now Playing (Lock Screen Controls)

    /// Setup remote command center for lock screen controls
    private var remoteCommandsConfigured = false

    private func setupRemoteCommandCenter() {
        // Only setup once
        guard !remoteCommandsConfigured else { return }
        remoteCommandsConfigured = true

        let commandCenter = MPRemoteCommandCenter.shared()

        // Play command
        commandCenter.playCommand.isEnabled = true
        commandCenter.playCommand.addTarget { [weak self] event in
            guard let self = self else { return .commandFailed }

            self.bridgedLog("🎵 Now Playing: Play command received")

            // Resume playback
            if let playerNode = self.currentPlayerNode {
                if !playerNode.isPlaying {
                    guard (try? self.playThroughBoundary(playerNode, site: "remote play")) != nil else {
                        return .commandFailed
                    }
                    self.updateNowPlayingPlaybackState(isPlaying: true)
                    DispatchQueue.main.async {
                        self.startPlayTimer()
                    }
                    // Notify JS/UI that play was triggered from lock screen
                    self.playCallback?()
                }
            }

            return .success
        }

        // Pause command
        commandCenter.pauseCommand.isEnabled = true
        commandCenter.pauseCommand.addTarget { [weak self] event in
            guard let self = self else { return .commandFailed }

            self.bridgedLog("🎵 Now Playing: Pause command received")

            // Pause playback
            if let playerNode = self.currentPlayerNode {
                if playerNode.isPlaying {
                    playerNode.pause()
                    self.stopPlayTimer()
                    self.updateNowPlayingPlaybackState(isPlaying: false)
                    // Notify JS/UI that pause was triggered from lock screen
                    self.pauseCallback?()
                }
            }

            return .success
        }

        // Toggle play/pause (for headphone controls)
        commandCenter.togglePlayPauseCommand.isEnabled = true
        commandCenter.togglePlayPauseCommand.addTarget { [weak self] event in
            guard let self = self else { return .commandFailed }

            self.bridgedLog("🎵 Now Playing: Toggle play/pause")

            if let playerNode = self.currentPlayerNode {
                if playerNode.isPlaying {
                    playerNode.pause()
                    self.stopPlayTimer()
                    self.updateNowPlayingPlaybackState(isPlaying: false)
                    // Notify JS/UI that pause was triggered from lock screen/headphones
                    self.pauseCallback?()
                } else {
                    guard (try? self.playThroughBoundary(playerNode, site: "remote toggle")) != nil else {
                        return .commandFailed
                    }
                    self.updateNowPlayingPlaybackState(isPlaying: true)
                    DispatchQueue.main.async {
                        self.startPlayTimer()
                    }
                    // Notify JS/UI that play was triggered from lock screen/headphones
                    self.playCallback?()
                }
            }

            return .success
        }

        // Seek command (scrubbing on lock screen)
        commandCenter.changePlaybackPositionCommand.isEnabled = true
        commandCenter.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self = self,
                  let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }

            let targetTime = positionEvent.positionTime
            self.bridgedLog("🎵 Now Playing: Seek to \(targetTime)s")

            // Convert to milliseconds and seek
            let targetMs = Double(targetTime * 1000)

            // Call existing seek method
            do {
                _ = try self.seekToPlayer(time: targetMs)

                // Update Now Playing position immediately after seek
                if let audioFile = self.currentAudioFile {
                    let durationSeconds = Double(audioFile.length) / audioFile.fileFormat.sampleRate
                    self.updateNowPlayingInfo(
                        title: self.currentTrackTitle,
                        artist: nil,
                        duration: durationSeconds,
                        currentTime: targetTime
                    )
                }

                return .success
            } catch {
                self.bridgedLog("❌ Seek failed: \(error)")
                return .commandFailed
            }
        }

        // Next track command (skip forward)
        commandCenter.nextTrackCommand.isEnabled = true
        commandCenter.nextTrackCommand.addTarget { [weak self] event in
            guard let self = self else { return .commandFailed }

            self.bridgedLog("⏭️  Now Playing: Next track command")

            // Call the callback if registered
            if let callback = self.nextTrackCallback {
                callback()
                return .success
            }

            return .commandFailed
        }

        // Previous track command (skip backward)
        commandCenter.previousTrackCommand.isEnabled = true
        commandCenter.previousTrackCommand.addTarget { [weak self] event in
            guard let self = self else { return .commandFailed }

            self.bridgedLog("⏮️  Now Playing: Previous track command")

            // Call the callback if registered
            if let callback = self.previousTrackCallback {
                callback()
                return .success
            }

            return .commandFailed
        }
    }

    /// Update Now Playing info on lock screen
    private func updateNowPlayingInfo(
        title: String,
        artist: String? = nil,
        duration: Double,
        currentTime: Double
    ) {
        var nowPlayingInfo = [String: Any]()

        // Track metadata
        nowPlayingInfo[MPMediaItemPropertyTitle] = title
        nowPlayingInfo[MPMediaItemPropertyArtist] = artist ?? self.currentTrackArtist

        // Timing
        nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = duration
        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = 1.0

        // CRITICAL: Mark as NOT a live stream to enable lock screen scrubbing
        nowPlayingInfo[MPNowPlayingInfoPropertyIsLiveStream] = false

        // Artwork (optional)
        if let artwork = self.nowPlayingArtwork {
            nowPlayingInfo[MPMediaItemPropertyArtwork] = artwork
        }

        // Update the info center
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo

        // Cache values
        self.currentTrackTitle = title
        if let artist = artist {
            self.currentTrackArtist = artist
        }
        self.currentTrackDuration = duration
    }

    /// Update only playback state (for pause/resume without recalculating everything)
    private func updateNowPlayingPlaybackState(isPlaying: Bool) {
        guard var nowPlayingInfo = MPNowPlayingInfoCenter.default().nowPlayingInfo else {
            return
        }

        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0

        // Use cached lastValidPosition (in ms) - more reliable than querying paused player
        let currentTimeSeconds = self.lastValidPosition / 1000.0
        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(0, currentTimeSeconds)

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
    }

    /// Clear Now Playing info from lock screen
    private func clearNowPlayingInfo() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        bridgedLog("🎵 Now Playing info cleared")
    }

    // MARK: - File Writing Methods

    private func trimLastSeconds(_ seconds: Double, fromFileAt url: URL) throws {
        guard seconds > 0 else { return }

        // Read the original file
        let originalFile = try AVAudioFile(forReading: url)
        let format = originalFile.processingFormat
        let sampleRate = format.sampleRate
        let totalFrames = originalFile.length
        let originalDuration = Double(totalFrames) / sampleRate

        // Calculate frames to keep (remove last N seconds)
        let framesToRemove = AVAudioFramePosition(seconds * sampleRate)
        let framesToKeep = max(0, totalFrames - framesToRemove)

        guard framesToKeep > 0 else {
            bridgedLog("⚠️ Trim would remove entire file, skipping")
            return
        }

        // Create temp file
        let tempURL = url.deletingLastPathComponent()
            .appendingPathComponent("temp_trim_\(UUID().uuidString).wav")
        let trimmedFile = try AVAudioFile(forWriting: tempURL, settings: format.settings)

        // Read and write frames in chunks
        let bufferSize: AVAudioFrameCount = 4096
        var framesRead: AVAudioFramePosition = 0

        while framesRead < framesToKeep {
            let framesToRead = min(bufferSize, AVAudioFrameCount(framesToKeep - framesRead))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: framesToRead) else {
                throw RuntimeError.error(withMessage: "Failed to create buffer for trimming")
            }

            try originalFile.read(into: buffer, frameCount: framesToRead)
            try trimmedFile.write(from: buffer)

            framesRead += AVAudioFramePosition(buffer.frameLength)
        }

        // Replace original with trimmed version
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: tempURL, to: url)

        let trimmedDuration = Double(framesToKeep) / sampleRate
        bridgedLog("✂️ Trim: \(String(format: "%.1f", originalDuration))s original → removed \(String(format: "%.1f", seconds))s silence → \(String(format: "%.1f", trimmedDuration))s final")
    }


    /// Ends the current segment and returns metadata for later callback
    /// Use this when you need to process the audio file before firing the callback
    /// Returns: Tuple with (filename, filePath, fileURL, isManual) or nil if no segment
    private func endCurrentSegmentWithoutCallback() -> (filename: String, filePath: String, fileURL: URL, isManual: Bool)? {
        guard let segmentFile = currentSegmentFile else { return nil }

        // Get file info before closing
        let filename = segmentFile.url.lastPathComponent
        let fileURL = segmentFile.url

        // Get relative path from Documents directory for cross-device compatibility
        let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].path
        let absolutePath = segmentFile.url.path
        let filePath = absolutePath.replacingOccurrences(of: documentsPath + "/", with: "")

        let isManual = self.currentSegmentIsManual

        // Close the file
        currentSegmentFile = nil
        segmentStartTime = nil
        silenceCounter = 0

        return (filename: filename, filePath: filePath, fileURL: fileURL, isManual: isManual)
    }

    /// Process a segment with trim + resample, then fire callback
    /// Use this for ALL manual segments to ensure proper playback speed
    private func processAndFireSegmentCallback(metadata: (filename: String, filePath: String, fileURL: URL, isManual: Bool), trimSeconds: Double) {
        // Trim silence from the end
        do {
            try self.trimLastSeconds(trimSeconds, fromFileAt: metadata.fileURL)
        } catch {
            bridgedLog("⚠️ Failed to trim silence: \(error.localizedDescription)")
        }

        // Note: 16kHz files are kept as-is - expo-av, SFSpeechRecognizer, and Groq all handle 16kHz fine

        // Read the actual processed file duration
        var actualDuration: Double = 0
        do {
            let processedFile = try AVAudioFile(forReading: metadata.fileURL)
            actualDuration = Double(processedFile.length) / processedFile.processingFormat.sampleRate
        } catch {
            bridgedLog("⚠️ Failed to read processed file: \(error.localizedDescription)")
        }

        // Fire callback with processed file info
        if let callback = self.segmentCallback {
            callback(metadata.filename, metadata.filePath, metadata.isManual, actualDuration)
        } else {
            bridgedLog("⚠️ No callback set for segment")
        }
    }

    // MARK: - Playback Methods

    public func startPlayer(uri: String?, httpHeaders: Dictionary<String, String>?, startVolume: Double?) throws -> Promise<String> {
        let promise = Promise<String>()

        // Return immediately and process in background
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                promise.reject(withError: RuntimeError.error(withMessage: "Self is nil"))
                return
            }

            do {
                try self.setupAudioEngine()

                // Engine not running at startPlayer entry (e.g. a route change stopped it and
                // recovery hasn't run yet, or already failed) — attempt the retry before
                // scheduling playback. Errors are logged, not thrown: startPlayer continues
                // exactly as before either way, and the DUS-969 play guard below still decides
                // whether the eventual play() actually runs (DUS-1714). This call runs on
                // DispatchQueue.global(qos: .userInitiated), never engineControlQueue.
                if let engine = self.audioEngine, !engine.isRunning {
                    self.bridgedLog("⚠️ ENGINE NOT RUNNING at startPlayer entry — attempting recovery")
                    do {
                        try self.ensureEngineRunning()
                    } catch {
                        self.bridgedLog("⚠️ ensureEngineRunning() retry failed: \(error.localizedDescription)")
                    }
                }

                // Note: Remote commands are NOT set up here - they're only set up
                // when updateNowPlaying() is explicitly called (evening phases only)

                guard let uri = uri, !uri.isEmpty else {
                    self.bridgedLog("❌ PLAYBACK: No URI provided")
                    promise.reject(withError: RuntimeError.error(withMessage: "URI is required for playback"))
                    return
                }

                self.currentPlaybackURI = uri

                // Handle all URLs the same way with AVAudioFile
                let url: URL
                if uri.hasPrefix("http") {
                    url = URL(string: uri)!
                } else if uri.hasPrefix("file://") {
                    url = URL(string: uri)!
                } else {
                    url = URL(fileURLWithPath: uri)
                }

                // For local files, check if file exists
                if !uri.hasPrefix("http") {
                    if !FileManager.default.fileExists(atPath: url.path) {
                        self.bridgedLog("❌ PLAYBACK: File not found - \(url.lastPathComponent)")
                        promise.reject(withError: RuntimeError.error(withMessage: "Audio file does not exist at path: \(uri)"))
                        return
                    }
                }

                // Load the audio file
                let audioFile: AVAudioFile
                if uri.hasPrefix("http") {
                    let data = try Data(contentsOf: url)
                    let tempURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("temp_audio_\(UUID().uuidString).m4a")
                    try data.write(to: tempURL)
                    audioFile = try AVAudioFile(forReading: tempURL)
                } else {
                    audioFile = try AVAudioFile(forReading: url)
                }

                self.currentAudioFile = audioFile

                // Reset starting frame offset (playing from beginning)
                self.startingFrameOffset = 0

                // Get the current player node (will alternate for crossfading in future)
                guard let playerNode = self.getCurrentPlayerNode() else {
                    promise.reject(withError: RuntimeError.error(withMessage: "Failed to get player node"))
                    return
                }

                // DUS-3349: a pause fade still running must not pause or
                // re-volume the new track.
                self.mainTrackFade.cancel()
                self.currentPlayerNode = playerNode

                // Stop any current playback on this node
                playerNode.stop()

                // CON-4: a starting volume given by the caller becomes the
                // playback volume before the node plays, so the track never
                // plays at the previous (stale) volume until a later setVolume.
                if let startVolume = startVolume, !startVolume.isNaN {
                    self.playbackVolume = Float(min(max(startVolume, 0.0), 1.0))
                }

                // Set volume (use playbackVolume if set, otherwise default to 1.0)
                // CON-4: the node's resting volume is read first, because a
                // node that starts below it ramps down over its first ~15 ms
                // and leaks a burst; startSeamlessLoop covers that ramp.
                let restingVolume = playerNode.volume
                playerNode.volume = self.playbackVolume

                // Schedule file for playback
                if self.shouldLoopPlayback {
                    // CRITICAL: Set looping file URI before starting seamless loop
                    self.currentLoopingFileURI = url.absoluteString
                    // Use crossfade looping for seamless M4A loops
                    self.startSeamlessLoop(
                        audioFile: audioFile,
                        url: url,
                        startsBelowRestingVolume: self.playbackVolume < restingVolume
                    )
                } else {
                    // Non-looping: schedule file with completion handler that stops the player
                    playerNode.scheduleFile(audioFile, at: nil) { [weak self] in
                        guard let self = self else { return }

                        // Get current position when completion fires
                        var currentPos: Double = 0
                        if let nodeTime = playerNode.lastRenderTime,
                           let playerTime = playerNode.playerTime(forNodeTime: nodeTime) {
                            currentPos = Double(playerTime.sampleTime) / audioFile.fileFormat.sampleRate
                        }

                        // DO NOT call stop() here - this completion handler fires when the buffer is SCHEDULED,
                        // not when playback ends. Calling stop() here causes premature audio cutoff.
                        // The timer-based detection (60ms polling of isPlaying) handles actual playback completion.
                    }
                }

                // Play on main queue
                DispatchQueue.main.async {
                    self.didEmitPlaybackEnd = false
                    self.startPlayTimer()

                    // endEngineSession() can stop and nil the engine between this
                    // block being queued on main and it running, and a later
                    // session can install a fresh engine, leaving this captured
                    // node detached. play() on a node whose engine is missing or
                    // stopped raises an ObjC exception that no Swift do/catch can
                    // catch, so it traps the process. Key the check on the node's
                    // own engine (as :3406 does) using the isRunning test the
                    // teardown uses (:943) — self.audioEngine would be the wrong
                    // subject, since it may be a new engine this node is not on.
                    // This narrows the window; it does not close it, as the check
                    // and the play are not atomic with a teardown on another queue.
                    // A phone call during an alarm stops the engine inside that
                    // window and play() trapped (DUS-3322), so the play itself runs
                    // inside ObjCExceptionCatcher, as the reconnect and tap installs
                    // do (:570, :1144); a caught exception skips the play as below.
                    if let engine = playerNode.engine, engine.isRunning {
                        do {
                            try ObjCExceptionCatcher.play(playerNode)
                            self.bridgedLog("🎵 PLAYING on Node \(self.getNodeName(for: playerNode)): \(url.lastPathComponent)")
                        } catch {
                            self.bridgedLog("⚠️ SKIPPED PLAY — play() raised (Node \(self.getNodeName(for: playerNode))): \(error.localizedDescription)")
                        }
                    } else {
                        self.bridgedLog("⚠️ SKIPPED PLAY — engine torn down before main-queue play (Node \(self.getNodeName(for: playerNode)))")
                    }

                    // Update Now Playing with track info
                    let filename = url.lastPathComponent
                    let title = filename.replacingOccurrences(of: ".mp3", with: "")
                                       .replacingOccurrences(of: ".m4a", with: "")
                                       .replacingOccurrences(of: ".wav", with: "")
                    let duration = Double(audioFile.length) / audioFile.fileFormat.sampleRate
                    self.updateNowPlayingInfo(
                        title: title,
                        artist: nil,
                        duration: duration,
                        currentTime: 0
                    )

                    promise.resolve(withResult: uri)
                }

            } catch {
                self.bridgedLog("❌ Playback error: \(error.localizedDescription)")
                promise.reject(withError: RuntimeError.error(withMessage: "Playback error: \(error.localizedDescription)"))
            }
        }

        return promise
    }

    // MARK: - Seamless Loop Methods

    /// Silence for the start node to render while its volume change applies.
    private static let loopLeadInSeconds: Double = 0.05
    /// DUS-4305: shortest wait before a loop crossfade that play() refused is tried again.
    private static let loopRetryMinDelay: TimeInterval = 5.0

    private func startSeamlessLoop(audioFile: AVAudioFile, url: URL, startsBelowRestingVolume: Bool) {
        guard let primaryNode = self.currentPlayerNode else { return }

        // CON-4: a node that starts below its resting volume ramps down over
        // its first ~15 ms and leaks a burst (see scheduleSilentLeadIn).
        if startsBelowRestingVolume {
            self.scheduleSilentLeadIn(on: primaryNode)
        }

        // Schedule first playback
        primaryNode.scheduleFile(audioFile, at: nil, completionHandler: nil)
        // Pre-schedule next iteration to prevent gaps (maintains buffer queue)
        primaryNode.scheduleFile(audioFile, at: nil, completionHandler: nil)

        // Calculate when to trigger crossfade (loopCrossfadeDuration before end)
        let totalDuration = Double(audioFile.length) / audioFile.fileFormat.sampleRate
        let crossfadeStartTime = max(0, totalDuration - self.loopCrossfadeDuration)

        // Schedule crossfade timer
        self.scheduleLoopCrossfade(after: crossfadeStartTime, audioFile: audioFile, url: url)
    }

    private func scheduleLoopCrossfade(after delay: TimeInterval, audioFile: AVAudioFile, url: URL) {
        // Cancel any existing timer
        self.loopCrossfadeTimer?.cancel()
        self.loopCrossfadeTimer = nil

        // A crossfade armed before a seek must not fire after it — cancel()
        // alone can't stop a handler that has already been queued.
        seekStateLock.lock()
        let armedGeneration = seekGeneration
        seekStateLock.unlock()

        // Create new timer
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + delay)

        timer.setEventHandler { [weak self] in
            guard let self = self else { return }

            // Check if looping is still enabled
            guard self.shouldLoopPlayback else {
                return
            }

            // Serialize against seeks; re-check staleness inside the block
            // in case a seek queued between fire and execution.
            self.playerMutationQueue.async {
                guard !self.isSeekSuperseded(armedGeneration) else {
                    return
                }
                self.triggerSeamlessLoopCrossfade(audioFile: audioFile, url: url)
            }
        }

        self.loopCrossfadeTimer = timer
        timer.resume()
    }

    private func triggerSeamlessLoopCrossfade(audioFile: AVAudioFile, url: URL) {
        guard self.shouldLoopPlayback,
              !self.isLoopCrossfadeActive,
              url.absoluteString == self.currentLoopingFileURI else {
            return
        }

        self.isLoopCrossfadeActive = true

        // Get alternate player node
        let newNode: AVAudioPlayerNode
        let oldNode = self.currentPlayerNode!

        // 3-node rotation: A→B→C→A
        switch self.activePlayer {
        case .playerA:
            newNode = self.audioPlayerNodeB!
        case .playerB:
            newNode = self.audioPlayerNodeC!
        case .playerC:
            newNode = self.audioPlayerNodeA!
        case .none:
            newNode = self.audioPlayerNodeA!
        }

        let totalDuration = Double(audioFile.length) / audioFile.fileFormat.sampleRate

        // Prepare new node
        // CON-4: read the node's resting volume before it is set to 0. A node
        // that last faded out rests at 0; one reset by stopPlayer, or left
        // part-way through a fade, rests above it and would leak a burst.
        let restingVolume = newNode.volume
        newNode.stop()
        newNode.reset()
        newNode.volume = 0.0
        if restingVolume > 0 {
            self.scheduleSilentLeadIn(on: newNode)
        }
        newNode.scheduleFile(audioFile, at: nil, completionHandler: nil)
        // Pre-schedule next iteration to prevent gaps (maintains buffer queue)
        newNode.scheduleFile(audioFile, at: nil, completionHandler: nil)

        let crossfadeStartTime = max(0, totalDuration - self.loopCrossfadeDuration)
        do {
            try self.playThroughBoundary(newNode, site: "loop crossfade")
        } catch {
            // The engine is stopped (DUS-4305: a failed recovery). Leave the current node as it
            // is and try the crossfade again one loop later, so the loop carries on once a later
            // recovery or restart brings the engine back. The next attempt stops and resets
            // this node before scheduling it again.
            // The retry waits at least loopRetryMinDelay so a file shorter than the crossfade
            // cannot spin on an immediate timer while the engine stays down.
            self.isLoopCrossfadeActive = false
            self.scheduleLoopCrossfade(after: max(crossfadeStartTime, Self.loopRetryMinDelay), audioFile: audioFile, url: url)
            return
        }

        // Schedule next crossfade IMMEDIATELY (before crossfade completes)
        // This ensures timing is relative to when playback STARTED, not when fade finishes
        self.scheduleLoopCrossfade(after: crossfadeStartTime, audioFile: audioFile, url: url)

        // Crossfade - use actual node volume, not stored playbackVolume.
        // Both fade timers are tracked so a seek can cancel them — otherwise
        // the fade-out completion stop()s the node the seek just rescheduled.
        let fadeOut = self.fadeVolume(node: oldNode, from: oldNode.volume, to: 0.0, duration: self.loopCrossfadeDuration) {
            oldNode.stop()
            oldNode.reset()
        }

        let fadeIn = self.fadeVolume(node: newNode, from: 0.0, to: self.playbackVolume, duration: self.loopCrossfadeDuration) { [weak self] in
            guard let self = self else { return }
            // Update current player reference and reset flag
            self.currentPlayerNode = newNode
            self.activePlayer = self.getPlayerEnum(for: newNode)
            self.isLoopCrossfadeActive = false
        }

        self.loopFadeTimers = [fadeOut, fadeIn]
    }

    /// CON-4: a volume change on an AVAudioPlayerNode is applied as a ~15 ms
    /// ramp when the mixer next renders the node, so a node resting at 1.0
    /// that starts at 0 plays its first samples while ramping down (a burst
    /// at 0%). Setting the volume earlier does not help: an idle node's change
    /// waits for its first render. Scheduling this short silence first makes
    /// the ramp happen during silence. Position reads ahead by this lead-in
    /// for as long as this node stays current (until a seek, the next
    /// startPlayer, or a loop crossfade hands over to another node).
    private func scheduleSilentLeadIn(on node: AVAudioPlayerNode) {
        let format = node.outputFormat(forBus: 0)
        let frames = AVAudioFrameCount(format.sampleRate * Self.loopLeadInSeconds)
        guard frames > 0,
              let leadIn = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        leadIn.frameLength = frames
        for buffer in UnsafeMutableAudioBufferListPointer(leadIn.mutableAudioBufferList) {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        node.scheduleBuffer(leadIn, completionHandler: nil)
    }

    public func setLoopEnabled(enabled: Bool) throws -> Promise<String> {
        let promise = Promise<String>()

        let previousState = self.shouldLoopPlayback
        self.shouldLoopPlayback = enabled
        let status = enabled ? "enabled" : "disabled"

        bridgedLog("🔁 setLoopEnabled: \(status) (was: \(previousState ? "enabled" : "disabled"))")
        bridgedLog("   currentPlayerNode: \(self.getNodeName(for: self.currentPlayerNode)), playing: \(self.currentPlayerNode?.isPlaying ?? false)")
        bridgedLog("   currentLoopingFileURI: \(self.currentLoopingFileURI ?? "nil")")

        promise.resolve(withResult: "Loop \(status)")
        return promise
    }

    public func stopPlayer() throws -> Promise<String> {
        let promise = Promise<String>()

        self.bridgedLog("🛑 STOPPING Node \(self.getNodeName(for: self.currentPlayerNode)) (stopPlayer called)")

        // DUS-3349: end any pause/resume fade before the nodes are reset.
        self.mainTrackFade.cancel()

        // Cancel loop crossfade timer
        self.loopCrossfadeTimer?.cancel()
        self.loopCrossfadeTimer = nil
        self.isLoopCrossfadeActive = false
        // DUS-3323: an in-flight crossfade's fade-in completion would set
        // currentPlayerNode/activePlayer back to its node after this stop.
        self.cancelLoopFades()

        // Stop AND RESET all three playback nodes. A loop crossfades
        // A→B→C→A (triggerSeamlessLoopCrossfade), so a loop stopped on its
        // third pass is playing on C. DUS-3323: C used to be skipped here, so
        // the annoying alarm kept ringing into the dream recording.
        if let playerA = self.audioPlayerNodeA {
            playerA.stop()
            playerA.reset()  // Clear all scheduled buffers and reset state
            playerA.volume = 1.0 // Reset volume
        }

        if let playerB = self.audioPlayerNodeB {
            playerB.stop()
            playerB.reset()  // Clear all scheduled buffers and reset state
            playerB.volume = 1.0 // Reset volume
        }

        if let playerC = self.audioPlayerNodeC {
            playerC.stop()
            playerC.reset()  // Clear all scheduled buffers and reset state
            playerC.volume = 1.0 // Reset volume
        }

        self.bridgedLog("   playback nodes still playing after stop: \(self.anyPlayerNodePlaying())")

        // NOTE: Ambient loop (Player D) is NOT stopped here.
        // JS layer manages ambient lifecycle explicitly via stopAmbientLoop()
        // to allow proper fade outs. See NitroSoundManager.stopAmbientLoop()

        self.currentPlayerNode = nil

        // Clear the audio file reference
        self.currentAudioFile = nil

        // Stop the play timer
        self.stopPlayTimer()

        // Reset active player state
        self.activePlayer = .none

        // Clear loop state
        self.shouldLoopPlayback = false
        self.currentPlaybackURI = nil

        // Reset position cache
        self.lastValidPosition = 0.0

        // Clear Now Playing info
        self.clearNowPlayingInfo()

        // Keep the unified engine running for recording or future playback
        promise.resolve(withResult: "Player stopped")

        return promise
    }

    public func pausePlayer() throws -> Promise<String> {
        let promise = Promise<String>()

        if let playerNode = self.currentPlayerNode {
            // DUS-3349: fade out over 0.1 s before pausing, like the ambient
            // loop below, so the pause doesn't click. During a loop crossfade
            // two fades already own the node volumes: pause at once, as before.
            if self.isLoopCrossfadeActive {
                playerNode.pause()
            } else {
                self.mainTrackFade.pause(node: playerNode)
            }

            // Also pause ambient loop if playing (uses dedicated Player D)
            // Use micro-fade to avoid audio click. The target volume is kept
            // by ambientVolume, so resume returns to the latest setting.
            if isAmbientLoopPlaying, let playerD = audioPlayerNodeD {
                // Quick fade out (100ms) then pause — skipped if a resume
                // superseded the fade before it finished
                self.ambientVolume.rampDown(node: playerD, duration: 0.1, stopping: false) { finished in
                    if finished {
                        playerD.pause()
                    }
                }
            }

            self.stopPlayTimer()
            self.didEmitPlaybackEnd = true  // Prevent native listener from firing while paused
            self.updateNowPlayingPlaybackState(isPlaying: false)
            promise.resolve(withResult: "Player paused")
        } else {
            promise.reject(withError: RuntimeError.error(withMessage: "No active player node"))
        }

        return promise
    }

    public func resumePlayer() throws -> Promise<String> {
        let promise = Promise<String>()

        if let playerNode = self.currentPlayerNode {
            // DUS-4305: each play() goes through the ObjC exception boundary;
            // a stopped engine rejects the resume instead of trapping.
            do {
                // DUS-3349: fade in over 0.1 s, like the ambient loop below, so
                // the resume doesn't click.
                if self.isLoopCrossfadeActive {
                    try self.playThroughBoundary(playerNode, site: "resumePlayer")
                } else {
                    try self.mainTrackFade.resume(node: playerNode)
                }
            } catch {
                self.bridgedLog("⚠️ resumePlayer: play() raised (Node \(self.getNodeName(for: playerNode))): \(error.localizedDescription)")
                promise.reject(withError: RuntimeError.error(withMessage: "Resume failed: \(error.localizedDescription)"))
                return promise
            }

            // Also resume ambient loop if it was playing (uses dedicated Player D)
            // Use micro-fade to avoid audio click
            if isAmbientLoopPlaying, let playerD = audioPlayerNodeD {
                if !playerD.isPlaying {
                    playerD.volume = 0.0  // Start at 0
                }
                do {
                    try self.playThroughBoundary(playerD, site: "resumePlayer ambient")
                    // Quick fade in (100ms) to the current target — the latest
                    // setAmbientVolume, not the level the pause started from
                    self.ambientVolume.rampUp(node: playerD, duration: 0.1)
                } catch {
                    // The main track is already playing, so the resume stands; only the
                    // ambient loop is dropped, and the log says so.
                    self.bridgedLog("⚠️ resumePlayer: ambient play() raised, ambient loop dropped: \(error.localizedDescription)")
                    self.isAmbientLoopPlaying = false
                    playerD.stop()
                    playerD.reset()
                }
            }

            self.updateNowPlayingPlaybackState(isPlaying: true)
            DispatchQueue.main.async {
                self.startPlayTimer()
            }
            promise.resolve(withResult: "Player resumed")
        } else {
            promise.reject(withError: RuntimeError.error(withMessage: "No active player node"))
        }

        return promise
    }

    public func seekToPlayer(time: Double) throws -> Promise<String> {
        let promise = Promise<String>()

        // Claim a generation synchronously — later calls supersede this one.
        seekStateLock.lock()
        seekGeneration &+= 1
        let generation = seekGeneration
        isSeekInFlight = true
        seekStateLock.unlock()

        // Optimistic position cache: polls during the seek window report the
        // target, not the stale pre-seek position. Re-clamped precisely below,
        // and rolled back if the seek can't run at all.
        let previousValidPosition = self.lastValidPosition
        self.lastValidPosition = max(0, time)

        playerMutationQueue.async { [weak self] in
            guard let self = self else {
                promise.reject(withError: RuntimeError.error(withMessage: "Sound deallocated"))
                return
            }

            // Superseded while queued → skip ALL work. The newest seek owns
            // the node; this one never even stops it.
            if self.isSeekSuperseded(generation) {
                promise.resolve(withResult: "Seek superseded")
                return
            }

            guard let playerNode = self.currentPlayerNode,
                  let audioFile = self.currentAudioFile else {
                // Roll back the optimistic write — the seek never happened,
                // and the cache must not report a position the audio never
                // reached.
                self.lastValidPosition = previousValidPosition
                self.finishSeek(generation: generation)
                promise.reject(withError: RuntimeError.error(withMessage: "No active playback"))
                return
            }

            // Calculate and clamp frame position
            let sampleRate = audioFile.fileFormat.sampleRate
            let totalFrames = audioFile.length
            let timeInSeconds = time / 1000.0  // Convert milliseconds to seconds
            let targetFrame = AVAudioFramePosition(timeInSeconds * sampleRate)
            // Looping tracks must never land inside the final crossfade
            // window — "seek to the end" would otherwise kill the loop.
            let crossfadeFrames = AVAudioFramePosition(self.loopCrossfadeDuration * sampleRate)
            let maxFrame = self.shouldLoopPlayback
                ? max(0, totalFrames - crossfadeFrames - 1)
                : totalFrames
            let clampedFrame = max(0, min(targetFrame, maxFrame))
            let remainingFrames = totalFrames - clampedFrame

            // Whether we're interrupting an active loop crossfade decides the
            // volume to restore: mid-crossfade the node volume is transient.
            let wasCrossfading = self.isLoopCrossfadeActive

            // Cancel loop machinery before the seeked-to-end guard below — a
            // stale armed crossfade timer must never fire against post-seek
            // state. (The two bails above are exempt: superseded → the newer
            // seek cancels instead; no-playback → stopPlayer already
            // cancelled the timer before nil-ing currentAudioFile.)
            self.loopCrossfadeTimer?.cancel()
            self.loopCrossfadeTimer = nil
            self.cancelLoopFades()
            self.isLoopCrossfadeActive = false

            // DUS-3349: end a pause/resume fade before reading the node. Its
            // volume is mid-ramp, and a pause fade's node still reports
            // isPlaying until the delayed pause lands. Taking it over here
            // means no fade step or delayed pause can touch the node after
            // this line.
            let fade = self.mainTrackFade.takeOverForSeek(node: playerNode)

            // Guard: If no frames left to play, stop playback (non-looping
            // only — looping targets were clamped before the crossfade window)
            guard remainingFrames > 0 else {
                self.stopAllPlayerNodes()
                if let fade = fade {
                    playerNode.volume = fade.volume
                }
                let seekTimeSeconds = Double(clampedFrame) / sampleRate
                self.lastValidPosition = seekTimeSeconds * 1000.0
                self.finishSeek(generation: generation)
                promise.resolve(withResult: "Seeked to end (\(String(format: "%.1f", seekTimeSeconds))s)")
                return
            }

            // "Was playing" must consider ALL nodes: during a crossfade the
            // incoming node is the one playing, not currentPlayerNode.
            // A pause fade in progress means the user paused: stay paused.
            // A fade's target volume wins over the node's mid-ramp volume.
            let wasPlaying = fade?.pausing == true ? false : self.anyPlayerNodePlaying()
            let volume = wasCrossfading
                ? self.playbackVolume
                : (fade?.volume ?? playerNode.volume)

            // Stop EVERY playback node, not just the current one — a seek
            // during a loop crossfade otherwise leaves the incoming node
            // playing underneath the seeked audio (double playback).
            self.stopAllPlayerNodes()

            // Save the starting frame offset for getCurrentPosition
            self.startingFrameOffset = clampedFrame

            // Schedule from new position
            if self.shouldLoopPlayback {
                // Use scheduleSegment for precise frame control
                playerNode.scheduleSegment(
                    audioFile,
                    startingFrame: clampedFrame,
                    frameCount: AVAudioFrameCount(remainingFrames),
                    at: nil,
                    completionHandler: nil
                )

                // Calculate remaining duration
                let totalDuration = Double(totalFrames) / sampleRate
                let seekTime = Double(clampedFrame) / sampleRate
                let remainingDuration = totalDuration - seekTime

                // Recalculate crossfade timing
                let crossfadeStartTime = max(0, remainingDuration - self.loopCrossfadeDuration)

                self.bridgedLog("🔍 Seeked to \(String(format: "%.2f", seekTime))s, crossfade in \(String(format: "%.2f", crossfadeStartTime))s [gen \(generation)]")

                // Get URL and reschedule crossfade
                if let uri = self.currentPlaybackURI {
                    let url: URL
                    if uri.hasPrefix("http") {
                        url = URL(string: uri)!
                    } else if uri.hasPrefix("file://") {
                        url = URL(string: uri)!
                    } else {
                        url = URL(fileURLWithPath: uri)
                    }

                    self.scheduleLoopCrossfade(after: crossfadeStartTime, audioFile: audioFile, url: url)
                }

            } else {
                // Non-looping: schedule WITHOUT a completion handler. The
                // handler fires when the segment's data is consumed OR when
                // the node is stopped/reset — NOT when audio finishes (same
                // trap as startPlayer's scheduleFile; see the warning there).
                // A stop() inside it detonates on the NEXT seek:
                // stopAllPlayerNodes() fires the stale handler, whose
                // main-queue stop() lands after that seek's play() and
                // silently kills the rescheduled audio — while the ambient
                // node (D) keeps playing (DUS-771: "rewind mutes the voice
                // but keeps the background"). End-of-track is handled the
                // same way as startPlayer: the play timer's end detection
                // below (offset-aware) and, in sessions, the JS playFor
                // timeout.
                playerNode.scheduleSegment(
                    audioFile,
                    startingFrame: clampedFrame,
                    frameCount: AVAudioFrameCount(remainingFrames),
                    at: nil,
                    completionHandler: nil
                )
            }

            // Restore state
            playerNode.volume = volume
            if wasPlaying {
                do {
                    try self.playThroughBoundary(playerNode, site: "seekToPlayer")
                } catch {
                    self.finishSeek(generation: generation)
                    promise.reject(withError: RuntimeError.error(withMessage: "Seek could not resume playback: \(error.localizedDescription)"))
                    return
                }
            }

            let seekTimeSeconds = Double(clampedFrame) / sampleRate

            // Update position cache to the seeked position (in milliseconds)
            self.lastValidPosition = seekTimeSeconds * 1000.0

            self.finishSeek(generation: generation)
            promise.resolve(withResult: "Seeked to \(String(format: "%.1f", seekTimeSeconds))s")
        }

        return promise
    }

    private func isSeekSuperseded(_ generation: UInt64) -> Bool {
        seekStateLock.lock()
        defer { seekStateLock.unlock() }
        return seekGeneration != generation
    }

    /// Clear the in-flight flag, but only if no newer seek has been claimed —
    /// otherwise the newer seek still owns the optimistic-position window.
    private func finishSeek(generation: UInt64) {
        seekStateLock.lock()
        if seekGeneration == generation {
            isSeekInFlight = false
        }
        seekStateLock.unlock()
    }

    private func cancelLoopFades() {
        for timer in loopFadeTimers {
            timer.cancel()
        }
        loopFadeTimers = []
    }

    private func anyPlayerNodePlaying() -> Bool {
        return [audioPlayerNodeA, audioPlayerNodeB, audioPlayerNodeC]
            .contains { $0?.isPlaying == true }
    }

    /// Stop + reset the three playback nodes (NOT node D — ambient is
    /// independent of seeks).
    private func stopAllPlayerNodes() {
        for node in [audioPlayerNodeA, audioPlayerNodeB, audioPlayerNodeC] {
            node?.stop()
            node?.reset()
        }
    }

    public func setVolume(volume: Double) throws -> Promise<String> {
        let promise = Promise<String>()

        // Store the desired playback volume for crossfades
        self.playbackVolume = Float(volume)

        if let playerNode = self.currentPlayerNode {
            playerNode.volume = Float(volume)
            // A pause/resume fade in flight ends at the new volume (DUS-3349).
            self.mainTrackFade.retarget(Float(volume), node: playerNode)
            promise.resolve(withResult: "Volume set to \(volume)")
        } else if let engine = self.audioEngine {
            engine.mainMixerNode.outputVolume = Float(volume)
            promise.resolve(withResult: "Volume set to \(volume)")
        } else {
            promise.reject(withError: RuntimeError.error(withMessage: "No player instance"))
        }

        return promise
    }

    // MARK: - Public Now Playing Methods

    /// Public method to update Now Playing info from TypeScript
    /// This also sets up remote commands (play/pause buttons on lock screen)
    /// Only call this during phases where lock screen controls are wanted (evening)
    public func updateNowPlaying(
        title: String,
        artist: String,
        duration: Double,
        currentTime: Double
    ) throws -> Promise<Void> {
        let promise = Promise<Void>()

        // Setup remote commands when Now Playing is explicitly requested
        // This ensures lock screen controls only appear during evening phases
        setupRemoteCommandCenter()

        updateNowPlayingInfo(
            title: title,
            artist: artist,
            duration: duration,
            currentTime: currentTime
        )

        promise.resolve(withResult: ())
        return promise
    }

    /// Public method to clear Now Playing info from TypeScript
    public func clearNowPlaying() throws -> Promise<Void> {
        let promise = Promise<Void>()

        clearNowPlayingInfo()

        promise.resolve(withResult: ())
        return promise
    }

    /// Completely tear down remote command center - removes all targets and clears Now Playing.
    /// Widget will disappear as if it was never configured.
    public func teardownRemoteCommands() throws -> Promise<Void> {
        let promise = Promise<Void>()

        let commandCenter = MPRemoteCommandCenter.shared()

        // Remove ALL targets with nil (Apple docs: "Specify nil to remove all targets")
        commandCenter.playCommand.removeTarget(nil)
        commandCenter.pauseCommand.removeTarget(nil)
        commandCenter.togglePlayPauseCommand.removeTarget(nil)
        commandCenter.changePlaybackPositionCommand.removeTarget(nil)
        commandCenter.nextTrackCommand.removeTarget(nil)
        commandCenter.previousTrackCommand.removeTarget(nil)

        // Disable all commands
        commandCenter.playCommand.isEnabled = false
        commandCenter.pauseCommand.isEnabled = false
        commandCenter.togglePlayPauseCommand.isEnabled = false
        commandCenter.changePlaybackPositionCommand.isEnabled = false
        commandCenter.nextTrackCommand.isEnabled = false
        commandCenter.previousTrackCommand.isEnabled = false

        // Clear Now Playing info
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil

        // Reset flag so setupRemoteCommandCenter can run again if needed
        self.remoteCommandsConfigured = false

        bridgedLog("🎛️ Remote command center torn down - widget removed")

        promise.resolve(withResult: ())
        return promise
    }

    /// Set artwork for Now Playing lock screen display
    public func setNowPlayingArtwork(imagePath: String) throws -> Promise<Void> {
        let promise = Promise<Void>()

        // Handle file:// prefix if present
        let cleanPath = imagePath.hasPrefix("file://")
            ? String(imagePath.dropFirst(7))
            : imagePath

        // Load the image from the path
        guard let image = UIImage(contentsOfFile: cleanPath) else {
            bridgedLog("⚠️ Failed to load artwork image from: \(cleanPath)")
            promise.resolve(withResult: ())
            return promise
        }

        // Create MPMediaItemArtwork
        let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in
            return image
        }

        // Store for use in updateNowPlayingInfo
        self.nowPlayingArtwork = artwork

        // Update existing Now Playing info with artwork if already set
        if var nowPlayingInfo = MPNowPlayingInfoCenter.default().nowPlayingInfo {
            nowPlayingInfo[MPMediaItemPropertyArtwork] = artwork
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
        }

        promise.resolve(withResult: ())
        return promise
    }

    public func getCurrentPosition() throws -> Promise<Double> {
        let promise = Promise<Double>()

        // While a seek is in flight the node is mid stop/reschedule — report
        // the optimistic target instead of a transient/stale node time.
        seekStateLock.lock()
        let seeking = isSeekInFlight
        seekStateLock.unlock()
        if seeking {
            promise.resolve(withResult: self.lastValidPosition)
            return promise
        }

        guard let playerNode = self.currentPlayerNode,
              let audioFile = self.currentAudioFile,
              playerNode.isPlaying else {
            // Return cached position instead of 0 when player is paused/transitioning
            promise.resolve(withResult: self.lastValidPosition)
            return promise
        }

        // Get last render time to calculate current position
        guard let nodeTime = playerNode.lastRenderTime,
              let playerTime = playerNode.playerTime(forNodeTime: nodeTime) else {
            // Return cached position instead of 0 when timing info unavailable
            promise.resolve(withResult: self.lastValidPosition)
            return promise
        }

        // Calculate position in milliseconds
        // Add the starting frame offset to account for seeks
        let sampleRate = audioFile.fileFormat.sampleRate
        let totalSampleTime = self.startingFrameOffset + playerTime.sampleTime
        let positionSeconds = Double(totalSampleTime) / sampleRate
        let positionMs = positionSeconds * 1000.0

        // Cache the valid position before returning
        self.lastValidPosition = positionMs

        promise.resolve(withResult: positionMs)
        return promise
    }

    public func getDuration() throws -> Promise<Double> {
        let promise = Promise<Double>()

        guard let audioFile = self.currentAudioFile else {
            promise.resolve(withResult: 0.0)
            return promise
        }

        // Get actual playable duration (uses AVAsset for M4A to exclude AAC padding)
        let durationSeconds = getActualDurationSeconds(audioFile: audioFile)
        let durationMs = durationSeconds * 1000.0

        promise.resolve(withResult: durationMs)
        return promise
    }

    // MARK: - Listeners

    public func addPlayBackListener(callback: @escaping (PlayBackType) -> Void) throws {
        self.playBackListener = callback
    }

    public func removePlayBackListener() throws {
        self.playBackListener = nil
        self.stopPlayTimer()
    }

    public func addPlaybackEndListener(callback: @escaping (PlaybackEndType) -> Void) throws {
        self.playbackEndListener = callback
    }

    public func removePlaybackEndListener() throws {
        self.playbackEndListener = nil
    }

    // MARK: - Logging Methods

    public func setLogCallback(callback: @escaping (String) -> Void) throws {
        self.logCallback = callback
    }

    public func setEngineEventCallback(callback: @escaping (String, String) -> Void) throws {
        self.engineEventCallback = callback
    }

    public func removeEngineEventCallback() throws {
        self.engineEventCallback = nil
    }

    /// Dispatches an engine lifecycle event to JS on main, matching how other JS-observable
    /// callbacks are delivered from this class.
    private func emitEngineEvent(_ event: String, _ detail: String) {
        DispatchQueue.main.async { [weak self] in
            self?.engineEventCallback?(event, detail)
        }
    }

    public func setSegmentCallback(callback: @escaping (String, String, Bool, Double) -> Void) throws {
        self.segmentCallback = callback
    }

    public func setCommandResultCallback(callback: @escaping (String, Bool) -> Void) throws {
        self.commandResultCallback = callback
        bridgedLog("🎙️ Command result callback registered")
    }

    public func removeCommandResultCallback() throws {
        self.commandResultCallback = nil
        bridgedLog("🎙️ Command result callback removed")
    }

    // DISABLED: Manual silence callback removed with simplified recording
    // public func setManualSilenceCallback(callback: @escaping () -> Void) throws {
    //     self.manualSilenceCallback = callback
    // }

    public func setNextTrackCallback(callback: @escaping () -> Void) throws {
        self.nextTrackCallback = callback
        bridgedLog("⏭️  Next track callback registered")
    }

    public func removeNextTrackCallback() throws {
        self.nextTrackCallback = nil
        bridgedLog("⏭️  Next track callback removed")
    }

    public func setPreviousTrackCallback(callback: @escaping () -> Void) throws {
        self.previousTrackCallback = callback
        bridgedLog("⏮️  Previous track callback registered")
    }

    public func removePreviousTrackCallback() throws {
        self.previousTrackCallback = nil
        bridgedLog("⏮️  Previous track callback removed")
    }

    public func setPauseCallback(callback: @escaping () -> Void) throws {
        self.pauseCallback = callback
        bridgedLog("⏸️  Pause callback registered")
    }

    public func removePauseCallback() throws {
        self.pauseCallback = nil
        bridgedLog("⏸️  Pause callback removed")
    }

    public func setPlayCallback(callback: @escaping () -> Void) throws {
        self.playCallback = callback
        bridgedLog("▶️  Play callback registered")
    }

    public func removePlayCallback() throws {
        self.playCallback = nil
        bridgedLog("▶️  Play callback removed")
    }

    private func bridgedLog(_ message: String) {
        // Send to JavaScript - JS Logger will handle console + file logging
        if let callback = self.logCallback {
            DispatchQueue.main.async {
                callback(message)
            }
        }
    }

    public func writeDebugLog(message: String) throws {
        FileLogger.shared.log(message)
    }

    public func getAllDebugLogPaths() throws -> [String] {
        return FileLogger.shared.getAllLogPaths()
    }

    public func readDebugLog(path: String?) throws -> String {
        if let path = path {
            return FileLogger.shared.readLog(at: path) ?? ""
        } else {
            return FileLogger.shared.readCurrentLog() ?? ""
        }
    }

    public func clearDebugLogs() throws -> Promise<Void> {
        let promise = Promise<Void>()

        FileLogger.shared.clearAllLogs()
        promise.resolve(withResult: ())

        return promise
    }

    public func setDebugLogUserIdentifier(identifier: String) throws {
        FileLogger.shared.setUserIdentifier(identifier)
    }

    public func writeDebugLogSummary() throws {
        FileLogger.shared.writeSessionSummary()
    }

    // MARK: - Utility Methods

    public func mmss(secs: Double) throws -> String {
        let totalSeconds = Int(secs)
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    public func mmssss(milisecs: Double) throws -> String {
        let totalSeconds = Int(milisecs / 1000)
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        let milliseconds = Int(milisecs.truncatingRemainder(dividingBy: 1000)) / 10
        return String(format: "%02d:%02d:%02d", minutes, seconds, milliseconds)
    }

    // MARK: - Audio File Concatenation

    /// Lay the given audio files end-to-end in a single AVMutableComposition
    /// track and export as one M4A. Resolves with the combined duration in
    /// milliseconds. Any partial output file is removed on failure.
    public func concatAudioFiles(inputPaths: [String], outputPath: String) throws -> Promise<Double> {
        let promise = Promise<Double>()

        func toFileURL(_ path: String) -> URL {
            if path.hasPrefix("file://"), let url = URL(string: path) {
                return url
            }
            return URL(fileURLWithPath: path)
        }

        guard inputPaths.count >= 2 else {
            promise.reject(withError: RuntimeError.error(withMessage: "concatAudioFiles requires at least 2 input files"))
            return promise
        }

        let inputURLs = inputPaths.map(toFileURL)
        let outputURL = toFileURL(outputPath)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            for url in inputURLs {
                guard FileManager.default.fileExists(atPath: url.path) else {
                    promise.reject(withError: RuntimeError.error(withMessage: "Input audio file not found: \(url.path)"))
                    return
                }
            }

            let composition = AVMutableComposition()
            guard let compositionTrack = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else {
                promise.reject(withError: RuntimeError.error(withMessage: "Could not create composition audio track"))
                return
            }

            var cursor = CMTime.zero
            for url in inputURLs {
                let asset = AVURLAsset(url: url)
                let duration = asset.duration
                guard duration.isValid, !duration.isIndefinite, duration > .zero else {
                    promise.reject(withError: RuntimeError.error(withMessage: "Could not read duration of: \(url.lastPathComponent)"))
                    return
                }
                guard let sourceTrack = asset.tracks(withMediaType: .audio).first else {
                    promise.reject(withError: RuntimeError.error(withMessage: "No audio track in file: \(url.lastPathComponent)"))
                    return
                }
                do {
                    try compositionTrack.insertTimeRange(
                        CMTimeRange(start: .zero, duration: duration),
                        of: sourceTrack,
                        at: cursor
                    )
                } catch {
                    promise.reject(withError: RuntimeError.error(withMessage: "Could not append \(url.lastPathComponent): \(error.localizedDescription)"))
                    return
                }
                cursor = CMTimeAdd(cursor, duration)
            }

            // Overwrite any stale file at the destination — the export
            // session refuses to write over an existing file.
            try? FileManager.default.removeItem(at: outputURL)

            guard let exportSession = AVAssetExportSession(
                asset: composition,
                presetName: AVAssetExportPresetAppleM4A
            ) else {
                promise.reject(withError: RuntimeError.error(withMessage: "Could not create audio export session"))
                return
            }
            exportSession.outputURL = outputURL
            exportSession.outputFileType = .m4a

            let totalMs = CMTimeGetSeconds(cursor) * 1000.0

            // The completion closure captures exportSession strongly, keeping
            // it alive for the duration of the export.
            exportSession.exportAsynchronously {
                switch exportSession.status {
                case .completed:
                    self?.bridgedLog("✅ Concatenated \(inputURLs.count) audio files (\(Int(totalMs)) ms) → \(outputURL.lastPathComponent)")
                    promise.resolve(withResult: totalMs)
                default:
                    try? FileManager.default.removeItem(at: outputURL)
                    let message = exportSession.error?.localizedDescription ?? "export status \(exportSession.status.rawValue)"
                    self?.bridgedLog("❌ Audio concat export failed: \(message)")
                    promise.reject(withError: RuntimeError.error(withMessage: "Audio concat export failed: \(message)"))
                }
            }
        }

        return promise
    }

    // MARK: - Speech Recognition Methods
    public func transcribeAudioFile(filePath: String) throws -> Promise<String> {
        let promise = Promise<String>()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                promise.reject(withError: RuntimeError.error(withMessage: "Self is nil"))
                return
            }

            // Create recognizer
            // Rejection messages are a fixed, parseable form the app turns into telemetry
            // codes (DUS-2610). Never put transcript text or file paths in them.
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) else {
                promise.reject(withError: RuntimeError.error(withMessage: "recognizer_unavailable reason=unsupported_locale"))
                return
            }

            guard recognizer.isAvailable else {
                promise.reject(withError: RuntimeError.error(withMessage: "recognizer_unavailable reason=not_available"))
                return
            }
            
            // Ensure file:// prefix
            var urlPath = filePath
            if !urlPath.hasPrefix("file://") {
                urlPath = "file://" + urlPath
            }
            
            guard let url = URL(string: urlPath) else {
                self.bridgedLog("ℹ️ Invalid file path: \(filePath)")
                promise.resolve(withResult: "No Speech Detected")
                return
            }

            // Check file exists
            if !FileManager.default.fileExists(atPath: url.path) {
                self.bridgedLog("ℹ️ Audio file not found: \(url.path)")
                promise.resolve(withResult: "No Speech Detected")
                return
            }

            // Create recognition request
            let request = SFSpeechURLRecognitionRequest(url: url)
            request.shouldReportPartialResults = false

            // SFSpeech result handlers are multi-shot: a final result can be
            // followed by a teardown/cancellation error (e.g. when the live
            // wake-word recognizer starts a competing speech task). Nitro
            // promises fatally assert on a second settle, so only the first
            // settle wins.
            let settleLock = NSLock()
            var settled = false
            func settleOnce(_ settle: () -> Void) {
                settleLock.lock()
                defer { settleLock.unlock() }
                guard !settled else {
                    self.bridgedLog("ℹ️ Ignored duplicate SFSpeech callback after promise settled")
                    return
                }
                settled = true
                settle()
            }

            // Start recognition task
            recognizer.recognitionTask(with: request) { result, error in
                if let error = error as NSError? {
                    // kAFAssistantErrorDomain 1110 is "No speech detected": a silent file,
                    // not a failure. Any other error is the recognizer failing; report it.
                    if error.domain == "kAFAssistantErrorDomain" && error.code == 1110 {
                        self.bridgedLog("ℹ️ SFSpeech file transcription: no speech (kAFAssistantErrorDomain 1110)")
                        settleOnce { promise.resolve(withResult: "No Speech Detected") }
                    } else {
                        self.bridgedLog("⚠️ SFSpeech file transcription failed: \(error.domain) \(error.code)")
                        settleOnce {
                            promise.reject(withError: RuntimeError.error(withMessage: "sfspeech_error domain=\(error.domain) code=\(error.code)"))
                        }
                    }
                    return
                }

                if let result = result, result.isFinal {
                    let transcription = result.bestTranscription.formattedString
                    if transcription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        settleOnce { promise.resolve(withResult: "No Speech Detected") }
                    } else {
                        self.bridgedLog("✅ Transcription complete: \(transcription.count) chars")
                        settleOnce { promise.resolve(withResult: transcription) }
                    }
                } else if let result = result {
                    let transcription = result.bestTranscription.formattedString
                    if transcription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        settleOnce { promise.resolve(withResult: "No Speech Detected") }
                    } else {
                        settleOnce { promise.resolve(withResult: transcription) }
                    }
                } else {
                    self.bridgedLog("ℹ️ No speech detected in audio")
                    settleOnce { promise.resolve(withResult: "No Speech Detected") }
                }
            }
        }

        return promise
    }

    // MARK: - Live Voice-Command Recognition (single-engine)

    /// Begin live recognition of short voice commands using the already-running
    /// engine + input tap (no second AVAudioEngine). Audio is consumed from the
    /// same SPSC buffer / worker that recording uses. See
    /// docs/voice-command-dual-engine-fix-implementation-plan.md.
    public func startCommandRecognition() throws -> Promise<Void> {
        // Playback-only night (DUS-1956): no input, so no voice commands.
        if sessionMode == .playback {
            return Promise<Void>.rejected(withError: playbackSessionInputError("startCommandRecognition"))
        }
        let promise = Promise<Void>()
        commandControlQueue.async { [weak self] in
            guard let self = self else {
                promise.reject(withError: RuntimeError.error(withMessage: "Self is nil"))
                return
            }
            if self.isCommandRecognitionActive {
                self.bridgedLog("🎙️ [VC] command recognition already active")
                promise.resolve(withResult: ())
                return
            }
            // DUS-4291: refuse while a full engine teardown is running. Its
            // step 1c stops commands on this queue, but a start that ran after
            // it and before the tap and engine were gone stayed marked active
            // with nothing feeding it, and the next night's start then said
            // "already active". teardownInFlight is set before step 1c and
            // cleared only once the engine is destroyed, so: read false here,
            // and step 1c is still to come and will stop this start; read
            // true, and the engine is about to go. This covers
            // performFullEngineTeardown (endEngineSession, setSessionMode);
            // the sleep-capture release sets and clears the flag inside one
            // engineControlQueue block and runs only when no night is open.
            // Lock order: this queue, then engineControlQueue; no
            // engineControlQueue block syncs onto this queue or takes
            // engineInitLock (setSessionMode holds that lock across step 1c).
            // A start may wait here behind a long engineControlQueue block
            // (session deactivation, route recovery): latency, not a deadlock.
            let tearingDown = self.engineControlQueue.sync { self.teardownInFlight }
            if tearingDown {
                self.bridgedLog("🎙️ [VC] command recognition not started: engine teardown in progress")
                promise.reject(withError: RuntimeError.error(
                    withMessage: "Command recognition not started: engine teardown in progress"))
                return
            }
            // Requires a live engine + input tap — both are set up at Start Journey.
            guard let engine = self.audioEngine, engine.isRunning, let pipeline = self.currentTapPipeline() else {
                promise.reject(withError: RuntimeError.error(
                    withMessage: "Command recognition requires a running engine + input tap"))
                return
            }
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
                  recognizer.isAvailable else {
                promise.reject(withError: RuntimeError.error(withMessage: "Speech recognizer unavailable"))
                return
            }
            // Recording and command recognition share the single SPSC consumer —
            // they must never run at once (FSM keeps them in separate phases).
            // Checked and claimed on recordingControlQueue, where recording
            // starts and stops (DUS-3305).
            let recording: Bool = self.recordingControlQueue.sync {
                guard !self.isRecordingSession else { return true }
                // Discard audio that piled up in the ring buffer while no consumer was
                // draining it, so recognition starts from "now", not minutes-old audio.
                self.discardQueuedChunks(in: pipeline)
                self.isCommandRecognitionActive = true
                return false
            }
            guard !recording else {
                promise.reject(withError: RuntimeError.error(
                    withMessage: "Cannot start command recognition during a recording session"))
                return
            }
            self.commandRecognizer = recognizer
            self.commandRestartBackoff.reset()

            self.startCommandRecognitionTask()
            self.recordingControlQueue.sync { self.ensureWorkerRunning() }
            self.bridgedLog("🎙️🟢 [VC] command recognition started")
            promise.resolve(withResult: ())
        }
        return promise
    }

    /// Stop live command recognition. Leaves the engine, tap, and SPSC buffer
    /// intact (owned by the recording/session lifecycle).
    public func stopCommandRecognition() throws -> Promise<Void> {
        let promise = Promise<Void>()
        commandControlQueue.async { [weak self] in
            guard let self = self else {
                promise.reject(withError: RuntimeError.error(withMessage: "Self is nil"))
                return
            }
            guard self.isCommandRecognitionActive else {
                promise.resolve(withResult: ())
                return
            }
            // Stop the worker feeding the request before tearing the request down.
            self.recordingControlQueue.sync { self.isCommandRecognitionActive = false }
            self.commandRestartWorkItem?.cancel()
            self.commandRestartWorkItem = nil
            self.commandTaskGate.end()
            self.commandRequest?.endAudio()
            self.commandTask?.cancel()
            self.commandTask = nil
            self.commandRequest = nil
            self.commandRecognizer = nil
            self.recordingControlQueue.sync { self.stopWorkerIfIdle() }
            self.bridgedLog("🎙️🔴 [VC] command recognition stopped")
            promise.resolve(withResult: ())
        }
        return promise
    }

    /// Create a fresh recognition request + task. Called on `commandControlQueue`
    /// at start and on each restart. SFSpeechAudioBufferRecognitionRequest self-
    /// terminates (~1 min cap / silence / error), so we recreate it to listen
    /// continuously across the alarm/snooze window.
    private func startCommandRecognitionTask() {
        // Tear down any previous request/task first. From here its callbacks
        // are ignored: cancel() still delivers a late error.
        let token = commandTaskGate.begin()
        commandTask?.cancel()
        commandTask = nil
        commandRequest?.endAudio()

        guard let recognizer = commandRecognizer else { return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // Use Apple's default/automatic recognition (NOT forced on-device). Forced
        // on-device requires the locale's speech model to be provisioned by the
        // system — which can't be guaranteed or triggered from the app on the
        // SFSpeechRecognizer API, so it fails with kAFAssistantErrorDomain 1101 on
        // devices where the model isn't installed (even with Dictation enabled).
        // Automatic mode matches the original (pre-expo) voice-command behavior and
        // the journal dictation path, which both work on-device hardware via Apple's
        // speech service. Requires network.
        request.requiresOnDeviceRecognition = false
        // DUS-2804: tell iOS the command words are likely, so a short "snooze" is not heard
        // as something else. The hints are honoured at least by the server recognizer that
        // the automatic mode above allows.
        request.contextualStrings = CommandVocabulary.contextualStrings
        commandRequest = request
        // DUS-4292: during a failure streak, only on the backoff line's throttle.
        if commandRestartBackoff.lastEndLogged {
            bridgedLog("🎙️ [VC] recognition task started (automatic mode, supportsOnDevice: \(recognizer.supportsOnDeviceRecognition))")
        }

        // For the restart backoff (DUS-2925): did this task run normally?
        // The handler runs on the recognizer's serial queue, so these
        // captured vars need no lock.
        let startedAt = ProcessInfo.processInfo.systemUptime
        var deliveredResult = false
        var ended = false
        commandTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self = self, self.commandTaskGate.accepts(token) else { return }
            if let result = result {
                deliveredResult = true
                let text = result.bestTranscription.formattedString
                self.bridgedLog("🎙️ [VC] SR result: \(text.count) chars isFinal: \(result.isFinal)")
                self.commandResultCallback?(text, result.isFinal)
            }
            // Restart on end (final result / ~1-min server cap / silence / error)
            // while still active, with a backoff so a persistent failure can't spin
            // in a tight loop.
            // A task ends once: a second end callback (an error after a final
            // result) must not count as another failure.
            let endsTask = !ended && (error != nil || (result?.isFinal ?? false))
            if let error = error, !endsTask {
                // A late error after the task already ended: not part of a streak.
                self.bridgedLog("⚠️ [VC] SR error: \(error.localizedDescription)")
            }
            if endsTask {
                ended = true
                let errorText = error?.localizedDescription
                let lifetime = ProcessInfo.processInfo.systemUptime - startedAt
                let heard = deliveredResult
                let noSpeech = (error as NSError?).map {
                    CommandRestartBackoff.isNoSpeechError(domain: $0.domain, code: $0.code)
                } ?? false
                self.commandControlQueue.async {
                    // The task can be stopped or replaced while this waits.
                    // A stop that won the race still gets this one error line.
                    guard self.commandTaskGate.accepts(token) else {
                        if let errorText = errorText { self.bridgedLog("⚠️ [VC] SR error: \(errorText)") }
                        return
                    }
                    self.restartCommandTaskIfActive(
                        deliveredResult: heard, heardNoSpeech: noSpeech, lifetime: lifetime, errorText: errorText)
                }
            }
        }
    }

    /// Re-arm the recognition task after a backoff, if recognition is still active.
    /// The backoff grows while tasks keep failing and resets after one that ran
    /// normally (CommandRestartBackoff.swift). Runs on `commandControlQueue`.
    /// `errorText` is the error that ended the task, logged here on the
    /// backoff line's throttle (DUS-4292).
    private func restartCommandTaskIfActive(
        deliveredResult: Bool, heardNoSpeech: Bool, lifetime: TimeInterval, errorText: String?
    ) {
        guard isCommandRecognitionActive else { return }
        let delay = commandRestartBackoff.delayAfterTaskEnded(
            deliveredResult: deliveredResult, heardNoSpeech: heardNoSpeech, lifetime: lifetime)
        let failures = commandRestartBackoff.consecutiveFailures
        if commandRestartBackoff.lastEndLogged {
            if let errorText = errorText { bridgedLog("⚠️ [VC] SR error: \(errorText)") }
            if failures > 0 {
                bridgedLog(String(format: "🎙️ [VC] restart backoff %.2fs (failed tasks in a row: %d, last lived %.2fs)", delay, failures, lifetime))
            } else {
                bridgedLog(String(format: "🎙️ [VC] restart backoff reset to %.2fs (task ran normally: result %@, no speech %@, lived %.2fs)", delay, deliveredResult ? "yes" : "no", heardNoSpeech ? "yes" : "no", lifetime))
            }
        }
        commandRestartWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.isCommandRecognitionActive else { return }
            self.startCommandRecognitionTask()
        }
        commandRestartWorkItem = work
        commandControlQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - Live Journal Dictation (SpeechAnalyzer, iOS 26+)
    // Thin Nitro entry points — nitrogen requires spec methods on this class;
    // all real logic is in LiveTranscriber.swift.

    public func liveTranscriptionSupported() throws -> Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    public func ensureLiveTranscriptionAssets(locale: String) throws -> Promise<String> {
        let promise = Promise<String>()
        if #available(iOS 26.0, *) {
            Task {
                let status = await LiveTranscriber.ensureAssets(localeIdentifier: locale)
                promise.resolve(withResult: status)
            }
        } else {
            promise.resolve(withResult: "unsupported")
        }
        return promise
    }

    public func startLiveTranscription(locale: String) throws -> Promise<Void> {
        let promise = Promise<Void>()
        if #available(iOS 26.0, *) {
            // Capture THIS session's JS callbacks at start time. The stored
            // properties are a mutable slot the next session overwrites; a
            // stopping session's native drain must keep routing to the
            // closures registered when IT started, so its late final hits the
            // old session's generation guard instead of the new session's
            // transcript (PR #991 review C2).
            let onResult = self.liveTranscriptionResultCallback
            let onError = self.liveTranscriptionErrorCallback
            Task {
                do {
                    try await self.liveTranscriberInstance().start(
                        localeIdentifier: locale,
                        onResult: { text, isFinal in onResult?(text, isFinal) },
                        onError: { code, message in onError?(code, message) }
                    )
                    promise.resolve(withResult: ())
                } catch {
                    promise.reject(withError: RuntimeError.error(withMessage: error.localizedDescription))
                }
            }
        } else {
            promise.reject(withError: RuntimeError.error(withMessage: "SpeechAnalyzer live transcription requires iOS 26"))
        }
        return promise
    }

    public func stopLiveTranscription() throws -> Promise<Void> {
        let promise = Promise<Void>()
        if #available(iOS 26.0, *) {
            Task {
                if let transcriber = self.liveTranscriberStorage as? LiveTranscriber {
                    await transcriber.stop()
                }
                promise.resolve(withResult: ())
            }
        } else {
            promise.resolve(withResult: ())
        }
        return promise
    }

    public func transcribeFileWithAnalyzer(filePath: String, locale: String) throws -> Promise<String> {
        let promise = Promise<String>()
        if #available(iOS 26.0, *) {
            Task {
                do {
                    let text = try await FileTranscriber.transcribe(filePath: filePath, localeIdentifier: locale)
                    promise.resolve(withResult: text)
                } catch {
                    promise.reject(withError: RuntimeError.error(withMessage: error.localizedDescription))
                }
            }
        } else {
            promise.reject(withError: RuntimeError.error(withMessage: "SpeechAnalyzer file transcription requires iOS 26"))
        }
        return promise
    }

    public func setLiveTranscriptionResultCallback(callback: @escaping (String, Bool) -> Void) throws {
        liveTranscriptionResultCallback = callback
    }

    public func removeLiveTranscriptionResultCallback() throws {
        liveTranscriptionResultCallback = nil
    }

    public func setLiveTranscriptionErrorCallback(callback: @escaping (String, String) -> Void) throws {
        liveTranscriptionErrorCallback = callback
    }

    public func removeLiveTranscriptionErrorCallback() throws {
        liveTranscriptionErrorCallback = nil
    }

    @available(iOS 26.0, *)
    private func liveTranscriberInstance() -> LiveTranscriber {
        if let existing = liveTranscriberStorage as? LiveTranscriber { return existing }
        let created = LiveTranscriber()
        // Result/error callbacks are passed per session in startLiveTranscription
        // (see the C2 note there); only the session-agnostic log bridge is shared.
        created.log = { [weak self] message in
            self?.bridgedLog(message)
        }
        liveTranscriberStorage = created
        return created
    }

    // MARK: - Sleep-Talking Capture (forwarders + engine keep-alive; detection
    // pipeline lives in SleepCapture.swift, fed from THIS engine's input tap)

    /// KEEP-ALIVE RULE (sleep capture ↔ the one engine):
    /// - ARM ensures the ONE engine is running with the persistent input tap
    ///   installed, even when nothing plays (alarm-only nights play no audio
    ///   until the 7am alarm, so nothing else would have started it).
    /// - DISARM releases ONLY what nothing else needs: the tap is removed iff
    ///   the recorder path doesn't own it and command recognition isn't
    ///   running. The engine is stopped by sleep capture only when the arm
    ///   started it and no night is running (releaseEngineAfterSleepCaptureIfIdle,
    ///   DUS-4160); a night's engine stops where it always did (endEngineSession).
    fileprivate func ensureEngineAndTapForSleepCapture() throws -> AVAudioFormat {
        // Also reached from sleep capture's watchdog, not only from
        // startSleepCapture: never install a tap on a playback session (DUS-1956).
        if sessionMode == .playback {
            throw playbackSessionInputError("sleep capture engine tap")
        }
        // DUS-4160: setupAudioEngine() starts the engine it builds, so a cold
        // arm never reaches the start branch below; it reports whether this
        // call built it (lock-guarded no-op otherwise).
        let builtForCapture = try setupAudioEngine()
        // DUS-1956 defence: same re-check as startRecorder, for a mode switch
        // that landed while this call waited on engineInitLock.
        if sessionMode == .playback {
            throw playbackSessionInputError("sleep capture engine tap")
        }
        guard let engine = audioEngine else {
            throw RuntimeError.error(withMessage: "Audio engine unavailable for sleep capture")
        }
        if builtForCapture {
            engineStartedForSleepCapture = true
            bridgedLog("😴 Engine started for sleep capture (cold arm)")
        }
        if !engine.isRunning || engineRecoveryFailed {
            // The shared session may be inactive (post-endEngineSession
            // revival, interruption). Re-activate before starting; category/
            // mode/options/input-pin were set by setupAudioEngine and persist
            // on the shared session — never reconfigured here.
            do {
                try AVAudioSession.sharedInstance().setActive(true)
            } catch {
                // Not fatal on its own — ensureEngineRunning() below is the real
                // gate — but log it so overnight failures distinguish
                // session-activation faults from engine-start faults.
                bridgedLog("⚠️ Session activation for sleep capture failed: \(error.localizedDescription)")
            }
            // ensureEngineRunning() — the shared repair-or-start entry point (DUS-1714 review) —
            // instead of a bare engine.start(): if a prior route-change recovery left the graph
            // partially reconnected, this repairs it (stop, reconnect, start) rather than the
            // watchdog just starting a still-broken graph and masking the failure until the
            // next play silently does nothing.
            try ensureEngineRunning()
            engineStartedForSleepCapture = true
            bridgedLog("😴 Engine started for sleep capture keep-alive")
        }
        let hwFormat = engine.inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw RuntimeError.error(withMessage: "Audio input unavailable (format \(hwFormat))")
        }
        var installError: Error?
        tapControlQueue.sync {
            if !isInputTapInstalled {
                let reinstall = resolveTapReinstall(format: hwFormat)
                do {
                    try ObjCExceptionCatcher.installTap(
                        on: engine.inputNode,
                        bus: 0,
                        bufferSize: 1024,
                        format: hwFormat,
                        block: makeInputTapBlock(ring: reinstall.pipeline?.ring),
                        removeFirst: false
                    )
                    isInputTapInstalled = true
                    publishTapReinstall(reinstall)
                    bridgedLog("🎙️🟠 TAP INSTALLED (sleep capture keep-alive)")
                } catch {
                    installError = error
                }
            }
        }
        if let installError {
            throw installError
        }
        return hwFormat
    }

    /// Arms/disarms the RT fan-out flag; on disarm, releases the tap if no
    /// other consumer needs it (see the keep-alive rule above). Serialized on
    /// tapControlQueue against the recorder's install/remove sites; the arm
    /// path re-checks the tap under the lock so a stopRecorder that removed it
    /// in the ensure→arm window can't leave capture armed against no tap.
    fileprivate func setSleepCaptureFanOutArmed(_ armed: Bool) {
        // DUS-4160: release the engine only on a real stop. A watchdog
        // reattach or a dream-recording pause disarms too, with capture still
        // active; releasing then would tear down an engine about to be reused.
        defer {
            if !armed && !SleepCapture.shared.isActiveOnCaptureQueue {
                releaseEngineAfterSleepCaptureIfIdle()
            }
        }
        tapControlQueue.sync {
            spsc_store_release_i64(sleepCaptureFanOutArmed, armed ? 1 : 0)
            if armed {
                if !isInputTapInstalled, sessionMode == .playAndRecord, let engine = audioEngine {
                    let hw = engine.inputNode.outputFormat(forBus: 0)
                    if hw.sampleRate > 0, hw.channelCount > 0 {
                        let reinstall = resolveTapReinstall(format: hw)
                        do {
                            try ObjCExceptionCatcher.installTap(
                                on: engine.inputNode,
                                bus: 0,
                                bufferSize: 1024,
                                format: hw,
                                block: makeInputTapBlock(ring: reinstall.pipeline?.ring),
                                removeFirst: false
                            )
                            isInputTapInstalled = true
                            publishTapReinstall(reinstall)
                            bridgedLog("🎙️🟠 TAP REINSTALLED at arm (was removed in the ensure→arm window)")
                        } catch {
                            bridgedLog("⚠️ TAP REINSTALL at arm failed: \(error.localizedDescription)")
                        }
                    }
                }
            } else if !tapOwnedByRecorder, !isCommandRecognitionActive {
                // Nothing else wants the input: a tap recovery took off must not come back either
                // (DUS-4316), whether or not one is installed right now.
                inputTapDroppedByRecovery = false
                if isInputTapInstalled {
                    audioEngine?.inputNode.removeTap(onBus: 0)
                    isInputTapInstalled = false
                    stopTapMonitor()
                    bridgedLog("🎙️⚪ SLEEP-CAPTURE TAP REMOVED (disarm, no other consumer)")
                }
            }
        }
    }

    /// Disarm-time engine release: when sleep capture started the engine for
    /// its own keep-alive and NOTHING else is using audio, wind the engine and
    /// session down exactly like endEngineSession does — otherwise the idle
    /// running engine keeps holding the audio session and every daytime
    /// expo-audio player fails with "insufficient priority" (observed
    /// on-device 2026-08-25 after stopping a test capture).
    private func releaseEngineAfterSleepCaptureIfIdle() {
        guard engineStartedForSleepCapture else { return }
        let othersActive = tapControlQueue.sync { tapOwnedByRecorder }
            || isCommandRecognitionActive
            || isRecordingSession
            || currentPlayerNode?.isPlaying == true
            || isAmbientLoopPlaying
        guard !othersActive else { return }
        // Serialized on engineControlQueue against any in-flight route-change recovery
        // (DUS-1714) — the caller here is always SleepCapture's own `com.dust.sleepcapture`
        // queue, never engineControlQueue, so .sync is safe.
        engineControlQueue.sync {
            // DUS-4160: during a night the engine belongs to the night (on an
            // alarm-only night it keeps Dust running until the alarm), and
            // endEngineSession ends it, as always.
            guard !nightEngineSessionOpen else {
                engineStartedForSleepCapture = false
                bridgedLog("😴 [SC] engine kept after sleep-capture disarm (a night is running)")
                return
            }
            teardownInFlight = true
            engineStartedForSleepCapture = false
            if let engine = audioEngine, engine.isRunning {
                engine.stop()
                bridgedLog("🔴 AUDIO ENGINE STOPPED (sleep-capture release)")
            }
            handBackAlarmTakeover(AVAudioSession.sharedInstance())
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
                bridgedLog("⚠️ Session deactivation after sleep-capture release failed: \(error.localizedDescription)")
            }
            // Same end state as endEngineSession so the next audio user
            // re-initializes from scratch.
            audioEngine = nil
            audioPlayerNodeA = nil
            audioPlayerNodeB = nil
            audioPlayerNodeC = nil
            audioPlayerNodeD = nil
            ambientVolume.reset()
            mainTrackFade.cancel()
            currentPlayerNode = nil
            audioEngineInitialized = false
            engineGeneration += 1
            engineRecoveryFailed = false
            // DUS-1956: same reset as endEngineSession.
            sessionMode = .playAndRecord
            alarmSpeakerOnly = false
            alarmTakesOverAudio = false
            teardownInFlight = false
            bridgedLog("😴🔚 [SC] engine released after sleep-capture disarm (no other consumers)")
        }
    }

    public func startSleepCapture(configJson: String) throws -> Promise<Void> {
        // Playback-only night (DUS-1956): sleep talking needs the input tap.
        if sessionMode == .playback {
            return Promise<Void>.rejected(withError: playbackSessionInputError("startSleepCapture"))
        }
        let promise = Promise<Void>()
        SleepCapture.shared.log = { [weak self] message in self?.bridgedLog(message) }
        // Guarded mode / ownAudioOverlap: reads existing playback state only.
        SleepCapture.shared.ownAudioActiveProvider = { [weak self] in
            guard let self else { return false }
            return self.currentPlayerNode?.isPlaying == true || self.isAmbientLoopPlaying
        }
        // Single-engine hooks: SleepCapture consumes THIS engine's input tap
        // as a third fan-out consumer — it owns no AVAudioEngine of its own.
        SleepCapture.shared.ensureSharedEngineTap = { [weak self] in
            guard let self else {
                throw RuntimeError.error(withMessage: "Sound instance released")
            }
            return try self.ensureEngineAndTapForSleepCapture()
        }
        SleepCapture.shared.setTapFanOutArmed = { [weak self] armed in
            self?.setSleepCaptureFanOutArmed(armed)
        }
        SleepCapture.shared.start(configJson: configJson) { error in
            if let error {
                promise.reject(withError: RuntimeError.error(withMessage: error.localizedDescription))
            } else {
                promise.resolve(withResult: ())
            }
        }
        return promise
    }

    public func stopSleepCapture() throws -> Promise<String> {
        let promise = Promise<String>()
        SleepCapture.shared.stop { summaryJson in promise.resolve(withResult: summaryJson) }
        return promise
    }

    public func isSleepCaptureActive() throws -> Bool {
        return SleepCapture.shared.isActive()
    }

    public func setSleepEpisodeCallback(callback: @escaping (_ episodeJson: String) -> Void) throws {
        SleepCapture.shared.episodeCallback = callback
    }

    public func getSleepCaptureStats() throws -> String {
        return SleepCapture.shared.statsJson()
    }

    // MARK: - Crossfade Methods
    public func crossfadeTo(uri: String, duration: Double? = 3.0, targetVolume: Double? = 1.0) throws -> Promise<String> {
        let promise = Promise<String>()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                promise.reject(withError: RuntimeError.error(withMessage: "Self is nil"))
                return
            }

            do {
                guard !uri.isEmpty else {
                    promise.reject(withError: RuntimeError.error(withMessage: "URI is required for crossfade"))
                    return
                }

                let fadeDuration = duration ?? 3.0
                let finalVolume = Float(targetVolume ?? 1.0)

                // Ensure audio engine is initialized for crossfading
                try self.setupAudioEngine()

                // Log if engine is not running (diagnostic - no auto-restart)
                if let engine = self.audioEngine, !engine.isRunning {
                    self.bridgedLog("⚠️ ENGINE NOT RUNNING at crossfadeTo entry")
                }

                // Cancel seamless loop timer from previous track. DUS-4305: remember
                // whether it was armed, so a refused play() below can re-arm it.
                let outgoingLoopWasArmed = self.loopCrossfadeTimer != nil
                self.loopCrossfadeTimer?.cancel()
                self.loopCrossfadeTimer = nil
                self.isLoopCrossfadeActive = false

                // Pick next player node (3-node rotation: A→B→C→A)
                let newNode: AVAudioPlayerNode
                switch self.activePlayer {
                case .playerA:
                    newNode = self.audioPlayerNodeB!
                case .playerB:
                    newNode = self.audioPlayerNodeC!
                case .playerC:
                    newNode = self.audioPlayerNodeA!
                case .none:
                    newNode = self.audioPlayerNodeA!
                }

                // Load the audio file
                let url: URL
                if uri.hasPrefix("http") {
                    // Handle RN dev/bundled assets (http://localhost:8081/…)
                    let data = try Data(contentsOf: URL(string: uri)!)

                    // Extract file extension from original URL (before query string)
                    let originalURL = URL(string: uri)!
                    let pathWithoutQuery = originalURL.path  // Gets path before ? query params
                    let fileExtension = (pathWithoutQuery as NSString).pathExtension.isEmpty ? "m4a" : (pathWithoutQuery as NSString).pathExtension

                    let tempURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("crossfade_temp_\(UUID().uuidString).\(fileExtension)")
                    try data.write(to: tempURL)
                    url = tempURL
                } else if uri.hasPrefix("file://") {
                    url = URL(string: uri)!
                } else {
                    url = URL(fileURLWithPath: uri)
                }

                guard FileManager.default.fileExists(atPath: url.path) else {
                    promise.reject(withError: RuntimeError.error(withMessage: "Audio file does not exist: \(url.path)"))
                    return
                }

                let audioFile = try AVAudioFile(forReading: url)
                let totalDuration = Double(audioFile.length) / audioFile.fileFormat.sampleRate

                // Prepare new node
                newNode.stop()
                newNode.volume = 0.0

                // Schedule file for playback (double-buffered for seamless looping)
                if self.shouldLoopPlayback {
                    newNode.scheduleFile(audioFile, at: nil, completionHandler: nil)
                    // Pre-schedule next iteration to prevent gaps (maintains buffer queue)
                    newNode.scheduleFile(audioFile, at: nil, completionHandler: nil)
                } else {
                    // DUS-980: no completion handler — same as startPlayer and
                    // seekToPlayer. It fires when the node is stopped/reset,
                    // not when audio finishes, so a later seek's
                    // stopAllPlayerNodes() fired it and it cleared
                    // currentPlayerNode, stopped the progress timer and sent
                    // a false end. The play timer's end detection owns it.
                    newNode.scheduleFile(audioFile, at: nil, completionHandler: nil)
                }

                // DUS-4305: through the ObjC exception boundary. A stopped engine
                // (a failed recovery) rejects this crossfade below instead of
                // trapping; the outgoing node stays current.
                do {
                    try self.playThroughBoundary(newNode, site: "crossfadeTo")
                } catch {
                    // The outgoing loop keeps its node, so it must keep its loop retry too,
                    // or it never comes back after the engine does.
                    // The URL comes from currentLoopingFileURI, the value the loop's own
                    // guard compares against.
                    if outgoingLoopWasArmed, let outgoingFile = self.currentAudioFile,
                       let loopingURI = self.currentLoopingFileURI,
                       let outgoingURL = URL(string: loopingURI) {
                        self.scheduleLoopCrossfade(after: Self.loopRetryMinDelay, audioFile: outgoingFile, url: outgoingURL)
                    }
                    throw error
                }
                let outgoingNode = self.currentPlayerNode
                let currentNodeName = self.getNodeName(for: outgoingNode)
                let newNodeName = self.getNodeName(for: newNode)
                self.bridgedLog("🎵 CROSSFADE: Node \(currentNodeName) → Node \(newNodeName): \(url.lastPathComponent)")

                // DUS-980: the incoming node, its file and a zero offset
                // become current together, now, not when its fade-in ends.
                // The play timer, seeks and getCurrentPosition then read the
                // node that plays currentAudioFile. Reading the outgoing one
                // paired its play time with the new file: a long outgoing
                // track tripped end detection, and its stop at the end of the
                // fade-out looked like the track ending.
                self.startingFrameOffset = 0
                self.lastValidPosition = 0.0
                self.currentAudioFile = audioFile
                self.currentPlayerNode = newNode
                self.activePlayer = self.getPlayerEnum(for: newNode)

                // DON'T schedule loop timer here - defer until after crossfade completes
                // This prevents race conditions between main and loop crossfades

                // Start fading
                if let currentNode = outgoingNode, currentNode !== newNode {
                    self.fadeVolume(node: currentNode, from: currentNode.volume, to: 0.0, duration: fadeDuration) {
                        // Stop old node when fade out completes — unless a
                        // later crossfade already reused it as the current node
                        guard currentNode !== self.currentPlayerNode else { return }
                        currentNode.stop()
                        currentNode.volume = 0.0  // Ensure volume stays at 0
                    }
                }

                // BUGFIX: Update playbackVolume to match target for subsequent loop iterations
                self.playbackVolume = finalVolume
                self.fadeVolume(node: newNode, from: 0.0, to: finalVolume, duration: fadeDuration) {
                    self.currentLoopingFileURI = uri

                    // NOW schedule loop timer AFTER crossfade completes (prevents race condition)
                    if self.shouldLoopPlayback {
                        let crossfadeStartTime = max(0, totalDuration - self.loopCrossfadeDuration)
                        self.scheduleLoopCrossfade(after: crossfadeStartTime, audioFile: audioFile, url: url)
                        self.bridgedLog("🎵 MAIN TRACK TRANSITION: Scheduled first loop in \(String(format: "%.1f", crossfadeStartTime))s")
                    }
                    self.bridgedLog("🎵 MAIN TRACK TRANSITION: Complete ✓")
                    self.bridgedLog("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
                }

                // Resolve immediately (crossfade started)
                self.bridgedLog("🔀 CROSSFADE PROMISE RESOLVED: Crossfade initiated successfully")
                promise.resolve(withResult: uri)

            } catch {
                promise.reject(withError: RuntimeError.error(withMessage: error.localizedDescription))
            }
        }

        return promise
    }

    // MARK: - Volume Fade Methods

    /// Smoothly fade the main player's volume to a target value using native equal-power curve.
    /// This eliminates the jitter and clicking that occurs with JS-based volume stepping.
    public func fadeVolumeTo(targetVolume: Double, duration: Double) throws -> Promise<Void> {
        let promise = Promise<Void>()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                promise.reject(withError: RuntimeError.error(withMessage: "Self is nil"))
                return
            }

            guard let playerNode = self.currentPlayerNode else {
                // No player node - resolve immediately (nothing to fade)
                self.bridgedLog("⚠️ fadeVolumeTo: No current player node, resolving immediately")
                promise.resolve(withResult: ())
                return
            }

            let currentVolume = playerNode.volume
            let target = Float(max(0.0, min(1.0, targetVolume)))  // Clamp to 0-1

            self.bridgedLog("🔊 fadeVolumeTo: \(currentVolume) → \(target) over \(duration)s")

            self.fadeVolume(node: playerNode, from: currentVolume, to: target, duration: duration) {
                // BUGFIX: Update playbackVolume to match target for seamless loop iterations
                self.playbackVolume = target
                self.bridgedLog("🔊 fadeVolumeTo: Complete ✓ (playbackVolume updated to \(target))")
                promise.resolve(withResult: ())
            }
        }

        return promise
    }

    // MARK: - Ambient Loop Methods
    public func startAmbientLoop(uri: String, volume: Double, fadeDuration: Double?) throws -> Promise<Void> {
        let promise = Promise<Void>()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                promise.reject(withError: RuntimeError.error(withMessage: "Self is nil"))
                return
            }

            do {
                // Initialize audio engine if needed
                try self.setupAudioEngine()

                // Log if engine is not running (diagnostic - no auto-restart)
                if let engine = self.audioEngine, !engine.isRunning {
                    self.bridgedLog("⚠️ ENGINE NOT RUNNING at startAmbientLoop entry")
                }

                guard let playerD = self.audioPlayerNodeD else {
                    promise.reject(withError: RuntimeError.error(withMessage: "Ambient player not initialized"))
                    return
                }

                // Load audio file
                let url: URL
                if uri.hasPrefix("http") {
                    let data = try Data(contentsOf: URL(string: uri)!)
                    let pathWithoutQuery = URL(string: uri)!.path
                    let fileExtension = (pathWithoutQuery as NSString).pathExtension.isEmpty ? "wav" : (pathWithoutQuery as NSString).pathExtension
                    let tempURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("ambient_\(UUID().uuidString).\(fileExtension)")
                    try data.write(to: tempURL)
                    url = tempURL
                } else if uri.hasPrefix("file://") {
                    url = URL(string: uri)!
                } else {
                    url = URL(fileURLWithPath: uri)
                }

                let audioFile = try AVAudioFile(forReading: url)
                self.currentAmbientFile = audioFile

                // Stop if already playing
                if self.isAmbientLoopPlaying {
                    playerD.stop()
                    playerD.reset()
                }

                // Determine if we should fade in
                let shouldFadeIn = fadeDuration != nil && fadeDuration! > 0

                // The start volume becomes the target later setAmbientVolume
                // calls replace (supersedes a stop fade still running)
                let target = self.ambientVolume.beginLoop(volume: Float(volume))

                // Set initial volume (0 if fading in, target if not)
                playerD.volume = shouldFadeIn ? 0.0 : target

                // Schedule for looping (pre-schedule 3 iterations)
                playerD.scheduleFile(audioFile, at: nil, completionHandler: nil)
                playerD.scheduleFile(audioFile, at: nil, completionHandler: nil)
                playerD.scheduleFile(audioFile, at: nil) { [weak self] in
                    self?.scheduleMoreAmbientLoops(audioFile: audioFile, playerNode: playerD)
                }

                // Play. DUS-4305: through the ObjC exception boundary; on a
                // stopped engine the loop is cleared and the call rejects.
                do {
                    try self.playThroughBoundary(playerD, site: "startAmbientLoop")
                } catch {
                    // Cleared first: stop() fires the last schedule's handler, which
                    // would otherwise queue more of this file on D.
                    self.isAmbientLoopPlaying = false
                    playerD.stop()
                    playerD.reset()
                    throw error
                }
                self.isAmbientLoopPlaying = true

                // Fade in if requested — ramps to the live target, so a
                // setAmbientVolume during the fade is honoured, not overwritten
                if shouldFadeIn {
                    self.bridgedLog("🎵 AMBIENT on Node D: \(url.lastPathComponent) - fading in to \(Int(target * 100))% over \(fadeDuration!)s")
                    self.ambientVolume.rampUp(node: playerD, duration: fadeDuration!)
                } else {
                    self.bridgedLog("🎵 AMBIENT on Node D: \(url.lastPathComponent) at \(Int(target * 100))% volume (instant)")
                    self.ambientVolume.settle(node: playerD)
                }

                promise.resolve(withResult: ())

            } catch {
                self.bridgedLog("❌ Failed to start ambient loop: \(error.localizedDescription)")
                promise.reject(withError: RuntimeError.error(withMessage: error.localizedDescription))
            }
        }

        return promise
    }

    public func stopAmbientLoop(fadeDuration: Double?) throws -> Promise<Void> {
        let promise = Promise<Void>()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                promise.reject(withError: RuntimeError.error(withMessage: "Self is nil"))
                return
            }

            guard let playerD = self.audioPlayerNodeD else {
                promise.resolve(withResult: ())
                return
            }

            if !self.isAmbientLoopPlaying {
                promise.resolve(withResult: ())
                return
            }

            let duration = fadeDuration ?? 5.0
            self.bridgedLog("🔇 STOPPING Ambient (Node D) - fade: \(duration)s")

            if duration > 0 {
                // Fade out. If a new loop (or a reset) superseded the fade,
                // the node now belongs to it: resolve without stopping.
                self.ambientVolume.rampDown(node: playerD, duration: duration, stopping: true) { finished in
                    guard finished else {
                        self.bridgedLog("🔇 Ambient stop fade superseded — node left alone")
                        promise.resolve(withResult: ())
                        return
                    }
                    playerD.stop()
                    playerD.reset()
                    self.isAmbientLoopPlaying = false
                    self.currentAmbientFile = nil
                    self.ambientVolume.reset()
                    self.bridgedLog("🔇 STOPPED Ambient (Node D) - faded")
                    promise.resolve(withResult: ())
                }
            } else {
                // Immediate stop
                self.ambientVolume.reset()
                playerD.stop()
                playerD.reset()
                self.isAmbientLoopPlaying = false
                self.currentAmbientFile = nil
                self.bridgedLog("🔇 STOPPED Ambient (Node D) - immediate")
                promise.resolve(withResult: ())
            }
        }

        return promise
    }

    /// Set the ambient loop's volume (0–1) while it plays, and the level
    /// resume and fade-ins return to (DUS-2094). With no loop playing it
    /// only stores the target.
    public func setAmbientVolume(volume: Double) throws -> Promise<Void> {
        let promise = Promise<Void>()
        self.ambientVolume.setTarget(Float(volume), node: self.audioPlayerNodeD)
        promise.resolve(withResult: ())
        return promise
    }

    // MARK: - Volume Fade Helper
    @discardableResult
    private func fadeVolume(
        node: AVAudioPlayerNode,
        from startVolume: Float,
        to targetVolume: Float,
        duration: Double,
        completion: (() -> Void)? = nil
    ) -> DispatchSourceTimer {
        let steps = 60
        let stepDuration = duration / Double(steps)

        var currentStep = 0
        node.volume = startVolume

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now(), repeating: stepDuration)

        timer.setEventHandler {
            guard node.engine != nil else {
                timer.cancel()
                return
            }

            // Calculate progress (0.0 to 1.0)
            let progress = Float(currentStep) / Float(steps)

            // Equal-power crossfade curve
            let newVolume: Float
            if startVolume > targetVolume {
                // Fading out: sqrt(1 - progress) * startVolume
                newVolume = sqrt(1.0 - progress) * startVolume
            } else {
                // Fading in: sqrt(progress) * targetVolume
                newVolume = sqrt(progress) * targetVolume
            }

            DispatchQueue.main.async {
                node.volume = newVolume
            }

            currentStep += 1
            if currentStep > steps {
                timer.cancel()
                DispatchQueue.main.async {
                    node.volume = targetVolume
                    completion?()
                }
            }
        }

        timer.resume()
        return timer
    }

    // MARK: - Private Methods

    /// Safe Double→Int conversion that handles corrupted std::optional<double>
    /// values from NitroModules C++ interop (swiftlang/swift#85735).
    /// Returns nil for NaN, infinity, or out-of-range values instead of trapping.
    private func safeInt(_ value: Double?) -> Int? {
        guard let v = value, v.isFinite else { return nil }
        let truncated = v.rounded(.towardZero)
        return Int(exactly: truncated)
    }

    /// Safe Double that handles corrupted std::optional<double> values.
    /// Returns nil for NaN or infinity values.
    private func safeDouble(_ value: Double?) -> Double? {
        guard let v = value, v.isFinite else { return nil }
        return v
    }

    // MARK: - Timer Management

    // Removed startRecordTimer - only needed for AVAudioRecorder metering

    // Removed stopRecordTimer - only needed for AVAudioRecorder

    private var cachedDurationURL: URL?
    private var cachedDurationSeconds: Double = 0

    /// Get actual playable duration in seconds for the current audio file
    /// For M4A files, uses AVAsset (respects iTunSMPB, excludes padding)
    /// For other formats, uses AVAudioFile
    /// Memoized for the current URL (single-entry cache) — the 60ms play
    /// timer calls this every tick.
    private func getActualDurationSeconds(audioFile: AVAudioFile) -> Double {
        let fileURL = audioFile.url
        if fileURL == cachedDurationURL {
            return cachedDurationSeconds
        }

        let seconds: Double
        if fileURL.pathExtension.lowercased() == "m4a" {
            let asset = AVAsset(url: fileURL)
            seconds = CMTimeGetSeconds(asset.duration)
        } else {
            seconds = Double(audioFile.length) / audioFile.fileFormat.sampleRate
        }

        cachedDurationURL = fileURL
        cachedDurationSeconds = seconds
        return seconds
    }

    private func startPlayTimer() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }


            self.didEmitPlaybackEnd = false

            self.playTimer = Timer.scheduledTimer(withTimeInterval: self.subscriptionDuration, repeats: true) { [weak self] timer in
                guard let self = self else { return }

                // Check if we have a player node and audio file
                guard let playerNode = self.currentPlayerNode,
                      let audioFile = self.currentAudioFile else {
                    self.stopPlayTimer()
                    return
                }

                // Continue running timer if EITHER listener is registered
                // This allows playback end detection even without progress updates
                guard self.playBackListener != nil || self.playbackEndListener != nil else {
                    return
                }

                // Calculate actual playable duration (uses AVAsset for M4A to exclude padding)
                let durationSeconds = self.getActualDurationSeconds(audioFile: audioFile)
                let durationMs = durationSeconds * 1000

                // Get current playback position from audio hardware.
                // Include startingFrameOffset — after a seek the node's
                // sampleTime restarts at 0, so without the offset this
                // understates the position by the seek target and end
                // detection fires late by exactly that amount.
                var currentTimeSeconds: Double = 0
                if let nodeTime = playerNode.lastRenderTime,
                   let playerTime = playerNode.playerTime(forNodeTime: nodeTime) {
                    currentTimeSeconds = Double(self.startingFrameOffset + playerTime.sampleTime) / audioFile.fileFormat.sampleRate
                }

                // Check if we've reached the end of the audio file
                // Use a small tolerance (0.05s) to account for timing precision.
                // Looping tracks never "reach the end" — the loop-crossfade
                // machinery owns their lifecycle, and stopping here would
                // kill the loop (reachable now that seeked positions carry
                // the frame offset).
                if !self.shouldLoopPlayback && playerNode.isPlaying && currentTimeSeconds >= (durationSeconds - 0.05) {
                    self.bridgedLog("🎯 Timer detected playback reached end at \(String(format: "%.2f", currentTimeSeconds))s / \(String(format: "%.2f", durationSeconds))s")
                    playerNode.stop()
                    // Next timer tick (60ms) will detect !isPlaying and fire completion
                }

                // Check if playback has finished (ALWAYS check, even if no playBackListener)
                if !playerNode.isPlaying {
                    // GUARD: Prevent infinite logging if we've already handled playback end
                    guard !self.didEmitPlaybackEnd else {
                        return
                    }

                    // GUARD: If the engine itself is stopped (e.g. config change killed it),
                    // the player node stopping is a side effect, not a real track completion
                    guard self.audioEngine?.isRunning == true else {
                        return
                    }

                    // Get position when timer detected stop
                    var stopPos: Double = 0
                    if let nodeTime = playerNode.lastRenderTime,
                       let playerTime = playerNode.playerTime(forNodeTime: nodeTime) {
                        stopPos = Double(playerTime.sampleTime) / audioFile.fileFormat.sampleRate
                    }

                    // Emit playback end events (will emit to both listeners if registered)
                    self.emitPlaybackEndEvents(durationMs: durationMs, includePlaybackUpdate: true)
                    self.stopPlayTimer()
                    return
                }

                // Emit progress updates ONLY if playBackListener is registered
                if let listener = self.playBackListener {
                    // Get the player node's current time
                    var currentTimeMs: Double = 0
                    if let nodeTime = playerNode.lastRenderTime,
                       let playerTime = playerNode.playerTime(forNodeTime: nodeTime) {
                        // Use audio file's sample rate, not hardware output rate.
                        // Include startingFrameOffset so the position is correct
                        // after a seek (matches getCurrentPosition).
                        let sampleRate = audioFile.fileFormat.sampleRate
                        currentTimeMs = Double(self.startingFrameOffset + playerTime.sampleTime) / sampleRate * 1000
                    }

                    let playBack = PlayBackType(
                        isMuted: false,
                        duration: durationMs,
                        currentPosition: currentTimeMs
                    )

                    listener(playBack)

                    // Update Now Playing position (convert ms to seconds)
                    self.updateNowPlayingInfo(
                        title: self.currentTrackTitle,
                        artist: nil,
                        duration: durationSeconds,
                        currentTime: currentTimeMs / 1000.0
                    )
                }
            }

        }
    }

    private func stopPlayTimer() {
        stopTimer(for: \.playTimer)
    }

    private func stopTimer(for keyPath: ReferenceWritableKeyPath<HybridSound, Timer?>) {
        if Thread.isMainThread {
            self[keyPath: keyPath]?.invalidate()
            self[keyPath: keyPath] = nil
        } else {
            DispatchQueue.main.sync {
                self[keyPath: keyPath]?.invalidate()
                self[keyPath: keyPath] = nil
            }
        }
    }

    private func emitPlaybackEndEvents(durationMs: Double, includePlaybackUpdate: Bool) {
        guard !self.didEmitPlaybackEnd else {
            return
        }
        self.didEmitPlaybackEnd = true

        if includePlaybackUpdate, let listener = self.playBackListener {
            let finalPlayBack = PlayBackType(
                isMuted: false,
                duration: durationMs,
                currentPosition: durationMs
            )
            listener(finalPlayBack)
        }

        if let endListener = self.playbackEndListener {
            let endEvent = PlaybackEndType(
                duration: durationMs,
                currentPosition: durationMs
            )
            endListener(endEvent)
        }
    }

    // MARK: - AVAudioPlayerDelegate via proxy
    deinit {
        appStateObservers.forEach { NotificationCenter.default.removeObserver($0) }
        playTimer?.invalidate()
        crossfadeTimer?.invalidate()
        loopCrossfadeTimer?.cancel()

        // Cleanup unified audio engine if needed (never the input node of a
        // playback session, DUS-1956)
        if let engine = audioEngine, sessionMode == .playAndRecord {
            engine.inputNode.removeTap(onBus: 0)
            speechClassifier.stop()
            stopTapMonitor()
            // Don't stop the engine here as it might be used by other instances
        }
        // Destroy the fan-out atomic LAST — after the tap is removed, so no
        // RT callback can still be reading it (review round 1 #1). (A callback
        // in flight also holds a strong self, deferring this deinit anyway.)
        spsc_atomic_i64_destroy(sleepCaptureFanOutArmed)
        // No callback to clear - using event emitting
    }

    private class AudioPlayerDelegateProxy: NSObject, AVAudioPlayerDelegate {
        weak var owner: HybridSound?
        init(owner: HybridSound) { self.owner = owner }

        func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
            guard let owner = owner else { return }
            let finalDurationMs = player.duration * 1000
            owner.emitPlaybackEndEvents(durationMs: finalDurationMs, includePlaybackUpdate: true)
            owner.stopPlayTimer()
        }

        func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
            NSLog("AVAudioPlayer decode error: \(String(describing: error))")
        }
    }

    private var playerDelegateProxy: AudioPlayerDelegateProxy?
    private func ensurePlayerDelegate() {
        if playerDelegateProxy == nil { playerDelegateProxy = AudioPlayerDelegateProxy(owner: self) }
        else { playerDelegateProxy?.owner = self }
    }
}

// MARK: - Audio Level Detection (Replacing SNResultsObserving)
extension HybridSound {
    // COMMENTED OUT - RMS detection replaced with VAD (kept for reference/fallback)
    // Simple audio level detection using RMS-based threshold
    private func isAudioLoudEnough(_ buffer: AVAudioPCMBuffer) -> Bool {
        // VAD is now the primary detection method - RMS used only as fallback
        // when VAD initialization fails
        guard let channelData = buffer.floatChannelData else { return false }

        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return false }

        // Calculate RMS (Root Mean Square) for audio level
        var sum: Float = 0.0
        let samples = channelData.pointee

        for i in 0..<frameLength {
            let sample = samples[i]
            sum += sample * sample
        }

        let rms = sqrt(sum / Float(frameLength))
        let db = 20 * log10(max(rms, 0.000001))

        // Fixed threshold -25dB (since audioLevelThreshold property is commented out)
        return db > -25.0  // HARDCODED fallback threshold
    }

    // SNResultsObserving stub methods (keeping for protocol conformance if needed)
    func request(_ request: SNRequest, didProduce result: SNResult) {
        // No longer used - using audio level detection instead
    }

    func request(_ request: SNRequest, didFailWithError error: Error) {
        // No longer used
    }

    func requestDidComplete(_ request: SNRequest) {
        // No longer used
    }
}
