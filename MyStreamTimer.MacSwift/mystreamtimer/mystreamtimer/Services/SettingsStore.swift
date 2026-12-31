import AppKit
import Combine
import Foundation
import SwiftUI

@MainActor
final class LegacySettingsStore: ObservableObject {
    private let defaults: UserDefaults

    @Published var directoryPath: String
    @Published var stayOnTop: Bool {
        didSet {
            defaults.set(stayOnTop, forKey: "StayOnTop")
            WindowManager.applyStayOnTop(stayOnTop)
        }
    }

    @Published var popOutFontSize: Double {
        didSet {
            defaults.set(popOutFontSize, forKey: "PopOutFontSize")
        }
    }

    /// Empty string means the system rounded font.
    @Published var popOutFontFamily: String {
        didSet {
            defaults.set(popOutFontFamily, forKey: "PopOutFontFamily")
        }
    }

    @Published var popOutTextColorHex: String {
        didSet {
            defaults.set(popOutTextColorHex, forKey: "PopOutTextColorHex")
        }
    }

    @Published var popOutBackgroundColorHex: String {
        didSet {
            defaults.set(popOutBackgroundColorHex, forKey: "PopOutBackgroundColorHex")
        }
    }

    @Published var theme: AppTheme {
        didSet {
            defaults.set(theme.rawValue, forKey: "AppTheme")
        }
    }

    /// A privacy choice, so it is not part of any settings reset.
    @Published var crashReportingEnabled: Bool {
        didSet {
            defaults.set(crashReportingEnabled, forKey: CrashReporting.enabledKey)
            CrashReporting.setEnabled(crashReportingEnabled, defaults: defaults)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let defaultDirectoryPath = Self.defaultDirectoryURL().path
        self.directoryPath = defaults.string(forKey: "global_directory_path") ?? defaultDirectoryPath
        self.stayOnTop = defaults.object(forKey: "StayOnTop") as? Bool ?? false
        self.popOutFontSize = defaults.object(forKey: "PopOutFontSize") as? Double ?? 48
        self.popOutFontFamily = defaults.string(forKey: "PopOutFontFamily") ?? ""
        self.popOutTextColorHex = defaults.string(forKey: "PopOutTextColorHex") ?? "#FFFFFF"
        self.popOutBackgroundColorHex = defaults.string(forKey: "PopOutBackgroundColorHex") ?? "#000000"
        self.theme = AppTheme(rawValue: defaults.string(forKey: "AppTheme") ?? "") ?? .system
        self.crashReportingEnabled = CrashReporting.isEnabled(in: defaults)
    }

    static let availableFontFamilies: [String] = NSFontManager.shared.availableFontFamilies.sorted {
        $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
    }

    var popOutFont: Font {
        let size = popOutFontSize
        guard !popOutFontFamily.isEmpty,
              let nsFont = NSFont(name: popOutFontFamily, size: size) else {
            return .system(size: size, weight: .bold, design: .rounded)
        }
        let bold = NSFontManager.shared.convert(nsFont, toHaveTrait: .boldFontMask)
        return Font(bold)
    }

    static func defaultDirectoryURL() -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return documents.appendingPathComponent("MyStreamTimer", isDirectory: true)
    }

    var defaultDirectoryPath: String {
        Self.defaultDirectoryURL().path
    }

    var timesUsed: Int {
        get {
            defaults.object(forKey: "TimesUsed") as? Int ?? 0
        }
        set {
            defaults.set(newValue, forKey: "TimesUsed")
        }
    }

    static let reviewRequestLaunch = 5
    private static let legacyReviewRequestLaunch = 10

    var hasRequestedReview: Bool {
        get { defaults.bool(forKey: "HasRequestedReview") }
        set { defaults.set(newValue, forKey: "HasRequestedReview") }
    }

