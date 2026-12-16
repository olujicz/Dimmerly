//
//  AppSettings.swift
//  Dimmerly
//
//  Application settings persisted to UserDefaults.
//  Observable for SwiftUI integration.
//
//  Migration note: @AppStorage is incompatible with @Observable (it relies on
//  ObservableObject's objectWillChange). All properties are now plain stored
//  properties with didSet handlers that persist to UserDefaults.
//

import Foundation
import Observation
import SwiftUI

/// Available menu bar icon styles
enum MenuBarIconStyle: String, CaseIterable, Identifiable {
    case defaultIcon = "default"
    case classic
    case monitor
    case moonFilled
    case moonOutline
    case sunMoon
    case sunSplit

    var id: String {
        rawValue
    }

    /// System SF Symbol name, or nil for one of Dimmerly's custom symbols (see `assetName`)
    var systemImageName: String? {
        switch self {
        case .defaultIcon: nil
        case .classic: nil
        case .monitor: "display"
        case .moonFilled: "moon.fill"
        case .moonOutline: "moon"
        case .sunMoon: "moon.haze"
        case .sunSplit: nil
        }
    }

    /// Asset catalog name of the custom symbol (a `.symbolset` drawn by
    /// `IconComposerLayers/generate_menubar_symbols.py`), or nil for system SF Symbol styles
    var assetName: String? {
        switch self {
        case .defaultIcon: "MenuBarIcon"
        case .classic: "MenuBarIconClassic"
        case .sunSplit: "MenuBarIconSplit"
        default: nil
        }
    }

    /// Asset catalog name for the variant shown while Dimmerly is affecting the displays,
    /// or nil for styles that stay the same regardless of state.
    ///
    /// Only the default style carries a state variant, and the remaining `nil`s are the
    /// rule rather than an oversight: a style picked for a particular look keeps that look.
    /// Someone who chose the Classic monitor glyph or one of the moons chose a mark, not a
    /// status light, and swapping it out from under them would take away the thing they
    /// picked. Sun (Split) makes the point most plainly - its disc already reads as half
    /// dimmed, so dimming it further would only muddy it.
    var activeAssetName: String? {
        switch self {
        case .defaultIcon: "MenuBarIconActive"
        default: nil
        }
    }

    /// Asset to render for this style given whether Dimmerly is currently affecting
    /// the displays. Styles without an active variant keep their idle asset, and
    /// SF Symbol styles return nil so the caller falls back to `systemImageName`.
    func resolvedAssetName(isActive: Bool) -> String? {
        guard isActive else { return assetName }
        return activeAssetName ?? assetName
    }

    var displayName: LocalizedStringKey {
        switch self {
        case .defaultIcon: "Default"
        case .classic: "Classic"
        case .monitor: "Monitor"
        case .moonFilled: "Moon (Filled)"
        case .moonOutline: "Moon (Outline)"
        case .sunMoon: "Moon & Haze"
        case .sunSplit: "Sun (Split)"
        }
    }
}

/// Application settings stored in UserDefaults
@MainActor
@Observable
class AppSettings {
    #if DEBUG
        /// Screenshot runs (`DIMMERLY_SCREENSHOT`) get an isolated instance; see `ScreenshotStage`.
        static let shared = ScreenshotStage.isActive ? ScreenshotStage.makeSettings() : AppSettings()
    #else
        static let shared = AppSettings()
    #endif

    // MARK: - UserDefaults Keys

    /// Key constants for settings that are observed by external managers.
    nonisolated static let scheduleEnabledKey = "dimmerlyScheduleEnabled"
    nonisolated static let autoColorTempEnabledKey = "dimmerlyAutoColorTempEnabled"

    private static let defaultShortcutData =
        (try? JSONEncoder().encode(GlobalShortcut.default)) ?? Data()

    private let defaults: UserDefaults

    // MARK: - Settings Properties

    /// The configured keyboard shortcut data for sleeping displays
    private var shortcutData: Data {
        didSet { defaults.set(shortcutData, forKey: "dimmerlyKeyboardShortcut") }
    }

    /// Whether the app should launch automatically at login
    var launchAtLogin: Bool {
        didSet { defaults.set(launchAtLogin, forKey: "dimmerlyLaunchAtLogin") }
    }

