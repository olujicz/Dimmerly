//
//  ScreenBlanker.swift
//  Dimmerly
//
//  Blanks displays using gamma output and screen-covering overlay windows.
//

import AppKit
import Observation
import OSLog

private let screenBlankerLogger = Logger(subsystem: "rs.in.olujic.dimmerly", category: "ScreenBlanker")

@MainActor
@Observable
final class ScreenBlanker {
    static let shared = ScreenBlanker()

    /// How far along a global blanking session is, if one is running at all.
    private enum GlobalBlankingPhase: Equatable {
        case none
        /// Fading to black. The set is what the fade targets.
        case fading(Set<CGDirectDisplayID>)
        /// Covered, windows up.
        case blanked(Set<CGDirectDisplayID>)
    }

    /// The whole blanking picture in one value, so the global session, the individually blanked
    /// displays, and the recovery arming can never disagree with one another.
    ///
    /// Global and per-display blanking are tracked side by side rather than as alternatives: a
    /// global blank can start on top of a partial per-display one, and the way out has to restore
    /// both.
    private struct BlankingState: Equatable {
        var global: GlobalBlankingPhase = .none
        /// Displays blanked one at a time, independent of any global session.
        var perDisplayCovered: Set<CGDirectDisplayID> = []
        /// True once every active display is covered per-display and the dismissal monitor is armed.
        var recoveryArmed = false
        /// When each per-display blank started, for the grace period before a click on its
        /// overlay wakes it. Entries outlive their display; blanking again overwrites them.
        var perDisplayBlankedAt: [CGDirectDisplayID: TimeInterval] = [:]

        var isGlobal: Bool {
            switch global {
            case .none: false
            case .fading, .blanked: true
            }
        }

        /// The displays the global session has put windows up for.
        var globalCovered: Set<CGDirectDisplayID> {
            switch global {
            case .none: []
            case let .fading(ids), let .blanked(ids): ids
            }
        }
    }

    private let inputMonitor: BlankingInputMonitoring
    private let windows: BlankingWindowControlling
    private let gamma: DisplayGammaControlling
    private let cursor: CursorVisibilityControlling
    private let clock: BlankingClock
    private let displays: ActiveDisplayProviding
    private let failurePresenter: @MainActor (BlankingInputMonitorError) -> Void
    private let isSessionLocked: @MainActor () -> Bool
    private let gracePeriod: TimeInterval
    private let captureVerificationDelay: Duration

    private var state = BlankingState()
    private var activationTime: TimeInterval = 0
    private var fadeTask: Task<Void, Never>?
    private var isCursorHidden = false
    /// Identifies the running session, so a capture check scheduled for an earlier one cannot
    /// act on a later one.
    private var sessionID = 0
    private var captureVerificationTask: Task<Void, Never>?

    /// True while a global blanking session is active. Per-display blanking deliberately does not
    /// count: it is dismissed differently and does not gate gamma writes the same way.
    var isBlanking: Bool {
        state.isGlobal
    }

    /// The displays blanked individually. A global session can start on top of these, so this is
    /// not necessarily empty while `isBlanking` is true.
    var blankedDisplayIDs: Set<CGDirectDisplayID> {
        state.perDisplayCovered
    }

    /// True while any display is blanked, whether by a global session or one display at a time.
    /// This is what the Control Center dim toggle reports, because it is exactly what
    /// `dismiss(force: true)` undoes.
    var isBlankingAnyDisplay: Bool {
        state.isGlobal || !state.perDisplayCovered.isEmpty
    }

    private var isPerDisplayFullBlanked: Bool {
        state.recoveryArmed
    }

    /// Called once blanking ends, with the displays already handed to `restoreDisplay`. Those
    /// have their output back; the callback only needs to bring back the rest.
    var onDismiss: ((_ restoredDisplayIDs: Set<CGDirectDisplayID>) -> Void)?
    var ignoreMouseMovement = false
    var useFadeTransition = false
    var requireEscapeToDismiss = false

    /// What the sessions follow: the preference, unless this edition cannot offer Escape-only.
    private var wakesOnlyOnEscape: Bool {
        requireEscapeToDismiss && BlankingInputPolicy.supportsEscapeOnly
    }

    var brightnessForDisplay: ((CGDirectDisplayID) -> Double)?
    var warmthForDisplay: ((CGDirectDisplayID) -> Double)?
    var contrastForDisplay: ((CGDirectDisplayID) -> Double)?
    var restoreDisplay: ((CGDirectDisplayID) -> Void)?

