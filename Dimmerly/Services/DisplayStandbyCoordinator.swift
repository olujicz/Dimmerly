//
//  DisplayStandbyCoordinator.swift
//  Dimmerly
//

#if !APPSTORE
    import CoreGraphics
    import Foundation
    import Observation
    import OSLog

    /// Runs monitor standby and gets every monitor back.
    ///
    /// One rule holds it together: once a D6 standby write may have reached a monitor, the monitor is in
    /// `unresolved`, on disk and in Settings, until a 01 readback or the person confirms the picture.
    /// - Only `recoverOnce` (a readback) and `confirmPictureIsBack` (the person) take one out.
    /// - Only `sleepNormally` turns displays off, and it refuses while anything is unresolved.
    /// - The display-sleep hold, the crash helper and the retries all live exactly as long as `unresolved`.
    @MainActor
    @Observable
    final class DisplayStandbyCoordinator {
        struct Operations {
            var targets: () async -> [StandbyTarget]?
            var read: (StandbyTarget) async -> UInt16?
            /// The last argument runs if a call given up on returns after all, having sent its write.
            var standby: (
                StandbyTarget, [StandbyTarget], [Double], StandbyEntryPermission,
                @escaping @MainActor @Sendable () -> Void
            ) async -> StandbySetResult
            var wake: (StandbyRecord) async -> StandbyWakeResult
            /// Wakes every monitor standby supports, for when nothing says which one was in standby.
            var wakeAll: () async -> Void
            /// Keeps every driver call that is queued or running from sending anything more.
            var cancelIO: () -> Void
            var targetIsActive: (StandbyTarget) -> Bool
            /// Whether the helper can be started at all. Checked before the lock.
            var helperAvailable: () -> Bool = { true }
            var assertDisplaySleep: () -> StandbyDisplayPower?
            var confirmLock: (_ automaticGuard: (@MainActor @Sendable () -> Bool)?) async -> Bool
            var isLocked: () -> Bool
            var keysReleased: () -> Bool
            var input: () -> [Double]?
            var startHelper: ([StandbyRecord]) async -> StandbyHelper?
            var persist: (StandbyUnresolved) throws -> Void
            var holdDDC: (StandbyDDCHold) -> Void
            var native: () async -> Void
            /// Darkens the screens without cutting a signal or locking.
            var dim: () -> Void
            var showPendingWakeAlert: () -> Void
            var bootSession: String?
            var now: () -> ContinuousClock.Instant = { ContinuousClock.now }
            var sleep: (Duration) async -> Void = { try? await Task.sleep(for: $0) }
            /// Synchronous snapshot of every active display's id and frame, or nil when it cannot be read.
            var displayLayout: () -> [UInt32: CGRect]? = { nil }
        }

        private enum CycleEnd {
            case deadline
            case wakeInput
            case displaySlept
            case aborted
            case badReadback
            /// The record for a monitor could not be saved, so that monitor was not touched.
            case journalFailed
        }

        private struct LockedSession {
            let selected: [StandbyTarget]
            /// One per selected monitor, in the same order.
            let records: [StandbyRecord]
            let topology: [StandbyTarget]
            let assertionDeadline: ContinuousClock.Instant
            let helper: StandbyHelper
        }

        let operations: Operations
        private let saveQualifications: (Set<StandbyQualification>) -> Void
        private(set) var qualifications: Set<StandbyQualification>
        /// Monitors that may still be in standby. During a session these are the ones in use.
        private(set) var unresolved: StandbyUnresolved
        /// Whether the last write of the journal worked. Without a journal there is no standby.
        private(set) var journalAvailable: Bool
        /// The helper that relaunches Dimmerly after a crash is missing or would not start.
        private(set) var helperUnavailable = false
        private(set) var isBusy = false
        /// The busy work is a recovery, not a standby session.
        private(set) var isRecovering = false
        /// Recovery has gone on for `recoveryHoldLimit` without a confirmed wake.
        private(set) var waitingExpired = false
        private var recoveryStarted: ContinuousClock.Instant?
        private var lastRecoveryEnded: ContinuousClock.Instant?
        private var stopRequested = false
        private var writePermission: StandbyEntryPermission?
        private var power: StandbyDisplayPower?
        private var sessionLocked = false
        private var lockedDisplaySlept = false
        private var helper: StandbyHelper?
        @ObservationIgnored private var retryTask: Task<Void, Never>?
        @ObservationIgnored private var quitTask: Task<Void, Never>?
        private var activeAutomatic: AutomaticStandbyEntry?
        private var wakeMonitor: WorkspaceWakeMonitor?
        private var terminating = false
        static let logger = Logger(subsystem: "rs.in.olujic.dimmerly", category: "DisplayStandby")

        init(
            operations: Operations,
            unresolved: StandbyUnresolved = .init(),
            journalAvailable: Bool = true,
            qualifications: Set<StandbyQualification>,
            saveQualifications: @escaping (Set<StandbyQualification>) -> Void
        ) {
            self.operations = operations
            self.unresolved = unresolved
            self.journalAvailable = journalAvailable
            self.qualifications = qualifications.filter(\.isCurrent)
            self.saveQualifications = saveQualifications
            updateDDCHold()
        }

        /// Whether the Idle Timer must wait. A wake that is never confirmed stops blocking it after
        /// `recoveryHoldLimit`; from then on it dims instead.
        var blocksSleep: Bool {
            isBusy || (!unresolved.isEmpty && !waitingExpired)
        }

        /// Whether something may still be in standby outside a session that put it there on purpose.
        var needsAttention: Bool {
            !unresolved.isEmpty && (!isBusy || isRecovering)
        }

        var needsQuitRecovery: Bool {
            isBusy || !unresolved.isEmpty
        }

        /// Starts the normal action.
        ///
        /// `automaticEntry` marks an idle-timer start ahead of the macOS display timeout. It is
        /// asked whether the person is still away before the hold and at each lock dispatch, and
        /// whether the mode is still on between cycles. An automatic start never
        /// runs native sleep or recovery prompts: when it cannot do standby, macOS keeps its own
        /// timeout in charge.
        func perform(enabled: Bool, automaticEntry: AutomaticStandbyEntry? = nil) async {
            guard !terminating, !Task.isCancelled else { return }
            if waitingExpired {
                // Display sleep would cut the signal to a monitor that may be in standby. Retries go on.
                Self.logger.notice("A monitor wake is still unconfirmed; dimming instead of display sleep")
                operations.dim()
                return
            }
            if automaticEntry != nil {
                guard enabled, journalAvailable, !isBusy, unresolved.isEmpty else { return }
                _ = await run(enrolling: nil, automaticEntry: automaticEntry)
                return
            }
            let deadline = operations.now() + StandbyPolicy.wakeBudget
            let waited = isRecovering
            while isRecovering, !terminating, !stopRequested, !Task.isCancelled, operations.now() < deadline {
                await operations.sleep(StandbyPolicy.shortPoll)
            }
            guard !terminating, !Task.isCancelled, !(waited && stopRequested), !isBusy || isRecovering
            else { return }
            if !isBusy, !unresolved.isEmpty {
                await runRecovery { await self.recover(until: deadline) }
                guard !terminating, !stopRequested, !Task.isCancelled else { return }
            }
            guard !isRecovering, unresolved.isEmpty else {
                operations.showPendingWakeAlert()
                return
            }
            guard enabled, journalAvailable else {
                await sleepNormally()
                return
            }
            _ = await run(enrolling: nil)
        }

        func enrollmentTargets() async -> [StandbyTarget] {
            guard canEnroll else { return [] }
            return await operations.targets() ?? []
        }

        func enroll(_ target: StandbyTarget) async -> StandbyEnrollmentResult {
            guard canEnroll, !Task.isCancelled else { return .couldNotStart }
            return await run(enrolling: target)
        }

        var canEnroll: Bool {
            !isBusy && unresolved.isEmpty && !terminating && journalAvailable
        }

        func recordPicture(_ qualification: StandbyQualification, passed: Bool) {
            qualifications.remove(qualification)
            if passed {
                qualifications.insert(qualification)
            }
            saveQualifications(qualifications)
        }

        func interrupt() {
            if isBusy {
                stopRequested = true
            }
            writePermission?.cancel()
        }

        func handleDisplaysDidSleep() {
            // Escape can make loginwindow request display sleep even while we hold the idle assertion.
            guard let power, operations.isLocked(), sessionLocked ? canStayLocked : !unresolved.isEmpty else {
                interrupt()
                return
            }
            Self.logger.notice("macOS put the displays to sleep during locked monitor standby")
            lockedDisplaySlept = sessionLocked
            writePermission?.cancel()
            // Restore the signal even if a DDC wake is already running.
            power.declareUserActivity()
        }

        func startObserving() {
            guard wakeMonitor == nil else { return }
            Self.inUse = true
            wakeMonitor = observeWorkspace()
        }

        private func begin() {
            isBusy = true
            stopRequested = false
        }

        private func finish() {
            isBusy = false
            if unresolved.isEmpty {
                releaseHolds()
            } else if !terminating {
                startBackgroundRecovery()
            }
        }

        /// Nothing is unresolved and no session is running: let macOS and the helper go.
        private func releaseHolds() {
            releasePower()
            disarmHelper()
        }

        private func releasePower() {
            power?.release()
            power = nil
        }

        private func disarmHelper() {
            helper?.disarm()
            helper = nil
        }

        /// Called when the Idle Timer or follow mode changed. An automatic session that is no
        /// longer authorized stops holding the displays; the normal recovery wakes them.
        func automaticAuthorizationChanged() {
            guard isBusy, let activeAutomatic, !activeAutomatic.authorized() else { return }
            Self.logger.notice("Automatic monitor standby no longer authorized; restoring the displays")
            interrupt()
        }

        private func run(
            enrolling candidate: StandbyTarget?, automaticEntry: AutomaticStandbyEntry? = nil
        ) async -> StandbyEnrollmentResult {
            let automatic = automaticEntry != nil
            begin()
            activeAutomatic = automaticEntry
            defer {
                activeAutomatic = nil
                finish()
            }

            guard let targets = await operations.targets(), !targets.isEmpty else {
                await useNativeFallback(enrolling: candidate, automatic: automatic)
                return .couldNotStart
            }
            let setup = Set(targets.map(\.route))
            revokeChangedRoutes(in: setup)
            let entries = targets.map { qualification(for: $0.route, setup: setup) }
            let selected = candidate.map { candidate in targets.filter { $0 == candidate } } ?? targets
            guard !selected.isEmpty,
                  candidate != nil || entries.allSatisfy(qualifications.contains)
            else {
                await useNativeFallback(enrolling: candidate, automatic: automatic)
                return .couldNotStart
            }
            guard await entryChecksPass(selected, enrolling: candidate, automatic: automatic),
                  await lockPrerequisitesMet(enrolling: candidate, automatic: automatic)
            else { return .couldNotStart }
            // Backing out costs nothing yet. Check before the hold so a start that ran late is not
            // locked in after macOS would already have acted.
            if let automaticEntry, !automaticEntry.readyToLock(.beforeHold, nil) {
                return .couldNotStart
            }
            guard let power = operations.assertDisplaySleep() else {
                await useNativeFallback(enrolling: candidate, automatic: automatic)
                return .couldNotStart
            }
            self.power = power
            let assertionDeadline = operations.now() + StandbyPolicy.assertionHoldLimit
            // Last checks before the automatic lock: a person who came back, a changed timeout, a
            // foreign hold, a changed setup or a different monitor topology must not be locked out.
            // The native timeout stays in charge.
            let own = power.assertionID
            var automaticGuard: (@MainActor @Sendable () -> Bool)?
            if let automaticEntry {
                automaticGuard = await automaticLockGuard(
                    automaticEntry, targets: targets, selected: selected, own: own
                )
                guard automaticGuard != nil else {
                    releasePower()
                    return .couldNotStart
                }
            }
            guard await operations.confirmLock(automaticGuard) else {
                releasePower()
                await useNativeFallback(enrolling: candidate, automatic: automatic)
                return .couldNotStart
            }
            guard await waitForInvocationRelease(), let baseline = operations.input() else {
                return .couldNotStart
            }
            let id = UUID()
            let records = selected.map {
                StandbyRecord(session: id, route: $0.route, proxy: $0.proxy, bootSession: operations.bootSession)
            }
            guard let helper = await operations.startHelper(records) else {
                // Locked already: say why standby did not start, and sleep the displays as usual.
                helperUnavailable = true
                Self.logger.error("Monitor standby could not start its helper after the lock")
                await useNativeFallback(enrolling: candidate, automatic: automatic)
                return .couldNotStart
            }
            self.helper = helper
            sessionLocked = true
            lockedDisplaySlept = false
            defer { sessionLocked = false }
            let session = LockedSession(
                selected: selected, records: records, topology: targets,
                assertionDeadline: assertionDeadline, helper: helper
            )
            let (result, end) = await runLocked(
                session, baseline: baseline, power: power,
                enrollment: candidate.map { qualification(for: $0.route, setup: setup) }
            )
            if end == .journalFailed, StandbyPolicy.inputUnchanged(since: baseline, in: operations.input()) {
                await useNativeFallback(enrolling: candidate, automatic: automatic)
            }
            return result
        }

        private func entryChecksPass(
            _ selected: [StandbyTarget], enrolling candidate: StandbyTarget?, automatic: Bool
        ) async -> Bool {
            guard layoutReadable(for: selected, automatic: automatic) else {
                await useNativeFallback(enrolling: candidate, automatic: automatic)
                return false
            }
            guard await preflight(selected), !stopRequested, !Task.isCancelled else {
                if !stopRequested, !Task.isCancelled {
                    revoke(selected)
                    await useNativeFallback(enrolling: candidate, automatic: automatic)
                }
                return false
            }
            return true
        }

        /// Nothing is locked yet, so everything that standby needs later is checked now: the helper
        /// that relaunches Dimmerly after a crash, and a journal that can be written. Otherwise the
        /// Mac would lock and then be unable to enter standby.
        private func lockPrerequisitesMet(enrolling candidate: StandbyTarget?, automatic: Bool) async -> Bool {
            guard operations.helperAvailable() else {
                helperUnavailable = true
                Self.logger.error("Monitor standby unavailable: the helper cannot be started")
                await useNativeFallback(enrolling: candidate, automatic: automatic)
                return false
            }
            guard record(unresolved) else {
                await useNativeFallback(enrolling: candidate, automatic: automatic)
                return false
            }
            helperUnavailable = false
            return true
        }

        private func runLocked(
            _ session: LockedSession, baseline: [Double], power: StandbyDisplayPower,
            enrollment: StandbyQualification?
        ) async -> (StandbyEnrollmentResult, CycleEnd) {
            var baseline = baseline
            var cycle = 0
            while canStayLocked, operations.now() < session.assertionDeadline,
                  activeAutomatic?.authorized() ?? true
            {
                writePermission = StandbyEntryPermission(helperRunning: session.helper.isRunning)
                let failure = await enter(session, baseline: baseline)
                let outcome: CycleEnd
                if let failure {
                    outcome = failure
                } else {
                    let limit = enrollment == nil
                        ? session.assertionDeadline
                        : min(operations.now() + StandbyPolicy.enrollmentHold, session.assertionDeadline)
                    outcome = await hold(session.selected, topology: session.topology, baseline: baseline, until: limit)
                }
                writePermission = nil

                let end = cycleEnd(
                    outcome, baseline: baseline, afterFirstCycle: cycle > 0, enrolling: enrollment != nil
                )
                if end == .wakeInput, cycle > 0 || !unresolved.isEmpty, canStayLocked {
                    power.declareUserActivity()
                }
                // A second display-sleep notification during recovery must also be observed below.
                lockedDisplaySlept = false
                let awake = await recover()
                let verifiedStandby = outcome == .deadline || outcome == .wakeInput
                if end == .badReadback || (verifiedStandby && !awake) {
                    revoke(session.selected)
                }
                if let enrollment {
                    return (enrollmentResult(enrollment, end: end, entered: failure == nil, awake: awake), end)
                }
                guard end == .wakeInput || end == .displaySlept || lockedDisplaySlept,
                      awake, journalAvailable, session.helper.isRunning(),
                      let nextBaseline = await waitToReenter(until: session.assertionDeadline)
                else { return (.interrupted, end) }
                baseline = nextBaseline
                cycle += 1
            }
            return (.couldNotStart, .aborted)
        }

        private func enrollmentResult(
            _ enrollment: StandbyQualification, end: CycleEnd, entered: Bool, awake: Bool
        ) -> StandbyEnrollmentResult {
            guard awake else { return .failed }
            if lockedDisplaySlept || end == .displaySlept || end == .wakeInput {
                return .interrupted
            }
            guard entered else { return .couldNotStart }
            return end == .deadline && !stopRequested && !Task.isCancelled ? .passed(enrollment) : .interrupted
        }

        private func cycleEnd(
            _ outcome: CycleEnd, baseline: [Double], afterFirstCycle: Bool, enrolling: Bool
        ) -> CycleEnd {
            if outcome == .badReadback || outcome == .journalFailed {
                return outcome
            }
            if lockedDisplaySlept {
                return .displaySlept
            }
            if outcome == .aborted, afterFirstCycle || !unresolved.isEmpty || enrolling,
               let current = operations.input(), StandbyPolicy.newInput(since: baseline, in: current)
            {
                return .wakeInput
            }
            return outcome
        }

        private func waitToReenter(until limit: ContinuousClock.Instant) async -> [Double]? {
            Self.logger.notice("Holding the display signal while the console is locked")
            var idleDeadline = operations.now() + StandbyPolicy.lockedIdleGrace
            var baseline = operations.input()
            while canStayLocked, operations.now() < limit {
                if lockedDisplaySlept {
                    lockedDisplaySlept = false
                    idleDeadline = operations.now() + StandbyPolicy.lockedIdleGrace
                }
                guard let current = operations.input(), let prior = baseline else { return nil }
                if StandbyPolicy.newInput(since: prior, in: current) {
                    baseline = current
                    idleDeadline = operations.now() + StandbyPolicy.lockedIdleGrace
                }
                if operations.now() >= idleDeadline, operations.keysReleased() {
                    Self.logger.notice("Locked console is idle, re-entering monitor standby")
                    return current
                }
                await operations.sleep(StandbyPolicy.inputPoll)
            }
            return nil
        }

        private func waitForInvocationRelease() async -> Bool {
            let deadline = operations.now() + StandbyPolicy.invocationReleaseLimit
            var releasedAt: ContinuousClock.Instant?
            while !stopRequested, !Task.isCancelled, operations.isLocked(), operations.now() <= deadline {
                let now = operations.now()
                if operations.keysReleased() {
                    if let releasedAt, now >= releasedAt + StandbyPolicy.invocationReleaseGrace {
                        return true
                    }
                    releasedAt = releasedAt ?? now
                } else {
                    releasedAt = nil
                }
                await operations.sleep(StandbyPolicy.shortPoll)
            }
            return false
        }

        /// A readable, non-empty layout that contains every selected target. Anything else is a veto.
        private func layoutCovers(_ selected: [StandbyTarget]) -> [UInt32: CGRect]? {
            guard let layout = operations.displayLayout(), !layout.isEmpty,
                  selected.allSatisfy({ layout[$0.id] != nil })
            else { return nil }
            return layout
        }

        /// Final pre-lock validation for an automatic start; nil means stand down and leave sleep to macOS.
        private func automaticLockGuard(
            _ entry: AutomaticStandbyEntry, targets: [StandbyTarget], selected: [StandbyTarget], own: UInt32?
        ) async -> (@MainActor @Sendable () -> Bool)? {
            // Taken before the enumeration so a reconfiguration after it cannot pass: the dispatch
            // compares this snapshot again, covering a new screen or a moved origin with every
            // original display id still active. An unreadable layout is a veto.
            guard let layout = layoutCovers(selected) else {
                Self.logger.notice("Automatic monitor standby cancelled before lock: display layout unreadable")
                return nil
            }
            // The full target list, not only its routes: a changed display id, proxy or origin
            // must also stop the lock.
            guard await operations.targets() == targets, entry.readyToLock(.beforeLock, own) else { return nil }
            Self.logger.notice("Automatic monitor standby requesting lock")
            return { [weak self] in
                guard let self, !stopRequested, !terminating, !Task.isCancelled,
                      selected.allSatisfy(operations.targetIsActive)
                else { return false }
                guard layoutCovers(selected) == layout else {
                    Self.logger.notice("Automatic monitor standby cancelled before lock: display layout changed")
                    return false
                }
                return entry.readyToLock(.beforeLock, own)
            }
        }

        private func layoutReadable(for selected: [StandbyTarget], automatic: Bool) -> Bool {
            guard layoutCovers(selected) == nil else { return true }
            let reason = "display layout unreadable or missing a monitor"
            let prefix = automatic ? "Automatic monitor standby cancelled before the hold" : "Standby unavailable"
            Self.logger.notice("\(prefix, privacy: .public): \(reason, privacy: .public)")
            return false
        }

        private func useNativeFallback(enrolling candidate: StandbyTarget?, automatic: Bool = false) async {
            guard candidate == nil, !automatic, !stopRequested, !Task.isCancelled else { return }
            Self.logger.notice("Monitor standby preflight fell back to native display sleep")
            await sleepNormally()
        }

        /// The only way this class turns displays off. It cuts their signal, so it waits for a verified
        /// wake, whatever brought us here.
        private func sleepNormally() async {
            guard unresolved.isEmpty else {
                Self.logger.error("Not using display sleep: a monitor may still be in standby")
                operations.showPendingWakeAlert()
                return
            }
            await operations.native()
        }

        private func qualification(for route: StandbyRoute, setup: Set<StandbyRoute>) -> StandbyQualification {
            StandbyQualification(route: route, setup: setup)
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
                guard !stopRequested, !Task.isCancelled, await operations.read(target) == 1 else { return false }
            }
            return true
        }

        /// Puts the monitors in standby one after the other. Nil when all of them confirmed it.
        private func enter(_ session: LockedSession, baseline: [Double]) async -> CycleEnd? {
            guard let permission = writePermission else { return .aborted }
            var entered: [StandbyTarget] = []
            for (target, saved) in zip(session.selected, session.records) {
                guard await mayGoOn(session, entered: entered, baseline: baseline, permission: permission) else {
                    return .aborted
                }
                var next = unresolved
                next.add([saved])
                guard record(next) else { return .journalFailed }
                let result = await operations.standby(target, session.topology, baseline, permission) { [weak self] in
                    // The write was stuck in the driver and has gone out by now, even if the record
                    // was resolved in the meantime.
                    self?.adopt([saved])
                }
                if result == .aborted {
                    // Nothing was sent, so there is nothing to wake.
                    resolve(saved)
                } else {
                    entered.append(target)
                }
                guard await mayGoOn(session, entered: entered, baseline: baseline, permission: permission),
                      case let .readback(value) = result
                else { return .aborted }
                guard let mode = value, StandbyPowerMode.isStandby(mode) else { return .badReadback }
                Self.logger.notice("Verified monitor standby with D6 readback \(mode)")
            }
            return nil
        }

        private func mayGoOn(
            _ session: LockedSession, entered: [StandbyTarget], baseline: [Double],
            permission: StandbyEntryPermission
        ) async -> Bool {
            guard canHold(permission),
                  await checkTopology(session.topology, entered: entered, baseline: baseline, permission: permission)
            else { return false }
            return canHold(permission) && StandbyPolicy.inputUnchanged(since: baseline, in: operations.input())
        }

        private func hold(
            _ entered: [StandbyTarget], topology: [StandbyTarget], baseline: [Double],
            until limit: ContinuousClock.Instant
        ) async -> CycleEnd {
            guard let permission = writePermission else { return .aborted }
            var nextTopologyCheck = operations.now() + StandbyPolicy.topologyInterval
            while canHold(permission), let current = operations.input() {
                if StandbyPolicy.newInput(since: baseline, in: current) {
                    let key = StandbyPolicy.newInput(since: Array(baseline.prefix(2)), in: Array(current.prefix(2)))
                    let category = key ? "key" : "click"
                    Self.logger.notice("Monitor standby wake input: \(category, privacy: .public)")
                    return .wakeInput
                }
                if operations.now() >= limit {
                    return .deadline
                }
                await operations.sleep(StandbyPolicy.inputPoll)
                if operations.now() >= nextTopologyCheck {
                    guard await checkTopology(
                        topology, entered: entered, baseline: baseline, permission: permission
                    ) else { return .aborted }
                    nextTopologyCheck = operations.now() + StandbyPolicy.topologyInterval
                }
            }
            return .aborted
        }

        private func checkTopology(
            _ topology: [StandbyTarget], entered: [StandbyTarget], baseline: [Double],
            permission: StandbyEntryPermission
        ) async -> Bool {
            let current = await operations.targets()
            if current == topology {
                return true
            }
            guard !entered.isEmpty, canHold(permission),
                  StandbyPolicy.inputUnchanged(since: baseline, in: operations.input())
            else { return false }
            let activeRoutes = Set(current?.map(\.route) ?? [])
            let dropped = entered.filter { !activeRoutes.contains($0.route) && !operations.targetIsActive($0) }
            if !dropped.isEmpty {
                revoke(dropped)
            }
            return false
        }

        private func canHold(_ permission: StandbyEntryPermission) -> Bool {
            canStayLocked && permission.allowsWrite
        }

        private var canStayLocked: Bool {
            !stopRequested && !Task.isCancelled && operations.isLocked()
        }
    }

    // MARK: - Unresolved monitors

    extension DisplayStandbyCoordinator {
        /// Saves and then takes over a new state. False, with nothing changed, when it cannot be saved.
        private func record(_ next: StandbyUnresolved) -> Bool {
            do {
                try operations.persist(next)
            } catch {
                Self.logger.error("Could not save monitor standby recovery journal: \(error)")
                journalAvailable = false
                return false
            }
            journalAvailable = true
            apply(next)
            return true
        }

        /// Takes over a state that is true whether or not it can be saved. A stale copy on disk only
        /// means that the next launch checks the monitor again.
        private func settle(_ next: StandbyUnresolved) {
            if !record(next) {
                apply(next)
            }
            if !isBusy {
                finish()
            }
        }

        private func apply(_ next: StandbyUnresolved) {
            unresolved = next
            if next.isEmpty {
                recoveryStarted = nil
                waitingExpired = false
            }
            updateDDCHold()
        }

        private func resolve(_ saved: StandbyRecord) {
            var next = unresolved
            next.records.removeAll { $0 == saved }
            settle(next)
        }

        /// Takes in records that something else knows about: the crash helper, or a late driver call.
        func adopt(_ records: [StandbyRecord]) {
            var next = unresolved
            next.add(records)
            guard next != unresolved else { return }
            Self.logger.error("A monitor may be in standby without a record; recovering it")
            settle(next)
        }

        /// The person sees a picture on every monitor. Driver calls still under way are stopped; one that
        /// turns out to have sent standby anyway comes back through `adopt`.
        func confirmPictureIsBack() {
            guard !terminating, needsAttention else { return }
            Self.logger.notice("The person confirmed the picture is back")
            interrupt()
            operations.cancelIO()
            settle(.init())
        }

        private func updateDDCHold() {
            operations.holdDDC(StandbyDDCHold(routes: waitingExpired ? [] : Set(unresolved.records.map(\.route))))
        }

        // MARK: - Recovery

        /// Runs a recovery outside a session.
        private func runRecovery(_ work: () async -> Void) async {
            begin()
            isRecovering = true
            await work()
            isRecovering = false
            finish()
        }

        func recoverPending() async {
            guard !terminating, !isBusy, !unresolved.isEmpty else { return }
            await runRecovery { await self.recover() }
        }

        /// Recovery at launch. Returns when it is done or after the launch grace period, whichever is
        /// first, so a monitor that will not answer cannot hold up shortcuts, schedules and the Idle
        /// Timer. Recovery carries on in the background and Settings shows its state.
        func recoverPendingAtLaunch() async {
            var finished = false
            Task {
                await recoverPending()
                finished = true
            }
            let deadline = operations.now() + StandbyPolicy.launchRecoveryGrace
            while !finished, operations.now() < deadline {
                await operations.sleep(StandbyPolicy.shortPoll)
            }
        }

        /// Wake Monitors Now, and Try Again for a journal or helper that could not be used.
        func retryRecovery() async {
            guard !terminating, !isBusy else { return }
            helperUnavailable = helperUnavailable && !operations.helperAvailable()
            recoveryStarted = nil
            waitingExpired = false
            updateDDCHold()
            await recoverPending()
            if !journalAvailable {
                _ = record(unresolved)
            }
        }

        /// Keeps the signal and starts the clock of `recoveryHoldLimit`.
        private func startWaiting() {
            recoveryStarted = recoveryStarted ?? operations.now()
            power = power ?? operations.assertDisplaySleep()
        }

        private func checkWaitingLimit() {
            guard !waitingExpired, !unresolved.isEmpty, let recoveryStarted,
                  operations.now() >= recoveryStarted + StandbyPolicy.recoveryHoldLimit
            else { return }
            Self.logger.error("Monitor wake still unconfirmed after the hold limit; releasing controls")
            waitingExpired = true
            updateDDCHold()
            operations.showPendingWakeAlert()
        }

        /// True when nothing is unresolved any more.
        @discardableResult
        private func recover(until limit: ContinuousClock.Instant? = nil) async -> Bool {
            guard !unresolved.isEmpty else { return true }
            startWaiting()
            let budget = operations.now() + StandbyPolicy.wakeBudget
            let deadline = min(budget, limit ?? budget)
            var modes: [String] = []
            repeat {
                let started = operations.now()
                modes = await recoverOnce(until: limit)
                // Without a record another pass cannot settle anything.
                guard !unresolved.records.isEmpty, started < deadline else { break }
                let next = min(started + StandbyPolicy.recoveryInterval, deadline)
                await operations.sleep(max(.zero, next - operations.now()))
            } while !Task.isCancelled && (limit.map { operations.now() < $0 } ?? true)
            guard !unresolved.isEmpty else { return true }
            let readbacks = modes.joined(separator: ", ")
            Self.logger.error("Monitor standby wake remains pending; D6 readback: \(readbacks, privacy: .public)")
            return false
        }

        /// One wake for everything unresolved. Returns the readbacks that were not 01.
        private func recoverOnce(until limit: ContinuousClock.Instant? = nil) async -> [String] {
            defer { lastRecoveryEnded = operations.now() }
            var modes: [String] = []
            for saved in unresolved.records {
                if let limit, Task.isCancelled || operations.now() >= limit {
                    return modes
                }
                // The person can confirm the picture while a pass runs.
                guard unresolved.records.contains(saved) else { continue }
                switch await operations.wake(saved) {
                case .verified:
                    guard unresolved.records.contains(saved) else { continue }
                    Self.logger.notice("Verified monitor wake with D6 readback 01")
                    resolve(saved)
                case let .unverified(mode):
                    modes.append(mode.map { String(format: "%02X", $0) } ?? "unavailable")
                }
            }
            if unresolved.unidentified {
                await operations.wakeAll()
            }
            return modes
        }

        private func startBackgroundRecovery() {
            startWaiting()
            guard retryTask == nil else { return }
            let initialInput = operations.input()
            let firstRetry = operations.now() + StandbyPolicy.minimumRetryInterval
            retryTask = Task { [weak self] in
                defer { self?.retryTask = nil }
                var baseline = initialInput
                var delay = StandbyPolicy.minimumRetryInterval
                var nextRetry = firstRetry
                while let self, !unresolved.isEmpty, !terminating {
                    checkWaitingLimit()
                    if !isBusy {
                        let input = operations.input()
                        let triggered = baseline.flatMap { prior in
                            input.map { StandbyPolicy.newInput(since: prior, in: $0) }
                        } ?? false
                        baseline = baseline ?? input
                        let retryAllowed = lastRecoveryEnded.map {
                            operations.now() >= $0 + StandbyPolicy.minimumRetryInterval
                        } ?? true
                        if retryAllowed, triggered || operations.now() >= nextRetry {
                            baseline = input ?? baseline
                            await runRecovery { _ = await self.recoverOnce() }
                            delay = triggered
                                ? StandbyPolicy.minimumRetryInterval
                                : min(delay * 2, StandbyPolicy.maximumRetryInterval)
                            nextRetry = operations.now() + delay
                        }
                    }
                    if !unresolved.isEmpty {
                        await operations.sleep(StandbyPolicy.inputPoll)
                    }
                }
            }
        }

        // MARK: - Quit

        /// Wakes what is in standby, for at most `quitBudget`. The helper stays armed only if something
        /// is still unresolved and no updater is about to replace the app: after an update the journal
        /// is what carries on.
        func prepareToQuit(updating: Bool = false) async {
            if let quitTask {
                await quitTask.value
                return
            }
            terminating = true
            interrupt()
            let deadline = operations.now() + StandbyPolicy.quitBudget
            let task = Task {
                await recoverBeforeQuit(until: deadline)
                operations.cancelIO()
                if updating || unresolved.isEmpty {
                    disarmHelper()
                }
            }
            quitTask = task
            await task.value
        }

        private func recoverBeforeQuit(until deadline: ContinuousClock.Instant) async {
            while isBusy, operations.now() < deadline {
                await operations.sleep(StandbyPolicy.shortPoll)
            }
            guard !unresolved.isEmpty, !isBusy, operations.now() < deadline else { return }
            begin()
            let recovery = Task {
                await runRecovery { await self.recover(until: deadline) }
            }
            // Queued I/O may outlive cancellation.
            while isBusy, operations.now() < deadline {
                await operations.sleep(StandbyPolicy.shortPoll)
            }
            recovery.cancel()
        }
    }
#endif