    /// Whether to blank screens instead of sleeping displays (prevents session lock)
    var preventScreenLock: Bool {
        didSet { defaults.set(preventScreenLock, forKey: "dimmerlyPreventScreenLock") }
    }

    /// Whether to ignore mouse movement when screens are dimmed (only wake on click or keyboard)
    var ignoreMouseMovement: Bool {
        didSet { defaults.set(ignoreMouseMovement, forKey: "dimmerlyIgnoreMouseMovement") }
    }

    /// Selected menu bar icon style (raw string)
    var menuBarIconRaw: String {
        didSet { defaults.set(menuBarIconRaw, forKey: "dimmerlyMenuBarIcon") }
    }

    /// Whether auto-dim after inactivity is enabled
    var idleTimerEnabled: Bool {
        didSet { defaults.set(idleTimerEnabled, forKey: "dimmerlyIdleTimerEnabled") }
    }

    /// Direct-edition mode, off until the person turns it on: start monitor standby shortly before the
    /// macOS display sleep deadline instead of after a fixed number of minutes. It has its own key,
    /// so a value saved by a development build of this mode does not switch it on.
    nonisolated static let idleTimerFollowsKey = "dimmerlyIdleTimerFollowsDisplaySleepRelease"
    var idleTimerFollowsDisplaySleep: Bool {
        didSet { defaults.set(idleTimerFollowsDisplaySleep, forKey: Self.idleTimerFollowsKey) }
    }

    /// Minutes of inactivity before auto-dim triggers
    var idleTimerMinutes: Int {
        didSet { defaults.set(idleTimerMinutes, forKey: "dimmerlyIdleTimerMinutes") }
    }

    /// Whether to use a fade transition when dimming displays
    var fadeTransition: Bool {
        didSet { defaults.set(fadeTransition, forKey: "dimmerlyFadeTransition") }
    }

    /// Whether to require Escape key to dismiss blanking (instead of any input). Only the direct
    /// download offers it; the App Store edition migrates a saved `true` away at launch (see
    /// `migrateEscapeOnlyWake(in:)`) and ignores the preference in `wakesOnlyOnEscape`.
    var requireEscapeToDismiss: Bool {
        didSet { defaults.set(requireEscapeToDismiss, forKey: "dimmerlyRequireEscapeToDismiss") }
    }

    /// Whether dimmed displays wake only on Escape in this edition. Always false in the App
    /// Store edition, whatever `requireEscapeToDismiss` holds.
    var wakesOnlyOnEscape: Bool {
        requireEscapeToDismiss && BlankingInputPolicy.supportsEscapeOnly
    }

    /// Whether schedule-based auto-dimming is enabled
    var scheduleEnabled: Bool {
        didSet { defaults.set(scheduleEnabled, forKey: Self.scheduleEnabledKey) }
    }

    /// Whether automatic color temperature adjustment is enabled
    var autoColorTempEnabled: Bool {
        didSet { defaults.set(autoColorTempEnabled, forKey: Self.autoColorTempEnabledKey) }
    }

    /// Warmth each display had before auto color temperature took over, keyed by stable display
    /// identity. Persisted because auto-driven warmth is persisted too: without it, a relaunch
    /// while auto is on would treat the last auto (night) warmth as the user's own.
    var preAutoWarmthSnapshot: [String: Double]? {
        didSet {
            if let preAutoWarmthSnapshot {
                defaults.set(preAutoWarmthSnapshot, forKey: "dimmerlyPreAutoWarmthSnapshot")
            } else {
                defaults.removeObject(forKey: "dimmerlyPreAutoWarmthSnapshot")
            }
        }
    }

    /// Daytime color temperature in Kelvin (used when sun is up)
    var dayTemperature: Int {
        didSet { defaults.set(dayTemperature, forKey: "dimmerlyDayTemperature") }
    }

    /// Nighttime color temperature in Kelvin (used after sunset)
    var nightTemperature: Int {
        didSet { defaults.set(nightTemperature, forKey: "dimmerlyNightTemperature") }
    }

    /// Duration in minutes for sunrise/sunset color temperature transitions
    var colorTempTransitionMinutes: Int {
        didSet { defaults.set(colorTempTransitionMinutes, forKey: "dimmerlyColorTempTransitionMinutes") }
    }

    #if !APPSTORE
        /// Lets a qualified setup use monitor standby for Sleep & lock.
        var monitorStandbyEnabled: Bool {
            didSet { defaults.set(monitorStandbyEnabled, forKey: "dimmerlyMonitorStandbyEnabled") }
        }

