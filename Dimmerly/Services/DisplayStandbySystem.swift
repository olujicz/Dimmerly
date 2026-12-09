//
//  DisplayStandbySystem.swift
//  Dimmerly
//

#if !APPSTORE
    import AppKit
    import ApplicationServices
    import IOKit.pwr_mgt
    import OSLog
    import Synchronization

    enum DisplayStandbySystem {
        private static let logger = Logger(subsystem: "rs.in.olujic.dimmerly", category: "DisplayStandby")

        #if DEBUG
            static let deskTesting = ProcessInfo.processInfo.environment["DIMMERLY_STANDBY_DESK_TEST"] == "1"
                && !ScreenshotStage.isActive
            static let useLegacyRead = ProcessInfo.processInfo.environment["DIMMERLY_STANDBY_LEGACY_READ"] == "1"
        #else
            static let deskTesting = false
            static let useLegacyRead = false
        #endif

        static func isLocked() -> Bool {
            let session = CGSessionCopyCurrentDictionary() as? [String: Any]
            return session?["CGSSessionScreenIsLocked"] as? Bool == true
                && session?["kCGSSessionOnConsoleKey"] as? Bool == true
        }

        @MainActor
        static func canAgeRecovery() -> Bool {
            guard !ScreenSleepState.shared.isAsleep, StandbyJournal.consoleSessionID != nil else { return false }
            var count: UInt32 = 0
            return CGGetActiveDisplayList(0, nil, &count) == .success && count > 0
        }

        static func input(
            uptime: Double = ProcessInfo.processInfo.systemUptime,
            secondsSinceEvent: (CGEventSourceStateID, CGEventType) -> Double = CGEventSource.secondsSinceLastEventType
        ) -> [Double]? {
            // Read only timestamps. Pointer motion and scroll deliberately do not wake standby.
            let groups: [[CGEventType]] = [
                [.keyDown, .keyUp], [.flagsChanged], [.leftMouseDown], [.rightMouseDown], [.otherMouseDown],
            ]
            var timestamps: [Double] = []
            for group in groups {
                let ages = group.flatMap { event in
                    [CGEventSourceStateID.hidSystemState, .combinedSessionState].map { secondsSinceEvent($0, event) }
                }.filter { $0.isFinite && $0 >= 0 }
                guard let age = ages.min() else { return nil }
                timestamps.append(uptime - age)
            }
            return timestamps
        }

        static func keysReleased() -> Bool {
            let modifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]
            return CGEventSource.flagsState(.hidSystemState).isDisjoint(with: modifiers)
                && (0 ..< 128).allSatisfy { !CGEventSource.keyState(.hidSystemState, key: CGKeyCode($0)) }
        }

        static func holdDisplaySleep() -> StandbyDisplayPower? {
            var assertion = IOPMAssertionID(0)
            let result = IOPMAssertionCreateWithDescription(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                "Dimmerly monitor standby" as CFString, nil, nil, nil, 8 * 3600,
                kIOPMAssertionTimeoutActionRelease as CFString, &assertion
            )
            guard result == kIOReturnSuccess else { return nil }
            var activity = IOPMAssertionID(0)
            return StandbyDisplayPower(
                declareUserActivity: {
                    let status = IOPMAssertionDeclareUserActivity(
                        "Dimmerly monitor standby wake" as CFString, kIOPMUserActiveLocal, &activity
                    )
                    if status == kIOReturnSuccess {
                        logger.notice("Declared local user activity for monitor standby wake")
                    } else {
                        logger.error("Could not declare local user activity for monitor standby wake: \(status)")
                    }
                },
                release: {
                    if activity != 0 { IOPMAssertionRelease(activity) }
                    IOPMAssertionRelease(assertion)
                    logger.notice("Released monitor standby display-sleep assertion")
                }
            )
        }

        private typealias Lock = @convention(c) () -> Int32

        private static let lockImmediately: Lock? = {
            let framework = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
            guard let handle = dlopen(framework, RTLD_LAZY),
                  let symbol = dlsym(handle, "SACLockScreenImmediate")
            else { return nil }
            return unsafeBitCast(symbol, to: Lock.self)
        }()

        @MainActor
        static func confirmLock() async -> Bool {
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(2)
            let signal = LockSignal()
            let notifications = DistributedNotificationCenter.default()
            notifications.addObserver(
                signal, selector: #selector(LockSignal.screenLocked),
                name: Notification.Name("com.apple.screenIsLocked"), object: nil,
                suspensionBehavior: .deliverImmediately
            )
            defer { notifications.removeObserver(signal) }

            #if DEBUG
                let override = ProcessInfo.processInfo.environment["DIMMERLY_STANDBY_LOCK_TEST"]
                if deskTesting, override == "timeout" {
                    try? await clock.sleep(until: deadline)
                    return false
                }
                let useChord = deskTesting && override == "chord"
            #else
                let useChord = false
            #endif
            guard !isLocked() else { return false }
            let result = Mutex<Int32?>(nil)
            let request = Task.detached {
                guard clock.now < deadline, !Task.isCancelled else { return }
                let status = useChord ? -1 : (lockImmediately?() ?? -1)
                result.withLock { $0 = status }
            }
            defer { request.cancel() }
            var attemptedChord = false
            while clock.now < deadline, !Task.isCancelled {
                if signal.didLock, isLocked() {
                    logger.notice("Confirmed the console session is locked")
                    return true
                }
                if !attemptedChord, let status = result.withLock({ $0 }), status != 0 {
                    attemptedChord = true
                    if !isLocked(), !postLockChord() { return false }
                }
                try? await Task.sleep(for: .milliseconds(40))
            }
            return false
        }

        private final class LockSignal: NSObject {
            private let received = Mutex(false)

            var didLock: Bool { received.withLock { $0 } }

            @objc func screenLocked(_: Notification) { received.withLock { $0 = true } }
        }

        private static func postLockChord() -> Bool {
            #if DEBUG
                // This desk-only chord uses the ANSI Q position. On other mappings,
                // missing lock confirmation falls back to native display sleep.
                guard deskTesting, AXIsProcessTrusted(), let source = CGEventSource(stateID: .privateState),
                      let down = CGEvent(keyboardEventSource: source, virtualKey: 12, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: 12, keyDown: false)
                else { return false }
                down.flags = [.maskControl, .maskCommand]
                up.flags = down.flags
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
                return true
            #else
                return false
            #endif
        }
    }

    @MainActor
    extension DisplayStandbyCoordinator {
        static let shared = live()

        func startObserving() {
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
            let wake = WorkspaceWakeMonitor(delay: .milliseconds(400)) { [weak self] in
                Task { await self?.recoverPending() }
            }
            wake.start()
            wakeMonitor = wake
            NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in await self?.recoverPending() }
            }
            let activated = NSWorkspace.sessionDidBecomeActiveNotification
            workspace.addObserver(forName: activated, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.recoverPending() }
            }
        }

        private static func live() -> DisplayStandbyCoordinator {
            let hardware = HardwareBrightnessManager.shared
            let defaults = UserDefaults.standard
            let key = "dimmerlyStandbyQualifications"
            let qualifications = defaults.data(forKey: key).flatMap {
                try? JSONDecoder().decode(Set<StandbyQualification>.self, from: $0)
            } ?? []
            return DisplayStandbyCoordinator(
                operations: .init(
                    targets: {
                        #if arch(arm64)
                            guard DisplayStandbySystem.deskTesting else { return nil }
                            return await hardware.performStandbyIO { DDCController.standbyTargets() }
                        #else
                            return nil
                        #endif
                    },
                    read: { target in
                        #if arch(arm64)
                            await hardware.performStandbyIO { DDCController.standbyRead(target) }
                        #else
                            nil
                        #endif
                    },
                    standby: { target, topology, baseline, permission in
                        #if arch(arm64)
                            await hardware.performStandbyIO {
                                DDCController.standbyOff(
                                    target, topology: topology, baseline: baseline, permission: permission
                                )
                            }
                        #else
                            .aborted
                        #endif
                    },
                    wake: { record in
                        #if arch(arm64)
                            await hardware.performStandbyIO { DDCController.standbyWake(record) }
                        #else
                            .unverified
                        #endif
                    },
                    targetIsActive: { CGDisplayIsActive($0.id) != 0 },
                    canAgeRecovery: DisplayStandbySystem.canAgeRecovery,
                    recoverQuarantinedJournal: {
                        #if arch(arm64)
                            await hardware.performStandbyIO { DDCController.recoverQuarantinedStandby() }
                        #endif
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
                    readLegacyShape: DisplayStandbySystem.useLegacyRead,
                    bootSession: StandbyJournal.bootSession
                ),
                pending: pendingOnLaunch(),
                qualifications: qualifications,
                saveQualifications: { defaults.set(try? JSONEncoder().encode($0), forKey: key) }
            )
        }

        private static func pendingOnLaunch() -> [StandbyRecord]? {
            #if DEBUG
                if ScreenshotStage.isActive { return [] }
            #endif
            return StandbyJournal.loadForApp()
        }
    }
#endif
