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
    /// `IOPMGetAggressiveness(kPMMinutesToDim)` is the public IOKit value that `pmset -g live`
    /// reports as `displaysleep` ("Currently in use", zero means never). It follows the active
    /// power source and profile, needs no entitlement, subprocess or privilege, and is a single
    /// in-process call, so no polling cost needs bounding.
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
            if idle < target { return .wait(target - idle) }
            return idle - target <= maximumLateness ? .start : .skipIdlePeriod
        }

        /// Whether an entry begun at `startIdle` may still lock the screen at `idle`.
        static func entryStillValid(
            startIdle: TimeInterval, idle: TimeInterval, startMinutes: Int, minutes: Int?
        ) -> String? {
            guard minutes == startMinutes else { return "display timeout changed" }
            guard idle.isFinite, idle + activityTolerance >= startIdle else { return "input resumed" }
            guard idle <= TimeInterval(startMinutes) * 60 - minimumRemaining else { return "deadline too close" }
            return nil
        }
    }
#endif

#if !APPSTORE
    extension AppSettings {
        /// Follow mode is a direct-edition desk-test option. It never exists in release builds.
        var followsDisplaySleepNow: Bool {
            DisplayStandbySystem.deskTesting && idleTimerFollowsDisplaySleep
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
        var followsDisplaySleepNow: Bool { false }
    }
#endif
