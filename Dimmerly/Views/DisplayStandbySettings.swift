//
//  DisplayStandbySettings.swift
//  Dimmerly
//

#if !APPSTORE
    import SwiftUI

    struct DisplayStandbySettings: View {
        @Environment(AppSettings.self) private var settings
        @State private var coordinator = DisplayStandbyCoordinator.shared
        @State private var targets: [StandbyTarget] = []
        @State private var testing: StandbyTarget?
        @State private var pictureCheck: StandbyQualification?
        @State private var showPreparation = false
        @State private var showPictureCheck = false
        @State private var showFailure = false

        var body: some View {
            @Bindable var settings = settings
            let screenChange = NSApplication.didChangeScreenParametersNotification
            let screenChanges = NotificationCenter.default.publisher(for: screenChange)
            Toggle("Use monitor standby when available", isOn: $settings.monitorStandbyEnabled)
                .onChange(of: settings.monitorStandbyEnabled) {
                    if !settings.monitorStandbyEnabled { coordinator.interrupt() }
                }
            Text("Locks your Mac immediately and keeps the video signal active. Press any key or click to wake.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("If any display is unqualified, macOS puts all displays to sleep.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Menu("Test standby") {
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
                if !coordinator.isBusy { Task { await refreshTargets() } }
            }
            .alert("Test standby", isPresented: $showPreparation) {
                Button("Cancel", role: .cancel) {}
                Button("I verified physical recovery") { testSelectedDisplay() }
            } message: {
                Text(
                    """
                    First verify that reconnecting the video cable or cycling power at the wall restores the picture. \
                    The test locks your Mac and wakes the monitor after 8 seconds.
                    """
                )
            }
            .alert("Did the picture come back?", isPresented: $showPictureCheck) {
                Button("Yes, without a signal warning") { savePictureCheck(passed: true) }
                Button("No", role: .cancel) { savePictureCheck(passed: false) }
            } message: {
                Text(
                    "Confirm only if the monitor went dark without a signal warning and showed the lock screen on wake."
                )
            }
            .alert("Standby test failed", isPresented: $showFailure) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("If the picture is still black, reconnect the video cable or cycle power at the wall.")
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
                pictureCheck = await coordinator.enroll(testing)
                showPictureCheck = pictureCheck != nil
                showFailure = pictureCheck == nil
            }
        }

        private func savePictureCheck(passed: Bool) {
            guard let pictureCheck else { return }
            coordinator.recordPicture(pictureCheck, passed: passed)
            self.pictureCheck = nil
            showFailure = !passed
        }
    }
#endif
