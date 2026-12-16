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

    extension StandbyRecord {
        /// Whether a monitor found on this record's connection is the one that was put in standby, and not
        /// another of the same model plugged in since: either the connection has stayed up since then, or
        /// the serial number is one that only this unit has.
        func isSurelySameMonitor(
            as target: StandbyTarget, among connected: [StandbyTarget], bootSession current: String?
        ) -> Bool {
            if let bootSession, bootSession == current, proxy == target.proxy {
                return true
            }
            return route.identifiesSameUnit(as: target.route)
                && connected.count { route.identifiesSameUnit(as: $0.route) } == 1
        }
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

        /// Whether these displays, and no others, are a setup in which every monitor passed. Enough to
        /// offer follow mode; a standby start checks the real connections.
        static func cover(_ displays: [StandbyDisplayIdentity], in saved: Set<Self>) -> Bool {
            !displays.isEmpty && saved.contains { one in
                guard one.setup.count == displays.count,
                      one.setup.allSatisfy({ saved.contains(Self(route: $0, setup: one.setup)) })
                else { return false }
                let wanted = one.setup.map(StandbyDisplayIdentity.init)
                return Dictionary(grouping: wanted, by: \.self).mapValues(\.count)
                    == Dictionary(grouping: displays, by: \.self).mapValues(\.count)
            }
        }

        private enum CodingKeys: String, CodingKey {
            case route, setup, readShape, readLegacyShape
        }
    }

    struct StandbyDisplayIdentity: Hashable {
        let vendor: UInt32
        let product: UInt32
        let serial: UInt32
    }

    extension StandbyDisplayIdentity {
        init(_ route: StandbyRoute) {
            self.init(vendor: route.vendor, product: route.product, serial: route.serial)
        }
    }

    extension StandbyDisplayIdentity {
        /// The only two models standby talks to. All others, including the ones whose power control is
        /// known to be hazardous, are excluded.
        var isReferenceMonitor: Bool {
            (vendor == 0x410C && product == 0xC18F) || (vendor == 0x4A8B && product == 0x2555)
        }
    }

    /// A connected monitor Test Standby can be offered for, as macOS describes it. Finding it takes no
    /// display driver call; its connection is looked up once the test starts.
    struct StandbyCandidate: Equatable {
        let id: UInt32
        let identity: StandbyDisplayIdentity

        func matches(_ target: StandbyTarget) -> Bool {
            target.id == id && StandbyDisplayIdentity(target.route) == identity
        }

        /// Every connected display, or none when standby cannot work with one of them.
        static func all(in displays: [Self]) -> [Self] {
            (1 ... 2).contains(displays.count) && displays.allSatisfy(\.identity.isReferenceMonitor) ? displays : []
        }
    }

    /// Whether the displays went dark for one request. The first answer counts.
    @MainActor
    final class SleepOutcome {
        private var result: Bool?
        private var listeners: [(Bool) -> Void]

        init(_ report: @escaping (Bool) -> Void = { _ in }) {
            listeners = [report]
        }

        func settle(_ dark: Bool) {
            guard result == nil else { return }
            result = dark
            listeners.forEach { $0(dark) }
            listeners = []
        }

        /// Takes the answer of the request this one overlapped, once there is one. Nil is no such request.
        func follow(_ other: SleepOutcome?) async {
            guard let other else { return }
            await withCheckedContinuation { done in
                other.whenSettled {
                    self.settle($0)
                    done.resume()
                }
            }
        }

        private func whenSettled(_ listener: @escaping (Bool) -> Void) {
            if let result {
                listener(result)
            } else {
                listeners.append(listener)
            }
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

    enum StandbySetResult: Equatable, Sendable {
        /// No standby write was handed to the driver.
        case aborted
        /// A write may have reached the monitor.
        case readback(UInt16?)
    }

    enum StandbyWakeResult: Equatable, Sendable {
        case verified
        case unverified(mode: UInt16? = nil)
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
        /// macOS ends the display-sleep hold after this long even while a monitor is unresolved, so a Mac
        /// nobody returns to is not kept awake for good. Nothing in Dimmerly ends it sooner.
        static let maximumAwakeSeconds: Double = 8 * 3600
        static let assertionHoldLimit = Duration.seconds(maximumAwakeSeconds) - .seconds(30)
        static let enrollmentHold = Duration.seconds(8)
        static let lockedIdleGrace = Duration.seconds(60)
        static let wakeBudget = Duration.seconds(15)
        /// How long one driver call may wait for the DDC queue, and then how long it may run.
        static let ioLimit = Duration.seconds(5)
        /// After this long without a confirmed wake, brightness is released and the Idle Timer may fire
        /// again. The record stays, retries go on, and display sleep stays off limits.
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
