//
//  DisplayStandbySettings.swift
//  Dimmerly
//

#if !APPSTORE
    import SwiftUI

    struct DisplayStandbySettings: View {
        @Environment(AppSettings.self) private var settings
        private let coordinator: DisplayStandbyCoordinator
        @State private var candidates: [StandbyCandidate] = []
        @State private var testing: StandbyCandidate?
        @State private var pictureCheck: StandbyQualification?
        @State private var showPreparation = false
        @State private var showPictureCheck = false
        @State private var showFailure = false
        @State private var showInterruption = false
        @State private var showStartFailure = false
        @State private var candidatesLoaded = false
        @State private var showInfo = false

        init(coordinator: DisplayStandbyCoordinator = .shared) {
            self.coordinator = coordinator
        }

        var body: some View {
            @Bindable var settings = settings
            let screenChange = NSApplication.didChangeScreenParametersNotification
            let screenChanges = NotificationCenter.default.publisher(for: screenChange)
            Toggle(isOn: $settings.monitorStandbyEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Use monitor standby")
                    Text("Turns monitors off without the “No signal” message.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!settings.ddcEnabled)
            .onChange(of: settings.monitorStandbyEnabled) {
                if !settings.monitorStandbyEnabled {
                    coordinator.interrupt()
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Text(
                    """
                    Turn Displays Off locks your Mac and puts monitors that passed the standby test in standby. \
                    Press any key or click to wake them.
                    """
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    showInfo.toggle()
                } label: {
                    Image(systemName: "questionmark.circle")
                }
                .buttonStyle(.borderless)
                .help("More about monitor standby")
                .accessibilityLabel("More about monitor standby")
                .popover(isPresented: $showInfo, arrowEdge: .bottom) { infoPopover }
            }
            StandbyRecoveryStatus(coordinator: coordinator)
            LabeledContent {
                Menu("Test Standby…") {
                    ForEach(candidates, id: \.id) { candidate in
                        Button(displayName(for: candidate)) {
                            testing = candidate
                            showPreparation = true
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(!settings.ddcEnabled || !coordinator.canEnroll || candidates.isEmpty || showPictureCheck)
            } label: {
                testHint
            }
            .onAppear { refreshCandidates() }
            .onReceive(screenChanges) { _ in refreshCandidates() }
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

        private var infoPopover: some View {
            VStack(alignment: .leading, spacing: 10) {
                Text("Your Mac stays awake while locked, for up to 8 hours.")
                Text("If a connected monitor hasn’t passed Test Standby, Turn Displays Off uses normal display sleep.")
                Text(
                    """
                    Requires an Apple Silicon Mac. With any other display connected, including a built-in one, \
                    Turn Displays Off uses normal display sleep for all displays.
                    """
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text("Supported monitors").fontWeight(.semibold)
                    Text(verbatim: "Philips PHL 276E8V")
                    Text("Monitors reporting as “ANMITE”")
                }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: 300, alignment: .leading)
            .padding()
        }

        @ViewBuilder
        private var testHint: some View {
            if settings.ddcEnabled, candidatesLoaded, coordinator.canEnroll {
                Group {
                    if candidates.isEmpty {
                        Text("No connected monitor can use standby yet.")
                    } else {
                        Text(
                            """
                            If your monitors show “No signal” after Turn Displays Off, choose Test Standby… \
                            for each one. All connected monitors must pass.
                            """
                        )
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }

        /// Looking at this tab must not touch a display driver. Only a test that was started does.
        private func refreshCandidates() {
            candidates = coordinator.operations.candidates()
            candidatesLoaded = true
        }

        private func displayName(for candidate: StandbyCandidate) -> String {
            let key = NSDeviceDescriptionKey("NSScreenNumber")
            return NSScreen.screens.first { ($0.deviceDescription[key] as? NSNumber)?.uint32Value == candidate.id }?
                .localizedName ?? String(localized: "Display \(Int(candidate.id))")
        }

        private func testSelectedDisplay() {
            guard settings.ddcEnabled, let testing else { return }
            // Sleep, session and display events must be able to stop the test from its first write.
            coordinator.startObserving()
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

    /// States that stop Turn Displays Off from using standby, each with a way out. Shown in both
    /// display modes, so choosing Dim only does not hide a monitor that may still be in standby.
    struct StandbyRecoveryStatus: View {
        let coordinator: DisplayStandbyCoordinator
        @State private var showPictureConfirmation = false

        var body: some View {
            if coordinator.needsAttention {
                caption(
                    coordinator.waitingExpired
                        ? Text(
                            """
                            Dimmerly couldn’t confirm that a monitor woke from standby and keeps trying. \
                            Until then, with Sleep & lock selected, Turn Displays Off and the Idle Timer lock your \
                            Mac and then dim the screens. Your Mac stays awake for up to 8 hours. \
                            If the picture is back, \
                            choose Stop Waiting. If not, choose Wake Monitors Now or reconnect the monitor’s \
                            video cable.
                            """
                        )
                        : Text(
                            """
                            A monitor hasn’t confirmed that it woke from standby. If the picture is back, \
                            choose Stop Waiting. If not, choose Wake Monitors Now.
                            """
                        )
                )
                recoveryButtons
            }
            if coordinator.driverStalled {
                caption(
                    Text(
                        """
                        Monitor standby is off because a monitor stopped responding to Dimmerly. \
                        Quit and reopen Dimmerly. If the monitor stays black, reconnect its video cable first. \
                        Until then, brightness changes on your monitors may have to wait.
                        """
                    )
                )
            }
            if coordinator.helperUnavailable, !coordinator.needsAttention {
                caption(
                    Text(
                        """
                        Monitor standby is unavailable because Dimmerly’s helper can’t start. \
                        Turn Displays Off uses normal display sleep. Try reinstalling Dimmerly.
                        """
                    )
                )
                Button("Try Again") { Task { await coordinator.retryRecovery() } }
            }
            if !coordinator.journalAvailable {
                caption(
                    coordinator.needsAttention
                        ? Text("Monitor standby is paused because Dimmerly couldn’t read or save its recovery record.")
                        : Text(
                            """
                            Monitor standby is paused because Dimmerly couldn’t read or save its recovery record. \
                            Turn Displays Off uses normal display sleep.
                            """
                        )
                )
                Button("Try Again") { Task { await coordinator.retryRecovery() } }
                    .disabled(coordinator.isBusy)
            }
        }

        private var recoveryButtons: some View {
            Group {
                HStack {
                    Button("Wake Monitors Now") { Task { await coordinator.retryRecovery() } }
                        .disabled(coordinator.isBusy)
                    Button("Stop Waiting") { showPictureConfirmation = true }
                        .disabled(!coordinator.canConfirmPicture)
                }
                if !coordinator.canConfirmPicture {
                    caption(
                        Text(
                            """
                            Stop Waiting isn’t available yet because a standby command may still reach the monitor. \
                            If this doesn’t change, quit and reopen Dimmerly once the picture is back.
                            """
                        )
                    )
                }
            }
            .alert("Do All Monitors Show a Picture?", isPresented: $showPictureConfirmation) {
                Button("Yes") { coordinator.confirmPictureIsBack() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(
                    """
                    Choose Yes only if you can see the picture on every monitor. \
                    Dimmerly then stops trying to wake them.
                    """
                )
            }
        }

        private func caption(_ text: Text) -> some View {
            text.font(.caption).foregroundStyle(.secondary)
        }
    }
#endif
