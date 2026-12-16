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

import AppKit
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
        /// deadline, in follow mode.
        var onFollowDeadlineApproaching: ((AutomaticStandbyEntry) -> Void)?
        /// Called when the mode, the timer or the system state changed in a way that can revoke
        /// an automatic attempt already under way.
        var onFollowAuthorizationChanged: (() -> Void)?
        /// Whether follow mode is switched on and the setup may use it, read live from settings.
        var followEligible: () -> Bool = { true }
        /// Whether the connected setup can use follow mode at all. While it cannot, or while
        /// `followEligible` says no, the fixed timer stays in charge.
        var canFollow: () -> Bool = { true }
        /// The idle time at which the fixed timer last fired.
        private var firedIdleSeconds: TimeInterval = 0
        /// Whether nobody has touched the Mac since then.
        var isStillIdle: Bool {
            idleSecondsProvider() + FollowStandbyPolicy.activityTolerance >= firedIdleSeconds
        }

        /// Whether the screen is already locked or asleep, or the session state is unreadable.
        var screenUnavailable: () -> Bool = IdleTimerManager.systemScreenUnavailable
        var displaySleepMinutes: () -> Int? = DisplaySleepTimeout.activeMinutes
        var sessionIdleSecondsProvider: IdleSecondsProvider = IdleTimerManager.systemSessionIdleSeconds
        /// Another process's display-sleep hold: `nil` when it cannot be determined.
        var externalHold: (UInt32?) -> Bool? = FollowAssertions.externalDisplaySleepHold
        /// Standby's own hold for an unresolved monitor, which is not someone watching a video.
        var ownHold: () -> UInt32? = { DisplayStandbySystem.activeHoldID }
        var followLead: () -> TimeInterval = { FollowStandbyPolicy.lead }
        private var followsDisplaySleep = false
        private var lastFollows = false
        private var followTimer: Timer?
        /// Bumped whenever a pending attempt, not yet locked, must stop being valid.
        private var attemptGeneration = 0
        /// After sleep, wake or a session change, nothing starts until the last-input time moves
        /// past this reading, i.e. until real input arrives. Timeout reads never clear it.
        private var staleInputTime: TimeInterval?
        var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        private var workspaceObservers: [NSObjectProtocol] = []
        private var screenParameterObserver: NSObjectProtocol?
        private let workspaceCenter: NotificationCenter
        private let screenParametersCenter: NotificationCenter
        private static let followLogger = Logger(subsystem: "rs.in.olujic.dimmerly", category: "DisplayStandby")
        var followCheckScheduled: Bool {
            followTimer != nil
        }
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

    #if APPSTORE
        init(
            idleSecondsProvider: @escaping IdleSecondsProvider = IdleTimerManager.systemIdleSeconds,
            displaySleepPreventedProvider: @escaping DisplaySleepPreventedProvider =
                IdleTimerManager.systemDisplaySleepPrevented
        ) {
            self.idleSecondsProvider = idleSecondsProvider
            self.displaySleepPreventedProvider = displaySleepPreventedProvider
        }
    #else
        init(
            idleSecondsProvider: @escaping IdleSecondsProvider = IdleTimerManager.systemIdleSeconds,
            displaySleepPreventedProvider: @escaping DisplaySleepPreventedProvider =
                IdleTimerManager.systemDisplaySleepPrevented,
            workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
            screenParametersCenter: NotificationCenter = .default
        ) {
            self.idleSecondsProvider = idleSecondsProvider
            self.displaySleepPreventedProvider = displaySleepPreventedProvider
            self.workspaceCenter = workspaceCenter
            self.screenParametersCenter = screenParametersCenter
        }
    #endif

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
        #if APPSTORE
            let own = 0
        #else
            let own = DisplayStandbySystem.activeHoldID == nil ? 0 : 1
        #endif
        return (counts[kIOPMAssertPreventUserIdleDisplaySleep as String] ?? 0) > own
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
        #if !APPSTORE
            if followsDisplaySleep {
                addWorkspaceObservers()
            }
        #endif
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
            attemptGeneration += 1
            removeWorkspaceObservers()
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
        #if !APPSTORE
            onFollowAuthorizationChanged?()
        #endif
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
            if followsDisplaySleep, followEligible(), canFollow() {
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
        #if !APPSTORE
            firedIdleSeconds = idleSeconds
        #endif
        onIdleThresholdReached?()
    }

    #if !APPSTORE
        /// Seconds since the last event in the combined session. Remote input can show here
        /// without moving the local HID clock.
        static func systemSessionIdleSeconds() -> TimeInterval {
            guard let anyInputEventType = CGEventType(rawValue: UInt32.max) else { return 0 }
            return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInputEventType)
        }

        /// Unreadable or off-console session state counts as unavailable.
        nonisolated static func systemScreenUnavailable() -> Bool {
            guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
                  session["kCGSSessionOnConsoleKey"] as? Bool == true,
                  session["CGSSessionScreenIsLocked"] as? Bool != true
            else { return true }
            return CGDisplayIsAsleep(CGMainDisplayID()) != 0
        }

        private func addWorkspaceObservers() {
            guard workspaceObservers.isEmpty else { return }
            let names: [Notification.Name] = [
                NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification,
            ]
            workspaceObservers = names.map { name in
                workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.invalidateAttempts() }
                }
            }
            // A display reconfiguration ends only the pending attempt. It is not input, so it does
            // not touch the wake latch, and a locked session is left to the coordinator.
            screenParameterObserver = screenParametersCenter.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.attemptGeneration += 1 }
            }
        }

        private func removeWorkspaceObservers() {
            workspaceObservers.forEach(workspaceCenter.removeObserver)
            workspaceObservers = []
            screenParameterObserver.map(screenParametersCenter.removeObserver)
            screenParameterObserver = nil
        }

        /// Sleep, wake and session changes end any attempt that has not locked yet. An established
        /// locked session is left to the coordinator's own sleep and wake recovery. Nothing starts
        /// again until input brings idle time below the stale reading, because after a wake the old
        /// reading can still fall inside the start window.
        private func invalidateAttempts() {
            attemptGeneration += 1
            let idle = currentFollowIdle()
            staleInputTime = uptime() - min(idle.hid, idle.session)
            followTimer?.invalidate()
            followTimer = nil
        }

        /// Follow mode tick. The 10 s poll stays cheap (idle reads and one in-process timeout
        /// read). Within one poll interval of the target a one-shot timer wakes at the target
        /// itself, and idle time and the timeout are read again before anything starts.
        private func checkFollowDeadline() {
            followTimer?.invalidate()
            followTimer = nil
            let idle = currentFollowIdle()
            // The most recent activity of either clock decides: remote input shows only in the
            // combined session, local input in both.
            let active = min(idle.hid, idle.session)
            if let stale = staleInputTime {
                // The time of the last input advances only with new input, so it also works when
                // the idle reading was already near zero when the latch was set.
                guard uptime() - active > stale + FollowStandbyPolicy.activityTolerance else { return }
                staleInputTime = nil
                hasFiredForCurrentIdle = false
            }
            guard let minutes = displaySleepMinutes(), minutes > 0 else {
                // Timeout disabled or unreadable: macOS will not sleep the display on idle, or
                // the deadline is unknown, so nothing is predicted.
                hasFiredForCurrentIdle = false
                return
            }
            let lead = followLead()
            switch FollowStandbyPolicy.decision(idle: active, timeoutMinutes: minutes, lead: lead) {
            case let .wait(remaining):
                hasFiredForCurrentIdle = false
                if remaining <= 10 {
                    scheduleFollowCheck(after: max(remaining, 0.05))
                }
            case .skipIdlePeriod:
                hasFiredForCurrentIdle = true
            case .start:
                guard !hasFiredForCurrentIdle else { return }
                guard followEligible(), !screenUnavailable(), externalHold(ownHold()) == false, mayFireIdleAction()
                else { return } // the next tick may still start inside the lateness window
                hasFiredForCurrentIdle = true
                let idleText = String(format: "%.1f", active)
                Self.followLogger.notice(
                    "Automatic monitor standby starting at idle \(idleText) s of \(minutes * 60) s timeout"
                )
                let generation = attemptGeneration
                onFollowDeadlineApproaching?(
                    AutomaticStandbyEntry(
                        // Once locked, the live opt-in alone keeps the session going; sleep and
                        // display-sleep events there belong to the coordinator's recovery.
                        authorized: { [weak self] in self?.followEligible() ?? false },
                        readyToLock: { [weak self] stage, own in
                            self?.followReady(
                                stage: stage, own: own, generation: generation, start: idle, startMinutes: minutes
                            ) ?? false
                        }
                    )
                )
            }
        }

        private func currentFollowIdle() -> FollowStandbyPolicy.Idle {
            .init(hid: idleSecondsProvider(), session: sessionIdleSecondsProvider())
        }

        private func scheduleFollowCheck(after delay: TimeInterval) {
            let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkFollowDeadline() }
            }
            timer.tolerance = 0.02
            RunLoop.main.add(timer, forMode: .common)
            followTimer = timer
        }

        private func followReady(
            stage: FollowStandbyPolicy.Stage, own: UInt32?, generation: Int,
            start: FollowStandbyPolicy.Idle, startMinutes: Int
        ) -> Bool {
            var reason: String? = if generation != attemptGeneration {
                "mode, timer or system state changed"
            } else if !followEligible() {
                "mode off or setup no longer eligible"
            } else {
                FollowStandbyPolicy.entryStillValid(
                    stage: stage, start: start, now: currentFollowIdle(),
                    startMinutes: startMinutes, minutes: displaySleepMinutes()
                )
            }
            if reason == nil, screenUnavailable() {
                reason = "screen locked, asleep or session unreadable"
            }
            if reason == nil {
                switch externalHold(own) {
                case .some(false): break
                case .some(true): reason = "display sleep held by another assertion"
                case .none: reason = "display sleep holds unreadable or own hold not found"
                }
            }
            guard let reason else { return true }
            let point = stage == .beforeHold ? "before the hold" : "before lock"
            Self.followLogger.notice("Automatic monitor standby cancelled \(point): \(reason)")
            return false
        }
    #endif

    // MARK: - Lifecycle

    // No deinit needed: the manager is owned by AppServices for the app's
    // lifetime, and the timer stops when `apply(enabled: false, ...)` is called.
}