    init(
        inputMonitor: BlankingInputMonitoring = SystemBlankingInputMonitor(),
        windows: BlankingWindowControlling = SystemBlankingWindowController(),
        gamma: DisplayGammaControlling = SystemDisplayGammaController(),
        cursor: CursorVisibilityControlling = SystemCursorVisibilityController(),
        clock: BlankingClock = SystemBlankingClock(),
        displays: ActiveDisplayProviding = SystemActiveDisplayProvider(),
        notificationCenter: NotificationCenter = .default,
        gracePeriod: TimeInterval = 0.5,
        captureVerificationDelay: Duration = .milliseconds(500),
        failurePresenter: @escaping @MainActor (BlankingInputMonitorError) -> Void = { error in
            NSApp.activate()
            let alert = NSAlert()
            alert.messageText = NSLocalizedString(
                "Unable to Filter Wake Input",
                comment: "Blanking input error title"
            )
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            if error.settingsURL != nil {
                alert.addButton(withTitle: NSLocalizedString("Open Accessibility Settings", comment: "Open settings"))
                alert.addButton(withTitle: NSLocalizedString("Cancel", comment: "Cancel button"))
            } else {
                alert.addButton(withTitle: NSLocalizedString("OK", comment: "Alert dismiss button"))
            }
            let response = alert.runModal()
            if response == .alertFirstButtonReturn, let settingsURL = error.settingsURL {
                NSWorkspace.shared.open(settingsURL)
            }
        },
        isSessionLocked: @escaping @MainActor () -> Bool = {
            let session = CGSessionCopyCurrentDictionary() as? [String: Any]
            return session?["CGSSessionScreenIsLocked"] as? Bool == true
        }
    ) {
        self.inputMonitor = inputMonitor
        self.windows = windows
        self.gamma = gamma
        self.cursor = cursor
        self.clock = clock
        self.displays = displays
        self.gracePeriod = gracePeriod
        self.captureVerificationDelay = captureVerificationDelay
        self.failurePresenter = failurePresenter
        self.isSessionLocked = isSessionLocked
        windows.onOverlayMouseDown = { [weak self] displayID in
            self?.overlayWasPressed(displayID)
        }

        // AppKit can publish a new display's NSScreen after the CoreGraphics reconfiguration
        // callback has already run. Reconciling again once the screen list changes covers a
        // display that had no screen to put a window on the first time round.
        notificationCenter.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.displayTopologyDidChange()
            }
        }
        notificationCenter.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.appDidResignActive()
            }
        }
    }

    /// Ends a session whose wake input can no longer be captured. In the App Store edition a
    /// local event monitor only sees events while Dimmerly is active, so once another app takes
    /// focus (Command-Tab, a notification, Mission Control) the overlay would stay black with no
    /// way to wake it. A partial per-display session has no input capture to lose.
    func appDidResignActive() {
        guard isCaptureRequired else { return }
        dismiss(force: true)
    }

    /// Wakes one display when its overlay is pressed during partial blanking.
    ///
    /// The dismissal monitor only starts once every active display is covered, so with one display
    /// still on, a press on a dark display's overlay has nothing else to catch it. Once the
    /// monitor is armed (or a global session runs) it owns wake input, grace period included, and
    /// the press is left to it. The same grace period as the other wakes applies, so the click
    /// that blanked the display cannot immediately wake it again. An Escape-only setting (direct
    /// edition) ignores the press, as it did before overlays reported clicks.
    func overlayWasPressed(_ displayID: CGDirectDisplayID) {
        guard !wakesOnlyOnEscape,
              !state.isGlobal,
              !state.recoveryArmed,
              state.perDisplayCovered.contains(displayID),
              clock.now - (state.perDisplayBlankedAt[displayID] ?? activationTime) >= gracePeriod
        else {
            return
        }
        unblankDisplay(displayID)
    }

    /// True while a session whose wake input depends on Dimmerly being the active app with a key
    /// overlay is running.
    private var isCaptureRequired: Bool {
        inputMonitor.requiresActiveApp && (state.isGlobal || state.recoveryArmed)
    }

    /// Gives AppKit a bounded interval to make Dimmerly active with a key overlay after the
    /// session asked for activation. An idle timer or schedule can blank while another app is
    /// frontmost; if activation never succeeds, Dimmerly gets no resign notification and the
    /// wake input would never arrive, so the session ends instead.
    private func scheduleCaptureVerification() {
        captureVerificationTask?.cancel()
        captureVerificationTask = nil
        guard isCaptureRequired else { return }
        let id = sessionID
        captureVerificationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await clock.sleep(for: captureVerificationDelay)
            } catch {
                return
            }
            guard !Task.isCancelled, id == sessionID else { return }
            captureVerificationTask = nil
            verifyCapture()
        }
    }

    /// Promotes an overlay if none is key, then ends the session when input still cannot be
    /// captured.
    private func verifyCapture() {
        guard isCaptureRequired else { return }
        windows.promoteKeyOverlayIfNeeded()
        guard !windows.hasInputCapture else { return }
        dismiss(force: true)
    }

    /// Runs after a topology change has been applied: a removed overlay may have held the key
    /// status, or AppKit may already have cleared it. The first check after the session starts
    /// still owns activation, so this leaves the verdict to it.
    private func reconcileCapture() {
        guard isCaptureRequired else { return }
        windows.promoteKeyOverlayIfNeeded()
        guard captureVerificationTask == nil else { return }
        verifyCapture()
    }

    private func endCaptureVerification() {
        sessionID += 1
        captureVerificationTask?.cancel()
        captureVerificationTask = nil
    }

    /// Starts a global blanking session.
    ///
    /// - Parameter showsFailure: Whether an input monitor that can't start, as without Accessibility
    ///   permission, is explained in an alert. The alert holds the caller up until it is closed, so it
    ///   must be off behind the lock screen, where nobody can close it.
    /// - Returns: `true` when the displays are blanked afterwards, including when they already
    ///   were. `false` when nothing was blanked: no display could be covered, the input monitor
    ///   could not start, or an overlay window could not be shown.
    @discardableResult
    func blank(showsFailure: Bool = true) -> Bool {
        guard !isBlanking, !isPerDisplayFullBlanked else { return true }
        // A display AppKit has no screen for yet cannot get a window. It is left for the screen
        // parameters change that covers it later. If no display can be covered at all, there is
        // nothing to blank, and swallowing input behind no visible overlay would only look like
        // a frozen Mac, so no session starts.
        let displayIDs = displays.activeDisplayIDs.filter { displays.hasScreen(for: $0) }
        guard !displayIDs.isEmpty else { return false }

        do {
            try startDismissMonitoring(action: { [weak self] in self?.dismiss() })
        } catch {
            if showsFailure {
                failurePresenter(error as? BlankingInputMonitorError ?? .unavailable)
            }
            return false
        }

        sessionID += 1
        activationTime = clock.now
        let displaySet = Set(displayIDs)
        state.global = useFadeTransition ? .fading(displaySet) : .blanked(displaySet)
        hideCursorIfNeeded()

        if useFadeTransition {
            fadeToBlack(displayIDs)
        } else {
            coverAfterBlankStarts()
        }
        // A window that cannot be shown ends the session again before this returns.
        return isBlanking
    }

    /// Puts the windows up once a global session has started or its fade has finished, covering
    /// whichever active displays have a screen by now.
    private func coverAfterBlankStarts() {
        guard let covered = coverDisplaysWithScreens(Set(displays.activeDisplayIDs), alreadyCovered: []) else {
            return
        }
        windows.beginBlankingSession()
        state.global = .blanked(covered)
        scheduleCaptureVerification()
    }

    func dismiss(force: Bool = false) {
        if state.isGlobal {
            guard force || clock.now - activationTime >= gracePeriod else { return }
            restoreAllAndFinish()
            return
        }

        // Per-display blanking never sets `isBlanking`; a fully covered session only arms recovery.
        // A forced wake must still clear a partial or fully-covered per-display session.
        guard force, !state.perDisplayCovered.isEmpty else { return }
        // Unblank before calling out: with optional chaining, a nil `onDismiss` would skip
        // evaluating its argument and leave every display blanked.
        let restoredDisplayIDs = forceUnblankAllDisplays()
        onDismiss?(restoredDisplayIDs)
    }

    func blankDisplay(_ displayID: CGDirectDisplayID) {
        guard !state.isGlobal,
              !state.perDisplayCovered.contains(displayID),
              displays.activeDisplayIDs.contains(displayID),
              displays.hasScreen(for: displayID),
              windows.showWindow(for: displayID, showsEscapeHint: false)
        else {
            return
        }

        gamma.blank(displayID)
        state.perDisplayCovered.insert(displayID)
        state.perDisplayBlankedAt[displayID] = clock.now

        updatePerDisplayRecovery(for: displays.activeDisplayIDs)
    }

    func unblankDisplay(_ displayID: CGDirectDisplayID) {
        guard state.perDisplayCovered.contains(displayID) else { return }

        stopPerDisplayRecovery()
        restore(displayID)
        windows.removeWindow(for: displayID)
        state.perDisplayCovered.remove(displayID)
        updatePerDisplayWakeHints()
    }

    func isDisplayBlanked(_ displayID: CGDirectDisplayID) -> Bool {
        state.perDisplayCovered.contains(displayID)
    }

    /// Reconciles blanking state after CoreGraphics reports a display topology change.
    ///
    /// A visible display can disappear while another display remains covered. In that case the
    /// remaining covered set may now include every active display and must become recoverable.
    /// Global blanking also needs to remove disconnected windows and cover newly-arrived displays
    /// while the session is still active. A display AppKit has no screen for yet is left for a
    /// later pass; this also runs when the screen parameters change.
    func displayTopologyDidChange() {
        guard state.isGlobal || !state.perDisplayCovered.isEmpty || state.recoveryArmed else { return }
        let activeDisplayIDs = Set(displays.activeDisplayIDs)

        if state.isGlobal {
            reconcileGlobalBlanking(for: activeDisplayIDs)
        } else {
            reconcilePerDisplayBlanking(for: activeDisplayIDs)
        }
        reconcileCapture()
    }

    private func reconcileGlobalBlanking(for activeDisplayIDs: Set<CGDirectDisplayID>) {
        for displayID in state.globalCovered.subtracting(activeDisplayIDs) {
            windows.removeWindow(for: displayID)
        }

        guard !activeDisplayIDs.isEmpty else {
            restoreAllAndFinish()
            return
        }

        switch state.global {
        case .fading:
            // The fade task owns a snapshot of the old topology. Finish the transition
            // synchronously so a newly-arrived display cannot remain visible during it.
            fadeTask?.cancel()
            fadeTask = nil
            coverAfterBlankStarts()
        case let .blanked(currentlyBlanked):
            guard let covered = coverDisplaysWithScreens(
                activeDisplayIDs,
                alreadyCovered: currentlyBlanked.intersection(activeDisplayIDs)
            ) else { return }
            state.global = .blanked(covered)
        case .none:
            break
        }
    }

    private func reconcilePerDisplayBlanking(for activeDisplayIDs: Set<CGDirectDisplayID>) {
        let disconnectedDisplayIDs = state.perDisplayCovered.subtracting(activeDisplayIDs)
        for displayID in disconnectedDisplayIDs {
            windows.removeWindow(for: displayID)
        }
        state.perDisplayCovered.subtract(disconnectedDisplayIDs)
        updatePerDisplayRecovery(for: Array(activeDisplayIDs))
    }

    private func updatePerDisplayRecovery(for activeDisplayIDs: [CGDirectDisplayID]) {
        if Self.shouldEnablePerDisplayRecovery(
            blankedDisplayIDs: state.perDisplayCovered,
            activeDisplayIDs: activeDisplayIDs
        ) {
            if !state.recoveryArmed {
                startPerDisplayRecovery()
            }
        } else {
            stopPerDisplayRecovery()
        }
        updatePerDisplayWakeHints()
    }

    private func updatePerDisplayWakeHints() {
        #if !APPSTORE
            let hint: BlankingOverlayWakeHint? = switch (state.recoveryArmed, wakesOnlyOnEscape) {
            case (true, true): .escape
            case (false, false): .click
            default: nil
            }
            for displayID in state.perDisplayCovered.sorted() {
                windows.setWakeHint(hint, for: displayID)
            }
        #endif
    }

    /// Puts windows up for the active displays not yet covered, returning the new covered set.
    ///
    /// A display without an NSScreen cannot get a window yet; it stays out of the covered set so
    /// a later reconcile picks it up. Only a window that fails for a display AppKit does know about
    /// ends the session (returning nil). That is not an input-filtering failure, so the displays
    /// waking is the only feedback rather than the input-filtering alert.
    private func coverDisplaysWithScreens(
        _ activeDisplayIDs: Set<CGDirectDisplayID>,
        alreadyCovered: Set<CGDirectDisplayID>
    ) -> Set<CGDirectDisplayID>? {
        let readyDisplayIDs = activeDisplayIDs
            .subtracting(alreadyCovered)
            .filter { displays.hasScreen(for: $0) }
        guard showWindowsAndBlank(readyDisplayIDs.sorted()) else {
            restoreAllAndFinish()
            return nil
        }
        return alreadyCovered.union(readyDisplayIDs)
    }

    /// How a display dimmed from the menu can be woken, mirroring the sessions' behavior: a click
    /// reaches it only in partial coverage without Escape only (`overlayWasPressed`), and the
    /// keyboard monitor, which honors Escape only, runs only once every display is covered.
    enum DimWakeInstruction: Equatable {
        /// Click the display now; any key once every display is black.
        case clickOrAnyKey
        /// Escape only with other displays still on: restore it from the menu; Esc once all are black.
        case restoreFromMenuThenEscape
        /// Escape only and this display is the last one on: Esc.
        case escape
    }

    static func dimWakeInstruction(wakesOnlyOnEscape: Bool, completesCoverage: Bool) -> DimWakeInstruction {
        guard wakesOnlyOnEscape else { return .clickOrAnyKey }
        return completesCoverage ? .escape : .restoreFromMenuThenEscape
    }

    static func shouldEnablePerDisplayRecovery(
        blankedDisplayIDs: Set<CGDirectDisplayID>,
        activeDisplayIDs: [CGDirectDisplayID]
    ) -> Bool {
        !activeDisplayIDs.isEmpty && activeDisplayIDs.allSatisfy { blankedDisplayIDs.contains($0) }
    }

    private func startDismissMonitoring(action: @escaping @MainActor () -> Void) throws {
        let policy = BlankingInputPolicy.forSession(
            requireEscape: requireEscapeToDismiss,
            ignorePointerMovement: ignoreMouseMovement
        )

        try inputMonitor.start(
            policy: policy,
            onWake: action,
            onSuppressedInput: { [weak self] in self?.windows.revealWakeHint() },
            onFailure: { [weak self] error in
                self?.handleMonitorFailure(error)
            }
        )
    }

    private func handleMonitorFailure(_ error: BlankingInputMonitorError) {
        if isBlanking {
            restoreAllAndFinish()
        } else if isPerDisplayFullBlanked {
            forceUnblankAllDisplays()
        }
        reportFailure(error)
    }

    /// Explains an input monitor failure in an alert, or only logs it behind the lock screen,
    /// where nobody could close the alert.
    private func reportFailure(_ error: BlankingInputMonitorError) {
        guard !isSessionLocked() else {
            screenBlankerLogger.error("Blanking ended while locked: \(error.localizedDescription, privacy: .public)")
            return
        }
        failurePresenter(error)
    }

    private func showWindowsAndBlank(_ displayIDs: [CGDirectDisplayID]) -> Bool {
        for displayID in displayIDs {
            guard windows.showWindow(
                for: displayID,
                showsEscapeHint: wakesOnlyOnEscape
            ) else {
                return false
            }
            gamma.blank(displayID)
        }
        return true
    }

    private func fadeToBlack(_ displayIDs: [CGDirectDisplayID]) {
        fadeTask?.cancel()
        // Capture the visible output before scheduling the fade. Preset and warmth transitions
        // may keep advancing their model values while blanking owns gamma.
        let startingGamma = displayIDs.map { displayID in
            (
                displayID: displayID,
                brightness: brightnessForDisplay?(displayID) ?? 1,
                warmth: warmthForDisplay?(displayID) ?? 0,
                contrast: contrastForDisplay?(displayID) ?? ExternalDisplay.neutralContrast
            )
        }
        fadeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let steps = 30
            let stepDelay = Duration.milliseconds(500 / steps)

            for step in 1 ... steps {
                guard !Task.isCancelled else { return }
                let progress = Double(step) / Double(steps)

                for start in startingGamma {
                    gamma.apply(
                        brightness: start.brightness * (1 - progress),
                        warmth: start.warmth,
                        contrast: start.contrast,
                        to: start.displayID
                    )
                }

                do {
                    try await clock.sleep(for: stepDelay)
                } catch {
                    return
                }
            }

            guard !Task.isCancelled, state.isGlobal else { return }
            fadeTask = nil
            coverAfterBlankStarts()
        }
    }

    private func restoreAllAndFinish() {
        guard state.isGlobal else { return }
        endCaptureVerification()
        fadeTask?.cancel()
        fadeTask = nil
        inputMonitor.stop()

        // A global session can sit on top of displays that were already blanked individually,
        // so both sets have to be restored. This runs before the state is cleared: `restore`
        // calls out to `restoreDisplay`, which reads `isBlanking` to decide how to re-apply.
        let idsToRestore = Set(displays.activeDisplayIDs).union(state.perDisplayCovered)
        for displayID in idsToRestore.sorted() {
            restore(displayID)
        }
        let restoredDisplayIDs = fullyRestoredDisplayIDs(idsToRestore)

        windows.removeAllWindows()
        windows.endBlankingSession()
        unhideCursorIfNeeded()
        state = BlankingState()
        onDismiss?(restoredDisplayIDs)
    }

    private func unblankAllDisplays() {
        guard state.recoveryArmed, clock.now - activationTime >= gracePeriod else { return }

        let restoredDisplayIDs = forceUnblankAllDisplays()
        onDismiss?(restoredDisplayIDs)
    }

    /// Returns the displays handed to `restoreDisplay`.
    @discardableResult
    private func forceUnblankAllDisplays() -> Set<CGDirectDisplayID> {
        // Only a session that was actually armed has a window session and hidden cursor to undo;
        // a partial per-display session has neither. This cannot delegate to
        // `stopPerDisplayRecovery()`, which would end the window session before the windows come
        // down rather than after.
        let hadArmedSession = state.recoveryArmed
        if hadArmedSession {
            endCaptureVerification()
            inputMonitor.stop()
        }
        let restoredDisplayIDs = fullyRestoredDisplayIDs(state.perDisplayCovered)
        for displayID in state.perDisplayCovered.sorted() {
            restore(displayID)
            windows.removeWindow(for: displayID)
        }
        if hadArmedSession {
            windows.endBlankingSession()
            unhideCursorIfNeeded()
        }
        state = BlankingState()
        return restoredDisplayIDs
    }

    /// Mirror of `stopPerDisplayRecovery()`. Arms the dismissal monitor once every active display
    /// is covered, tearing the whole session down if the monitor cannot start.
    private func startPerDisplayRecovery() {
        do {
            try startDismissMonitoring(action: { [weak self] in self?.unblankAllDisplays() })
        } catch {
            forceUnblankAllDisplays()
            reportFailure(error as? BlankingInputMonitorError ?? .unavailable)
            return
        }

        state.recoveryArmed = true
        sessionID += 1
        activationTime = clock.now
        windows.beginBlankingSession()
        hideCursorIfNeeded()
        scheduleCaptureVerification()
    }

    private func stopPerDisplayRecovery() {
        guard state.recoveryArmed else { return }
        endCaptureVerification()
        inputMonitor.stop()
        windows.endBlankingSession()
        unhideCursorIfNeeded()
        state.recoveryArmed = false
    }

    /// The displays `restore` hands to `restoreDisplay`, which brings back their full output.
    /// Without it, restoring only resets gamma, so `onDismiss` must still re-apply everything.
    private func fullyRestoredDisplayIDs(_ displayIDs: Set<CGDirectDisplayID>) -> Set<CGDirectDisplayID> {
        restoreDisplay == nil ? [] : displayIDs
    }

    private func restore(_ displayID: CGDirectDisplayID) {
        if let restoreDisplay {
            restoreDisplay(displayID)
        } else if brightnessForDisplay != nil || warmthForDisplay != nil || contrastForDisplay != nil {
            gamma.apply(
                brightness: brightnessForDisplay?(displayID) ?? 1,
                warmth: warmthForDisplay?(displayID) ?? 0,
                contrast: contrastForDisplay?(displayID) ?? ExternalDisplay.neutralContrast,
                to: displayID
            )
        } else {
            gamma.restore(displayID)
        }
    }

    private func hideCursorIfNeeded() {
        guard !isCursorHidden else { return }
        cursor.hide()
        isCursorHidden = true
    }

    private func unhideCursorIfNeeded() {
        guard isCursorHidden else { return }
        cursor.unhide()
        isCursorHidden = false
    }
}
