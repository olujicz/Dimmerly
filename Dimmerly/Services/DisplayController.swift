//
//  DisplayController.swift
//  Dimmerly
//
//  Controller for managing display sleep and dim operations.
//

import AppKit
import Foundation

/// Shared display sleep/blanking logic for all app entry points.
///
/// This enum provides a single consistent implementation for the "sleep displays" action,
/// which can be triggered from:
/// - Menu bar button
/// - Global keyboard shortcut
/// - App Intents (Shortcuts.app, Siri)
/// - Home Screen widgets
///
/// Build configuration behavior:
/// - **App Store build**: Always uses gamma-based blanking (sandbox prevents pmset)
/// - **Direct download build**: Respects user preference (pmset vs blanking)
enum DisplayAction {
    /// What `performSleep(settings:)` does with the current settings and build.
    ///
    /// Every place that names the action reads this, so the panel, the menus, the widgets, and
    /// the Control Center button never promise a dim when the displays will sleep and lock.
    @MainActor
    static func offMode(settings: AppSettings) -> DisplayOffMode {
        #if APPSTORE
            .dim
        #else
            settings.preventScreenLock ? .dim : .turnOff
        #endif
    }

    /// Performs the display sleep/blank action based on app settings and build configuration.
    ///
    /// Decision tree:
    /// 1. If App Store build → always use ScreenBlanker (sandbox restriction)
    /// 2. If "Prevent Screen Lock" enabled → use ScreenBlanker (user preference)
    /// 3. Otherwise → qualified monitor standby once this Mac has used it, with native display
    ///    sleep as the fallback (and as the only path before then)
    ///
    /// User preferences applied to ScreenBlanker:
    /// - `ignoreMouseMovement`: Whether to ignore mouse movement (only wake on click/key)
    /// - `fadeTransition`: Whether to animate fade (respects Reduce Motion setting)
    /// - `requireEscapeToDismiss`: Whether Escape key is required (vs any input). The App Store
    ///   edition always wakes on any input.
    ///
    /// - Parameters:
    ///   - settings: Current app settings
    ///   - sleepDisplays: Replaces real display sleep (direct download only). Injectable for tests.
    ///   - report: Called once with whether anything was turned off or dimmed. Blanking answers before
    ///     this returns; display sleep and monitor standby answer once the displays are dark, or as soon as
    ///     it is clear that they stay on.
    @MainActor
    static func performSleep(
        settings: AppSettings,
        sleepDisplays: (() async -> Result<Void, DisplayError>)? = nil,
        report: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        #if APPSTORE
            // Sandbox prevents spawning pmset — always use gamma-based screen blanking
            report(blankWithSettings(settings))
        #else
            performSleep(
                settings: settings, sleepDisplays: sleepDisplays, report: report,
                standby: { DisplayStandbyCoordinator.ifEnabled }
            )
        #endif
    }

    /// `performSleep` for callers that pass the result on. Returns once the displays are dark, not when
    /// they wake.
    @MainActor
    static func sleepReportingResult(settings: AppSettings) async -> Bool {
        await withCheckedContinuation { result in
            performSleep(settings: settings, report: { result.resume(returning: $0) })
        }
    }

    #if !APPSTORE
        /// The Idle Timer's action. `stillIdle` is asked again right before the Mac locks, because checking
        /// the monitors takes a moment in which the person can come back.
        @MainActor
        static func performSleep(settings: AppSettings, stillIdle: @escaping @MainActor @Sendable () -> Bool) {
            performSleep(
                settings: settings, sleepDisplays: nil, stillIdle: stillIdle,
                standby: { DisplayStandbyCoordinator.ifEnabled }
            )
        }

