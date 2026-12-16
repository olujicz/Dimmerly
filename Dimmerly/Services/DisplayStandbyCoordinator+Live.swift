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

        /// The shared coordinator while monitor standby is being desk-tested, otherwise `nil`.
        ///
        /// Every caller outside the coordinator goes through this, so that a build without the
        /// desk-test flag (every Release build) never creates the coordinator: it reads or moves
        /// no wake journal, holds no DDC controls, starts no helper and observes nothing.
        static var ifEnabled: DisplayStandbyCoordinator? {
            resolve(enabled: DisplayStandbySystem.deskTesting) { shared }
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
            let key = "dimmerlyStandbyQualifications"
            let qualifications = defaults.data(forKey: key).flatMap {
                try? JSONDecoder().decode(Set<StandbyQualification>.self, from: $0)
            } ?? []
            return DisplayStandbyCoordinator(
                operations: .init(
                    targets: {
                        guard DisplayStandbySystem.deskTesting else { return nil }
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
                    readLegacyShape: DisplayStandbySystem.useLegacyRead,
                    bootSession: StandbyJournal.bootSession,
                    displayLayout: DisplayStandbySystem.displayLayout
                ),
                pending: pendingOnLaunch(journal: journal),
                qualifications: qualifications,
                saveQualifications: { defaults.set(try? JSONEncoder().encode($0), forKey: key) }
            )
        }

        private static func pendingOnLaunch(journal: URL) -> [StandbyRecord]? {
            #if DEBUG
                if ScreenshotStage.isActive {
                    return []
                }
            #endif
            return StandbyJournal.loadForApp(from: journal)
        }
    }
#endif
