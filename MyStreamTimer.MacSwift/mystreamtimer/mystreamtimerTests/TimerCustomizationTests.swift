import Foundation
import XCTest
@testable import My_Stream_Timer

final class TimerCustomizationTests: XCTestCase {
    func testReviewRequestIsClaimedOnceFromLaunchFive() throws {
        let suiteName = "TimerCustomizationTests.Review.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = LegacySettingsStore(defaults: defaults)

        store.timesUsed = 4
        XCTAssertFalse(store.claimReviewRequest())
        store.timesUsed = 5
        XCTAssertTrue(store.claimReviewRequest())
        store.timesUsed = 6
        XCTAssertFalse(store.claimReviewRequest())

        store.hasRequestedReview = false
        store.timesUsed = 11
        XCTAssertFalse(store.claimReviewRequest())
        XCTAssertTrue(store.hasRequestedReview)
    }

    func testOutputMigrationReplacesOnlyExactBuiltInTemplates() throws {
        let suiteName = "TimerCustomizationTests.OutputMigration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(#"{0:hh\:mm\:ss}"#, forKey: "key_output_countup")
        defaults.set(#"Starting in {0:hh\:mm\:ss}"#, forKey: "key_output_countdown")
        defaults.set(#"Elapsed {0:hh\:mm\:ss}"#, forKey: "key_output_countup2")

        let store = LegacySettingsStore(defaults: defaults)
        XCTAssertEqual(store.loadConfiguration(for: .countup).output, "{0:total-hours}")
        XCTAssertEqual(store.loadConfiguration(for: .countdown).output, "Starting in {0:total-hours}")
        XCTAssertEqual(store.loadConfiguration(for: .countup2).output, #"Elapsed {0:hh:mm:ss}"#)
        XCTAssertEqual(defaults.string(forKey: "key_output_countup"), "{0:total-hours}")
        XCTAssertEqual(defaults.string(forKey: "key_output_countdown"), "Starting in {0:total-hours}")
    }

    func testOutputMigrationPreservesWrappingTemplateChosenAfterUpgrade() throws {
        let suiteName = "TimerCustomizationTests.OutputMigrationOnce.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(#"{0:hh\:mm\:ss}"#, forKey: "key_output_countup")

        let store = LegacySettingsStore(defaults: defaults)
        XCTAssertEqual(store.loadConfiguration(for: .countup).output, "{0:total-hours}")
        _ = store.loadConfiguration(for: .countdown)
        defaults.set("{0:hh:mm:ss}", forKey: "key_output_countup")
        defaults.set("Starting in {0:hh:mm:ss}", forKey: "key_output_countdown")

        XCTAssertEqual(store.loadConfiguration(for: .countup).output, "{0:hh:mm:ss}")
        XCTAssertEqual(store.loadConfiguration(for: .countdown).output, "Starting in {0:hh:mm:ss}")
    }

    func testSavedProgressPersistsByTimerAndKeepsExistingCountUpValue() throws {
        let suiteName = "TimerCustomizationTests.SavedElapsed.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = LegacySettingsStore(defaults: defaults)
        defaults.set(83_520, forKey: "LastCountUpElapsedSeconds_countup")
        XCTAssertEqual(store.savedProgressSeconds(for: .countup), 83_520)
        store.saveProgressSeconds(-1, for: .countup)
        store.saveProgressSeconds(123, for: .countdown)
        XCTAssertEqual(store.savedProgressSeconds(for: .countup), 0)
        XCTAssertEqual(store.savedProgressSeconds(for: .countup2), 0)
        XCTAssertEqual(store.savedProgressSeconds(for: .countdown), 123)
        XCTAssertEqual(store.savedProgressSeconds(for: .countdown2), 0)
    }

    func testEffectiveAppearanceUsesDefaultsForEmptyValues() {
        XCTAssertEqual(TimerKind.countdown.effectiveTitle(displayName: ""), "Countdown 1")
        XCTAssertEqual(TimerKind.countup.effectiveTitle(displayName: " \n "), "Count Up 1")
        XCTAssertEqual(TimerKind.time.effectiveSystemImage(iconGlyph: ""), "clock")
    }

    func testEffectiveAppearanceUsesTrimmedNameAndCustomSymbol() {
        XCTAssertEqual(TimerKind.countdown2.effectiveTitle(displayName: "  Intermission  "), "Intermission")
        XCTAssertEqual(TimerKind.countdown2.effectiveSystemImage(iconGlyph: "star.fill"), "star.fill")
    }

    @MainActor
    func testAppearancePersistsUsingSharedTimerKeys() throws {
        let suiteName = "TimerCustomizationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = LegacySettingsStore(defaults: defaults)
        var configuration = store.loadConfiguration(for: .countdown2)
        XCTAssertEqual(configuration.displayName, "")
        XCTAssertEqual(configuration.iconGlyph, "")

        configuration.displayName = "Intermission"
        configuration.iconGlyph = "star.fill"
        store.saveConfiguration(configuration, for: .countdown2)

        XCTAssertEqual(defaults.string(forKey: "DisplayName_countdown2"), "Intermission")
        XCTAssertEqual(defaults.string(forKey: "IconGlyph_countdown2"), "star.fill")

        let reloaded = store.loadConfiguration(for: .countdown2)
        XCTAssertEqual(reloaded.displayName, "Intermission")
        XCTAssertEqual(reloaded.iconGlyph, "star.fill")
    }
}
