//
//  DisplayStandbyCoordinator.swift
//  Dimmerly
//

#if !APPSTORE
    import CoreGraphics
    import Foundation
    import Observation
    import OSLog
    import Synchronization

    struct StandbyTarget: Equatable, Sendable {
        let route: StandbyRoute
        let id: UInt32
        let proxy: UInt64
        let x: Int
        let y: Int
    }

    struct StandbyQualification: Codable, Hashable {
        let route: StandbyRoute
        let setup: Set<StandbyRoute>
        var revision = 1
        var readLegacyShape = false
    }

    struct StandbyHelper {
        let isRunning: @Sendable () -> Bool
        let disarm: () -> Void
    }

    enum StandbyDDCHold: Equatable, Sendable {
        case targets(Set<StandbyRoute>)
        case all

        func contains(displayID: UInt32) -> Bool {
            switch self {
            case .all: true
            case let .targets(routes):
                routes.contains { route in
                    route.matches(
                        vendor: CGDisplayVendorNumber(displayID),
                        product: CGDisplayModelNumber(displayID),
                        serial: CGDisplaySerialNumber(displayID)
                    )
                }
            }
        }
    }

    final class StandbyEntryPermission: Sendable {
        private let cancelled = Mutex(false)
        let helperRunning: @Sendable () -> Bool

        init(helperRunning: @escaping @Sendable () -> Bool) {
            self.helperRunning = helperRunning
        }

        var allowsWrite: Bool { !cancelled.withLock { $0 } && helperRunning() }

        func cancel() { cancelled.withLock { $0 = true } }
    }

    @MainActor
    @Observable
    final class DisplayStandbyCoordinator {
        struct Operations {
            var targets: () async -> [StandbyTarget]?
            var read: (StandbyTarget) async -> UInt16?
            var standby: (StandbyTarget, [StandbyTarget], [Double], StandbyEntryPermission) async -> UInt16?
            var wake: (StandbyRecord) async -> Bool
            var assertDisplaySleep: () -> (() -> Void)?
            var confirmLock: () async -> Bool
            var isLocked: () -> Bool
            var input: () -> [Double]?
            var startHelper: (UUID) async -> StandbyHelper?
            var persist: ([StandbyRecord]) throws -> Void
            var holdDDC: (StandbyDDCHold) -> Void
            var native: () async -> Void
            var readLegacyShape = false
            var bootSession: String?
        }

        private let operations: Operations
        private let saveQualifications: (Set<StandbyQualification>) -> Void
        private let journalReadable: Bool
        private(set) var pending: [StandbyRecord]
        private(set) var qualifications: Set<StandbyQualification>
        private(set) var isBusy = false
        private var stopRequested = false
        private var writePermission: StandbyEntryPermission?
        var wakeMonitor: WorkspaceWakeMonitor?
        private var terminating = false
        private static let logger = Logger(subsystem: "rs.in.olujic.dimmerly", category: "DisplayStandby")

        init(
            operations: Operations,
            pending: [StandbyRecord]?,
            qualifications: Set<StandbyQualification>,
            saveQualifications: @escaping (Set<StandbyQualification>) -> Void
        ) {
            self.operations = operations
            self.pending = pending ?? []
            journalReadable = pending != nil
            self.qualifications = qualifications
            self.saveQualifications = saveQualifications
            updateDDCHold()
        }

        var blocksSleep: Bool { isBusy || !pending.isEmpty || !journalReadable }

        func perform(enabled: Bool) async {
            guard !terminating, !isBusy, journalReadable else { return }
            if !pending.isEmpty {
                await recoverPending()
                return
            }
            guard enabled else {
                await operations.native()
                return
            }
            _ = await run(enrolling: nil)
        }

        func enrollmentTargets() async -> [StandbyTarget] {
            guard !blocksSleep, !terminating else { return [] }
            return await operations.targets() ?? []
        }

        func enroll(_ target: StandbyTarget) async -> StandbyQualification? {
            guard !blocksSleep, !terminating else { return nil }
            revoke([target])
            return await run(enrolling: target)
        }

        func recordPicture(_ qualification: StandbyQualification, passed: Bool) {
            qualifications.remove(qualification)
            if passed { qualifications.insert(qualification) }
            saveQualifications(qualifications)
        }

        func interrupt() {
            if isBusy { stopRequested = true }
            writePermission?.cancel()
        }

        func prepareToQuit() async {
            terminating = true
            if isBusy {
                interrupt()
                while isBusy { try? await Task.sleep(for: .milliseconds(50)) }
            } else {
                await recoverPending()
            }
        }

        func recoverPending() async {
            guard !isBusy, !pending.isEmpty else { return }
            begin()
            defer { finish() }
            _ = await recover()
        }

        private func begin() {
            isBusy = true
            stopRequested = false
        }

        private func finish() {
            isBusy = false
        }

        private func run(enrolling candidate: StandbyTarget?) async -> StandbyQualification? {
            begin()
            defer { finish() }

            guard let targets = await operations.targets(), !targets.isEmpty else {
                await useNativeFallback(enrolling: candidate)
                return nil
            }
            let setup = Set(targets.map(\.route))
            revokeChangedRoutes(in: setup)
            let entries = targets.map { qualification(for: $0.route, setup: setup) }
            let selected = candidate.map { candidate in targets.filter { $0 == candidate } } ?? targets
            guard !selected.isEmpty,
                  candidate != nil || entries.allSatisfy(qualifications.contains)
            else {
                await useNativeFallback(enrolling: candidate)
                return nil
            }
            guard await preflight(selected), !stopRequested else {
                if !stopRequested {
                    revoke(selected)
                    await useNativeFallback(enrolling: candidate)
                }
                return nil
            }
            guard let release = operations.assertDisplaySleep() else {
                await useNativeFallback(enrolling: candidate)
                return nil
            }
            guard await operations.confirmLock() else {
                release()
                await useNativeFallback(enrolling: candidate)
                return nil
            }

            let session = UUID()
            guard !stopRequested, let baseline = operations.input(), let helper = await operations.startHelper(session)
            else {
                release()
                return nil
            }
            writePermission = StandbyEntryPermission(helperRunning: helper.isRunning)
            let verified = await enterAndHold(selected, topology: targets, session: session,
                                              baseline: baseline, enrollment: candidate != nil)
            writePermission = nil
            let woke = await recover()
            release()
            helper.disarm()
            if !verified || !woke {
                revoke(selected)
            }
            guard verified, woke, let candidate else { return nil }
            return qualification(for: candidate.route, setup: setup)
        }

        private func useNativeFallback(enrolling candidate: StandbyTarget?) async {
            guard candidate == nil, !stopRequested else { return }
            Self.logger.notice("Monitor standby preflight fell back to native display sleep")
            await operations.native()
        }

        private func qualification(for route: StandbyRoute, setup: Set<StandbyRoute>) -> StandbyQualification {
            StandbyQualification(route: route, setup: setup, readLegacyShape: operations.readLegacyShape)
        }

        private func revoke(_ targets: [StandbyTarget]) {
            let routes = Set(targets.map(\.route))
            let retained = qualifications.filter { !routes.contains($0.route) }
            guard retained != qualifications else { return }
            qualifications = retained
            saveQualifications(retained)
        }

        private func revokeChangedRoutes(in setup: Set<StandbyRoute>) {
            let retained = qualifications.filter { qualification in
                !setup.contains {
                    $0 != qualification.route && $0.identifiesSameUnit(as: qualification.route)
                }
            }
            guard retained != qualifications else { return }
            qualifications = retained
            saveQualifications(retained)
        }

        private func preflight(_ targets: [StandbyTarget]) async -> Bool {
            for target in targets {
                guard !stopRequested, await operations.read(target) == 1 else { return false }
            }
            return true
        }

        private func enterAndHold(
            _ targets: [StandbyTarget],
            topology: [StandbyTarget],
            session: UUID,
            baseline: [Double],
            enrollment: Bool
        ) async -> Bool {
            guard let permission = writePermission else { return false }
            for target in targets {
                let record = StandbyRecord(
                    session: session, route: target.route, readLegacyShape: operations.readLegacyShape,
                    proxy: target.proxy, bootSession: operations.bootSession
                )
                guard canHold(permission), await operations.targets() == topology,
                      canHold(permission), operations.input().map({ !Self.newInput(since: baseline, in: $0) }) == true,
                      save(pending + [record]),
                      let mode = await operations.standby(target, topology, baseline, permission),
                      mode == 2 || mode == 4,
                      await operations.targets() == topology
                else { return false }
                Self.logger.notice("Verified monitor standby with D6 readback \(mode)")
            }
            let clock = ContinuousClock()
            let started = clock.now
            let limit = started + (enrollment ? .seconds(8) : .seconds(8 * 3600 - 30))
            var nextTopologyCheck = started + .seconds(1)
            while canHold(permission), let current = operations.input() {
                if Self.newInput(since: baseline, in: current) {
                    let key = Self.newInput(since: Array(baseline.prefix(2)), in: Array(current.prefix(2)))
                    let category = key ? "key" : "click"
                    Self.logger.notice("Monitor standby wake input: \(category, privacy: .public)")
                    return !enrollment
                }
                if clock.now >= limit { return true }
                try? await Task.sleep(for: .milliseconds(150))
                if clock.now >= nextTopologyCheck {
                    guard await operations.targets() == topology else { return false }
                    nextTopologyCheck = clock.now + .seconds(1)
                }
            }
            return stopRequested && !enrollment
        }

        private func canHold(_ permission: StandbyEntryPermission) -> Bool {
            !stopRequested && !Task.isCancelled && permission.allowsWrite && operations.isLocked()
        }

        nonisolated static func newInput(since baseline: [Double], in current: [Double]) -> Bool {
            current.count != baseline.count || zip(baseline, current).contains { prior, latest in
                latest > prior + 0.03
            }
        }

        private func recover() async -> Bool {
            guard !pending.isEmpty else { return true }
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(15)
            repeat {
                let next = clock.now + .seconds(1)
                for record in pending where await operations.wake(record) {
                    Self.logger.notice("Verified monitor wake with D6 readback 01")
                    _ = save(pending.filter { $0 != record })
                }
                if pending.isEmpty { return true }
                guard clock.now < deadline else { break }
                try? await clock.sleep(until: next)
            } while clock.now < deadline && !Task.isCancelled
            Self.logger.error("Monitor standby wake remains pending")
            return false
        }

        @discardableResult
        private func save(_ records: [StandbyRecord]) -> Bool {
            do {
                try operations.persist(records)
                pending = records
                updateDDCHold()
                return true
            } catch {
                Self.logger.error("Could not save monitor standby recovery journal: \(error)")
                return false
            }
        }

        private func updateDDCHold() {
            operations.holdDDC(journalReadable ? .targets(Set(pending.map(\.route))) : .all)
        }
    }
#endif
