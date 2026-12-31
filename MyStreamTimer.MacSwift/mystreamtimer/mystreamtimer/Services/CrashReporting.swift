import Foundation
import os
import Sentry

/// Sends crash and unhandled-error reports to Sentry unless the user turns them off in Settings.
/// No tracing, sessions, screenshots or personal data are collected.
nonisolated enum CrashReporting {
    static let enabledKey = "CrashReportingEnabled"

    // A DSN only identifies where to send reports; it is safe to ship in a client app.
    private static let defaultDSN =
        "https://07854ab744a4ca74746dfbbb96cf1285@o4512545015726080.ingest.us.sentry.io/4512697040306176"

    private struct State {
        var enabled = false
        var started = false
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static var isEnabled: Bool { state.withLock { $0.enabled } }

    static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    /// Starts the SDK the first time reports are enabled; turning reports off drops every later event.
    static func setEnabled(_ enabled: Bool) {
        let shouldStart = state.withLock { state -> Bool in
            state.enabled = enabled
            guard enabled, !state.started else { return false }
            state.started = true
            return true
        }
        guard shouldStart else { return }

        SentrySDK.start { options in
            let environmentDSN = ProcessInfo.processInfo.environment["SENTRY_DSN"]
            let bundledDSN = Bundle.main.object(forInfoDictionaryKey: "SentryDSN") as? String
            options.dsn = [environmentDSN, bundledDSN].compactMap { $0 }.first { !$0.isEmpty } ?? defaultDSN
            #if DEBUG
            options.environment = "development"
            #else
            options.environment = "production"
            #endif
            options.sendDefaultPii = false
            options.enableCrashHandler = true
            options.enableUncaughtNSExceptionReporting = true
            options.enableAutoSessionTracking = false
            options.enableAutoPerformanceTracing = false
            options.enableNetworkBreadcrumbs = false
            options.enableCaptureFailedRequests = false
            options.enableAutoBreadcrumbTracking = false
            options.maxBreadcrumbs = 0
            options.beforeSend = { event in scrub(event) }
        }
    }

    private static func scrub(_ event: Event) -> Event? {
        guard isEnabled else { return nil }

        event.serverName = nil
        event.user = nil
        event.breadcrumbs = nil
        event.context?["culture"] = nil
        event.context?["app"]?["device_app_hash"] = nil
        event.context?["app"]?["app_id"] = nil
        for key in ["locale", "timezone", "connection_type", "boot_time"] {
            event.context?["device"]?[key] = nil
        }
        if let formatted = event.message?.formatted {
            event.message = SentryMessage(formatted: redact(formatted))
        }
        event.exceptions?.forEach { exception in
            if let value = exception.value {
                exception.value = redact(value)
            }
            if let mechanism = exception.mechanism {
                if let description = mechanism.desc {
                    mechanism.desc = redact(description)
                }
                if let data = mechanism.data {
                    mechanism.data = data.mapValues { redactValue($0) }
                }
            }
        }
        // NSError userInfo and other free-form values land in contexts, so scrub every string there too.
        event.context = event.context?.mapValues { context in
            context.mapValues { redactValue($0) }
        }
        return event
    }

    private static func redactValue(_ value: Any) -> Any {
        switch value {
        case let text as String:
            return redact(text)
        case let dictionary as [String: Any]:
            return dictionary.mapValues { redactValue($0) }
        case let array as [Any]:
            return array.map { redactValue($0) }
        default:
            return value
        }
    }

    static func redact(_ text: String, home: String = realHomeDirectory()) -> String {
        redactIPAddresses(redactUserHome(text, home: home))
    }

    /// The sandbox container lives under the real home folder, so redacting that covers both.
    static func redactUserHome(_ text: String, home: String = realHomeDirectory()) -> String {
        let trimmed = home.hasSuffix("/") ? String(home.dropLast()) : home
        guard !trimmed.isEmpty else { return text }
        return text.replacingOccurrences(of: trimmed, with: "~")
    }

    // Keep these patterns in sync with CrashReportPrivacy.cs in MyStreamTimer.Core.
    private static let ipPatterns: [NSRegularExpression] = [
        #"(?<![\w.])(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?![\w.])"#,
        #"(?<![\w:])(?:(?:[0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}|(?:[0-9A-Fa-f]{1,4}:){1,7}:(?:[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4})*)?|::(?:[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4})*))(?:%\w+)?(?![\w:])"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    static func redactIPAddresses(_ text: String) -> String {
        ipPatterns.reduce(text) { result, pattern in
            pattern.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: "[ip]"
            )
        }
    }

    private static func realHomeDirectory() -> String {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            return String(cString: directory)
        }
        return NSHomeDirectory()
    }
}
