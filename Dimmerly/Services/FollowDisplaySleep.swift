//
//  FollowDisplaySleep.swift
//  Dimmerly
//
//  Desk-gated mode for the Idle Timer: start the qualified lock-first monitor standby a few
//  seconds before the macOS idle display-sleep deadline, so the monitors enter DDC standby
//  instead of the system cutting their signal.
//
//  Documented limits:
//  - macOS reports display sleep at the moment it happens. IOKit's will-sleep callback is for
//    system sleep, so no public hook runs ahead of the display timeout. The start is predicted
//    from HID idle time and the active display-sleep minutes.
//  - Sleep that another process starts independently (lid, power button, `pmset displaysleepnow`,
//    hot corner) can still win. The native behavior stays in charge in that case.
//

#if !APPSTORE
    import Foundation
    import IOKit
    import IOKit.pwr_mgt

    /// Reads the display-sleep timeout that is in use right now.
    ///
    /// `IOPMGetAggressiveness(kPMMinutesToDim)` is the public IOKit factor for the display timeout.
    /// It matched `pmset -g live` `displaysleep` on this desk's AC profile (zero means never), needs
    /// no entitlement, subprocess or privilege, and is one in-process call. That it tracks power
    /// source switches is an assumption not yet verified on a battery Mac, so the value is read
    /// again before every start and lock and any change cancels the attempt.
    enum DisplaySleepTimeout {
        static func activeMinutes() -> Int? {
            let connection = IOPMFindPowerManagement(mach_port_t(MACH_PORT_NULL))
            guard connection != IO_OBJECT_NULL else { return nil }
            defer { IOServiceClose(connection) }
            var minutes: UInt = 0
            guard IOPMGetAggressiveness(connection, UInt(kPMMinutesToDim), &minutes) == kIOReturnSuccess,
                  minutes <= 24 * 60
            else { return nil }
            return Int(minutes)
        }
    }

    /// One automatic start. The coordinator asks `readyToLock` at each point where it could still
    /// back out without having changed anything, and `authorized` between standby cycles.
    @MainActor
    struct AutomaticStandbyEntry {
        /// The mode is still switched on, the attempt is current and the setup is eligible.
        var authorized: () -> Bool
        /// Full check before the hold (`beforeHold`) and at each lock dispatch (`beforeLock`).
        /// `ownAssertion` is the display-sleep hold this attempt created, which does not count
        /// as someone else keeping the display awake.
        var readyToLock: (_ stage: FollowStandbyPolicy.Stage, _ ownAssertion: UInt32?) -> Bool
    }

    /// Display-sleep holds other than the one an attempt owns.
    enum FollowAssertions {
        /// `true` if some other assertion keeps the display awake, `false` if none does, and `nil`
        /// if the system's answer is unreadable or the attempt's own hold cannot be positively
        /// identified. Callers treat `nil` as a veto. Every active assertion whose type names display
        /// sleep counts, including the internal and legacy types that macOS maps to the same effect.
        static func externalDisplaySleepHold(excluding own: UInt32?) -> Bool? {
            var raw: Unmanaged<CFDictionary>?
            guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess,
                  let byProcess = raw?.takeRetainedValue() as? [NSNumber: [[String: Any]]]
            else { return nil }
            return externalHold(in: byProcess, excluding: own, ownPID: getpid())
        }

        static func externalHold(
            in byProcess: [NSNumber: [[String: Any]]], excluding own: UInt32?, ownPID: pid_t
        ) -> Bool? {
            var found = false
            var ownSeen = own == nil
            for (pid, assertions) in byProcess {
                for assertion in assertions {
                    guard let kind = assertion["AssertType"] as? String else { return nil }
                    let trueKind = assertion["AssertionTrueType"] as? String ?? kind
                    guard kind.contains("DisplaySleep") || trueKind.contains("DisplaySleep") else { continue }
                    guard let level = assertion["AssertLevel"] as? Int else { return nil }
                    guard level != 0 else { continue }
                    if let own, pid.int32Value == ownPID, assertion["AssertionId"] as? UInt32 == own {
                        ownSeen = true
                        continue
                    }
                    found = true
                }
            }
            return ownSeen ? found : nil
        }
    }

    enum FollowStandbyPolicy {
        /// How long before the macOS deadline the automatic entry starts. The preflight reads
        /// (about 0.07 s per monitor measured on the desk) and the display-sleep assertion must
        /// finish before the deadline. Lock confirmation (up to 2 s) and the D6 write follow the
        /// assertion, so they may run past it. Ten seconds leaves room for slow reads and a late
        /// timer without showing the lock screen much earlier than macOS would turn the displays
        /// off. Desk runs can shorten it with `DIMMERLY_STANDBY_FOLLOW_LEAD`.
        static var lead: TimeInterval {
            #if DEBUG
                if let value = ProcessInfo.processInfo.environment["DIMMERLY_STANDBY_FOLLOW_LEAD"],
                   let seconds = Double(value), (2 ... 60).contains(seconds)
                {
                    return seconds
                }
            #endif
            return 10
        }

        /// A start later than this behind its target is skipped, e.g. the timer was delayed, the
        /// Mac slept, or the mode was enabled while already idle.
        static let maximumLateness: TimeInterval = 3

        /// The automatic lock is abandoned when less than this remains before macOS would act,
        /// because the display-sleep assertion could no longer land in time.
        static let minimumRemaining: TimeInterval = 1

        /// Idle time can move this far backwards between reads (clock rounding) without counting
        /// as renewed input.
        static let activityTolerance: TimeInterval = 0.25

        enum Decision: Equatable {
            case wait(TimeInterval)
            case start
            case skipIdlePeriod
        }

        static func decision(idle: TimeInterval, timeoutMinutes: Int, lead: TimeInterval) -> Decision {
            let timeout = TimeInterval(timeoutMinutes) * 60
            // A timeout shorter than the lead leaves nothing to predict from.
            let target = timeout - lead
            guard timeoutMinutes > 0, target > 0, idle >= 0, idle.isFinite else { return .skipIdlePeriod }
            if idle < target {
                return .wait(target - idle)
            }
            return idle - target <= maximumLateness ? .start : .skipIdlePeriod
        }

        enum Stage { case beforeHold, beforeLock }

        struct Idle: Equatable {
            /// Seconds since the last local HID event.
            var hid: TimeInterval
            /// Seconds since the last event in the combined session, which also sees remote input.
            var session: TimeInterval
        }

        /// Whether an entry begun at `start` may still continue at `now`. The time budget applies
        /// only before the display-sleep hold exists: once it is held macOS no longer turns the
        /// displays off on idle, so a lock a moment past the old deadline is still safe.
        static func entryStillValid(
            stage: Stage, start: Idle, now: Idle, startMinutes: Int, minutes: Int?
        ) -> String? {
            guard minutes == startMinutes else { return "display timeout changed" }
            guard now.hid.isFinite, now.session.isFinite,
                  now.hid + activityTolerance >= start.hid, now.session + activityTolerance >= start.session
            else { return "input resumed" }
            if stage == .beforeHold, min(now.hid, now.session) > TimeInterval(startMinutes) * 60 - minimumRemaining {
                return "deadline too close"
            }
            return nil
        }
    }
#endif

#if !APPSTORE
    extension AppSettings {
        /// Follow mode is a direct-edition option, off until the person turns it on. The App Store
        /// edition never has it.
        var followsDisplaySleepNow: Bool {
            DisplayStandbySystem.isAvailable && idleTimerFollowsDisplaySleep
        }

        /// Follow mode only starts the qualified standby path. With monitor standby or hardware
        /// control off, or with blanking chosen over locking, macOS keeps its own timeout.
        var followStandbyEligible: Bool {
            monitorStandbyEnabled && ddcEnabled && !preventScreenLock
        }
    }
#endif

#if APPSTORE
    extension AppSettings {
        /// The App Store edition has no monitor standby, so the Idle Timer never follows macOS.
        var followsDisplaySleepNow: Bool {
            false
        }
    }
#endif
