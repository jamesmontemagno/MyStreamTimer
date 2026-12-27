import AppKit
import Combine
import Foundation

@MainActor
final class TimerController: ObservableObject, Identifiable {
    let kind: TimerKind

    @Published var minutes: Int
    @Published var seconds: Int
    @Published var useMinutes: Bool
    @Published var finishAt: Date
    @Published var output: String
    @Published var finishText: String
    @Published var fileName: String
    @Published var autoStart: Bool
    @Published var beepAtZero: Bool
    @Published var endSound: EndSound
    @Published var customEndSoundBookmark: Data?
    @Published private(set) var customEndSoundFileName: String
    @Published var soundMinutes: Int
    @Published var soundSeconds: Int
    @Published var showAMPM: Bool
    @Published var outputStyle: Int
    @Published var displayName: String
    @Published var iconGlyph: String
    @Published var showInMenuBar: Bool
    @Published private(set) var currentText = ""
    @Published private(set) var isRunning = false
    @Published private(set) var isPaused = false
    @Published private(set) var lastError: String?
    @Published private(set) var savedProgressSeconds: Int64 = 0

    private let settingsStore: LegacySettingsStore
    private let fileAccess: BookmarkFileAccess
    private let initializeFile: @MainActor (String) async throws -> Void
    private let writeTimerOutput: TimerOutputWriter
    private let now: @Sendable () -> Date
    private let canUseProFeatures: () -> Bool
    private lazy var endSoundPlayer = EndSoundPlayer()

    private var startDate = Date()
    private var endDate = Date()
    private var pausedRemaining: TimeInterval = 0
    private var pausedElapsed: TimeInterval = 0
    private var generation: UInt64 = 0
    private var activeGeneration: UInt64?
    private var isShutDown = false
    private var initializationTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var activityToken: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()
    private var activeSoundEnabled = false
    private var activeEndSound: EndSound = .defaultBeep
    private var activeCustomEndSoundBookmark: Data?
    private var activeCountUpSoundTarget: TimeInterval = 0
    private var previousCountUpSoundElapsed: TimeInterval = 0
    private var didPlayCountUpSound = false
    private lazy var timerEngine = TimerEngine(writeTimerOutput: writeTimerOutput, now: now) { [weak self] event in
        self?.handleTimerEvent(event)
    }

    var id: String { kind.rawValue }

    var canPauseResume: Bool {
        isRunning && kind != .time
    }

    var startStopTitle: String {
        isRunning ? "Stop" : "Start"
    }

    var pauseResumeTitle: String {
        isPaused ? "Resume" : "Pause"
    }

    var canContinueFromSavedTime: Bool {
        kind != .time && !isRunning && savedProgressSeconds > 0
    }

    var continueFromSavedTimeTitle: String {
        let interval = TimeInterval(savedProgressSeconds)
        guard TimerInterval.isSupported(interval) else { return "Saved time out of range" }
        return "Continue from " + TimerEngine.formatElapsed(
            interval,
            style: TimerEngine.totalHoursStyle,
            template: ""
        )
    }

    var isPreviewingEndSound: Bool {
        endSoundPlayer.isPlaying
    }

    var effectiveOutputStyle: Int {
        let requiresPro = kind == .time ? outputStyle > 0 : TimerEngine.isProElapsedStyle(outputStyle)
        return requiresPro && !canUseProFeatures() ? 0 : outputStyle
    }

    // Preserve the legacy total-minutes setting and URL input.
    static let maximumDurationHours = 1_666

    var durationHours: Int {
        get { minutes / 60 }
        set { minutes = min(Self.maximumDurationHours, max(0, newValue)) * 60 + max(0, minutes % 60) }
    }

    var durationMinuteComponent: Int {
        get { minutes % 60 }
        set { minutes = min(Self.maximumDurationHours, max(0, durationHours)) * 60 + min(59, max(0, newValue)) }
    }

    var outputPreview: String {
        let interval = configuredDuration(at: now())
        guard TimerInterval.isSupported(interval) else { return "Duration out of range" }
        return TimerEngine.formatElapsed(
            interval,
            style: effectiveOutputStyle,
            template: output.isEmpty ? kind.defaultOutput : output
        )
    }

