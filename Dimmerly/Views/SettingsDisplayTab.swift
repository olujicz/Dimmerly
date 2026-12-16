//
//  SettingsDisplayTab.swift
//  Dimmerly
//

import AppKit
import SwiftUI

// MARK: - Displays Tab

/// Display-related settings: dimming mode, idle timer, color temperature, hardware control
struct DisplaySettingsTab: View {
    @Environment(AppSettings.self) var settings
    @Environment(BrightnessManager.self) var brightnessManager
    @Environment(ColorTemperatureManager.self) var colorTempManager
    #if !APPSTORE
        @Environment(HardwareBrightnessManager.self) var hardwareManager
        /// Counts display changes: whether follow mode can be used depends on what is connected.
        @State private var displayChanges = 0

        private var canFollow: Bool {
            _ = displayChanges
            return settings.followStandbyEligible && DisplayStandbyCoordinator.canFollow
        }
    #endif

    var body: some View {
        Form {
            dimmingSection

            idleTimerSection

            colorTemperatureSection

            #if !APPSTORE
                hardwareControlSection

                if showsHiDPISection {
                    HiDPISettingsSection()
                }
            #endif
        }
        .formStyle(.grouped)
    }

    /// The HiDPI section lists the real displays and override files, so staged screenshot
    /// runs leave it out.
    private var showsHiDPISection: Bool {
        #if DEBUG
            !ScreenshotStage.isActive
        #else
            true
        #endif
    }

    // MARK: - Dimming