    /// True once, on the first launch at or after `reviewRequestLaunch`. Users past launch 10 were
    /// already asked by earlier versions, so they are marked as asked without another prompt.
    func claimReviewRequest() -> Bool {
        guard !hasRequestedReview, timesUsed >= Self.reviewRequestLaunch else { return false }
        hasRequestedReview = true
        return timesUsed <= Self.legacyReviewRequestLaunch
    }

    var hasSeenWelcomeBack: Bool {
        get {
            defaults.object(forKey: "HasSeenWelcomeBackV2") as? Bool ?? false
        }
        set {
            defaults.set(newValue, forKey: "HasSeenWelcomeBackV2")
        }
    }

    var bookmarkData: Data? {
        get { defaults.data(forKey: "bookmark") }
        set { defaults.set(newValue, forKey: "bookmark") }
    }

    var hasLegacyProEntitlement: Bool {
        let hasGold = defaults.object(forKey: "IsGold") as? Bool ?? false
        let hasBronze = defaults.object(forKey: "IsBronze") as? Bool ?? false
        let hasSilver = defaults.object(forKey: "IsSilver") as? Bool ?? false
        let hasSubscription = defaults.object(forKey: "HasTippedSub") as? Bool ?? false
        let expiry = legacyDate(forKey: "SubExpirationDate") ?? .distantPast
        return hasGold || hasBronze || hasSilver || (hasSubscription && expiry > Date())
    }

    func updateDirectoryPath(_ newPath: String) {
        directoryPath = newPath
        defaults.set(newPath, forKey: "global_directory_path")
    }

    func endSound(for kind: TimerKind) -> EndSound {
        let rawValue = defaults.string(forKey: "key_end_sound_\(kind.rawValue)") ?? ""
        return EndSound(rawValue: rawValue) ?? .defaultBeep
    }

    func customEndSoundBookmark(for kind: TimerKind) -> Data? {
        defaults.data(forKey: "key_custom_end_sound_bookmark_\(kind.rawValue)")
    }

    func customEndSoundFileName(for kind: TimerKind) -> String {
        defaults.string(forKey: "key_custom_end_sound_file_name_\(kind.rawValue)") ?? ""
    }

    func saveCustomEndSound(bookmark: Data, fileName: String, for kind: TimerKind) {
        defaults.set(bookmark, forKey: "key_custom_end_sound_bookmark_\(kind.rawValue)")
        defaults.set(fileName, forKey: "key_custom_end_sound_file_name_\(kind.rawValue)")
        defaults.set(EndSound.custom.rawValue, forKey: "key_end_sound_\(kind.rawValue)")
    }

    func updateCustomEndSoundBookmark(_ bookmark: Data, for kind: TimerKind) {
        defaults.set(bookmark, forKey: "key_custom_end_sound_bookmark_\(kind.rawValue)")
    }

    func syncPurchaseState(
        entitledProductIDs: Set<String>,
        subscriptionExpiration: Date?,
        authoritative: Bool
    ) {
        let hasSubscription = !entitledProductIDs.intersection(PurchaseManager.subscriptionIDs).isEmpty

        let lifetimeKeys = [
            PurchaseManager.bronzeLifetimeID: "IsBronze",
            PurchaseManager.silverLifetimeID: "IsSilver",
            PurchaseManager.lifetimeID: "IsGold",
        ]
        for (productID, key) in lifetimeKeys {
            if entitledProductIDs.contains(productID) {
                defaults.set(true, forKey: key)
            } else if authoritative {
                defaults.set(false, forKey: key)
            }
        }

        if hasSubscription, let subscriptionExpiration {
            defaults.set(true, forKey: "HasTippedSub")
            defaults.set(true, forKey: "CheckSubStatus")
            defaults.set(subscriptionExpiration, forKey: "SubExpirationDate")
        } else if authoritative {
            defaults.set(false, forKey: "HasTippedSub")
            defaults.set(false, forKey: "CheckSubStatus")
            defaults.removeObject(forKey: "SubExpirationDate")
        }
    }

