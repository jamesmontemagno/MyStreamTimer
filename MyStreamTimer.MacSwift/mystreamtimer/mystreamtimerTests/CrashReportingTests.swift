import Sentry
import XCTest
import os
@testable import My_Stream_Timer

final class CrashReportingTests: XCTestCase {
    func testCrashReportOmitsTextAndKeepsDiagnosticLabelsAndSymbolicationData() throws {
        let privateText = "Could not connect to 192.0.2.10. Contact private-user@example.invalid."
        let error = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError, userInfo: [
            NSLocalizedDescriptionKey: privateText,
            NSFilePathErrorKey: "/Volumes/\(privateText)/timer.txt",
        ])
        let event = Event(error: error)
        event.message = SentryMessage(formatted: privateText)
        event.extra = ["value": privateText]
        event.context = ["app": ["install_id": privateText]]
        event.tags = ["component": privateText, "startup_phase": "timer_autostart"]
        event.releaseName = "com.refractored.mystreamtimer@3.4.0+1"
        let mechanism = Mechanism(type: "NSError")
        mechanism.data = ["arbitrary": privateText]
        let exception = Exception(value: privateText, type: privateText)
        exception.mechanism = mechanism
        let frame = Frame()
        frame.package = "/Users/\(privateText)/My Stream Timer"
        frame.fileName = privateText
        frame.function = "BookmarkFileWorker.writeTimerOutput"
        frame.instructionAddress = "0x100024"
        frame.vars = ["text": privateText]
        exception.stacktrace = SentryStacktrace(frames: [frame], registers: ["pc": "0x100024"])
        event.exceptions = [exception]
        let thread = SentryThread(threadId: 0)
        thread.name = privateText
        event.threads = [thread]
        let image = DebugMeta()
        image.debugID = "44efa1ca-1d0d-4ea9-967a-dba85eb1f011"
        image.imageAddress = "0x100000"
        image.codeFile = frame.package
        event.debugMeta = [image]