    private var dimmingSection: some View {
        @Bindable var settings = settings
        return Section {
            #if APPSTORE
                Text("Dims screens without putting displays to sleep. Your session stays unlocked.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            #else
                Picker("Turn Displays Off", selection: Binding(
                    get: { settings.preventScreenLock ? 1 : 0 },
                    set: { settings.preventScreenLock = $0 == 1 }
                )) {
                    Text("Sleep & lock").tag(0)
                    Text("Dim only").tag(1)
                }
                .pickerStyle(.radioGroup)
                .help("Choose between sleeping displays or dimming them")

                if !settings.preventScreenLock {
                    Text(
                        """
                        Turns off all displays and locks your Mac, just like closing the lid. \
                        To control how quickly your password is required, \
                        adjust your Lock Screen settings.
                        """
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    ExternalLinkButton(
                        Text("Open Lock Screen Settings"),
                        url: URL(string: "x-apple.systempreferences:com.apple.Lock-Screen-Settings.extension"),
                        help: Text("Open macOS Lock Screen settings")
                    )
                    .font(.caption)

                    DisplayStandbySettings()
                } else {
                    Text("Dims screens without putting displays to sleep. Your session stays unlocked.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    StandbyRecoveryStatus(coordinator: .shared)
                }
            #endif

            #if APPSTORE
                let showDimOptions = true
            #else
                let showDimOptions = settings.preventScreenLock
            #endif

            if showDimOptions {
                Toggle("Fade transition", isOn: $settings.fadeTransition)
                    .help(Text("Gradually dims displays instead of turning them off instantly"))

                #if !APPSTORE
                    Picker("Wake Displays", selection: $settings.requireEscapeToDismiss) {
                        Text("Any input").tag(false)
                        Text("Escape key only").tag(true)
                    }
                    .pickerStyle(.radioGroup)
                    .help("Choose how to wake displays after dimming")
                #endif

                #if APPSTORE
                    Text(
                        """
                        Dimmerly captures standard keyboard and pointer input while its overlays are active. \
                        macOS system shortcuts and media keys may still be handled by the system.
                        """
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                #endif

                if !settings.wakesOnlyOnEscape {
                    Toggle("Ignore mouse movement", isOn: $settings.ignoreMouseMovement)
                        .help(
                            Text(
                                """
                                Only wake the screen on keyboard input, a mouse click or scrolling, \
                                not mouse movement
                                """
                            )
                        )
                }
            }
        } header: {
            Label("Dimming", systemImage: "moon.fill")
        }
    }

    // MARK: - Idle Timer

    private var idleTimerSection: some View {
        @Bindable var settings = settings
        return Section {
            #if APPSTORE
                let turnsOff = false
            #else
                let turnsOff = !settings.preventScreenLock
            #endif
            Toggle(isOn: $settings.idleTimerEnabled) {
                turnsOff ? Text("Turn off displays after inactivity") : Text("Auto-dim after inactivity")
            }
            .help(
                turnsOff
                    ? Text("Automatically turn off displays after a period of inactivity")
                    : Text("Automatically dim displays after a period of inactivity")
            )

            #if !APPSTORE
                let followsDisplaySleep = settings.followsDisplaySleepNow && canFollow
                if settings.idleTimerEnabled, turnsOff {
                    Toggle("Follow the macOS display sleep timer", isOn: $settings.idleTimerFollowsDisplaySleep)
                        .disabled(!canFollow && !settings.idleTimerFollowsDisplaySleep)
                        .onReceive(
                            NotificationCenter.default.publisher(
                                for: NSApplication.didChangeScreenParametersNotification
                            )
                        ) { _ in displayChanges += 1 }
                    if !canFollow {
                        Text(
                            """
                            Available when monitor standby is on and every connected monitor has passed Test Standby. \
                            Until then, the set time applies.
                            """
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    } else if settings.idleTimerFollowsDisplaySleep {
                        Text(
                            """
                            Instead of waiting a set time, starts monitor standby a few seconds before \
                            macOS would turn the displays off. Only monitors that passed Test Standby are used. \
                            Otherwise macOS keeps its own timeout.
                            """
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                if settings.idleTimerEnabled, !followsDisplaySleep, turnsOff,
                   settings.monitorStandbyEnabled, settings.ddcEnabled
                {
                    Text(
                        """
                        When every connected monitor has passed Test Standby, this also locks your Mac and uses \
                        standby, like Turn Displays Off. Otherwise it uses normal display sleep.
                        """
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            #else
                let followsDisplaySleep = false
            #endif

            if settings.idleTimerEnabled, !followsDisplaySleep {
                Stepper(value: $settings.idleTimerMinutes, in: 1 ... 60) {
                    // The catalog's plural variations pick "minute" or "minutes" per language.
                    Text(
                        String.localizedStringWithFormat(
                            NSLocalizedString(
                                "%d minutes",
                                comment: "Idle timer stepper label: number of minutes"
                            ),
                            settings.idleTimerMinutes
                        )
                    )
                }

                Text(
                    String.localizedStringWithFormat(
                        turnsOff
                            ? NSLocalizedString(
                                "Displays will turn off automatically after %d minutes of inactivity.",
                                comment: "Idle timer description when the action is Sleep & lock"
                            )
                            : NSLocalizedString(
                                "Displays will dim automatically after %d minutes of inactivity.",
                                comment: "Idle timer description"
                            ),
                        settings.idleTimerMinutes
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        } header: {
            Label("Idle Timer", systemImage: "timer")
        }
    }

    // MARK: - Color Temperature

    private var colorTemperatureSection: some View {
        @Bindable var settings = settings
        return Section {
            Toggle("Automatic color temperature", isOn: $settings.autoColorTempEnabled)
                .help("Adjust warmth automatically based on sunrise and sunset")

            if settings.autoColorTempEnabled {
                LocationPickerRow()

                TemperatureSliderRow(
                    label: "Day",
                    accessibilityLabel: "Day color temperature",
                    temperature: $settings.dayTemperature,
                    range: 2700 ... 6500
                )

                TemperatureSliderRow(
                    label: "Night",
                    accessibilityLabel: "Night color temperature",
                    temperature: $settings.nightTemperature,
                    range: 1900 ... 4500
                )

                Stepper(value: $settings.colorTempTransitionMinutes, in: 10 ... 120, step: 10) {
                    Text(
                        String(
                            format: NSLocalizedString(
                                "Transition: %d minutes",
                                comment: "Color temperature transition duration stepper label"
                            ),
                            settings.colorTempTransitionMinutes
                        )
                    )
                }

                Text("Adjusts gradually during sunrise and sunset.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Label("Color Temperature", systemImage: "thermometer.sun")
        }
    }

    // MARK: - Hardware Control (DDC/CI)

    #if !APPSTORE
        private var hardwareControlSection: some View {
            @Bindable var settings = settings
            return Section {
                Toggle("Use hardware controls when available", isOn: $settings.ddcEnabled)
                    // The toggle flips the setting at once; enabling or disabling the
                    // hardware manager follows asynchronously. A change the user has
                    // already reverted is skipped, so the setting is never written back
                    // to a stale value (which would fire this handler again).
                    .onChange(of: settings.ddcEnabled) { _, isEnabled in
                        Task {
                            guard settings.ddcEnabled == isEnabled else { return }
                            if !isEnabled {
                                DisplayStandbyCoordinator.ifEnabled?.interrupt()
                            }
                            await applyDDCEnabledChange(
                                isEnabled,
                                settings: settings,
                                hardwareManager: hardwareManager
                            )
                        }
                    }
                    .help(
                        """
                        Uses native brightness or DDC/CI to control compatible external displays directly. \
                        Unsupported displays continue using software brightness.
                        """
                    )

                if settings.ddcEnabled {
                    Toggle("Experimental native brightness", isOn: Binding(
                        get: { settings.experimentalNativeBrightnessEnabled },
                        set: { newValue in
                            applyExperimentalNativeBrightnessChange(
                                newValue,
                                settings: settings,
                                hardwareManager: hardwareManager,
                                brightnessManager: brightnessManager
                            )
                        }
                    ))
                    .help(
                        """
                        Tries native brightness control for compatible external Apple and LG displays. \
                        Support varies by model; software brightness remains the fallback.
                        """
                    )

                    Text(
                        """
                        Experimental and unverified across display models. If native control fails, \
                        Dimmerly falls back to software brightness.
                        """
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    let hardwareControlModesAvailable = isDDCControlModeAvailable(
                        .hardware,
                        hardwareManager: hardwareManager,
                        supportsNativeBacklight: brightnessManager.displays.contains {
                            brightnessManager.supportsNativeBacklight(for: $0.id)
                        }
                    )

                    // Keep the picker reachable while opted in, since native support is only
                    // discovered in hardware mode.
                    if hardwareControlModesAvailable || settings.experimentalNativeBrightnessEnabled {
                        Picker("Brightness Control", selection: $settings.ddcControlMode) {
                            ForEach(DDCControlMode.allCases) { mode in
                                Text(mode.displayName)
                                    .tag(mode)
                            }
                        }
                        .pickerStyle(.radioGroup)
                        .help("Choose how Dimmerly controls display brightness")
                        .onChange(of: settings.ddcControlMode) {
                            applyDDCRuntimeSettings(settings: settings, hardwareManager: hardwareManager)
                            brightnessManager.refreshDisplays()
                            if settings.ddcEnabled {
                                hardwareManager.probeAllDisplays(force: true)
                            }
                        }

                        Text(settings.ddcControlMode.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        DisclosureGroup("Advanced") {
                            ddcAdvancedStepperRow(
                                String(
                                    format: NSLocalizedString(
                                        "Poll every %d seconds",
                                        comment: "DDC polling interval stepper label"
                                    ),
                                    settings.ddcPollingInterval
                                )
                            ) {
                                Stepper("", value: $settings.ddcPollingInterval, in: 1 ... 30)
                                    .labelsHidden()
                                    .controlSize(.small)
                                    .accessibilityLabel("DDC polling interval")
                                    .accessibilityValue("\(settings.ddcPollingInterval) seconds")
                                    .help("How often to read hardware values from the monitor")
                                    .onChange(of: settings.ddcPollingInterval) {
                                        applyDDCRuntimeSettings(settings: settings, hardwareManager: hardwareManager)
                                        if settings.ddcEnabled {
                                            hardwareManager.startPolling()
                                        }
                                    }
                            }

                            ddcAdvancedStepperRow(
                                String(
                                    format: NSLocalizedString(
                                        "Write delay: %d ms",
                                        comment: "DDC write delay stepper label"
                                    ),
                                    settings.ddcWriteDelay
                                )
                            ) {
                                Stepper("", value: $settings.ddcWriteDelay, in: 20 ... 200, step: 10)
                                    .labelsHidden()
                                    .controlSize(.small)
                                    .accessibilityLabel("DDC write delay")
                                    .accessibilityValue("\(settings.ddcWriteDelay) milliseconds")
                                    .help("Minimum delay between DDC writes (increase if monitor is unresponsive)")
                                    .onChange(of: settings.ddcWriteDelay) {
                                        applyDDCRuntimeSettings(settings: settings, hardwareManager: hardwareManager)
                                    }
                            }
                        }
                    } else {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Hardware brightness isn’t available")
                                    .fontWeight(.medium)

                                Text(
                                    """
                                    Dimmerly is using software brightness for your external displays. \
                                    Other supported monitor controls remain available. Hardware brightness \
                                    will be used when a compatible display is connected.
                                    """
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                        // No tinted box: a translucent orange fill loses contrast on the grouped
                        // form background, and the orange warning icon already marks the row.
                        .accessibilityElement(children: .combine)
                    }

                    // Per-display native brightness and DDC status.
                    let nativeDisplays = brightnessManager.displays.filter {
                        brightnessManager.supportsNativeBacklight(for: $0.id)
                    }
                    if !hardwareManager.capabilities.isEmpty || !nativeDisplays.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Display compatibility")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            ForEach(nativeDisplays) { display in
                                HStack(spacing: 6) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                    Text(display.name)
                                    Spacer()
                                    Text("Native hardware brightness")
                                        .foregroundStyle(.secondary)
                                }
                                .font(.caption)
                                .accessibilityElement(children: .combine)
                            }
                            ForEach(hardwareManager.capabilities.keys.sorted(), id: \.self) { displayID in
                                if !nativeDisplays.contains(where: { $0.id == displayID }),
                                   let cap = hardwareManager.capabilities[displayID]
                                {
                                    ddcDisplayStatusRow(displayID: displayID, capability: cap)
                                }
                            }
                        }
                    }
                }
            } header: {
                Label("Hardware Control", systemImage: "cable.connector.horizontal")
            }
        }

        private func ddcAdvancedStepperRow(
            _ label: String,
            @ViewBuilder control: () -> some View
        ) -> some View {
            HStack(alignment: .center, spacing: 8) {
                Text(label)
                    .lineLimit(1)
                    .layoutPriority(1)

                control()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        private func ddcDisplayStatusRow(
            displayID: CGDirectDisplayID,
            capability: HardwareDisplayCapability
        ) -> some View {
            let displayName = brightnessManager.displays.first(where: { $0.id == displayID })?.name
                ?? String(
                    localized: "Display \(Int(displayID))",
                    comment: "Fallback name for a display without a known name; the number is its display ID"
                )
            let statusText = ddcDisplayStatusText(for: capability)
            let supportsHardwareBrightness = capability.supportsDDC && capability.supportsBrightness

            return HStack(spacing: 6) {
                Image(systemName: ddcDisplayStatusSymbolName(for: capability))
                    .foregroundStyle(supportsHardwareBrightness ? Color.green : Color.secondary)
                    .font(.caption)

                Text(displayName)
                    .font(.caption)

                Spacer()

                Text(statusText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                "\(displayName), \(ddcDisplayAccessibilityStatus(for: capability))"
            )
        }
    #endif
}

private struct TemperatureSliderRow: View {
    let label: LocalizedStringKey
    let accessibilityLabel: LocalizedStringKey
    @Binding var temperature: Int
    let range: ClosedRange<Double>

    var body: some View {
        LabeledContent(label) {
            HStack(spacing: 4) {
                Text("Warm")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(width: 34, alignment: .trailing)
                    .accessibilityHidden(true)
                Slider(
                    value: Binding(
                        get: { Double(temperature) },
                        set: { temperature = Int($0) }
                    ),
                    in: range,
                    step: 100
                )
                .accessibilityLabel(accessibilityLabel)
                .accessibilityValue(GammaMath.formattedKelvin(Double(temperature), spelledOut: true))
                Text("Cool")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(verbatim: GammaMath.formattedKelvin(Double(temperature)))
                    .monospacedDigit()
                    .frame(width: 50, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        }
    }
}
