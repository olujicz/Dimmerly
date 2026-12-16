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

        /// Set once this run observes the system for standby. From then on the coordinator stays in charge,
        /// even if its journal could not be saved.
        static var inUse = false

        static let qualificationsKey = "dimmerlyStandbyQualifications"

        /// Whether this Mac has used monitor standby: a monitor passed Test Standby with the shipped
        /// read, or a wake journal still asks for recovery (records pending, or damaged). An empty or
        /// missing journal asks for nothing. A helper relaunch after a crash also counts.
        ///
        /// Until then the standby coordinator does not exist: no journal is read or moved, no DDC
        /// control is held, no helper starts and nothing is observed, so Turn Displays Off, the Idle
        /// Timer and brightness behave as in 1.5.1. The Settings test creates the journal before
        /// its first monitor write, and from then on this is true.
        static func hasUsedStandby(
            defaults: UserDefaults = .standard, journal: URL = StandbyJournal.url
        ) -> Bool {
            let qualified = savedQualifications(in: defaults).isEmpty == false
            return qualified || StandbyJournal.needsRecovery(at: journal)
        }

        /// Qualifications that used the shipped read. Older or unmarked ones need a fresh Test Standby.
        static func savedQualifications(in defaults: UserDefaults) -> Set<StandbyQualification> {
            let saved = defaults.data(forKey: qualificationsKey).flatMap {
                try? JSONDecoder().decode(Set<StandbyQualification>.self, from: $0)
            } ?? []
            return saved.filter(\.isCurrent)
        }

        /// The shared coordinator once this Mac has used monitor standby, otherwise `nil`.
        ///
        /// Every caller outside Settings goes through this. It also starts the workspace observers
        /// the first time, so a monitor that passed its test during this run is covered at once.
        static var ifEnabled: DisplayStandbyCoordinator? {
            let enabled = DisplayStandbySystem.isAvailable
                && (inUse || hasUsedStandby() || DisplayStandbySystem.relaunchRecords != nil)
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
                    MainActor.assumeIsolated { self?.interrupt() }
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

        /// Takes in what the crash helper knows when it finds the app already running.
        static func observeHelper() {
            guard DisplayStandbySystem.isAvailable else { return }
            DistributedNotificationCenter.default().addObserver(
                forName: StandbyJournal.recoveryNotification, object: nil, queue: .main
            ) { notification in
                guard let records = (notification.object as? String).flatMap(StandbyRelaunch.decode) else { return }
                MainActor.assumeIsolated {
                    shared.startObserving()
                    shared.adopt(records)
                }
            }
        }

        static func live(journal: URL = StandbyJournal.url) -> DisplayStandbyCoordinator {
            let hardware = HardwareBrightnessManager.shared
            let bus = hardware.standbyBus
            let defaults = UserDefaults.standard
            let key = qualificationsKey
            let qualifications = savedQualifications(in: defaults)
            let saved = savedState(journal: journal, used: !qualifications.isEmpty)
            return DisplayStandbyCoordinator(
                operations: .init(
                    targets: {
                        guard DisplayStandbySystem.isAvailable else { return nil }
                        return await bus.run(.displays) { _ in DDCController.standbyTargets() } ?? nil
                    },
                    read: { target in
                        await bus.run(.monitor(target.route)) { DDCController.standbyRead(target, ticket: $0) } ?? nil
                    },
                    standby: { target, topology, baseline, permission, late in
                        let ticket = StandbyIOTicket()
                        let result = await bus.run(.monitor(target.route), ticket: ticket, lateStandby: late) {
                            DDCController.standbyOff(
                                target, topology: topology, baseline: baseline, permission: permission, ticket: $0
                            )
                        }
                        // The ticket knows whether a call that ran out of time had sent its write.
                        return result ?? (ticket.sentStandby ? .readback(nil) : .aborted)
                    },
                    wake: { record in
                        await bus.run(.monitor(record.route)) { DDCController.standbyWake(record, ticket: $0) }
                            ?? .unverified()
                    },
                    wakeAll: {
                        await bus.run(.displays) { DDCController.wakeReferenceMonitors($0) }
                    },
                    cancelIO: { bus.cancelAll() },
                    targetIsActive: { CGDisplayIsActive($0.id) != 0 },
                    helperAvailable: StandbyHelper.isInstalled,
                    assertDisplaySleep: DisplayStandbySystem.holdDisplaySleep,
                    confirmLock: DisplayStandbySystem.confirmLock,
                    isLocked: DisplayStandbySystem.isLocked,
                    keysReleased: DisplayStandbySystem.keysReleased,
                    input: { DisplayStandbySystem.input() },
                    startHelper: StandbyHelper.start,
                    persist: { try StandbyJournal.write($0, to: journal) },
                    holdDDC: { hardware.setStandbyDDCHold($0) },
                    native: {
                        #if DEBUG
                            guard !ScreenshotStage.isActive else { return }
                        #endif
                        if case let .failure(error) = await DisplayController.sleepDisplays() {
                            AlertPresenter.showError(error)
                        }
                    },
                    dim: { DisplayAction.blankWithSettings(.shared) },
                    showPendingWakeAlert: showPendingWakeAlert,
                    bootSession: StandbyJournal.bootSession,
                    displayLayout: DisplayStandbySystem.displayLayout
                ),
                unresolved: saved.unresolved,
                journalAvailable: saved.available,
                qualifications: qualifications,
                saveQualifications: { defaults.set(try? JSONEncoder().encode($0), forKey: key) }
            )
        }

        private static func savedState(
            journal: URL, used: Bool
        ) -> (unresolved: StandbyUnresolved, available: Bool) {
            guard DisplayStandbySystem.isAvailable || journal != StandbyJournal.url else { return (.init(), true) }
            return StandbyJournal.loadForApp(
                from: journal, used: used, helper: DisplayStandbySystem.relaunchRecords
            )
        }

        private static var isShowingAlert = false

        /// Shown from the run loop, not from the caller's task: an alert that runs inside a main-actor
        /// task stops every other one, and with them the wake retries, until it is closed.
        private static func showPendingWakeAlert() {
            guard !isShowingAlert else { return }
            isShowingAlert = true
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    AlertPresenter.showError(.standbyWakeUnverified)
                    isShowingAlert = false
                }
            }
        }
    }
#endif