    private func configuredDuration(at now: Date) -> TimeInterval {
        if kind.isCountdown && !useMinutes {
            let calendar = Calendar.current
            let chosenTime = calendar.dateComponents([.hour, .minute], from: finishAt)
            var target = calendar.dateComponents([.year, .month, .day], from: now)
            target.hour = chosenTime.hour
            target.minute = chosenTime.minute
            target.second = 0
            let targetToday = calendar.date(from: target) ?? now
            let effectiveTarget = targetToday > now
                ? targetToday
                : calendar.date(byAdding: .day, value: 1, to: targetToday) ?? targetToday
            return max(0, effectiveTarget.timeIntervalSince(now))
        }
        return TimeInterval(minutes) * 60 + TimeInterval(seconds)
    }

    var effectiveTitle: String {
        kind.effectiveTitle(displayName: displayName)
    }

    var effectiveSystemImage: String {
        kind.effectiveSystemImage(iconGlyph: iconGlyph)
    }

    init(
        kind: TimerKind,
        settingsStore: LegacySettingsStore,
        fileAccess: BookmarkFileAccess,
        initializeFile: (@MainActor (String) async throws -> Void)? = nil,
        writeTimerOutput: @escaping TimerOutputWriter = { text, destination in
            try await BookmarkFileWorker.shared.writeTimerOutput(text: text, destination: destination)
        },
        now: @escaping @Sendable () -> Date = { Date() },
        canUseProFeatures: @escaping () -> Bool
    ) {
        self.kind = kind
        self.settingsStore = settingsStore
        self.fileAccess = fileAccess
        self.initializeFile = initializeFile ?? { try await fileAccess.initializeFile(named: $0) }
        self.writeTimerOutput = writeTimerOutput
        self.now = now
        self.canUseProFeatures = canUseProFeatures
        self.savedProgressSeconds = settingsStore.savedProgressSeconds(for: kind)

        let configuration = settingsStore.loadConfiguration(for: kind)
        self.minutes = configuration.minutes
        self.seconds = configuration.seconds
        self.useMinutes = configuration.useMinutes
        self.finishAt = configuration.finishAt
        self.output = configuration.output
        self.finishText = configuration.finishText
        self.fileName = configuration.fileName
        self.autoStart = configuration.autoStart
        self.beepAtZero = configuration.beepAtZero
        self.endSound = configuration.endSound
        self.customEndSoundBookmark = configuration.customEndSoundBookmark
        self.customEndSoundFileName = configuration.customEndSoundFileName
        self.soundMinutes = configuration.soundMinutes
        self.soundSeconds = configuration.soundSeconds
        self.showAMPM = configuration.showAMPM
        self.outputStyle = configuration.outputStyle
        self.displayName = configuration.displayName
        self.iconGlyph = configuration.iconGlyph
        self.showInMenuBar = configuration.showInMenuBar

        endSoundPlayer.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
        endSoundPlayer.onPlaybackError = { [weak self] message in
            self?.lastError = message
        }

        persist()

        initializationTask = Task { [weak self] in
            guard let self, self.generation == 0 else { return }
            do {
                try await self.initializeFile(configuration.fileName)
                guard self.generation == 0 else { return }
                self.lastError = nil
            } catch {
                guard self.generation == 0 else { return }
                self.lastError = "Couldn't prepare \(configuration.fileName): \(error.localizedDescription)"
            }
        }
    }

    func persist(restartTimer: Bool = true) {
        let configuration = TimerConfiguration(
            minutes: minutes,
            seconds: seconds,
            useMinutes: useMinutes,
            finishAt: finishAt,
            output: output,
            finishText: finishText,
            fileName: fileName,
            autoStart: autoStart,
            beepAtZero: beepAtZero,
            endSound: endSound,
            customEndSoundBookmark: customEndSoundBookmark,
            customEndSoundFileName: customEndSoundFileName,
            soundMinutes: soundMinutes,
            soundSeconds: soundSeconds,
            showAMPM: showAMPM,
            outputStyle: outputStyle,
            displayName: displayName,
            iconGlyph: iconGlyph,
            showInMenuBar: showInMenuBar
        )
        settingsStore.saveConfiguration(configuration, for: kind)

        if restartTimer, isRunning, !isPaused {
            launchTimerEngine()
        }
    }

    func selectEndSound(_ sound: EndSound) throws {
        stopEndSoundPreview()
        if sound == .custom, !endSoundPlayer.hasUsableCustomSound(bookmark: customEndSoundBookmark) {
            try chooseCustomEndSound()
        } else {
            endSound = sound
            persist(restartTimer: false)
        }
    }

    func chooseCustomEndSound() throws {
        stopEndSoundPreview()
        guard let customFile = try endSoundPlayer.chooseCustomSound() else { return }
        saveCustomEndSound(customFile)
    }