        /// Whether DDC/CI hardware display control is enabled.
        /// When disabled, all displays use software-only gamma control.
        var ddcEnabled: Bool {
            didSet { defaults.set(ddcEnabled, forKey: "dimmerlyDDCEnabled") }
        }

        /// Whether experimental native brightness is enabled for compatible external displays.
        /// This remains opt-in even when DDC hardware control is already enabled.
        var experimentalNativeBrightnessEnabled: Bool {
            didSet {
                defaults.set(experimentalNativeBrightnessEnabled, forKey: Self.experimentalNativeBrightnessEnabledKey)
            }
        }

        nonisolated static let experimentalNativeBrightnessEnabledKey =
            "dimmerlyExperimentalNativeBrightnessEnabled"

        /// The active DDC control mode raw value.
        /// Only meaningful when ddcEnabled is true.
        var ddcControlModeRaw: String {
            didSet { defaults.set(ddcControlModeRaw, forKey: "dimmerlyDDCControlMode") }
        }

        /// How often to poll displays for hardware value changes (seconds).
        /// Longer intervals reduce I2C traffic but delay detecting OSD changes.
        var ddcPollingInterval: Int {
            didSet { defaults.set(ddcPollingInterval, forKey: "dimmerlyDDCPollingInterval") }
        }

        /// Whether Local Control is on: other apps on this Mac may read and set display
        /// brightness through `LocalControlServer` on 127.0.0.1. Off by default.
        var localControlEnabled: Bool {
            didSet { defaults.set(localControlEnabled, forKey: Self.localControlEnabledKey) }
        }

        nonisolated static let localControlEnabledKey = "dimmerlyLocalControlEnabled"

        /// Minimum delay between DDC write operations (milliseconds).
        /// Higher values are safer for monitors with slow MCUs.
        var ddcWriteDelay: Int {
            didSet { defaults.set(ddcWriteDelay, forKey: "dimmerlyDDCWriteDelay") }
        }

        /// Computed property for the DDC control mode
        var ddcControlMode: DDCControlMode {
            get { DDCControlMode(rawValue: ddcControlModeRaw) ?? .hardware }
            set { ddcControlModeRaw = newValue.rawValue }
        }
    #endif

    // MARK: - Ranges

    /// Ranges the Settings controls allow. Stored values outside them (edited defaults, or
    /// written by another build) are clamped on load; a polling interval of 0, for example,
    /// would make the hardware poll loop spin.
    nonisolated static let idleTimerMinutesRange = 1 ... 60
    nonisolated static let dayTemperatureRange = 2700 ... 6500
    nonisolated static let nightTemperatureRange = 1900 ... 4500
    nonisolated static let colorTempTransitionMinutesRange = 10 ... 120
    nonisolated static let ddcPollingIntervalRange = 1 ... 30
    nonisolated static let ddcWriteDelayRange = 20 ... 200

    // MARK: - Computed Properties

    /// Computed property for the selected menu bar icon style
    var menuBarIcon: MenuBarIconStyle {
        get { MenuBarIconStyle(rawValue: menuBarIconRaw) ?? .defaultIcon }
        set { menuBarIconRaw = newValue.rawValue }
    }

    /// The current keyboard shortcut
    var keyboardShortcut: GlobalShortcut {
        get {
            guard let shortcut = try? JSONDecoder().decode(GlobalShortcut.self, from: shortcutData) else {
                return .default
            }
            return shortcut
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else {
                return
            }
            shortcutData = data
        }
    }

    // MARK: - Initialization

    /// - Parameter defaults: The `UserDefaults` suite to read from and persist to. Defaults to
    ///   `.standard` for production use; tests should inject an isolated suite so they don't
    ///   read or overwrite the developer's real app settings.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let d = defaults

        #if APPSTORE
            Self.migrateEscapeOnlyWake(in: d)
        #endif

        // Load shortcut data (Data type needs special handling)
        shortcutData = d.data(forKey: "dimmerlyKeyboardShortcut") ?? Self.defaultShortcutData