        /// The direct download's version, with the standby coordinator passed in so tests can use their own.
        ///
        /// The Idle Timer comes through here too, so with monitor standby on and every monitor tested it
        /// also locks and uses standby. Settings says so. With the toggle off, or before a monitor passed
        /// Test Standby, it is plain display sleep, as in 1.5.1.
        @MainActor
        static func performSleep(
            settings: AppSettings,
            sleepDisplays: (() async -> Result<Void, DisplayError>)?,
            stillIdle: (@MainActor @Sendable () -> Bool)? = nil,
            report: @escaping @MainActor (Bool) -> Void = { _ in },
            standby: @MainActor () -> DisplayStandbyCoordinator?
        ) {
            if settings.preventScreenLock {
                // User wants blanking to avoid triggering screen lock
                report(blankWithSettings(settings))
                return
            }
            let coordinator = standby()
            Task {
                if let coordinator {
                    await coordinator.perform(
                        enabled: settings.monitorStandbyEnabled && settings.ddcEnabled, stillIdle: stillIdle,
                        report: report
                    )
                } else {
                    #if DEBUG
                        guard !ScreenshotStage.isActive else {
                            report(true)
                            return
                        }
                    #endif
                    let result: Result<Void, DisplayError> = if let sleepDisplays {
                        await sleepDisplays()
                    } else {
                        await DisplayController.sleepDisplays()
                    }
                    guard case let .failure(error) = result else {
                        report(true)
                        return
                    }
                    report(false)
                    // From the run loop: inside this task the alert would hold up whoever waits for the report.
                    RunLoop.main.perform {
                        MainActor.assumeIsolated { AlertPresenter.showError(error) }
                    }
                }
            }
        }
    #endif

    /// Turns dimming on or off for the Control Center dim toggle.
    ///
    /// Turning it on always blanks the displays, even when "Turn Displays Off" is chosen in
    /// Settings. The toggle shows whether Dimmerly is blanking a display; real display sleep
    /// through `pmset` leaves no such state, so the toggle would snap back off and misreport what
    /// happened. Turning it off wakes every display Dimmerly is blanking, whether blanked globally
    /// or one at a time.
    ///
    /// - Parameters:
    ///   - isDimmed: The state the toggle asked for.
    ///   - settings: Current app settings, used when dimming.
    ///   - blanker: The blanker to wake. Injectable for tests.
    ///   - blank: The dim action. Injectable for tests.
    /// - Returns: `false` only when dimming was asked for and nothing could be blanked. A request
    ///   that finds the state already as asked is a success.
    @MainActor
    @discardableResult
    static func setDimmed(
        _ isDimmed: Bool,
        settings: AppSettings,
        blanker: ScreenBlanker = .shared,
        blank: (AppSettings) -> Bool = { DisplayAction.blankWithSettings($0) }
    ) -> Bool {
        if isDimmed {
            guard !blanker.isBlankingAnyDisplay else { return true }
            return blank(settings)
        } else {
            blanker.dismiss(force: true)
            return true
        }
    }

    /// Configures ScreenBlanker from app settings and triggers blanking. `showsFailure` is as in
    /// `ScreenBlanker.blank(showsFailure:)`.
    @MainActor
    @discardableResult
    static func blankWithSettings(_ settings: AppSettings, showsFailure: Bool = true) -> Bool {
        applyWakePolicy(from: settings, to: .shared)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        ScreenBlanker.shared.useFadeTransition = settings.fadeTransition && !reduceMotion
        return ScreenBlanker.shared.blank(showsFailure: showsFailure)
    }

    /// Hands the blanker the user's wake preferences. Every way of blanking goes through this,
    /// the global action and the per-display buttons alike, so a session wakes the way the
    /// settings say even if no global blank has run since launch.
    @MainActor
    static func applyWakePolicy(from settings: AppSettings, to blanker: ScreenBlanker) {
        blanker.ignoreMouseMovement = settings.ignoreMouseMovement
        blanker.requireEscapeToDismiss = settings.wakesOnlyOnEscape
    }
}

