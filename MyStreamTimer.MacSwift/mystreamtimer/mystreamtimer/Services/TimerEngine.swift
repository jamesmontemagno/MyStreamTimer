import Foundation

typealias TimerOutputWriter = @Sendable (String, TimerOutputDestination) async throws -> Data?

actor TimerEngine {
    nonisolated static let totalHoursStyle = 4
    nonisolated static let totalHoursTemplate = "{0:total-hours}"

    nonisolated static func isProElapsedStyle(_ style: Int) -> Bool {
        style > 0 && style != totalHoursStyle
    }

    enum Mode: Sendable {
        case countdown
        case countUp
        case time
    }

    struct Configuration: Sendable {
        let generation: UInt64
        let mode: Mode
        let startDate: Date
        let endDate: Date
        let initialElapsed: TimeInterval
        let output: String
        let finishText: String
        let showAMPM: Bool
        let outputStyle: Int
        let destination: TimerOutputDestination
        let countUpSoundTarget: TimeInterval?
    }

    enum Event: Sendable {
        case rendered(generation: UInt64, text: String, progress: TimeInterval)
        case writeSucceeded(
            generation: UInt64,
            refreshedBookmark: Data?,
            destination: TimerOutputDestination
        )
        case writeFailed(generation: UInt64, message: String)
        case failed(generation: UInt64, message: String)
        case completed(generation: UInt64)
    }

    private let writeTimerOutput: TimerOutputWriter
    private let now: @Sendable () -> Date
    private let eventHandler: @MainActor @Sendable (Event) -> Void
    private var newestGeneration: UInt64 = 0
    private var activeGeneration: UInt64?
    private var runTask: Task<Void, Never>?
    private var isShutDown = false

    init(
        writeTimerOutput: @escaping TimerOutputWriter = { text, destination in
            try await BookmarkFileWorker.shared.writeTimerOutput(text: text, destination: destination)
        },
        now: @escaping @Sendable () -> Date = { Date() },
        eventHandler: @escaping @MainActor @Sendable (Event) -> Void
    ) {
        self.writeTimerOutput = writeTimerOutput
        self.now = now
        self.eventHandler = eventHandler
    }

    func start(_ configuration: Configuration) async {
        guard !isShutDown, configuration.generation > newestGeneration else { return }

        newestGeneration = configuration.generation
        activeGeneration = configuration.generation
        let task = runTask
        task?.cancel()
        await task?.value
        guard !isShutDown, isCurrent(configuration.generation) else { return }

        runTask = Task { [weak self] in
            await self?.run(configuration)
        }
    }

    func invalidate(upThrough generation: UInt64) async {
        newestGeneration = max(newestGeneration, generation)
        if let activeGeneration, activeGeneration > generation { return }

        let task = runTask
        task?.cancel()
        self.activeGeneration = nil
        await task?.value
        if self.activeGeneration == nil {
            runTask = nil
        }
    }

    func shutdown() async {
        isShutDown = true
        let task = runTask
        task?.cancel()
        activeGeneration = nil
        await task?.value
        runTask = nil
    }

    private func run(_ configuration: Configuration) async {
        var lastSuccessfullyWrittenText: String?
        var shouldRetryWrite = false

        while !Task.isCancelled, isCurrent(configuration.generation) {
            let now = self.now()
            let interval: TimeInterval
            switch configuration.mode {
            case .countdown:
                interval = configuration.endDate.timeIntervalSince(now)
            case .countUp:
                interval = now.timeIntervalSince(configuration.startDate) + configuration.initialElapsed
            case .time:
                interval = 0
            }
            guard TimerInterval.isSupported(abs(interval)) else {
                activeGeneration = nil
                runTask = nil
                emit(.failed(
                    generation: configuration.generation,
                    message: "The timer duration is outside the supported range."
                ))
                return
            }
            let text = formattedOutput(configuration, now: now)
            emit(.rendered(generation: configuration.generation, text: text, progress: max(0, interval)))

            guard !Task.isCancelled, isCurrent(configuration.generation) else { return }

            if text != lastSuccessfullyWrittenText {
                do {
                    let refreshedBookmark = try await writeTimerOutput(text, configuration.destination)
                    guard !Task.isCancelled, isCurrent(configuration.generation) else { return }

                    lastSuccessfullyWrittenText = text
                    shouldRetryWrite = false
                    emit(
                        .writeSucceeded(
                            generation: configuration.generation,
                            refreshedBookmark: refreshedBookmark,
                            destination: configuration.destination
                        )
                    )
                } catch {
                    guard !Task.isCancelled, isCurrent(configuration.generation) else { return }

                    shouldRetryWrite = true
                    emit(
                        .writeFailed(
                            generation: configuration.generation,
                            message: error.localizedDescription
                        )
                    )
                }
            }

            if configuration.mode == .countdown, now >= configuration.endDate {
                guard isCurrent(configuration.generation) else { return }
                if shouldRetryWrite {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    continue
                }

                activeGeneration = nil
                runTask = nil
                emit(.completed(generation: configuration.generation))
                return
            }

            let nextTransition = nextTransitionDate(for: configuration, after: now)
            let retryDate = shouldRetryWrite
                ? now.addingTimeInterval(1)
                : nextTransition
            // Checkpoint saved progress every second even when the output template updates less often.
            let checkpointDate = configuration.mode == .time ? nextTransition : now.addingTimeInterval(1)
            let wakeDate = min(nextTransition, retryDate, checkpointDate)
            // Long static countdowns must not overflow the nanosecond conversion.
            let delay = min(86_400, max(0.01, wakeDate.timeIntervalSince(self.now())))
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    private func emit(_ event: Event) {
        let eventHandler = eventHandler
        Task { @MainActor in
            eventHandler(event)
        }
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        activeGeneration == generation && newestGeneration == generation
    }

    private func nextTransitionDate(
        for configuration: Configuration,
        after now: Date
    ) -> Date {
        if configuration.mode == .countdown, now >= configuration.endDate {
            return now
        }

        let cadence = outputCadence(for: configuration)
        let outputTransition: Date
        switch cadence {
        case .static:
            outputTransition = configuration.mode == .countdown
                ? configuration.endDate
                : now.addingTimeInterval(86_400)

        case .second:
            if configuration.mode == .time {
                outputTransition = nextWallClockBoundary(after: now, interval: 1)
            } else {
                outputTransition = nextElapsedBoundary(
                    for: configuration,
                    after: now,
                    interval: 1
                )
            }

        case .minute:
            if configuration.mode == .time {
                outputTransition = nextWallClockBoundary(after: now, interval: 60)
            } else {
                outputTransition = nextElapsedBoundary(
                    for: configuration,
                    after: now,
                    interval: 60
                )
            }

        case .hour:
            outputTransition = nextElapsedBoundary(
                for: configuration,
                after: now,
                interval: 3_600
            )

        case .day:
            outputTransition = nextElapsedBoundary(
                for: configuration,
                after: now,
                interval: 86_400
            )
        }

        guard configuration.mode == .countUp,
              let target = configuration.countUpSoundTarget,
              target > 0,
              let elapsed = elapsedCountUpInterval(configuration, now: now),
              elapsed < target
        else {
            return outputTransition
        }

        let targetTransition = configuration.startDate
            .addingTimeInterval(target - configuration.initialElapsed)
        return min(outputTransition, targetTransition)
    }

    private func nextWallClockBoundary(after now: Date, interval: TimeInterval) -> Date {
        let next = (floor(now.timeIntervalSinceReferenceDate / interval) + 1) * interval
        return Date(timeIntervalSinceReferenceDate: next)
    }

    private func nextElapsedBoundary(
        for configuration: Configuration,
        after now: Date,
        interval: TimeInterval
    ) -> Date {
        switch configuration.mode {
        case .countdown:
            let remaining = max(0, configuration.endDate.timeIntervalSince(now))
            let renderedUnit = floor(remaining / interval)
            return configuration.endDate
                .addingTimeInterval(-(renderedUnit * interval) + 0.01)

        case .countUp:
            let elapsed = max(
                0,
                now.timeIntervalSince(configuration.startDate) + configuration.initialElapsed
            )
            let nextUnit = (floor(elapsed / interval) + 1) * interval
            return configuration.startDate
                .addingTimeInterval(nextUnit - configuration.initialElapsed)

        case .time:
            return now.addingTimeInterval(interval)
        }
    }

    private func outputCadence(for configuration: Configuration) -> Cadence {
        if configuration.mode == .time {
            return configuration.outputStyle == 0 || configuration.outputStyle == 2
                ? .minute
                : .second
        }

        guard configuration.outputStyle == 0 else { return .second }
        let pattern = configuration.output.isEmpty ? Self.totalHoursTemplate : configuration.output
        guard let regex = try? NSRegularExpression(pattern: #"\{0:([^}]*)\}"#) else {
            return .static
        }

        let range = NSRange(pattern.startIndex..<pattern.endIndex, in: pattern)
        let tokens = regex.matches(in: pattern, range: range).compactMap {
            Range($0.range(at: 1), in: pattern).map { String(pattern[$0]) }
        }
        if tokens.contains(where: { $0.contains("s") }) { return .second }
        if tokens.contains(where: { $0.contains("m") }) { return .minute }
        if tokens.contains(where: { $0.contains("h") }) { return .hour }
        if tokens.contains(where: { $0.contains("d") }) { return .day }
        return .static
    }

    private func formattedOutput(_ configuration: Configuration, now: Date) -> String {
        switch configuration.mode {
        case .time:
            return formattedTimeOutput(configuration, now: now)

        case .countdown:
            let remaining = max(0, configuration.endDate.timeIntervalSince(now))
            return remaining <= 0
                ? configuration.finishText
                : Self.formatElapsed(remaining, style: configuration.outputStyle, template: configuration.output)

        case .countUp:
            let elapsed = max(
                0,
                now.timeIntervalSince(configuration.startDate) + configuration.initialElapsed
            )
            return Self.formatElapsed(elapsed, style: configuration.outputStyle, template: configuration.output)
        }
    }

    private func elapsedCountUpInterval(_ configuration: Configuration, now: Date) -> TimeInterval? {
        guard configuration.mode == .countUp else { return nil }
        return max(
            0,
            now.timeIntervalSince(configuration.startDate) + configuration.initialElapsed
        )
    }

    private func formattedTimeOutput(_ configuration: Configuration, now: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")

        switch configuration.outputStyle {
        case 1:
            formatter.dateFormat = configuration.showAMPM ? "h:mm:ss a" : "h:mm:ss"
        case 2:
            formatter.dateFormat = configuration.showAMPM ? "H:mm a" : "H:mm"
        case 3:
            formatter.dateFormat = configuration.showAMPM ? "H:mm:ss a" : "H:mm:ss"
        default:
            formatter.dateFormat = configuration.showAMPM ? "h:mm a" : "h:mm"
        }

        return formatter.string(from: now)
    }

    nonisolated static func formatElapsed(_ interval: TimeInterval, style: Int, template: String) -> String {
        switch style {
        case 1:
            return formatAuto(interval)
        case 2:
            return formattedNumber(Int(floor(interval)))
        case 3:
            let totalSeconds = Int(floor(interval))
            return "\(formattedNumber(totalSeconds / 60)):\(String(format: "%02d", totalSeconds % 60))"
        case Self.totalHoursStyle:
            return formatTotalHours(interval)
        default:
            return renderCustomOutput(
                template.isEmpty ? totalHoursTemplate : template,
                interval: interval
            )
        }
    }

    private nonisolated static func formatAuto(_ interval: TimeInterval) -> String {
        let totalSeconds = max(0, Int(floor(interval)))
        let days = totalSeconds / 86_400
        let hours = (totalSeconds % 86_400) / 3_600
        let mins = (totalSeconds % 3_600) / 60
        let secs = totalSeconds % 60

        if days > 0 {
            let padding = days >= 10_000 ? 5 : days >= 1_000 ? 4 : days >= 100 ? 3 : days >= 10 ? 2 : 1
            return "\(String(format: "%0\(padding)lld", Int64(days))):\(String(format: "%02d", hours)):\(String(format: "%02d", mins)):\(String(format: "%02d", secs))"
        }
        if hours > 0 {
            let hourText = hours >= 10 ? String(format: "%02d", hours) : "\(hours)"
            return "\(hourText):\(String(format: "%02d", mins)):\(String(format: "%02d", secs))"
        }
        if mins > 0 {
            let minuteText = mins >= 10 ? String(format: "%02d", mins) : "\(mins)"
            return "\(minuteText):\(String(format: "%02d", secs))"
        }
        return secs >= 10 ? String(format: "%02d", secs) : formattedNumber(secs)
    }

    nonisolated static func renderCustomOutput(_ pattern: String, interval: TimeInterval) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"\{0:([^}]*)\}"#) else {
            return pattern
        }

        let range = NSRange(pattern.startIndex..<pattern.endIndex, in: pattern)
        var rendered = pattern
        for match in regex.matches(in: pattern, range: range).reversed() {
            guard
                let tokenRange = Range(match.range(at: 1), in: rendered),
                let fullRange = Range(match.range(at: 0), in: rendered)
            else {
                continue
            }
            rendered.replaceSubrange(
                fullRange,
                with: formattedToken(String(rendered[tokenRange]), interval: interval)
            )
        }
        return rendered
    }

    private nonisolated static func formatTotalHours(_ interval: TimeInterval) -> String {
        let totalSeconds = max(0, Int(floor(interval)))
        return String(format: "%02lld:%02d:%02d", Int64(totalSeconds / 3_600), (totalSeconds % 3_600) / 60, totalSeconds % 60)
    }

    private nonisolated static func formattedToken(_ token: String, interval: TimeInterval) -> String {
        if token == "total-hours" {
            return formatTotalHours(interval)
        }
        let totalSeconds = max(0, Int(floor(interval)))
        let days = totalSeconds / 86_400
        let hours = (totalSeconds % 86_400) / 3_600
        let mins = (totalSeconds % 3_600) / 60
        let secs = totalSeconds % 60
        var value = token.replacingOccurrences(of: #"\\:"# , with: ":")

        for (needle, replacement) in [
            ("ddddd", String(format: "%05lld", Int64(days))),
            ("dddd", String(format: "%04lld", Int64(days))),
            ("ddd", String(format: "%03lld", Int64(days))),
            ("dd", String(format: "%02lld", Int64(days))),
            ("d", "\(days)"),
            ("hh", String(format: "%02d", hours)),
            ("h", "\(hours)"),
            ("mm", String(format: "%02d", mins)),
            ("m", "\(mins)"),
            ("ss", String(format: "%02d", secs)),
            ("s", "\(secs)"),
        ] {
            value = value.replacingOccurrences(of: needle, with: replacement)
        }
        return value
    }

    private nonisolated static func formattedNumber(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    private enum Cadence {
        case second
        case minute
        case hour
        case day
        case `static`
    }
}
