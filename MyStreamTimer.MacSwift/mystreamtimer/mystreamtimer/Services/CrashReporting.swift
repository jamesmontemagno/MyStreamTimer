import Foundation
import os
import Sentry

/// Sends crash and unhandled-error reports to Sentry unless the user turns them off in Settings.
/// No tracing, sessions, screenshots or personal data are collected.
nonisolated enum CrashReporting {
    static let enabledKey = "CrashReportingEnabled"
    static let cacheGenerationKey = "CrashReportingCacheGeneration"

    enum StartupPhase: String {
        case initialization
        case settingsLoad = "settings_load"
        case timerAutostart = "timer_autostart"
        case windowSetup = "window_setup"
    }

    // A DSN only identifies where to send reports; it is safe to ship in a client app.
    private static let defaultDSN =
        "https://07854ab744a4ca74746dfbbb96cf1285@o4512545015726080.ingest.us.sentry.io/4512697040306176"

    fileprivate struct Delivery {
        let generation: UUID
        let session: URLSession
    }

    fileprivate static let delivery = OSAllocatedUnfairLock<Delivery?>(initialState: nil)
    private static let logger = Logger(subsystem: "com.refractored.mystreamtimer", category: "CrashReporting")

    #if DEBUG
    private static let reportEnvironment = "development"
    #else
    private static let reportEnvironment = "production"
    #endif

    static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    @MainActor
    static func setEnabled(
        _ enabled: Bool,
        defaults: UserDefaults = .standard,
        deliveryConfiguration: URLSessionConfiguration = .ephemeral
    ) {
        let cachedGeneration = defaults.string(forKey: cacheGenerationKey).flatMap(UUID.init(uuidString:))
        if !enabled {
            let previous = delivery.withLock { active in
                defer { active = nil }
                return active
            }
            if let previous {
                // close() flushes, so revoke and cancel transport access before uninstalling the SDK.
                previous.session.invalidateAndCancel()
                SentrySDK.close()
            }
            defaults.removeObject(forKey: cacheGenerationKey)
            if let generation = previous?.generation ?? cachedGeneration {
                do {
                    try FileManager.default.removeItem(at: cacheDirectory(for: generation))
                } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
                    // Nothing was queued.
                } catch {
                    logger.error("Failed to discard crash reports: \(error.localizedDescription, privacy: .private)")
                }
            }
            return
        }
        guard delivery.withLock({ $0 == nil }) else { return }

        let generation = cachedGeneration ?? UUID()
        defaults.set(generation.uuidString, forKey: cacheGenerationKey)
        delivery.withLock { $0 = Delivery(generation: generation, session: URLSession(configuration: deliveryConfiguration)) }

        SentrySDK.start { options in
            let environmentDSN = ProcessInfo.processInfo.environment["SENTRY_DSN"]
            let bundledDSN = Bundle.main.object(forInfoDictionaryKey: "SentryDSN") as? String
            options.dsn = [environmentDSN, bundledDSN].compactMap { $0 }.first { !$0.isEmpty } ?? defaultDSN
            options.environment = reportEnvironment
            options.cacheDirectoryPath = cacheDirectory(for: generation).path
            options.urlSession = transportSession(for: generation)
            options.shutdownTimeInterval = 0
            options.sendDefaultPii = false
            options.enableCrashHandler = true
            options.enableUncaughtNSExceptionReporting = true
            options.enableAutoSessionTracking = false
            options.enableAutoPerformanceTracing = false
            options.enableNetworkBreadcrumbs = false
            options.enableCaptureFailedRequests = false
            options.enableAutoBreadcrumbTracking = false
            options.enableMetrics = false
            options.sendClientReports = false
            options.maxBreadcrumbs = 0
            options.beforeSend = { event in
                delivery.withLock { $0?.generation == generation } ? sanitize(event) : nil
            }
        }
    }

    // Each opt-in gets a new directory so an old transport cannot repopulate the next report queue.
    static func cacheDirectory(for generation: UUID) -> URL {
        URL.cachesDirectory.appendingPathComponent("MyStreamTimerCrashReports", isDirectory: true)
            .appendingPathComponent(generation.uuidString, isDirectory: true)
    }

    static func transportSession(for generation: UUID) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CrashReportURLProtocol.self]
        configuration.httpAdditionalHeaders = [CrashReportURLProtocol.generationHeader: generation.uuidString]
        return URLSession(configuration: configuration)
    }

    static func setStartupPhase(_ phase: StartupPhase?) {
        guard delivery.withLock({ $0 != nil }) else { return }
        // The crash SDK records scope tags with native crashes, even when delivery is deferred to the next launch.
        SentrySDK.configureScope { scope in
            if let phase {
                scope.setTag(value: phase.rawValue, key: "startup_phase")
            } else {
                scope.removeTag(key: "startup_phase")
            }
        }
    }

    static func sanitize(_ source: Event) -> Event {
        let report = Event(level: source.level)
        report.eventId = source.eventId
        report.timestamp = source.timestamp
        report.environment = reportEnvironment
        if let release = source.releaseName,
           release.range(of: #"^com\.refractored\.mystreamtimer@[0-9.]+\+[0-9.]+$"#, options: .regularExpression) != nil {
            report.releaseName = release
        }
        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        report.context = [
            "os": ["name": "macOS", "version": "\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)"],
            "device": ["arch": architecture],
        ]

        var tags: [String: String] = [:]
        let phase = source.tags?["startup_phase"].flatMap(StartupPhase.init(rawValue:))
        if let phase { tags["startup_phase"] = phase.rawValue }
        let exceptions = source.exceptions ?? []
        let rootError = (source.error as NSError?).flatMap { allowedError(domain: $0.domain, code: $0.code) }
        if let code = rootError?.code ?? signalCode(exceptions.last?.mechanism) {
            tags["error_code"] = code
        }
        let stacks = [source.stacktrace] + (source.exceptions ?? []).map(\.stacktrace) +
            (source.threads ?? []).filter { $0.crashed?.boolValue == true || $0.current?.boolValue == true }.map(\.stacktrace)
        let timerOutput = stacks.contains { stack in
            stack?.frames.contains { frame in
                appImageName(frame.package) != nil && frame.function?.contains("BookmarkFileWorker") == true
            } == true
        }
        tags["component"] = timerOutput ? "timer_output" : (phase == nil ? "runtime" : "startup")
        report.tags = tags
        report.exceptions = exceptions.enumerated().map { index, exception in
            let mechanismType = allowedMechanism(exception.mechanism?.type)
            let platformError = exception.mechanism?.meta?.error.flatMap { allowedError(domain: $0.domain, code: $0.code) }
            let type = mechanismType == "NSError"
                ? (platformError ?? (index == exceptions.count - 1 ? rootError : nil))?.type ?? "UnknownError"
                : allowedExceptionType(exception.type, mechanism: mechanismType)
            let safe = Exception(value: nil, type: type)
            safe.threadId = exception.threadId
            safe.stacktrace = safeStack(exception.stacktrace)
            if let mechanism = exception.mechanism {
                let safeMechanism = Mechanism(type: mechanismType)
                safeMechanism.handled = mechanism.handled
                safeMechanism.synthetic = mechanism.synthetic
                safe.mechanism = safeMechanism
            }
            return safe
        }
        report.stacktrace = safeStack(source.stacktrace)
        report.threads = source.threads?.map { thread in
            let safe = SentryThread(threadId: thread.threadId)
            safe.crashed = thread.crashed
            safe.current = thread.current
            safe.isMain = thread.isMain
            safe.stacktrace = safeStack(thread.stacktrace)
            return safe
        }
        // Debug IDs and addresses are enough to match archived dSYMs without sending loaded image paths.
        report.debugMeta = source.debugMeta?.map { image in
            let safe = DebugMeta()
            safe.type = "macho"
            safe.debugID = image.debugID.flatMap { UUID(uuidString: $0)?.uuidString.lowercased() }
            safe.imageAddress = image.imageAddress
            safe.imageVmAddress = image.imageVmAddress
            safe.imageSize = image.imageSize
            safe.codeFile = safeImageName(image.codeFile) ?? "image"
            return safe
        }
        return report
    }

    private static func safeStack(_ stack: SentryStacktrace?) -> SentryStacktrace? {
        guard let stack else { return nil }
        let frames = stack.frames.map { frame in
            let safe = Frame()
            safe.package = safeImageName(frame.package)
            safe.function = safe.package == nil ? nil : frame.function
            safe.inApp = frame.inApp
            safe.stackStart = frame.stackStart
            safe.instructionAddress = frame.instructionAddress
            safe.symbolAddress = frame.symbolAddress
            safe.imageAddress = frame.imageAddress
            safe.lineNumber = frame.lineNumber
            safe.columnNumber = frame.columnNumber
            return safe
        }
        let safe = SentryStacktrace(frames: frames, registers: [:])
        safe.snapshot = stack.snapshot
        return safe
    }

    private static func appImageName(_ path: String?) -> String? {
        switch path?.split(separator: "/").last {
        case "My Stream Timer": return "My Stream Timer"
        case "My Stream Timer.debug.dylib": return "My Stream Timer.debug.dylib"
        default: return nil
        }
    }

    private static func safeImageName(_ path: String?) -> String? {
        if let name = appImageName(path) { return name }
        guard let path, path.hasPrefix("/System/Library/") || path.hasPrefix("/usr/lib/"),
              !path.split(separator: "/").contains("..") else { return nil }
        return path
    }

    private static func allowedMechanism(_ mechanism: String?) -> String {
        switch mechanism {
        case "signal", "mach", "nsexception", "cpp_exception", "AppHang", "NSError": return mechanism ?? "generic"
        default: return "generic"
        }
    }

    private static func allowedExceptionType(_ type: String?, mechanism: String) -> String {
        switch type {
        case "EXC_BAD_ACCESS", "EXC_BAD_INSTRUCTION", "EXC_ARITHMETIC", "EXC_BREAKPOINT", "EXC_CRASH",
             "SIGABRT", "SIGBUS", "SIGFPE", "SIGILL", "SIGSEGV", "SIGTRAP",
             "NSInvalidArgumentException", "NSRangeException", "NSInternalInconsistencyException":
            return type ?? "UnknownError"
        default:
            switch mechanism {
            case "AppHang": return "AppHang"
            case "signal", "mach": return "NativeCrash"
            case "nsexception": return "NSException"
            case "cpp_exception": return "CppException"
            default: return "UnknownError"
            }
        }
    }

    private static func signalCode(_ mechanism: Mechanism?) -> String? {
        guard let mechanism, mechanism.type == "signal" || mechanism.type == "mach",
              let number = mechanism.meta?.signal?["number"] as? NSNumber else { return nil }
        switch number.intValue {
        case Int(SIGABRT): return "abort"
        case Int(SIGBUS): return "bus_error"
        case Int(SIGFPE): return "arithmetic_fault"
        case Int(SIGILL): return "illegal_instruction"
        case Int(SIGSEGV): return "segmentation_fault"
        case Int(SIGTRAP): return "trap"
        default: return nil
        }
    }

    private static func allowedError(domain: String, code: Int) -> (type: String, code: String?)? {
        switch (domain, code) {
        case (NSCocoaErrorDomain, NSFileReadNoPermissionError), (NSCocoaErrorDomain, NSFileWriteNoPermissionError):
            return ("CocoaError", "access_denied")
        case (NSCocoaErrorDomain, NSFileNoSuchFileError), (NSCocoaErrorDomain, NSFileReadNoSuchFileError):
            return ("CocoaError", "file_not_found")
        case (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError):
            return ("CocoaError", "disk_full")
        case (NSPOSIXErrorDomain, Int(EACCES)), (NSPOSIXErrorDomain, Int(EPERM)):
            return ("POSIXError", "access_denied")
        case (NSPOSIXErrorDomain, Int(ENOENT)): return ("POSIXError", "file_not_found")
        case (NSPOSIXErrorDomain, Int(ENOSPC)): return ("POSIXError", "disk_full")
        case (NSPOSIXErrorDomain, Int(ENOMEM)): return ("POSIXError", "out_of_memory")
        case (NSCocoaErrorDomain, _): return ("CocoaError", nil)
        case (NSPOSIXErrorDomain, _): return ("POSIXError", nil)
        default: return nil
        }
    }
}

