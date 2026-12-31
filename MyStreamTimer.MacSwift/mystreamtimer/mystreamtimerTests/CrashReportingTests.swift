import XCTest
@testable import My_Stream_Timer

final class CrashReportingTests: XCTestCase {
    func testRedactsHomeFolderIncludingSandboxContainer() {
        let message = "Could not write /Users/jane/Library/Containers/com.refractored.mystreamtimer/Data/timer.txt"

        XCTAssertEqual(
            CrashReporting.redactUserHome(message, home: "/Users/jane/"),
            "Could not write ~/Library/Containers/com.refractored.mystreamtimer/Data/timer.txt"
        )
    }

    func testLeavesPathsOutsideHomeUnchanged() {
        XCTAssertEqual(
            CrashReporting.redactUserHome("Could not write /Volumes/Stream/timer.txt", home: "/Users/jane"),
            "Could not write /Volumes/Stream/timer.txt"
        )
    }

    func testRedactsIPv4AndIPv6AddressesButKeepsTimesAndVersions() {
        XCTAssertEqual(
            CrashReporting.redactIPAddresses("OBS at 192.168.1.20:4455 and fe80::1%en0 failed"),
            "OBS at [ip]:4455 and [ip] failed"
        )
        XCTAssertEqual(
            CrashReporting.redactIPAddresses("Timer at 10:30 on macOS 15.4.1"),
            "Timer at 10:30 on macOS 15.4.1"
        )
    }

    func testDefaultsToEnabledAndHonorsOptOut() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "CrashReportingTests-\(UUID().uuidString)"))
        XCTAssertTrue(CrashReporting.isEnabled(in: defaults))

        defaults.set(false, forKey: CrashReporting.enabledKey)
        XCTAssertFalse(CrashReporting.isEnabled(in: defaults))
    }
}