        let report = CrashReporting.sanitize(event)
        XCTAssertEqual(report.tags, [
            "component": "timer_output", "startup_phase": "timer_autostart", "error_code": "access_denied",
        ])
        XCTAssertEqual(report.exceptions?.first?.type, "CocoaError")
        XCTAssertEqual(report.exceptions?.first?.stacktrace?.frames.first?.package, "My Stream Timer")
        XCTAssertEqual(report.exceptions?.first?.stacktrace?.frames.first?.instructionAddress, "0x100024")
        XCTAssertEqual(report.debugMeta?.first?.debugID, image.debugID)
        XCTAssertEqual(report.debugMeta?.first?.codeFile, "My Stream Timer")
        XCTAssertEqual(report.debugMeta?.first?.imageAddress, image.imageAddress)
        XCTAssertEqual(report.releaseName, event.releaseName)
        let data = try JSONSerialization.data(withJSONObject: report.serialize())
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(json.contains("private-user"))
        XCTAssertFalse(json.contains("192.0.2.10"))
        XCTAssertFalse(json.contains("\"extra\""))
    }

    func testUnknownExceptionAndUnrecognizedPhaseDoNotFallBackToRawValues() {
        let event = Event(error: NSError(domain: "private-domain", code: Int.max))
        event.tags = ["startup_phase": "private-phase"]
        let exception = Exception(value: "private-value", type: "private-type")
        exception.mechanism = Mechanism(type: "NSError")
        event.exceptions = [exception, Exception(value: "raw hang message", type: "App Hanging")]
        event.exceptions?.last?.mechanism = Mechanism(type: "AppHang")

        let report = CrashReporting.sanitize(event)
        XCTAssertEqual(report.tags, ["component": "runtime"])
        XCTAssertEqual(report.exceptions?.map(\.type), ["UnknownError", "AppHang"])
        XCTAssertTrue(report.exceptions?.allSatisfy { $0.value == nil } == true)
    }

    func testNativeCrashUsesKnownSignalCodeWithoutSendingRawSignalMetadata() {
        let event = Event(level: .fatal)
        let exception = Exception(value: "raw crash reason", type: "EXC_BAD_ACCESS")
        let mechanism = Mechanism(type: "mach")
        let meta = MechanismContext()
        meta.signal = ["number": NSNumber(value: SIGSEGV), "name": "untrusted name"]
        mechanism.meta = meta
        mechanism.handled = false
        exception.mechanism = mechanism
        event.exceptions = [exception]
        event.tags = ["startup_phase": "settings_load"]

        let report = CrashReporting.sanitize(event)

        XCTAssertEqual(report.tags, [
            "component": "startup", "startup_phase": "settings_load", "error_code": "segmentation_fault",
        ])
        XCTAssertEqual(report.exceptions?.first?.type, "EXC_BAD_ACCESS")
        XCTAssertEqual(report.exceptions?.first?.mechanism?.handled, false)
        XCTAssertNil(report.exceptions?.first?.mechanism?.meta)
    }

    func testDefaultsToEnabledAndHonorsOptOut() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "CrashReportingTests-\(UUID().uuidString)"))
        XCTAssertTrue(CrashReporting.isEnabled(in: defaults))

        defaults.set(false, forKey: CrashReporting.enabledKey)
        XCTAssertFalse(CrashReporting.isEnabled(in: defaults))
    }

    @MainActor
    func testOptOutCancelsDeliveryDiscardsCacheAndAllowsFreshReports() async throws {
        let suite = "CrashReportingTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CrashReportDeliveryProbe.self]
        defer {
            CrashReporting.setEnabled(false, defaults: defaults)
            defaults.removePersistentDomain(forName: suite)
            CrashReportDeliveryProbe.onStart.withLock { $0 = nil }
            CrashReportDeliveryProbe.onStop.withLock { $0 = nil }
        }

        let deliveryStarted = expectation(description: "first envelope reached the network session")
        let deliveryCancelled = expectation(description: "pending network request was cancelled")
        CrashReportDeliveryProbe.onStart.withLock { $0 = { probe in
            XCTAssertEqual(probe.request.httpMethod, "POST")
            XCTAssertNil(probe.request.value(forHTTPHeaderField: "X-MyStreamTimer-Local-Consent"))
            XCTAssertEqual(probe.request.value(forHTTPHeaderField: "Content-Encoding"), "gzip")
            let stream = probe.request.httpBodyStream
            stream?.open()
            var byte: UInt8 = 0
            XCTAssertEqual(stream?.read(&byte, maxLength: 1), 1)
            XCTAssertEqual(byte, 0x1f) // gzip magic byte
            stream?.close()
            deliveryStarted.fulfill()
        } }
        CrashReportDeliveryProbe.onStop.withLock { $0 = { deliveryCancelled.fulfill() } }

        CrashReporting.setEnabled(true, defaults: defaults, deliveryConfiguration: configuration)
        XCTAssertTrue(SentrySDK.isEnabled)
        let original = try XCTUnwrap(defaults.string(forKey: CrashReporting.cacheGenerationKey).flatMap(UUID.init(uuidString:)))
        let originalCache = CrashReporting.cacheDirectory(for: original)
        let retiredTransport = CrashReporting.transportSession(for: original)
        defer { retiredTransport.invalidateAndCancel() }
        _ = SentrySDK.capture(event: Event(level: .error))
        await fulfillment(of: [deliveryStarted], timeout: 5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalCache.path))

        CrashReporting.setEnabled(false, defaults: defaults)
        XCTAssertFalse(SentrySDK.isEnabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalCache.path))
        XCTAssertNil(defaults.object(forKey: CrashReporting.cacheGenerationKey))
        await fulfillment(of: [deliveryCancelled], timeout: 5)
        CrashReportDeliveryProbe.onStop.withLock { $0 = nil }

        let newDelivery = expectation(description: "delivery restarts after opt-in")
        CrashReportDeliveryProbe.onStart.withLock { $0 = { probe in
            let response = HTTPURLResponse(url: probe.request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            probe.client?.urlProtocol(probe, didReceive: response, cacheStoragePolicy: .notAllowed)
            probe.client?.urlProtocolDidFinishLoading(probe)
            newDelivery.fulfill()
        } }
        CrashReporting.setEnabled(true, defaults: defaults, deliveryConfiguration: configuration)
        XCTAssertTrue(SentrySDK.isEnabled)
        XCTAssertNotEqual(defaults.string(forKey: CrashReporting.cacheGenerationKey), original.uuidString)
        let retiredURL = try XCTUnwrap(URL(string: "http://127.0.0.1:1/envelope/"))
        do {
            _ = try await retiredTransport.data(from: retiredURL)
            XCTFail("Retired transport forwarded a request after opt-in")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cancelled)
        }
        _ = SentrySDK.capture(event: Event(level: .error))
        await fulfillment(of: [newDelivery], timeout: 5)
    }
}

private nonisolated final class CrashReportDeliveryProbe: URLProtocol, @unchecked Sendable {
    static let onStart = OSAllocatedUnfairLock<(@Sendable (CrashReportDeliveryProbe) -> Void)?>(initialState: nil)
    static let onStop = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.onStart.withLock { $0 }?(self) }
    override func stopLoading() { Self.onStop.withLock { $0 }?() }
}
