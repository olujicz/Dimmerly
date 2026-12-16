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
            /// Debug builds only: lets a desk session force the lock timeout or the lock chord.
            /// A Release build has no such hook, whatever its environment holds.
            static let testHooks = ProcessInfo.processInfo.environment["DIMMERLY_STANDBY_DESK_TEST"] == "1"
                && !ScreenshotStage.isActive
        #else
            static let testHooks = false
        #endif

        /// Whether the standby machinery may run in this process at all. A unit-test host never
        /// locks the Mac, writes to a monitor or reads the real wake journal, and Debug screenshot
        /// runs show staged windows only. Tests that need the machinery inject their own coordinator.
        static let isAvailable: Bool = {
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
                return false
            }
            #if DEBUG
                return !ScreenshotStage.isActive
            #else
                return true
            #endif
        }()

        static func isLocked() -> Bool {
            let session = CGSessionCopyCurrentDictionary() as? [String: Any]
            return session?["CGSSessionScreenIsLocked"] as? Bool == true
                && session?["kCGSSessionOnConsoleKey"] as? Bool == true
        }

        static func input(
            uptime: Double = ProcessInfo.processInfo.systemUptime,
            secondsSinceEvent: (CGEventSourceStateID, CGEventType) -> Double = CGEventSource.secondsSinceLastEventType
        ) -> [Double]? {
            // Read only timestamps. Pointer motion and scroll deliberately do not wake standby.
            // The combined session also covers input delivered through remote control at the lock screen.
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

        @MainActor private static var holdID: IOPMAssertionID?

        /// Standby's own display-sleep hold while macOS still honors it. The Idle Timer must not mistake
        /// it for a video or presentation.
        @MainActor static var activeHoldID: UInt32? {
            holdID.flatMap { IOPMAssertionCopyProperties($0)?.takeRetainedValue() == nil ? nil : $0 }
        }

        @MainActor
        static func holdDisplaySleep() -> StandbyDisplayPower? {
            var assertion = IOPMAssertionID(0)
            let result = IOPMAssertionCreateWithDescription(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                "Dimmerly monitor standby" as CFString, nil, nil, nil, StandbyPolicy.maximumAwakeSeconds,
                kIOPMAssertionTimeoutActionRelease as CFString, &assertion
            )
            guard result == kIOReturnSuccess else { return nil }
            holdID = assertion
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
                    if activity != 0 {
                        IOPMAssertionRelease(activity)
                    }
                    IOPMAssertionRelease(assertion)
                    holdID = nil
                    logger.notice("Released monitor standby display-sleep assertion")
                },
                assertionID: assertion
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

        /// The connected monitors Test Standby can be offered for. CoreGraphics already has these numbers,
        /// so this makes no display driver or DDC call.
        static func testCandidates() -> [StandbyCandidate] {
            #if arch(arm64)
                isAvailable ? StandbyCandidate.all(in: onlineDisplays()) : []
            #else
                []
            #endif
        }

        /// What every online display says it is.
        static func displayIdentities() -> [StandbyDisplayIdentity] {
            onlineDisplays().map(\.identity)
        }

        private static func onlineDisplays() -> [StandbyCandidate] {
            var ids = [CGDirectDisplayID](repeating: 0, count: 32)
            var count: UInt32 = 0
            guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
            return ids.prefix(Int(count)).map {
                .init(id: $0, identity: .init(
                    vendor: CGDisplayVendorNumber($0), product: CGDisplayModelNumber($0),
                    serial: CGDisplaySerialNumber($0)
                ))
            }
        }

        /// Id and frame of every active display, or nil when the list cannot be read or is empty. A new
        /// screen or a moved origin changes it even when every original display id is still active.
        static func displayLayout() -> [UInt32: CGRect]? {
            // A fixed buffer larger than any realistic desk, so a display added between the count and
            // the fill cannot truncate the list. A full buffer is treated as unreadable.
            let capacity: UInt32 = 32
            var ids = [CGDirectDisplayID](repeating: 0, count: Int(capacity))
            var count: UInt32 = 0
            guard CGGetActiveDisplayList(capacity, &ids, &count) == .success, count > 0, count < capacity
            else { return nil }
            return Dictionary(ids.prefix(Int(count)).map { ($0, CGDisplayBounds($0)) }) { first, _ in first }
        }

        /// Whether an automatic lock may be dispatched now. The guard runs on the main actor and the
        /// deadline and cancellation are checked again after the hop, so a request that waited behind
        /// the main actor cannot fire after its confirmation window has closed.
        static func authorizeDispatch(
            _ guardCheck: (@MainActor @Sendable () -> Bool)?, deadline: ContinuousClock.Instant,
            clock: ContinuousClock = ContinuousClock()
        ) async -> Bool {
            guard let guardCheck else { return true }
            guard await MainActor.run(body: guardCheck) else { return false }
            return clock.now < deadline && !Task.isCancelled
        }

        private static func resolvedLock(useChord: Bool) -> (@Sendable () -> Int32)? {
            guard !useChord, let call = lockImmediately else { return nil }
            return { call() }
        }

        /// The lock call in the order that keeps its checks last: resolve the (lazily loaded) symbol
        /// first, ask the guard, then check the window and cancellation in this task directly before
        /// invoking it. Returns nil when it did not dispatch.
        static func dispatchLock(
            resolve: @Sendable () -> (@Sendable () -> Int32)?,
            automaticGuard: (@MainActor @Sendable () -> Bool)?,
            deadline: ContinuousClock.Instant, clock: ContinuousClock = ContinuousClock()
        ) async -> Int32? {
            guard clock.now < deadline, !Task.isCancelled else { return nil }
            let lock = resolve()
            guard await authorizeDispatch(automaticGuard, deadline: deadline, clock: clock) else { return nil }
            guard clock.now < deadline, !Task.isCancelled else { return nil }
            return lock?() ?? -1
        }

        /// `automaticGuard` is nil for the manual action, which keeps its direct dispatch and the
        /// Control-Command-Q fallback. An automatic start is guarded and never posts the chord.
        @MainActor
        static func confirmLock(automaticGuard: (@MainActor @Sendable () -> Bool)? = nil) async -> Bool {
            let clock = ContinuousClock()
            let deadline = clock.now + StandbyPolicy.lockConfirmationLimit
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
                if testHooks, override == "timeout" {
                    try? await clock.sleep(until: deadline)
                    return false
                }
                let useChord = testHooks && override == "chord"
            #else
                let useChord = false
            #endif
            guard !isLocked() else { return false }
            let result = Mutex<Int32?>(nil)
            let vetoed = Mutex(false)
            let request = Task.detached {
                let status = await dispatchLock(
                    resolve: { resolvedLock(useChord: useChord) },
                    automaticGuard: automaticGuard, deadline: deadline, clock: clock
                )
                guard let status else {
                    vetoed.withLock { $0 = true }
                    return
                }
                result.withLock { $0 = status }
            }
            defer { request.cancel() }
            var attemptedChord = false
            while clock.now < deadline, !Task.isCancelled {
                if vetoed.withLock({ $0 }) {
                    return false
                }
                if signal.didLock, isLocked() {
                    logger.notice("Confirmed the console session is locked")
                    return true
                }
                if !attemptedChord, let status = result.withLock({ $0 }), status != 0 {
                    attemptedChord = true
                    if automaticGuard != nil {
                        return false
                    }
                    if !isLocked(), !postLockChord() {
                        return false
                    }
                }
                try? await Task.sleep(for: StandbyPolicy.lockPoll)
            }
            return false
        }

        private final class LockSignal: NSObject {
            private let received = Mutex(false)

            var didLock: Bool {
                received.withLock { $0 }
            }

            @objc func screenLocked(_: Notification) {
                received.withLock { $0 = true }
            }
        }

        private static func postLockChord() -> Bool {
            #if DEBUG
                // This desk-only chord uses the ANSI Q position. On other mappings,
                // missing lock confirmation falls back to native display sleep.
                guard testHooks, AXIsProcessTrusted(), let source = CGEventSource(stateID: .privateState),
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
#endif
