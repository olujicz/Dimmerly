//
//  DisplayStandbySettings.swift
//  Dimmerly
//

#if !APPSTORE
    import SwiftUI

    struct DisplayStandbySettings: View {
        @Environment(AppSettings.self) private var settings
        private let coordinator = DisplayStandbyCoordinator.shared
        @State private var targets: [StandbyTarget] = []
        @State private var testing: StandbyTarget?
        @State private var pictureCheck: StandbyQualification?
        @State private var showPreparation = false
        @State private var showPictureCheck = false
        @State private var showFailure = false
        @State private var showInterruption = false
        @State private var showStartFailure = false

        var body: some View {
            @Bindable var settings = settings
            let screenChange = NSApplication.didChangeScreenParametersNotification
            let screenChanges = NotificationCenter.default.publisher(for: screenChange)
            Toggle("Use monitor standby", isOn: $settings.monitorStandbyEnabled)
                .disabled(!settings.ddcEnabled)
                .onChange(of: settings.monitorStandbyEnabled) {
                    if !settings.monitorStandbyEnabled {
                        coordinator.interrupt()
                    }
                }
            Text(
                """
                Turn Displays Off locks your Mac and puts monitors that passed the standby test in standby \
                without cutting their signal. \
                Press any key or click to wake them. Your Mac stays awake while locked, for up to 8 hours.
                """
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            Text("If a connected monitor hasn’t passed Test Standby, Turn Displays Off uses normal display sleep.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Menu("Test Standby…") {
                ForEach(targets, id: \.id) { target in
                    Button(displayName(for: target)) {
                        testing = target
                        showPreparation = true
                    }
                }
            }
            .disabled(!settings.ddcEnabled || coordinator.blocksSleep || targets.isEmpty || showPictureCheck)
            .task { await refreshTargets() }
            .onReceive(screenChanges) { _ in
                Task { await refreshTargets() }
            }
            .onChange(of: coordinator.isBusy) {
                if !coordinator.isBusy {
                    Task { await refreshTargets() }
                }
            }
            .alert("Test Standby", isPresented: $showPreparation) {
                Button("Cancel", role: .cancel) {}
                Button("Start Test") { testSelectedDisplay() }
            } message: {
                Text(
                    """
                    Before testing, make sure you can restore the picture by reconnecting the monitor’s video cable \
                    or unplugging the monitor from power and plugging it back in. \
                    The test locks your Mac, puts the monitor in standby for 8 seconds, then wakes it.
                    """
                )
            }
            .alert("Did the Picture Come Back?", isPresented: $showPictureCheck) {
                Button("Yes") { savePictureCheck(passed: true) }
                Button("No", role: .cancel) { savePictureCheck(passed: false) }
            } message: {
                Text(
                    #"""
                    Choose Yes only if the monitor went dark without a "No signal" message, \#
                    then showed the lock screen again.
                    """#
                )
            }
            .alert("Standby Test Failed", isPresented: $showFailure) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(
                    """
                    If the picture is still black, reconnect the video cable \
                    or unplug the monitor from power and plug it back in.
                    """
                )
            }
            .alert("Standby Test Stopped", isPresented: $showInterruption) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("A key press or click was detected. Try again without touching the keyboard or mouse.")
            }
            .alert("Couldn’t Start Standby Test", isPresented: $showStartFailure) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Try again.")
            }
        }

        private func refreshTargets() async {
            targets = await coordinator.enrollmentTargets()
        }

        private func displayName(for target: StandbyTarget) -> String {
            let key = NSDeviceDescriptionKey("NSScreenNumber")
            return NSScreen.screens.first { ($0.deviceDescription[key] as? NSNumber)?.uint32Value == target.id }?
                .localizedName ?? String(localized: "Display \(Int(target.id))")
        }

        private func testSelectedDisplay() {
            guard settings.ddcEnabled, let testing else { return }
            Task {
                switch await coordinator.enroll(testing) {
                case let .passed(qualification):
                    pictureCheck = qualification
                    showPictureCheck = true
                case .interrupted:
                    showInterruption = true
                case .couldNotStart:
                    showStartFailure = true
                case .failed:
                    showFailure = true
                }
            }
        }

        private func savePictureCheck(passed: Bool) {
            guard let pictureCheck else { return }
            coordinator.recordPicture(pictureCheck, passed: passed)
            self.pictureCheck = nil
        }
    }
#endif
