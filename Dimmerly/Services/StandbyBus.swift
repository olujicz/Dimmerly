//
//  StandbyBus.swift
//  Dimmerly
//
//  Runs the standby driver calls on the DDC queue with a time limit, and takes away a call's right to
//  touch the monitor when the limit passes.
//

#if !APPSTORE
    import Foundation
    import Observation
    import Synchronization

    /// The right of one standby call to talk to a monitor. Every send and every receive asks it first, so
    /// after `cancel()` a call that is still queued never starts and one that is running does nothing more.
    /// A request already handed to the driver cannot be taken back; `sentStandby` then says so.
    final class StandbyIOTicket: Sendable {
        enum Phase: Equatable {
            case queued
            case running(since: ContinuousClock.Instant)
            case returned
        }

        private struct State {
            var phase = Phase.queued
            var cancelled = false
            var sentStandby = false
        }

        private let state = Mutex(State())

        var phase: Phase {
            state.withLock { $0.phase }
        }

        /// Whether a standby write was handed to the driver. Final once `cancel()` has returned.
        var sentStandby: Bool {
            state.withLock { $0.sentStandby }
        }

        func start() -> Bool {
            state.withLock { state in
                guard !state.cancelled else { return false }
                state.phase = .running(since: .now)
                return true
            }
        }

        func finish() {
            state.withLock { $0.phase = .returned }
        }

        /// Asked directly before each driver request. The claim and `cancel()` share one lock, so a write
        /// is either refused or on record, never unknown.
        func claim(standby: Bool = false) -> Bool {
            state.withLock { state in
                guard !state.cancelled else { return false }
                state.sentStandby = state.sentStandby || standby
                return true
            }
        }

        func cancel() {
            state.withLock { $0.cancelled = true }
        }
    }

    /// Standby's share of the one serial DDC queue.
    ///
    /// A call may wait `limit` for its turn and then run for `limit`. The driver offers no way to cancel a
    /// call, so one that overruns keeps the queue, and with it all other DDC work, until it returns.
    /// Standby is then off for the rest of this run, and no further standby call is queued behind it.
    @MainActor
    @Observable
    final class StandbyBus {
        /// A call overran its limit in this run of the app. Stays set even if the call returns.
        private(set) var isStalled = false
        /// Calls given up on that the queue has not come back from.
        @ObservationIgnored private var overdue = 0
        @ObservationIgnored private let limit: Duration
        @ObservationIgnored private let sleep: (Duration) async -> Void
        @ObservationIgnored private let submit: (@escaping @Sendable () -> Void) -> Void

        init(
            limit: Duration = StandbyPolicy.ioLimit,
            sleep: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) },
            submit: @escaping (@escaping @Sendable () -> Void) -> Void
        ) {
            self.limit = limit
            self.sleep = sleep
            self.submit = submit
        }

        /// Returns nil when the call was refused or ran out of time; the ticket is cancelled by then.
        /// `onReturn` runs once the queue is done with the call, in time or not.
        func run<Value: Sendable>(
            ticket: StandbyIOTicket = StandbyIOTicket(),
            onReturn: @escaping @MainActor @Sendable () -> Void = {},
            _ work: @escaping @Sendable (StandbyIOTicket) -> Value
        ) async -> Value? {
            guard overdue == 0 else {
                ticket.cancel()
                return nil
            }
            return await withCheckedContinuation { continuation in
                let reply = FirstReply(continuation)
                let clock = Task {
                    await sleep(limit)
                    if case let .running(started) = ticket.phase {
                        await sleep(max(.zero, started + limit - .now))
                    }
                    guard !Task.isCancelled else { return }
                    ticket.cancel()
                    switch ticket.phase {
                    case .returned: return // The result is on its way.
                    case .running: isStalled = true
                    case .queued: break
                    }
                    overdue += 1
                    reply.finish(nil)
                }
                submit {
                    let value = ticket.start() ? work(ticket) : nil
                    ticket.finish()
                    Task { @MainActor in
                        clock.cancel()
                        onReturn()
                        if !reply.finish(value) {
                            self.overdue -= 1
                        }
                    }
                }
            }
        }
    }

    /// Resumes a continuation once, whichever of the call and the clock gets there first.
    @MainActor
    private final class FirstReply<Value: Sendable> {
        private var continuation: CheckedContinuation<Value?, Never>?

        init(_ continuation: CheckedContinuation<Value?, Never>) {
            self.continuation = continuation
        }

        @discardableResult
        func finish(_ value: Value?) -> Bool {
            guard let continuation else { return false }
            self.continuation = nil
            continuation.resume(returning: value)
            return true
        }
    }
#endif
