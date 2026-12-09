//
//  IdleTimerManager.swift
//  Dimmerly
//
//  Monitors system idle time and triggers auto-dim after a configurable inactivity period.
//  Uses CoreGraphics HID event APIs to detect user activity (keyboard, mouse, trackpad).
//
//  Design decisions:
//  - Poll every 10 seconds (balance between responsiveness and CPU usage)
//  - Fire once per idle period (prevents repeated triggers if user stays idle)
//  - Reset on activity (allows firing again after next idle period)
//

import CoreGraphics
import Foundation
import IOKit.pwr_mgt

/// Manages automatic display blanking after a period of user inactivity.
///
/// How it works:
/// 1. Polls system idle time every 10 seconds via CGEventSource
/// 2. Compares idle time to configured threshold (user setting in minutes)
/// 3. Fires callback once when threshold is crossed
/// 4. Waits for activity before allowing another fire (prevents spam)
///
/// HID event source: CGEventSource.secondsSinceLastEventType(.hidSystemState) tracks
/// all Human Interface Device input: keyboard, mouse, trackpad, but excludes programmatic
/// events (doesn't count fake events from accessibility APIs or remote control software).
///
/// Thread safety: All methods must be called from the main actor.
@MainActor
class IdleTimerManager {
    typealias IdleSecondsProvider = @MainActor () -> TimeInterval
    typealias DisplaySleepPreventedProvider = @MainActor () -> Bool

    /// Callback invoked once when the idle threshold is reached
    var onIdleThresholdReached: (() -> Void)?
    var mayFireIdleAction: () -> Bool = { true }

    /// Polls idle time every 10 seconds.
    private let pollingTimer = PollingTimer()

    /// Idle threshold in seconds (converted from user setting in minutes)
    private var thresholdSeconds: TimeInterval = 300 // 5 minutes default

    /// Tracks whether callback has fired for the current idle period.
    /// Reset to false when user activity is detected, allowing callback to fire again
    /// after next idle period.
    private var hasFiredForCurrentIdle = false

    /// Cached configuration for change detection (so identical calls are no-ops).
    private var lastEnabled: Bool?
    private var lastMinutes: Int?

    /// Reads current system idle time. Injectable so tests can simulate idle/active
    /// states without depending on real HID hardware state.
    private let idleSecondsProvider: IdleSecondsProvider

    /// Reports whether some app holds a "keep the display awake" assertion (video playback,
    /// presentations, `caffeinate -d`). Injectable for tests.
    private let displaySleepPreventedProvider: DisplaySleepPreventedProvider

    init(
        idleSecondsProvider: @escaping IdleSecondsProvider = IdleTimerManager.systemIdleSeconds,
        displaySleepPreventedProvider: @escaping DisplaySleepPreventedProvider =
            IdleTimerManager.systemDisplaySleepPrevented
    ) {
        self.idleSecondsProvider = idleSecondsProvider
        self.displaySleepPreventedProvider = displaySleepPreventedProvider
    }

    /// True while any process holds a `PreventUserIdleDisplaySleep` power assertion.
    ///
    /// Reading the assertion summary needs no entitlement, so this works in the sandboxed
    /// App Store edition too. If the summary cannot be read it returns false, keeping the
    /// previous behaviour (idle time alone decides).
    static func systemDisplaySleepPrevented() -> Bool {
        var status: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsStatus(&status) == kIOReturnSuccess,
              let counts = status?.takeRetainedValue() as? [String: Int]
        else { return false }
        return (counts[kIOPMAssertPreventUserIdleDisplaySleep as String] ?? 0) > 0
    }

    /// Seconds since the last HID input event (keyboard, mouse, trackpad).
    ///
    /// Uses `kCGAnyInputEventType` (represented here as `CGEventType(rawValue: UInt32.max)`) rather
    /// than `.null`, which reports seconds since the last *null-type* event — effectively
    /// always a stale, enormous value unrelated to real user activity.
    static func systemIdleSeconds() -> TimeInterval {
        // The `else` branch is unreachable today: `UInt32.max` is a defined case
        // (`kCGEventTapDisabledByUserInput`), so the failable init always succeeds. It exists
        // only so a future SDK that drops that raw value degrades instead of trapping. Zero is
        // the safe direction to fail in — it reads as "user is active", so auto-dim stays put
        // rather than blanking the screen out from under someone.
        guard let anyInputEventType = CGEventType(rawValue: UInt32.max) else {
            return 0
        }
        return CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyInputEventType)
    }

    /// Starts monitoring idle time
    func start(thresholdMinutes: Int) {
        stop()
        thresholdSeconds = TimeInterval(thresholdMinutes * 60)
        pollingTimer.start(interval: 10) { [weak self] in
            self?.checkIdleTime()
        }
    }

    /// Stops monitoring idle time
    func stop() {
        pollingTimer.stop()
        hasFiredForCurrentIdle = false
    }

    /// Applies the current idle-timer setting. Called by the app on launch and whenever
    /// `AppSettings.idleTimerEnabled` or `.idleTimerMinutes` changes.
    ///
    /// Short-circuits when the resolved state is identical to the last call so that
    /// unrelated observable updates don't needlessly restart the timer.
    func apply(enabled: Bool, thresholdMinutes: Int) {
        guard enabled != lastEnabled || thresholdMinutes != lastMinutes else { return }
        lastEnabled = enabled
        lastMinutes = thresholdMinutes
        if enabled {
            start(thresholdMinutes: thresholdMinutes)
        } else {
            stop()
        }
    }

    /// Checks current system idle time and fires callback if threshold is crossed.
    ///
    /// Firing logic:
    /// - If idle time >= threshold AND not yet fired AND no display-sleep assertion is held: Fire callback and set flag
    /// - If idle time < threshold: Reset flag (user became active)
    ///
    /// This ensures the callback fires exactly once per idle period, even if the user
    /// remains idle for hours. Once activity is detected, the flag resets and the callback
    /// can fire again after the next idle period.
    func checkIdleTime() {
        // Query system for seconds since last HID event (keyboard, mouse, trackpad)
        let idleSeconds = idleSecondsProvider()

        guard idleSeconds >= thresholdSeconds else {
            hasFiredForCurrentIdle = false
            return
        }
        guard !hasFiredForCurrentIdle else { return }
        // A video or presentation keeps the display awake on purpose; do not blank over it.
        // The flag stays clear, so blanking still happens once the assertion is released
        // if the user is still idle.
        guard !displaySleepPreventedProvider(), mayFireIdleAction() else { return }
        hasFiredForCurrentIdle = true
        onIdleThresholdReached?()
    }

    // MARK: - Lifecycle

    // No deinit needed: the manager is owned by AppServices for the app's
    // lifetime, and the timer stops when `apply(enabled: false, ...)` is called.
}