    private func legacyDate(forKey key: String) -> Date? {
        guard let storedValue = defaults.object(forKey: key) else { return nil }
        if let date = storedValue as? Date {
            return date
        }

        let rawTicks: Int64?
        if let string = storedValue as? String {
            rawTicks = Int64(string)
        } else if let number = storedValue as? NSNumber {
            rawTicks = number.int64Value
        } else {
            rawTicks = nil
        }

        guard let rawTicks, rawTicks != .min else { return nil }
        let ticks = rawTicks < 0 ? -rawTicks : rawTicks
        let dotNetTicksAtUnixEpoch: Int64 = 621_355_968_000_000_000
        let secondsSinceUnixEpoch = Double(ticks - dotNetTicksAtUnixEpoch) / 10_000_000
        return Date(timeIntervalSince1970: secondsSinceUnixEpoch)
    }

    func loadConfiguration(for kind: TimerKind) -> TimerConfiguration {
        let keyPrefix = kind.rawValue
        let defaultFinishAt = Calendar.current.date(byAdding: .minute, value: 15, to: Date()) ?? Date()
        let outputKey = "key_output_\(keyPrefix)"
        let migratedKey = "OutputTemplateMigrated_\(keyPrefix)"
        let storedOutput = string(forKey: outputKey, default: kind.defaultOutput)
            .replacingOccurrences(of: #"\:"#, with: ":")
        var output = storedOutput
        // Runs once per timer so a wrapping template chosen after the upgrade is preserved.
        if kind != .time && !defaults.bool(forKey: migratedKey) {
            let oldDefaultOutput = kind.isCountUp ? "{0:hh:mm:ss}" : "Starting in {0:hh:mm:ss}"
            if storedOutput == oldDefaultOutput {
                output = kind.defaultOutput
                defaults.set(output, forKey: outputKey)
            }
            defaults.set(true, forKey: migratedKey)
        }

        return TimerConfiguration(
            minutes: int(forKey: "key_minutes_\(keyPrefix)", default: kind.defaultMinutes),
            seconds: int(forKey: "key_seconds_\(keyPrefix)", default: kind.defaultSeconds),
            useMinutes: bool(forKey: "UseMinutes_\(keyPrefix)", default: true),
            finishAt: dateFromTicks(forKey: "FinishAtTime_\(keyPrefix)") ?? defaultFinishAt,
            output: output,
            finishText: string(forKey: "key_finish_\(keyPrefix)", default: kind.defaultFinishText),
            fileName: string(forKey: "key_file_name_\(keyPrefix)", default: kind.defaultFileName),
            autoStart: bool(forKey: "key_auto_start_\(keyPrefix)", default: false),
            beepAtZero: bool(forKey: "make_sound_\(keyPrefix)", default: false),
            endSound: endSound(for: kind),
            customEndSoundBookmark: customEndSoundBookmark(for: kind),
            customEndSoundFileName: customEndSoundFileName(for: kind),
            soundMinutes: int(forKey: "key_sound_minutes_\(keyPrefix)", default: 5),
            soundSeconds: min(59, max(0, int(forKey: "key_sound_seconds_\(keyPrefix)", default: 0))),
            showAMPM: bool(forKey: "key_show_ampm_\(keyPrefix)", default: false),
            outputStyle: int(forKey: "key_output_style_\(keyPrefix)", default: 0),
            displayName: string(forKey: "DisplayName_\(keyPrefix)", default: ""),
            iconGlyph: string(forKey: "IconGlyph_\(keyPrefix)", default: ""),
            showInMenuBar: bool(forKey: "ShowInMenuBar_\(keyPrefix)", default: false)
        )
    }

    private func savedProgressKey(for kind: TimerKind) -> String {
        "\(kind.isCountdown ? "LastCountdownRemainingSeconds" : "LastCountUpElapsedSeconds")_\(kind.rawValue)"
    }

    func savedProgressSeconds(for kind: TimerKind) -> Int64 {
        max(0, Int64(defaults.integer(forKey: savedProgressKey(for: kind))))
    }

    func saveProgressSeconds(_ seconds: Int64, for kind: TimerKind) {
        guard kind != .time else { return }
        defaults.set(max(0, seconds), forKey: savedProgressKey(for: kind))
    }

    func saveConfiguration(_ config: TimerConfiguration, for kind: TimerKind) {
        let keyPrefix = kind.rawValue
        defaults.set(config.minutes, forKey: "key_minutes_\(keyPrefix)")
        defaults.set(config.seconds, forKey: "key_seconds_\(keyPrefix)")
        defaults.set(config.useMinutes, forKey: "UseMinutes_\(keyPrefix)")
        defaults.set(config.output, forKey: "key_output_\(keyPrefix)")
        defaults.set(config.finishText, forKey: "key_finish_\(keyPrefix)")
        defaults.set(config.fileName, forKey: "key_file_name_\(keyPrefix)")
        defaults.set(config.autoStart, forKey: "key_auto_start_\(keyPrefix)")
        defaults.set(config.beepAtZero, forKey: "make_sound_\(keyPrefix)")
        defaults.set(config.endSound.rawValue, forKey: "key_end_sound_\(keyPrefix)")
        if let bookmark = config.customEndSoundBookmark {
            defaults.set(bookmark, forKey: "key_custom_end_sound_bookmark_\(keyPrefix)")
        } else {
            defaults.removeObject(forKey: "key_custom_end_sound_bookmark_\(keyPrefix)")
        }
        if config.customEndSoundFileName.isEmpty {
            defaults.removeObject(forKey: "key_custom_end_sound_file_name_\(keyPrefix)")
        } else {
            defaults.set(config.customEndSoundFileName, forKey: "key_custom_end_sound_file_name_\(keyPrefix)")
        }
        defaults.set(config.soundMinutes, forKey: "key_sound_minutes_\(keyPrefix)")
        defaults.set(min(59, max(0, config.soundSeconds)), forKey: "key_sound_seconds_\(keyPrefix)")
        defaults.set(config.showAMPM, forKey: "key_show_ampm_\(keyPrefix)")
        defaults.set(config.outputStyle, forKey: "key_output_style_\(keyPrefix)")
        defaults.set(config.displayName, forKey: "DisplayName_\(keyPrefix)")
        defaults.set(config.iconGlyph, forKey: "IconGlyph_\(keyPrefix)")
        defaults.set(config.showInMenuBar, forKey: "ShowInMenuBar_\(keyPrefix)")

        let midnight = Calendar.current.startOfDay(for: config.finishAt)
        let ticks = Int64(config.finishAt.timeIntervalSince(midnight) * 10_000_000)
        defaults.set(ticks, forKey: "FinishAtTime_\(keyPrefix)")
    }

    private func int(forKey key: String, default defaultValue: Int) -> Int {
        guard defaults.object(forKey: key) != nil else { return defaultValue }
        return defaults.integer(forKey: key)
    }

    private func bool(forKey key: String, default defaultValue: Bool) -> Bool {
        guard defaults.object(forKey: key) != nil else { return defaultValue }
        return defaults.bool(forKey: key)
    }

    private func string(forKey key: String, default defaultValue: String) -> String {
        defaults.string(forKey: key) ?? defaultValue
    }

    private func dateFromTicks(forKey key: String) -> Date? {
        guard let value = defaults.object(forKey: key) else { return nil }

        let ticks: Int64?
        if let asInt64 = value as? Int64 {
            ticks = asInt64
        } else if let asInt = value as? Int {
            ticks = Int64(asInt)
        } else if let asNumber = value as? NSNumber {
            ticks = asNumber.int64Value
        } else {
            ticks = nil
        }

        guard let ticks, ticks >= 0 else { return nil }

        let seconds = Double(ticks) / 10_000_000
        let midnight = Calendar.current.startOfDay(for: Date())
        return midnight.addingTimeInterval(seconds)
    }
}
