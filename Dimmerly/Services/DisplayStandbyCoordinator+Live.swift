//
//  DisplayStandbyCoordinator+Live.swift
//  Dimmerly
//

#if !APPSTORE
    import AppKit
    import CoreGraphics

    @MainActor
    extension DisplayStandbyCoordinator {
        static let shared = live()

        static let qualificationsKey = "dimmerlyStandbyQualifications"

        /// Whether this Mac has ever used monitor standby: a monitor passed Test Standby, or a wake
        /// journal exists (a test or a session started, or one needs recovery).
        ///
        /// Until then the standby coordinator does not exist: no journal is read or moved, no DDC
        /// control is held, no helper starts and nothing is observed, so Turn Displays Off, the Idle
        /// Timer and brightness behave as in 1.5.1. The Settings test creates the journal before
        /// its first monitor write, and from then on this is true.
        static func hasUsedStandby(
            defaults: UserDefaults = .standard, journal: URL = StandbyJournal.url
        ) -> Bool {
            let qualified = defaults.data(forKey: qualificationsKey).flatMap {
                try? JSONDecoder().decode(Set<StandbyQualification>.self, from: $0)
            }?.isEmpty == false
            return qualified || FileManager.default.fileExists(atPath: journal.path)
        }

        /// The shared coordinator once this Mac has used monitor standby, otherwise `nil`.
        ///
        /// Every caller outside Settings goes through this. It also starts the workspace observers
        /// the first time, so a monitor that passed its test during this run is covered at once.
        static var ifEnabled: DisplayStandbyCoordinator? {
            let enabled = DisplayStandbySystem.isAvailable && hasUsedStandby()
            guard let coordinator = resolve(enabled: enabled, make: { shared }) else { return nil }
            coordinator.startObserving()
            return coordinator
        }

        /// Calls `make` only when `enabled`. Separate from `ifEnabled` so tests can check the off state.
        static func resolve(
            enabled: Bool, make: () -> DisplayStandbyCoordinator
        ) -> DisplayStandbyCoordinator? {
            enabled ? make() : nil
        }

        func observeWorkspace() -> WorkspaceWakeMonitor {
            _ = ScreenSleepState.shared
            let workspace = NSWorkspace.shared.notificationCenter
            for name in [
                NSWorkspace.willSleepNotification,
                NSWorkspace.sessionDidResignActiveNotification,
                NSWorkspace.willPowerOffNotification,
            ] {
                workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handleSleepOrSessionLoss() }
                }
            }
            let displaysDidSleep = NSWorkspace.screensDidSleepNotification
            workspace.addObserver(forName: displaysDidSleep, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleDisplaysDidSleep() }
            }
            let wake = WorkspaceWakeMonitor(delay: StandbyPolicy.workspaceWakeDelay) { [weak self] in
                Task { await self?.recoverPending() }
            }
            wake.start()
            NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in await self?.recoverPending() }
            }
            let activated = NSWorkspace.sessionDidBecomeActiveNotification
            workspace.addObserver(forName: activated, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.recoverPending() }
            }
            return wake
        }

        static func live(journal: URL = StandbyJournal.url) -> DisplayStandbyCoordinator {
            let hardware = HardwareBrightnessManager.shared
            let defaults = UserDefaults.standard
            let key = qualificationsKey
            let qualifications = defaults.data(forKey: key).flatMap {
                try? JSONDecoder().decode(Set<StandbyQualification>.self, from: $0)
            } ?? []
            return DisplayStandbyCoordinator(
                operations: .init(
                    targets: {
                        guard DisplayStandbySystem.isAvailable else { return nil }
                        return await hardware.performStandbyIO { DDCController.standbyTargets() }
                    },
                    read: { target in
                        await hardware.performStandbyIO { DDCController.standbyRead(target) }
                    },
                    standby: { target, topology, baseline, permission in
                        await hardware.performStandbyIO {
                            DDCController.standbyOff(
                                target, topology: topology, baseline: baseline, permission: permission
                            )
                        }
                    },
                    wake: { record in
                        await hardware.performStandbyIO { DDCController.standbyWake(record) }
                    },
                    targetIsActive: { CGDisplayIsActive($0.id) != 0 },
                    canAgeRecovery: DisplayStandbySystem.canAgeRecovery,
                    recoverQuarantinedJournal: {
                        await hardware.performStandbyIO { DDCController.recoverQuarantinedStandby() }
                    },
                    assertDisplaySleep: DisplayStandbySystem.holdDisplaySleep,
                    confirmLock: DisplayStandbySystem.confirmLock,
                    isLocked: DisplayStandbySystem.isLocked,
                    keysReleased: DisplayStandbySystem.keysReleased,
                    input: { DisplayStandbySystem.input() },
                    startHelper: StandbyHelper.start,
                    persist: { try StandbyJournal.write($0) },
                    holdDDC: { hardware.setStandbyDDCHold($0) },
                    native: {
                        #if DEBUG
                            guard !ScreenshotStage.isActive else { return }
                        #endif
                        if case let .failure(error) = await DisplayController.sleepDisplays() {
                            AlertPresenter.showError(error)
                        }
                    },
                    showPendingWakeAlert: { AlertPresenter.showError(.standbyWakeUnverified) },
                    bootSession: StandbyJournal.bootSession,
                    displayLayout: DisplayStandbySystem.displayLayout
                ),
                pending: pendingOnLaunch(journal: journal),
                qualifications: qualifications,
                saveQualifications: { defaults.set(try? JSONEncoder().encode($0), forKey: key) }
            )
        }

        private static func pendingOnLaunch(journal: URL) -> [StandbyRecord]? {
            guard DisplayStandbySystem.isAvailable || journal != StandbyJournal.url else { return [] }
            return StandbyJournal.loadForApp(from: journal)
        }
    }
#endif