    func selectCustomEndSoundFile(_ url: URL?) throws {
        guard let customFile = try endSoundPlayer.selectCustomFile(url) else { return }
        saveCustomEndSound(customFile)
    }

    @discardableResult
    func previewEndSound() throws -> Bool {
        if isPreviewingEndSound {
            stopEndSoundPreview()
            return false
        }
        return try endSoundPlayer.play(
            sound: endSound,
            customBookmark: customEndSoundBookmark,
            updateCustomBookmark: { [weak self] bookmark in
                self?.updateCustomEndSoundBookmark(bookmark)
            }
        )
    }

    func stopEndSoundPreview() {
        endSoundPlayer.stop()
    }

    func apply(_ command: URLCommand) async {
        guard !isShutDown else { return }

        switch command.action {
        case .start:
            start(overrideMinutes: command.minutes)

        case .stop:
            await stop(clearOutput: true)

        case .add:
            adjustBy(minutes: command.minutes)

        case .subtract:
            adjustBy(minutes: -command.minutes)

        case .pause:
            if canPauseResume, !isPaused {
                pauseResume()
            }

        case .resume:
            if canPauseResume, isPaused {
                pauseResume()
            }

        case .reset:
            await reset()
        }
    }

    func start(overrideMinutes: Double? = nil) {
        start(overrideDuration: overrideMinutes.map { $0 * 60 })
    }