        // Bool properties (UserDefaults.bool returns false for missing keys, matching @AppStorage defaults)
        launchAtLogin = d.bool(forKey: "dimmerlyLaunchAtLogin")
        preventScreenLock = d.bool(forKey: "dimmerlyPreventScreenLock")
        ignoreMouseMovement = d.bool(forKey: "dimmerlyIgnoreMouseMovement")
        idleTimerEnabled = d.bool(forKey: "dimmerlyIdleTimerEnabled")
        idleTimerFollowsDisplaySleep = d.bool(forKey: Self.idleTimerFollowsKey)
        fadeTransition = d.object(forKey: "dimmerlyFadeTransition") != nil
            ? d.bool(forKey: "dimmerlyFadeTransition") : true
        requireEscapeToDismiss = d.bool(forKey: "dimmerlyRequireEscapeToDismiss")
        scheduleEnabled = d.bool(forKey: Self.scheduleEnabledKey)
        autoColorTempEnabled = d.bool(forKey: Self.autoColorTempEnabledKey)
        preAutoWarmthSnapshot = d.dictionary(forKey: "dimmerlyPreAutoWarmthSnapshot") as? [String: Double]

        // String properties
        menuBarIconRaw = d.string(forKey: "dimmerlyMenuBarIcon") ?? MenuBarIconStyle.defaultIcon.rawValue

        // Int properties (need default value handling since UserDefaults.integer returns 0 for missing)
        idleTimerMinutes = Self.integer(d, "dimmerlyIdleTimerMinutes", default: 5, in: Self.idleTimerMinutesRange)
        dayTemperature = Self.integer(d, "dimmerlyDayTemperature", default: 6500, in: Self.dayTemperatureRange)
        nightTemperature = Self.integer(d, "dimmerlyNightTemperature", default: 2700, in: Self.nightTemperatureRange)
        colorTempTransitionMinutes = Self.integer(
            d, "dimmerlyColorTempTransitionMinutes", default: 40, in: Self.colorTempTransitionMinutesRange
        )

        #if !APPSTORE
            monitorStandbyEnabled = d.object(forKey: "dimmerlyMonitorStandbyEnabled") as? Bool ?? true
            ddcEnabled = d.object(forKey: "dimmerlyDDCEnabled") != nil
                ? d.bool(forKey: "dimmerlyDDCEnabled") : true
            experimentalNativeBrightnessEnabled = d.bool(forKey: Self.experimentalNativeBrightnessEnabledKey)
            let storedMode = d.string(forKey: "dimmerlyDDCControlMode")
            ddcControlModeRaw = storedMode == DDCControlMode.softwareOnly.rawValue
                ? DDCControlMode.softwareOnly.rawValue
                : DDCControlMode.hardware.rawValue
            ddcPollingInterval = Self.integer(
                d, "dimmerlyDDCPollingInterval", default: 5, in: Self.ddcPollingIntervalRange
            )
            ddcWriteDelay = Self.integer(d, "dimmerlyDDCWriteDelay", default: 50, in: Self.ddcWriteDelayRange)
            localControlEnabled = d.bool(forKey: Self.localControlEnabledKey)
        #endif
    }

    /// Moves a saved "Escape key only" wake preference to the closest thing the App Store edition
    /// still offers: wake on any input, with mouse movement ignored. That keeps a wake that a
    /// stray pointer nudge cannot trigger, which is what most people chose Escape-only for.
    /// Safe to run on every launch: once the Escape-only flag is off there is nothing to move.
    /// The Escape-only flag is what marks the migration as pending, so it is cleared last. If the
    /// launch is interrupted between the two writes, the flag is still set and the next launch
    /// finishes the move; the other order could lose the choice and leave mouse movement waking.
    /// Compiled into every edition so it can be tested; only the App Store edition runs it.
    static func migrateEscapeOnlyWake(in defaults: UserDefaults) {
        guard defaults.bool(forKey: "dimmerlyRequireEscapeToDismiss") else { return }
        defaults.set(true, forKey: "dimmerlyIgnoreMouseMovement")
        defaults.set(false, forKey: "dimmerlyRequireEscapeToDismiss")
    }

    /// The integer stored under `key` clamped to `range`, or `defaultValue` when nothing is stored.
    private static func integer(
        _ defaults: UserDefaults,
        _ key: String,
        default defaultValue: Int,
        in range: ClosedRange<Int>
    ) -> Int {
        guard defaults.object(forKey: key) != nil else { return defaultValue }
        return min(max(defaults.integer(forKey: key), range.lowerBound), range.upperBound)
    }
}
