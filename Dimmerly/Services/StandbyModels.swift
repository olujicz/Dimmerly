//
//  StandbyModels.swift
//  Dimmerly
//

#if !APPSTORE
    import CoreGraphics
    import Foundation
    import Synchronization

    struct StandbyTarget: Equatable, Sendable {
        let route: StandbyRoute
        let id: UInt32
        let proxy: UInt64
        let x: Int
        let y: Int
    }

    struct StandbyQualification: Codable, Hashable {
        /// The D6 read that Release ships (11 bytes at offset 0), which a Test Standby must have used.
        static let shippedReadShape = 1

        let route: StandbyRoute
        let setup: Set<StandbyRoute>
        let readShape: Int

        init(route: StandbyRoute, setup: Set<StandbyRoute>) {
            self.route = route
            self.setup = setup
            readShape = Self.shippedReadShape
        }

        /// A saved test counts only if it used the shipped read. Development builds saved either no
        /// read marker or `readLegacyShape`; only `true` means the shipped read, so anything else
        /// needs a fresh Test Standby.
        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            route = try container.decode(StandbyRoute.self, forKey: .route)
            setup = try container.decode(Set<StandbyRoute>.self, forKey: .setup)
            if let shape = try container.decodeIfPresent(Int.self, forKey: .readShape) {
                readShape = shape
            } else {
                let legacy = try container.decodeIfPresent(Bool.self, forKey: .readLegacyShape) == true
                readShape = legacy ? Self.shippedReadShape : 0
            }
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(route, forKey: .route)
            try container.encode(setup, forKey: .setup)
            try container.encode(readShape, forKey: .readShape)
        }

        var isCurrent: Bool {
            readShape == Self.shippedReadShape
        }

        private enum CodingKeys: String, CodingKey {
            case route, setup, readShape, readLegacyShape
        }
    }

    struct StandbyHelper {
        let isRunning: @Sendable () -> Bool
        let disarm: () -> Void
    }

    struct StandbyDisplayPower {
        let declareUserActivity: () -> Void
        let release: () -> Void
        /// The IOKit assertion this hold created, so an automatic start can tell it from foreign holds.
        var assertionID: UInt32?
    }

    struct StandbyDDCHold: Equatable, Sendable {
        let routes: Set<StandbyRoute>

        func contains(displayID: UInt32) -> Bool {
            routes.contains { route in
                route.matches(
                    vendor: CGDisplayVendorNumber(displayID),
                    product: CGDisplayModelNumber(displayID),
                    serial: CGDisplaySerialNumber(displayID)
                )
            }
        }
    }

    enum StandbySetResult {
        case aborted
        case readback(UInt16?)
    }

    enum StandbyWakeResult: Equatable, Sendable {
        case verified
        case unverified(mode: UInt16? = nil)
        case absent
    }

    final class StandbyEntryPermission: Sendable {
        private let cancelled = Mutex(false)
        let helperRunning: @Sendable () -> Bool

        init(helperRunning: @escaping @Sendable () -> Bool) {
            self.helperRunning = helperRunning
        }

        var allowsWrite: Bool {
            !cancelled.withLock { $0 } && helperRunning()
        }

        func cancel() {
            cancelled.withLock { $0 = true }
        }
    }

    enum StandbyEnrollmentResult: Equatable {
        case passed(StandbyQualification)
        case interrupted
        case couldNotStart
        case failed
    }

    enum StandbyPowerMode {
        static func isStandby(_ mode: UInt16?) -> Bool {
            mode.map { (2 ... 4).contains($0) } == true
        }
    }

    enum StandbyPolicy {
        static let maximumAwakeSeconds: Double = 8 * 3600
        static let assertionHoldLimit = Duration.seconds(maximumAwakeSeconds) - .seconds(30)
        static let enrollmentHold = Duration.seconds(8)
        static let lockedIdleGrace = Duration.seconds(60)
        static let wakeBudget = Duration.seconds(15)
        /// One driver call (read, write or enumeration) that has not returned by now is given up on, so a
        /// stalled call cannot keep the coordinator busy. The call itself may still be running.
        static let ioLimit = Duration.seconds(5)
        /// After this long without a confirmed wake the DDC hold and the Idle Timer veto end. The record
        /// stays, and Settings keeps offering Wake Monitors Now and Stop Waiting.
        static let recoveryHoldLimit = Duration.seconds(60)
        static let quitBudget = Duration.seconds(20)
        /// How long launch waits for a pending wake before the rest of the app starts.
        static let launchRecoveryGrace = Duration.seconds(3)
        static let recoveryInterval = Duration.seconds(1)
        static let minimumRetryInterval = Duration.seconds(2)
        static let maximumRetryInterval = Duration.seconds(30)
        static let inputPoll = Duration.milliseconds(150)
        static let shortPoll = Duration.milliseconds(50)
        static let invocationReleaseLimit = Duration.milliseconds(1300)
        static let invocationReleaseGrace = Duration.milliseconds(300)
        static let topologyInterval = Duration.seconds(1)
        static let lockConfirmationLimit = Duration.seconds(2)
        static let lockPoll = Duration.milliseconds(40)
        static let workspaceWakeDelay = Duration.milliseconds(400)
        static let helperReadyLimit = Duration.seconds(1)
        static let helperPoll = Duration.milliseconds(30)
        private static let inputThreshold = 0.03

        static func inputUnchanged(since baseline: [Double], in current: [Double]?) -> Bool {
            current.map { !newInput(since: baseline, in: $0) } == true
        }

        static func newInput(since baseline: [Double], in current: [Double]) -> Bool {
            current.count != baseline.count || zip(baseline, current).contains { prior, latest in
                latest > prior + inputThreshold
            }
        }
    }
#endif
