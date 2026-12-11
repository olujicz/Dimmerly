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
import OSLog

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

    #if !APPSTORE
        /// Called once per idle period, `FollowStandbyPolicy.lead` before the macOS display-sleep
        /// deadline, in follow mode. The closure answers whether the start is still valid and is
        /// asked again right before the lock.
        var onFollowDeadlineApproaching: ((_ stillValid: @escaping () -> Bool) -> Void)?
        /// Whether follow mode may act now (qualified setup and compatible options).
        var followEligible: () -> Bool = { true }
        /// Whether the screen is already locked or asleep.
        var screenUnavailable: () -> Bool = IdleTimerManager.systemScreenUnavailable
        var displaySleepMinutes: () -> Int? = DisplaySleepTimeout.activeMinutes
        var followLead: () -> TimeInterval = { FollowStandbyPolicy.lead }
        private var followsDisplaySleep = false
        private var lastFollows = false
        private var followTimer: Timer?
        private static let followLogger = Logger(subsystem: "rs.in.olujic.dimmerly", category: "DisplayStandby")
    #endif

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
        #if !APPSTORE
            followTimer?.invalidate()
            followTimer = nil
        #endif
    }

    /// Applies the current idle-timer setting. Called by the app on launch and whenever
    /// `AppSettings.idleTimerEnabled` or `.idleTimerMinutes` changes.
    ///
    /// Short-circuits when the resolved state is identical to the last call so that
    /// unrelated observable updates don't needlessly restart the timer.
    func apply(enabled: Bool, thresholdMinutes: Int, followsDisplaySleep follows: Bool = false) {
        #if APPSTORE
            guard enabled != lastEnabled || thresholdMinutes != lastMinutes else { return }
        #else
            guard enabled != lastEnabled || thresholdMinutes != lastMinutes || follows != lastFollows else { return }
            lastFollows = follows
            followsDisplaySleep = follows
        #endif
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
        #if !APPSTORE
            if followsDisplaySleep {
                checkFollowDeadline()
                return
            }
        #endif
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

    #if !APPSTORE
        nonisolated static func systemScreenUnavailable() -> Bool {
            DisplayStandbySystem.isLocked() || CGDisplayIsAsleep(CGMainDisplayID()) != 0
        }

        /// Follow mode tick. The 10 s poll stays cheap (one idle read and one in-process timeout
        /// read). Within one poll interval of the target a one-shot timer wakes at the target
        /// itself, and both idle time and the timeout are read again before anything starts.
        private func checkFollowDeadline() {
            followTimer?.invalidate()
            followTimer = nil
            let idle = idleSecondsProvider()
            guard let minutes = displaySleepMinutes(), minutes > 0 else {
                // Timeout disabled or unreadable: macOS will not sleep the display on idle, or
                // the deadline is unknown, so nothing is predicted.
                hasFiredForCurrentIdle = false
                return
            }
            let lead = followLead()
            switch FollowStandbyPolicy.decision(idle: idle, timeoutMinutes: minutes, lead: lead) {
            case let .wait(remaining):
                hasFiredForCurrentIdle = false
                if remaining <= 10 { scheduleFollowCheck(after: max(remaining, 0.05)) }
            case .skipIdlePeriod:
                hasFiredForCurrentIdle = true
            case .start:
                guard !hasFiredForCurrentIdle else { return }
                guard followEligible(), !screenUnavailable(), !displaySleepPreventedProvider(),
                      mayFireIdleAction()
                else {
                    // The next tick may still start inside the lateness window.
                    return
                }
                hasFiredForCurrentIdle = true
                let idleText = String(format: "%.1f", idle)
                Self.followLogger.notice(
                    "Automatic monitor standby starting at idle \(idleText) s of \(minutes * 60) s timeout"
                )
                let startIdle = idle
                onFollowDeadlineApproaching? { [weak self] in
                    self?.followEntryStillValid(startIdle: startIdle, startMinutes: minutes) ?? false
                }
            }
        }

        private func scheduleFollowCheck(after delay: TimeInterval) {
            let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkFollowDeadline() }
            }
            timer.tolerance = 0.02
            RunLoop.main.add(timer, forMode: .common)
            followTimer = timer
        }

        private func followEntryStillValid(startIdle: TimeInterval, startMinutes: Int) -> Bool {
            var reason = FollowStandbyPolicy.entryStillValid(
                startIdle: startIdle, idle: idleSecondsProvider(),
                startMinutes: startMinutes, minutes: displaySleepMinutes()
            )
            if reason == nil {
                if !followEligible() {
                    reason = "setup no longer eligible"
                } else if screenUnavailable() {
                    reason = "screen locked or asleep"
                } else if displaySleepPreventedProvider() {
                    reason = "display sleep prevented"
                }
            }
            guard let reason else { return true }
            Self.followLogger.notice("Automatic monitor standby cancelled before lock: \(reason)")
            return false
        }
    #endif

    // MARK: - Lifecycle

    // No deinit needed: the manager is owned by AppServices for the app's
    // lifetime, and the timer stops when `apply(enabled: false, ...)` is called.
}