// The SDK can still enqueue work as it shuts down. Keep its session valid, but only forward
// requests from the active consent generation to the separately cancellable network session.
private nonisolated final class CrashReportURLProtocol: URLProtocol, @unchecked Sendable {
    static let generationHeader = "X-MyStreamTimer-Local-Consent"
    private let outboundTask = OSAllocatedUnfairLock<URLSessionDataTask?>(initialState: nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var outgoing = request
        let generation = outgoing.value(forHTTPHeaderField: Self.generationHeader).flatMap(UUID.init(uuidString:))
        outgoing.setValue(nil, forHTTPHeaderField: Self.generationHeader)
        let outgoingRequest = outgoing

        let started = CrashReporting.delivery.withLock { active -> Bool in
            guard let active, active.generation == generation else { return false }
            outboundTask.withLock {
                let sending = active.session.dataTask(with: outgoingRequest) { [weak self] data, response, error in
                    guard let self, outboundTask.withLock({ current in
                        defer { current = nil }
                        return current != nil
                    }) else { return }
                    if let error {
                        client?.urlProtocol(self, didFailWithError: error)
                    } else if let response {
                        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                        if let data { client?.urlProtocol(self, didLoad: data) }
                        client?.urlProtocolDidFinishLoading(self)
                    } else {
                        client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                    }
                }
                $0 = sending
                sending.resume()
            }
            return true
        }
        if !started { client?.urlProtocol(self, didFailWithError: URLError(.cancelled)) }
    }

    override func stopLoading() {
        outboundTask.withLock {
            $0?.cancel()
            $0 = nil
        }
    }
}
