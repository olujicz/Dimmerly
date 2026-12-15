//
//  SettingsGeneralTab.swift
//  Dimmerly
//

import AppKit
import SwiftUI

// MARK: - General Tab

/// General settings: launch at login, menu bar icon
struct GeneralSettingsTab: View {
    @Environment(AppSettings.self) var settings
    @Environment(KeyboardShortcutManager.self) var shortcutManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Alert content, kept separate from whether the alert is presented (below) so dismissing
    /// doesn't clear the title/message text while the dismiss animation is still fading out —
    /// only a fresh alert trigger replaces this, never the dismissal itself.
    @State private var launchAtLoginAlert: LaunchAtLoginAlertContent?
    @State private var isLaunchAtLoginAlertPresented = false
    @State private var launchAtLoginStatus = LaunchAtLoginStatus.disabled

    var body: some View {
        Form {
            Section {
                Toggle("Launch at login", isOn: Binding(
                    get: { settings.launchAtLogin },
                    set: { newValue in
                        launchAtLoginAlert = applyLaunchAtLoginChange(
                            requestedValue: newValue,
                            settings: settings,
                            result: LaunchAtLoginManager.setEnabled(newValue)
                        )
                        isLaunchAtLoginAlertPresented = launchAtLoginAlert != nil
                        syncLaunchAtLoginStatus()
                    }
                ))
                .help(Text("Automatically start Dimmerly when you log in"))

                if launchAtLoginStatus == .requiresApproval {
                    LabeledContent {
                        Button("Open Login Items Settings") {
                            LaunchAtLoginManager.openLoginItemsSettings()
                        }
                    } label: {
                        Text("Allow Dimmerly in Login Items in System Settings to finish turning this on.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                menuBarIconPicker
            }

            #if !APPSTORE
                LocalControlSection()
            #endif
        }
        .formStyle(.grouped)
        .alert(
            launchAtLoginAlert?.title ?? "",
            isPresented: $isLaunchAtLoginAlertPresented
        ) {
            // A single dismissive button doesn't need a `.cancel` role.
            Button("OK") {
                isLaunchAtLoginAlertPresented = false
            }
        } message: {
            Text(launchAtLoginAlert?.message ?? "")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Pick up approval granted in System Settings while this tab stayed open.
            syncLaunchAtLoginStatus()
        }
        .onAppear {
            syncLaunchAtLoginStatus()
            #if !APPSTORE
                // Re-check accessibility permission for the direct-distribution shortcuts.
                shortcutManager.hasAccessibilityPermission = KeyboardShortcutManager.checkAccessibilityPermission()
            #endif
        }
    }

    private func syncLaunchAtLoginStatus() {
        launchAtLoginStatus = LaunchAtLoginManager.status
        settings.launchAtLogin = launchAtLoginStatus.isRequested
    }

    // MARK: - Menu Bar Icon Picker

    /// Icon buttons rather than a segmented Picker, which would draw the custom menu bar
    /// asset at segment size and lose the 32 pt preview. The row is exposed as one labelled
    /// group of choices, each saying whether it's the selected one.
    private var menuBarIconPicker: some View {
        LabeledContent("Menu Bar Icon") {
            HStack(spacing: 8) {
                ForEach(MenuBarIconStyle.allCases) { style in
                    let isSelected = settings.menuBarIconRaw == style.rawValue
                    Button {
                        settings.menuBarIcon = style
                    } label: {
                        Group {
                            if let systemImage = style.systemImageName {
                                Image(systemName: systemImage)
                            } else {
                                Image(style.assetName ?? "MenuBarIcon")
                            }
                        }
                        .frame(width: 32, height: 32)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary))
                        )
                        .foregroundStyle(isSelected ? .white : .primary)
                    }
                    .buttonStyle(.plain)
                    .help(style.displayName)
                    .accessibilityLabel(style.displayName)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text("Menu Bar Icon"))
            .animation(
                reduceMotion ? nil : .spring(response: 0.2, dampingFraction: 0.8),
                value: settings.menuBarIconRaw
            )
        }
    }
}

#if !APPSTORE

    // MARK: - Local Control

    /// The Local Control switch, with the address other apps use and a note when the port is taken.
    struct LocalControlSection: View {
        @Environment(AppSettings.self) private var settings
        private let server = LocalControlServer.shared
        private let port = String(LocalControlServer.defaultPort)

        var body: some View {
            @Bindable var settings = settings
            Section {
                Toggle(
                    "Allow apps on this Mac to control display brightness",
                    isOn: $settings.localControlEnabled
                )
                .help(Text("Other apps on this Mac can read and set brightness through Dimmerly"))
                if settings.localControlEnabled, case let .failed(failure) = server.state {
                    Group {
                        if failure == .portInUse {
                            Text("Port \(port) is in use by another app, so Local Control is off.")
                        } else {
                            Text("Local Control couldn’t start.")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            } header: {
                Text("Local Control")
            } footer: {
                Text(
                    // swiftlint:disable:next line_length
                    "Any app on this Mac, under any account, can connect at 127.0.0.1, port \(port). Web pages can’t read or change brightness; other computers can’t connect."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }
#endif