    private func start(overrideDuration: TimeInterval?) {
        guard !isShutDown else { return }

        guard !kind.requiresPro || canUseProFeatures() else {
            lastError = "\(effectiveTitle) requires Pro."
            return
        }

        if effectiveOutputStyle == 0, kind != .time,
           TimerEngine.renderCustomOutput(output.isEmpty ? kind.defaultOutput : output, interval: 5).isEmpty {
            let message = "Invalid time format. Use \(TimerEngine.totalHoursTemplate)"
            lastError = message
            if !isRunning {
                currentText = message
            }
            return
        }

        let now = self.now()
        let duration = kind == .time ? 0 : overrideDuration ?? configuredDuration(at: now)

        guard TimerInterval.isSupported(duration) else {
            lastError = "The timer duration is outside the supported range."
            return
        }
        let targetEndDate = now.addingTimeInterval(duration)
        guard !kind.isCountdown || TimerInterval.isSupported(targetEndDate.timeIntervalSince(now)) else {
            lastError = "The timer duration is outside the supported range."
            return
        }

        invalidateTimerEngine()
        endActivity()
        lastError = nil
        isRunning = true
        isPaused = false
        pausedRemaining = 0
        pausedElapsed = 0

        if kind.isCountdown {
            startDate = now
            endDate = targetEndDate
            saveProgress(duration)
        } else if kind.isCountUp {
            startDate = now
            pausedElapsed = duration
        }

        captureEndSoundSettings(startingElapsed: kind.isCountUp ? currentCountUpElapsed(at: now) : 0)

        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled],
            reason: "My Stream Timer is actively writing timer output."
        )
        launchTimerEngine()
    }

    func continueFromSavedTime() {
        guard canContinueFromSavedTime else { return }
        start(overrideDuration: TimeInterval(savedProgressSeconds))
    }

    func stop(clearOutput: Bool) async {
        guard !isShutDown else { return }

        saveRunningProgress()
        let invalidatedGeneration = invalidateTimerEngine()
        isRunning = false
        isPaused = false
        pausedRemaining = 0
        pausedElapsed = 0
        endActivity()
        if clearOutput {
            currentText = ""
        }

        let previousStop = stopTask
        let task = Task {
            await previousStop?.value
            await timerEngine.invalidate(upThrough: invalidatedGeneration)
            guard generation == invalidatedGeneration, !isShutDown else { return }

            if clearOutput {
                let destination = fileAccess.timerOutputDestination(fileName: fileName)
                do {
                    let refreshedBookmark = try await writeTimerOutput("", destination)
                    guard generation == invalidatedGeneration, !isShutDown else { return }
                    fileAccess.applyRefreshedTimerBookmark(refreshedBookmark, destination: destination)
                    lastError = nil
                } catch {
                    guard generation == invalidatedGeneration, !isShutDown else { return }
                    lastError = error.localizedDescription
                }
            }
        }
        stopTask = task
        await task.value
        if generation == invalidatedGeneration {
            stopTask = nil
        }
    }

    func shutdown() async {
        saveRunningProgress()
        isShutDown = true
        invalidateTimerEngine()
        isRunning = false
        isPaused = false
        pausedRemaining = 0
        pausedElapsed = 0
        endActivity()
        stopEndSoundPreview()
        // Keep the last output on quit, but finish any write already in flight.
        await initializationTask?.value
        await stopTask?.value
        await timerEngine.shutdown()
    }

    func pauseResume() {
        guard canPauseResume else { return }

        if !isPaused {
            if kind.isCountdown {
                pausedRemaining = max(0, endDate.timeIntervalSince(now()))
                saveProgress(pausedRemaining)
            } else if kind.isCountUp {
                pausedElapsed = max(0, now().timeIntervalSince(startDate) + pausedElapsed)
                saveProgress(pausedElapsed)
            }
            isPaused = true
            invalidateTimerEngine()
        } else {
            isPaused = false
            if kind.isCountdown {
                endDate = now().addingTimeInterval(pausedRemaining)
            } else if kind.isCountUp {
                startDate = now()
                previousCountUpSoundElapsed = currentCountUpElapsed()
            }
            launchTimerEngine()
        }
    }

    func addMinute() {
        adjustBy(minutes: 1)
    }

    func reset() async {
        guard isRunning else { return }
        start()
    }

    func adjustBy(minutes delta: Double) {
        guard isRunning else { return }

        let adjustment = delta * 60
        guard TimerInterval.isSupported(abs(adjustment)) else {
            lastError = "The timer adjustment is outside the supported range."
            return
        }

        if kind.isCountdown {
            let adjustedEndDate = endDate.addingTimeInterval(adjustment)
            let remaining = isPaused
                ? pausedRemaining + adjustment
                : adjustedEndDate.timeIntervalSince(now())
            guard TimerInterval.isSupported(abs(remaining)) else {
                lastError = "The adjusted timer duration is outside the supported range."
                return
            }
            if isPaused {
                pausedRemaining = max(0, remaining)
                saveProgress(pausedRemaining)
            } else {
                endDate = adjustedEndDate
                saveProgress(remaining)
                launchTimerEngine()
            }
        } else if kind.isCountUp {
            let timeSinceStart = isPaused ? 0 : now().timeIntervalSince(startDate)
            let previousElapsed = max(0, timeSinceStart + pausedElapsed)
            let elapsed = max(0, previousElapsed + adjustment)
            guard TimerInterval.isSupported(elapsed) else {
                lastError = "The adjusted timer duration is outside the supported range."
                return
            }
            pausedElapsed = elapsed - timeSinceStart
            saveProgress(elapsed)
            observeCountUpSoundCrossing(from: previousElapsed, to: elapsed)
            if !isPaused {
                launchTimerEngine()
            }
        }
    }

    func refreshOutputDestination() {
        guard isRunning, !isPaused else { return }
        launchTimerEngine()
    }

    private func launchTimerEngine() {
        guard isRunning, !isPaused else { return }

        generation &+= 1
        let newGeneration = generation
        activeGeneration = newGeneration
        let configuration = TimerEngine.Configuration(
            generation: newGeneration,
            mode: kind.isCountdown ? .countdown : kind.isCountUp ? .countUp : .time,
            startDate: startDate,
            endDate: endDate,
            initialElapsed: pausedElapsed,
            output: output.isEmpty ? kind.defaultOutput : output,
            finishText: finishText,
            showAMPM: showAMPM,
            outputStyle: effectiveOutputStyle,
            destination: fileAccess.timerOutputDestination(fileName: fileName),
            countUpSoundTarget: kind.isCountUp && activeSoundEnabled && activeCountUpSoundTarget > 0 && !didPlayCountUpSound
                ? activeCountUpSoundTarget
                : nil
        )

        // A new run must not overtake an in-flight output clear.
        let pendingStop = stopTask
        Task {
            await pendingStop?.value
            await timerEngine.start(configuration)
        }
    }

    @discardableResult
    private func invalidateTimerEngine() -> UInt64 {
        generation &+= 1
        activeGeneration = nil
        let invalidatedGeneration = generation
        Task {
            await timerEngine.invalidate(upThrough: invalidatedGeneration)
        }
        return invalidatedGeneration
    }

    private func handleTimerEvent(_ event: TimerEngine.Event) {
        let eventGeneration: UInt64
        switch event {
        case let .rendered(generation, _, _),
             let .writeSucceeded(generation, _, _),
             let .writeFailed(generation, _),
             let .failed(generation, _),
             let .completed(generation):
            eventGeneration = generation
        }

        guard activeGeneration == eventGeneration else { return }

        switch event {
        case let .rendered(_, text, progress):
            if currentText != text {
                currentText = text
            }
            if kind != .time {
                saveProgress(progress)
            }
            if kind.isCountUp {
                observeCountUpSoundCrossing(from: previousCountUpSoundElapsed, to: progress)
            }

        case let .writeSucceeded(_, refreshedBookmark, destination):
            fileAccess.applyRefreshedTimerBookmark(
                refreshedBookmark,
                destination: destination
            )
            lastError = nil

        case let .writeFailed(_, message):
            lastError = "Unable to save timer output: \(message)"

        case let .failed(_, message):
            isRunning = false
            isPaused = false
            activeGeneration = nil
            endActivity()
            lastError = message

        case .completed:
            saveProgress(0)
            isRunning = false
            isPaused = false
            activeGeneration = nil
            endActivity()
            if activeSoundEnabled {
                playActiveEndSound()
            }
        }
    }

    static func shouldPlayCountUpSound(
        previous: TimeInterval,
        current: TimeInterval,
        target: TimeInterval
    ) -> Bool {
        target > 0 && previous < target && target <= current
    }

    private func saveCustomEndSound(_ customFile: CustomEndSoundFile) {
        customEndSoundBookmark = customFile.bookmark
        customEndSoundFileName = customFile.fileName
        endSound = .custom
        settingsStore.saveCustomEndSound(
            bookmark: customFile.bookmark,
            fileName: customFile.fileName,
            for: kind
        )
        persist(restartTimer: false)
    }

    private func updateCustomEndSoundBookmark(_ bookmark: Data) {
        customEndSoundBookmark = bookmark
        settingsStore.updateCustomEndSoundBookmark(bookmark, for: kind)
        persist(restartTimer: false)
    }

    private func captureEndSoundSettings(startingElapsed: TimeInterval) {
        activeSoundEnabled = kind != .time && beepAtZero
        activeEndSound = endSound
        activeCustomEndSoundBookmark = customEndSoundBookmark
        activeCountUpSoundTarget = TimeInterval(soundMinutes) * 60 + TimeInterval(min(59, max(0, soundSeconds)))
        previousCountUpSoundElapsed = startingElapsed
        didPlayCountUpSound = false
    }

    private func observeCountUpSoundCrossing(from previous: TimeInterval, to current: TimeInterval) {
        defer {
            previousCountUpSoundElapsed = current
        }
        guard kind.isCountUp,
              activeSoundEnabled,
              !didPlayCountUpSound,
              Self.shouldPlayCountUpSound(
                previous: previous,
                current: current,
                target: activeCountUpSoundTarget
              )
        else {
            return
        }

        didPlayCountUpSound = true
        playActiveEndSound()
    }

    private func currentCountUpElapsed(at date: Date? = nil) -> TimeInterval {
        guard kind.isCountUp else { return 0 }
        return max(0, isPaused ? pausedElapsed : (date ?? now()).timeIntervalSince(startDate) + pausedElapsed)
    }

    private func saveRunningProgress() {
        guard isRunning, kind != .time else { return }
        saveProgress(kind.isCountdown
            ? (isPaused ? pausedRemaining : endDate.timeIntervalSince(now()))
            : currentCountUpElapsed())
    }

    private func saveProgress(_ progress: TimeInterval) {
        let nonnegative = max(0, progress)
        let wholeSeconds = kind.isCountdown ? ceil(nonnegative) : floor(nonnegative)
        guard let seconds = Int64(exactly: wholeSeconds), seconds != savedProgressSeconds else { return }
        savedProgressSeconds = seconds
        settingsStore.saveProgressSeconds(seconds, for: kind)
    }

    private func playActiveEndSound() {
        endSoundPlayer.playAtCompletion(
            sound: activeEndSound,
            customBookmark: activeCustomEndSoundBookmark,
            updateCustomBookmark: { [weak self] bookmark in
                self?.updateActiveCustomEndSoundBookmark(bookmark)
            }
        )
    }

    private func updateActiveCustomEndSoundBookmark(_ bookmark: Data) {
        activeCustomEndSoundBookmark = bookmark
        if activeEndSound == endSound {
            updateCustomEndSoundBookmark(bookmark)
        } else {
            settingsStore.updateCustomEndSoundBookmark(bookmark, for: kind)
        }
    }

    private func endActivity() {
        if let activityToken {
            ProcessInfo.processInfo.endActivity(activityToken)
            self.activityToken = nil
        }
    }
}