#if !APPSTORE
    /// Controller responsible for putting displays to sleep via the pmset command-line tool.
    ///
    /// This controller is only compiled for direct download builds (not App Store builds),
    /// because the App Sandbox prevents spawning command-line tools like pmset.
    ///
    /// Mechanism:
    /// - Executes `/usr/bin/pmset displaysleepnow` to trigger native display sleep
    /// - This is the same command macOS uses internally for display sleep timers
    /// - Unlike ScreenBlanker (gamma-based), this actually powers down displays
    ///
    /// Advantages over ScreenBlanker:
    /// - Real power savings (displays physically turn off)
    /// - System integration (respects pmset config, triggers sleep sensors)
    /// - No GPU usage (gamma-based blanking keeps GPU active)
    ///
    /// Disadvantages:
    /// - Triggers screen lock on macOS Sonoma+ (security policy change)
    /// - Not available in App Store builds (sandbox restriction)
    enum DisplayController {
        /// Injectable process runner for testing.
        ///
        /// When non-nil, this closure is called instead of spawning pmset. This allows
        /// unit tests to verify sleep logic without actually putting displays to sleep.
        ///
        /// Safety: Marked `nonisolated(unsafe)` because:
        /// - Only mutated during test setup (before concurrent access begins)
        /// - Becomes effectively read-only for the test duration
        /// - Tests run serially, preventing data races
        nonisolated(unsafe) static var processRunner: (@Sendable () async -> Result<Void, DisplayError>)?

        /// Puts all connected displays to sleep using `pmset displaysleepnow`.
        ///
        /// This method:
        /// 1. Verifies pmset exists at /usr/bin/pmset
        /// 2. Spawns pmset process with "displaysleepnow" argument
        /// 3. Waits for it to exit without blocking a thread, for at most `pmsetTimeout`
        /// 4. Returns success/failure based on exit code
        ///
        /// Error cases:
        /// - `.pmsetNotFound`: pmset binary doesn't exist or isn't executable
        /// - `.pmsetFailed(status)`: pmset ran but returned non-zero exit code, or was terminated
        ///   because it timed out or the calling task was cancelled
        /// - `.unknownError(message)`: Process spawn failed (e.g., insufficient permissions)
        ///
        /// - Returns: Result indicating success or specific failure type
        static func sleepDisplays() async -> Result<Void, DisplayError> {
            // Allow tests to intercept without actually sleeping displays
            if let runner = processRunner {
                return await runner()
            }

            let pmsetPath = "/usr/bin/pmset"
            guard FileManager.default.isExecutableFile(atPath: pmsetPath) else {
                return .failure(.pmsetNotFound)
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: pmsetPath)
            process.arguments = ["displaysleepnow"]
            return await run(process, timeout: pmsetTimeout)
        }

        /// How long `pmset` may run before it is terminated. It normally exits at once.
        static let pmsetTimeout = Duration.seconds(10)

        /// Runs `process` and waits for it to exit without blocking a thread. The process is
        /// terminated when `timeout` passes or the calling task is cancelled, which reports
        /// `.pmsetFailed` with the termination status.
        static func run(_ process: Process, timeout: Duration) async -> Result<Void, DisplayError> {
            var timeoutTask: Task<Void, Error>?
            defer { timeoutTask?.cancel() }

            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    process.terminationHandler = { finished in
                        let status = finished.terminationStatus
                        let result: Result<Void, DisplayError> = status == 0
                            ? .success(())
                            : .failure(.pmsetFailed(status: status))
                        continuation.resume(returning: result)
                    }
                    do {
                        try process.run()
                        timeoutTask = Task {
                            try await Task.sleep(for: timeout)
                            if process.isRunning {
                                process.terminate()
                            }
                        }
                        // Cancellation that arrived before launch found nothing to terminate.
                        if Task.isCancelled {
                            process.terminate()
                        }
                    } catch {
                        process.terminationHandler = nil
                        continuation.resume(returning: .failure(.unknownError(error.localizedDescription)))
                    }
                }
            } onCancel: {
                if process.isRunning {
                    process.terminate()
                }
            }
        }
    }
#endif
