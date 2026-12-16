//
//  DisplayStandbyCoordinator+Limits.swift
//  Dimmerly
//

#if !APPSTORE
    import Foundation

    /// Resumes a continuation once, whichever of the call and the clock gets there first.
    @MainActor
    private final class FirstResult<Value: Sendable> {
        private var continuation: CheckedContinuation<Value?, Never>?
        private var timer: Task<Void, Never>?

        init(_ continuation: CheckedContinuation<Value?, Never>) {
            self.continuation = continuation
        }

        func arm(_ timer: Task<Void, Never>) {
            self.timer = timer
            if continuation == nil {
                timer.cancel()
            }
        }

        func finish(_ value: Value?) {
            guard let continuation else { return }
            self.continuation = nil
            timer?.cancel()
            continuation.resume(returning: value)
        }
    }

    extension DisplayStandbyCoordinator {
        /// Runs a driver call and gives up on it after `ioLimit`. A call that is stuck inside the
        /// driver cannot be cancelled and may finish later; its result is dropped. This keeps a stalled
        /// call from holding the coordinator busy, and with it the Idle Timer and Turn Displays Off.
        func limited<Value: Sendable>(_ call: @escaping () async -> Value) async -> Value? {
            let limit = operations.ioLimit
            return await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
                let first = FirstResult(continuation)
                Task { await first.finish(call()) }
                first.arm(Task {
                    try? await Task.sleep(for: limit)
                    first.finish(nil)
                })
            }
        }

        func limitedTargets() async -> [StandbyTarget]? {
            let operations = operations
            return await limited { await operations.targets() } ?? nil
        }

        func limitedRead(_ target: StandbyTarget) async -> UInt16? {
            let operations = operations
            return await limited { await operations.read(target) } ?? nil
        }

        func limitedStandby(
            _ target: StandbyTarget, _ topology: [StandbyTarget], _ baseline: [Double],
            _ permission: StandbyEntryPermission
        ) async -> StandbySetResult {
            let operations = operations
            // A call that never returned may have sent the write, so it counts as a write with no readback.
            return await limited { await operations.standby(target, topology, baseline, permission) }
                ?? .readback(nil)
        }

        func limitedWake(_ record: StandbyRecord) async -> StandbyWakeResult {
            let operations = operations
            return await limited { await operations.wake(record) } ?? .unverified()
        }

        func limitedProbe() async -> Bool {
            let operations = operations
            return await limited { await operations.recoverQuarantinedJournal() } ?? false
        }

        /// Whether the journal can be written, learned before anything is locked.
        func journalWritable() -> Bool {
            guard journalAvailable else { return false }
            do {
                try operations.checkJournal(pending)
                return true
            } catch {
                Self.logger.error("Monitor standby unavailable: the wake journal cannot be written: \(error)")
                journalAvailable = false
                return false
            }
        }

        /// Starts the clock after which a monitor that never confirms stops holding controls back.
        func noteRecoveryStarted() {
            guard recoveryStarted == nil, !pending.isEmpty else { return }
            let started = operations.now()
            recoveryStarted = started
            holdExpiryTask?.cancel()
            let limit = operations.holdLimit
            holdExpiryTask = Task { [weak self] in
                // The real clock: the limit is about waiting for hardware, not about the fake one.
                try? await Task.sleep(for: limit)
                guard !Task.isCancelled else { return }
                self?.expireRecoveryHold(started: started)
            }
        }

        private func expireRecoveryHold(started: ContinuousClock.Instant) {
            guard !recoveryGaveUp, !pending.isEmpty, recoveryStarted == started else { return }
            recoveryGaveUp = true
            Self.logger.error("Monitor wake still unconfirmed after the hold limit; releasing controls")
            updateDDCHold()
        }
    }
#endif
