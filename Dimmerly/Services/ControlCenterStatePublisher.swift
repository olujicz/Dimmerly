//
//  ControlCenterStatePublisher.swift
//  Dimmerly
//
//  Publishes app state for the Control Center toggles and applies their commands.
//

import Foundation
import WidgetKit

/// Shares the state the Control Center toggles show, and asks the system to redraw them.
///
/// Control values are read by the widget extension, which cannot see the app's managers. The app
/// writes each value to the app-group suite as it changes, then reloads the controls of that kind
/// so Control Center asks its value provider again.
@MainActor
struct ControlCenterStatePublisher {
    #if DEBUG
        /// Screenshot runs (`DIMMERLY_SCREENSHOT`) publish nowhere, so a staged Auto Warmth or dim
        /// change can't reach the real app-group suite or redraw the user's controls.
        static let live = ScreenshotStage.isActive
            ? ControlCenterStatePublisher(defaults: nil, reloadControls: { _ in }, reloadTimelines: {})
            : ControlCenterStatePublisher()
    #else
        static let live = ControlCenterStatePublisher()
    #endif

    let defaults: UserDefaults?
    let reloadControls: (String) -> Void
    let reloadTimelines: () -> Void

    init(
        defaults: UserDefaults? = SharedConstants.sharedDefaults,
        reloadControls: @escaping (String) -> Void = { ControlCenterStatePublisher.reloadSystemControls(ofKind: $0) },
        reloadTimelines: @escaping () -> Void = { WidgetCenter.shared.reloadAllTimelines() }
    ) {
        self.defaults = defaults
        self.reloadControls = reloadControls
        self.reloadTimelines = reloadTimelines
    }

    /// Publishes what the dim button does, so the widgets and the Control Center button can say
    /// "Dim Displays" or "Turn Displays Off" to match. Redraws them only when the mode changed.
    func publishDisplayOffMode(_ mode: DisplayOffMode) {
        guard SharedConstants.publishDisplayOffMode(mode, in: defaults) else { return }
        reloadControls(SharedConstants.dimControlKind)
        reloadTimelines()
    }

    /// Publishes whether any display is blanked. Commands can also reload an unchanged value
    /// to reset Control Center's optimistic toggle state.
    func publishDimState(_ isDimming: Bool, forceReload: Bool = false) {
        publish(
            isDimming,
            forKey: SharedConstants.controlDimStateKey,
            kind: SharedConstants.dimToggleControlKind,
            forceReload: forceReload
        )
    }

    /// Publishes whether Auto Warmth is on. Reloads the Auto Warmth toggle only when the value changed.
    func publishAutoWarmthState(_ isEnabled: Bool) {
        publish(
            isEnabled,
            forKey: SharedConstants.controlAutoWarmthStateKey,
            kind: SharedConstants.autoWarmthControlKind
        )
    }

    /// Redraws the dim toggle after a command, even if the state did not change.
    ///
    /// Control Center flips a toggle as soon as it is tapped. When the action leaves nothing to
    /// report, such as real display sleep through `pmset`, the toggle has to be told to read the
    /// published value again or it would keep showing the state it guessed.
    func refreshDimToggle() {
        reloadControls(SharedConstants.dimToggleControlKind)
    }

    /// Redraws the Auto Warmth toggle after a command, even if the setting did not change.
    func refreshAutoWarmthToggle() {
        reloadControls(SharedConstants.autoWarmthControlKind)
    }

    /// Redraws configured preset controls after presets were renamed, reordered, or deleted.
    func refreshPresetControls() {
        reloadControls(SharedConstants.presetControlKind)
    }

    private func publish(_ isOn: Bool, forKey key: String, kind: String, forceReload: Bool = false) {
        let didChange = SharedConstants.publishControlState(isOn, forKey: key, in: defaults)
        guard didChange || forceReload else { return }
        reloadControls(kind)
    }

    static func reloadSystemControls(ofKind kind: String) {
        #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                ControlCenter.shared.reloadControls(ofKind: kind)
            }
        #endif
    }
}

@MainActor
extension WidgetActionCommand {
    /// Runs a widget or Control Center command inside the app process.
    ///
    /// `report` gets false when the command could not be done: a preset that was deleted after the
    /// widget or control was set up, an ID that is not a preset ID at all, or a request to dim or turn
    /// off the displays that left them on. Only turning them off answers after this returns. A dim request
    /// that finds the displays already dimmed succeeded. The state is published either way, so
    /// the toggle shows what really happened.
    func performInApp(
        settings: AppSettings = .shared,
        presetManager: PresetManager = .shared,
        report: @escaping @MainActor (Bool) -> Void
    ) {
        switch self {
        case .dimDisplays:
            DisplayAction.performSleep(settings: settings, report: report)
        case let .applyPreset(presetID):
            guard let uuid = UUID(uuidString: presetID), let preset = presetManager.preset(withID: uuid) else {
                report(false)
                return
            }
            presetManager.applyPreset(preset, to: BrightnessManager.shared, animated: true)
            report(true)
        case let .setDimming(value):
            report(handleWidgetDimStateCommand(value, settings: settings))
        case let .setAutoWarmth(value):
            handleWidgetAutoWarmthCommand(value, settings: settings)
            report(true)
        }
    }

    /// Runs the command for an intent the app performs itself, throwing the error the extension
    /// would show for the same failure.
    func performForIntent(settings: AppSettings = .shared) async throws {
        let succeeded = await withCheckedContinuation { result in
            performInApp(settings: settings, report: { result.resume(returning: $0) })
        }
        guard succeeded else { throw WidgetActionExecution.failure(for: self) }
    }
}

/// Applies the Control Center dim toggle's requested state.
/// Publishes actual blanking state before reloading, even when the action leaves it unchanged.
/// Returns whether the request was met: `false` only when dimming was asked for and failed.
@MainActor
@discardableResult
func handleWidgetDimStateCommand(
    _ isDimmed: Bool,
    settings: AppSettings,
    setDimmed: (Bool, AppSettings) -> Bool = { DisplayAction.setDimmed($0, settings: $1) },
    isBlankingAnyDisplay: () -> Bool = { ScreenBlanker.shared.isBlankingAnyDisplay },
    publisher: ControlCenterStatePublisher = .live
) -> Bool {
    let succeeded = setDimmed(isDimmed, settings)
    publisher.publishDimState(isBlankingAnyDisplay(), forceReload: true)
    return succeeded
}

/// Applies the Control Center Auto Warmth toggle's requested state.
///
/// Only the setting changes here. The scene's `.onChange` on `autoColorTempEnabled` starts or
/// stops the colour temperature manager, exactly as it does when the setting is changed in the
/// menu bar panel. The state is published straight away so the toggle does not wait for the
/// next view update to read it.
@MainActor
func handleWidgetAutoWarmthCommand(
    _ isEnabled: Bool,
    settings: AppSettings,
    publisher: ControlCenterStatePublisher = .live
) {
    settings.autoColorTempEnabled = isEnabled
    publisher.publishAutoWarmthState(settings.autoColorTempEnabled)
    publisher.refreshAutoWarmthToggle()
}
