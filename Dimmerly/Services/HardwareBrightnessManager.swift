//
//  HardwareBrightnessManager.swift
//  Dimmerly
//
//  Manages DDC/CI hardware display control for external monitors.
//  Provides brightness, volume, input source, and power mode control
//  via the DDC/CI protocol, integrating with BrightnessManager for
//  hybrid software+hardware control.
//
//  This manager is only available in direct distribution builds (#if !APPSTORE)
//  because DDC requires IOKit access incompatible with the App Sandbox.
//
//  Known limitations:
//  - DDC transactions are slow (~40ms each). All DDC I/O is dispatched to
//    a serial background queue to avoid blocking the main thread.
//  - Writes are rate-limited (minimum 50ms between writes to the same display)
//    to prevent overwhelming the monitor's embedded MCU.
//  - VCP reads are cached with a configurable polling interval (default 5s)
//    to avoid excessive I2C traffic.
//  - Display capability probing happens once per connection (~360ms).
//  - Some monitors take 100–200ms to apply DDC changes — UI feedback may lag.
//  - Monitors may silently clamp or ignore out-of-range values.
//

#if !APPSTORE

    import CoreGraphics
    import Foundation
    import Synchronization

    // MARK: - DDC Interface Protocol

    /// Abstraction over DDC I/O for testability.
    ///
    /// Production code uses `DefaultDDCInterface` which delegates to `DDCController`.
    /// Tests inject a mock conformance to avoid real hardware interaction.
    ///
    /// All methods are `nonisolated` and synchronous — callers must dispatch to a
    /// background queue to avoid blocking the main thread.
    protocol DDCInterface: Sendable {
        /// Reads a VCP code from a display.
        func read(vcp: VCPCode, for displayID: CGDirectDisplayID) -> DDCReadResult?
        /// Runs consecutive reads of one display as a batch that may share transport lookup.
        func withReadBatch<Result>(
            for displayID: CGDirectDisplayID,
            _ body: (_ read: (VCPCode) -> DDCReadResult?) -> Result
        ) -> Result
        /// Writes a VCP code value to a display.
        func write(vcp: VCPCode, value: UInt16, for displayID: CGDirectDisplayID) -> Bool
        /// Probes a display for DDC capabilities.
        func probeCapabilities(
            for displayID: CGDirectDisplayID,
            skippingBrightness: Bool
        ) -> HardwareDisplayCapability
    }

    extension DDCInterface {
        /// Without a batching transport, each read stands alone.
        func withReadBatch<Result>(
            for displayID: CGDirectDisplayID,
            _ body: (_ read: (VCPCode) -> DDCReadResult?) -> Result
        ) -> Result {
            body { vcp in read(vcp: vcp, for: displayID) }
        }
    }

    /// Default DDC interface that delegates to the real DDCController.
    struct DefaultDDCInterface: DDCInterface {
        func read(vcp: VCPCode, for displayID: CGDirectDisplayID) -> DDCReadResult? {
            DDCController.read(vcp: vcp, for: displayID)
        }

        func withReadBatch<Result>(
            for displayID: CGDirectDisplayID,
            _ body: (_ read: (VCPCode) -> DDCReadResult?) -> Result
        ) -> Result {
            DDCController.withReadBatch(for: displayID, body)
        }

        func write(vcp: VCPCode, value: UInt16, for displayID: CGDirectDisplayID) -> Bool {
            DDCController.write(vcp: vcp, value: value, for: displayID)
        }

        func probeCapabilities(
            for displayID: CGDirectDisplayID,
            skippingBrightness: Bool
        ) -> HardwareDisplayCapability {
            HardwareDisplayCapability.probe(
                displayID: displayID,
                skippingBrightness: skippingBrightness
            )
        }
    }

    private struct HardwareReadValues {
        /// The VCP codes a full read covers, in bus order.
        static let codes: [VCPCode] = [.brightness, .contrast, .volume, .audioMute, .inputSource]

        let brightness: Double?
        let contrast: Double?
        let volume: Double?
        let muted: Bool?
        let inputSource: InputSource?

        init(results: [VCPCode: DDCReadResult]) {
            func level(_ vcp: VCPCode) -> Double? {
                guard let result = results[vcp], result.maxValue > 0 else { return nil }
                return Double(result.currentValue) / Double(result.maxValue)
            }
            brightness = level(.brightness)
            contrast = level(.contrast)
            volume = level(.volume)
            // Non-continuous VCP codes return the value in the low byte only.
            muted = results[.audioMute].map { ($0.currentValue & 0xFF) == 1 }
            inputSource = results[.inputSource].flatMap { InputSource(rawValue: $0.currentValue & 0xFF) }
        }
    }

    /// Manages hardware (DDC/CI) display control for external monitors.
    ///
    /// Responsibilities:
    /// - Probes displays for DDC capability on connection
    /// - Reads/writes hardware brightness, contrast, volume, input source
    /// - Caches VCP reads to minimize I2C traffic
    /// - Rate-limits writes to prevent MCU overload
    /// - Integrates with BrightnessManager for hybrid control
    ///
    /// Thread safety: observable state is updated on @MainActor.
    /// DDC I/O is dispatched to a serial background queue.
    @MainActor
    @Observable
    class HardwareBrightnessManager {
        #if DEBUG
            /// Screenshot runs (`DIMMERLY_SCREENSHOT`) get an isolated instance; see `ScreenshotStage`.
            static let shared = ScreenshotStage.isActive
                ? ScreenshotStage.makeHardwareBrightnessManager()
                : HardwareBrightnessManager()
        #else
            static let shared = HardwareBrightnessManager()
        #endif

        // MARK: - Observable State

        /// Cached DDC capabilities per display (keyed by CGDirectDisplayID).
        /// Internal setter for @testable test access; set via probeAllDisplays() at runtime.
        var capabilities: [CGDirectDisplayID: HardwareDisplayCapability] = [:]

        /// Current hardware brightness values (0.0–1.0) per display.
        /// Updated from DDC reads and user writes.
        var hardwareBrightness: [CGDirectDisplayID: Double] = [:]

        /// Current hardware contrast values (0.0–1.0) per display.
        var hardwareContrast: [CGDirectDisplayID: Double] = [:]

        /// Current hardware volume values (0.0–1.0) per display.
        var hardwareVolume: [CGDirectDisplayID: Double] = [:]

        /// Current audio mute state per display (true = muted).
        var hardwareMute: [CGDirectDisplayID: Bool] = [:]

        /// Current input source per display.
        var activeInputSource: [CGDirectDisplayID: InputSource] = [:]

        /// Whether DDC hardware control is globally enabled.
        /// Controlled by AppSettings.ddcEnabled.
        private(set) var isEnabled: Bool = false

        /// True while an invalidated session is draining from the serial DDC queue.
        private(set) var isDisabling = false

        /// The active control mode.
        var controlMode: DDCControlMode = .hardware

        /// Enables experimental native backlight control for eligible external displays.
        /// Defaults off until the private DisplayServices path is validated on real hardware.
        private(set) var experimentalNativeBrightnessEnabled = false

        /// True only when the user opted in and hardware brightness control is active.
        var isExternalNativeBrightnessActive: Bool {
            isEnabled && controlMode == .hardware && experimentalNativeBrightnessEnabled
        }

        // MARK: - Private State

        /// Serial queue for DDC I/O operations (prevents interleaved transactions).
        /// Replaced only when a standby call is stuck in the driver.
        @ObservationIgnored private var ddcQueue = HardwareBrightnessManager.makeDDCQueue()

        private static func makeDDCQueue() -> DispatchQueue {
            DispatchQueue(label: "com.dimmerly.ddc", qos: .userInitiated)
        }

        /// Displays that brightness and other controls must leave alone: the coordinator's hold and any
        /// monitor whose standby call is still stuck.
        private let pausedDisplays = Mutex(StandbyDDCHold(routes: []))
        @ObservationIgnored private var standbyHold = StandbyDDCHold(routes: [])
        @ObservationIgnored private var stalledRoutes: Set<StandbyRoute> = []

        /// Set before the first standby call. Tests shorten it.
        @ObservationIgnored var standbyIOLimit = StandbyPolicy.ioLimit
        @ObservationIgnored private(set) lazy var standbyBus = StandbyBus(
            limit: standbyIOLimit,
            submit: { [weak self] work in self?.ddcQueue.async(execute: work) },
            stallChanged: { [weak self] routes, abandonQueue in
                self?.standbyStallChanged(routes, abandonQueue: abandonQueue)
            }
        )

        func setStandbyDDCHold(_ hold: StandbyDDCHold) {
            standbyHold = hold
            updatePausedDisplays()
        }

        private nonisolated func isStandbyIOPaused(for displayID: CGDirectDisplayID) -> Bool {
            pausedDisplays.withLock { $0.contains(displayID: displayID) }
        }

        /// Identifies the currently enabled DDC lifecycle. Queued work must carry a
        /// session and validate it immediately before I/O and again before publication.
        private let sessionGate = DDCSessionGate()

        /// Invalidates queued brightness I/O when native/DDC ownership changes.
        private let nativeBrightnessWorkGate = DDCSessionGate()

        /// Queue-owned write timing state. Used from `ddcQueue` so the minimum interval
        /// is measured between actual hardware writes, not between enqueue times.
        private let writeTiming = DDCWriteTiming()

        /// Count of local user/app writes that have not yet completed on the hardware bus,
        /// per display+VCP code. A counter rather than a `Set` membership flag: if two writes
        /// to the same key overlap (e.g. two slider nudges close enough together that both
        /// escape debounce cancellation), the first write's completion must not clear the
        /// "pending" state while the second write is still in flight — that gap previously let
        /// a concurrent poll apply a stale hardware read and snap the UI back to the old value.
        private var pendingHardwareWrites: [WriteKey: Int] = [:]

        /// Timestamps of local user/app writes, used to ignore stale DDC poll results.
        private var lastLocalWriteTime: [WriteKey: Date] = [:]

        /// Consecutive DDC write failure count per display+VCP code.
        /// When a single code's count exceeds `maxWriteFailuresBeforeFallback`, only that
        /// code is dropped from the display's supported set — a flaky volume or input-source
        /// control no longer takes hardware brightness down with it.
        private var consecutiveWriteFailures: [WriteKey: Int] = [:]

        /// Number of consecutive DDC write failures (for a single VCP code) before
        /// auto-downgrading that code to software/no control.
        private let maxWriteFailuresBeforeFallback = 3

        /// Backoff window for restoring a VCP code after a temporary write-failure fallback.
        private let writeFailureRecoveryDelays: [Duration] = [.seconds(1), .seconds(5), .seconds(30)]

        /// Minimum interval between DDC writes to the same display.
        /// Updated from AppSettings.ddcWriteDelay by `applyRuntimeSettings`.
        var minimumWriteInterval: TimeInterval = 0.05 // 50ms

        /// Composite key for debouncing DDC writes per display+VCP code pair.
        /// Without the VCP code in the key, rapid changes to different controls
        /// (e.g., brightness then volume) on the same display would cancel each other.
        private struct WriteKey: Hashable {
            let displayID: CGDirectDisplayID
            let vcp: VCPCode
            let incarnation: UInt64

            init(vcp: VCPCode, connection: DDCDisplayConnectionToken) {
                displayID = connection.displayID
                self.vcp = vcp
                incarnation = connection.incarnation
            }

            /// The connection this key was minted against.
            var connection: DDCDisplayConnectionToken {
                DDCDisplayConnectionToken(displayID: displayID, incarnation: incarnation)
            }
        }

        private struct DDCWriteContext {
            let session: DDCSession
            let connection: DDCDisplayConnectionToken
            let nativeWorkSession: DDCSession?
        }

        private final class DDCWriteTiming: Sendable {
            private let lastWriteTime = Mutex<[CGDirectDisplayID: Date]>([:])

            func waitUntilReady(for displayID: CGDirectDisplayID, minimumInterval: TimeInterval) {
                while true {
                    let remaining = lastWriteTime.withLock { lastWriteTime in
                        let now = Date()
                        let remaining = lastWriteTime[displayID]
                            .map { minimumInterval - now.timeIntervalSince($0) } ?? 0
                        if remaining <= 0 {
                            lastWriteTime[displayID] = now
                        }
                        return remaining
                    }

                    if remaining <= 0 {
                        return
                    }
                    Thread.sleep(forTimeInterval: remaining)
                }
            }

            func removeDisplay(_ displayID: CGDirectDisplayID) {
                _ = lastWriteTime.withLock { $0.removeValue(forKey: displayID) }
            }

            func reset() {
                lastWriteTime.withLock { $0.removeAll() }
            }
        }

        /// Pending write tasks per display+VCP code (for debouncing rapid slider changes).
        /// Entries are removed once their scheduled task's body finishes (see
        /// `clearPendingWriteSlotIfCurrent`) rather than left to sit as completed/cancelled
        /// `Task` objects until the next write to the same key happens to replace them.
        private var pendingWrites: [WriteKey: Task<Void, Never>] = [:]

        /// Recovery probes scheduled after repeated write failures, keyed per display+VCP
        /// so multiple failures cannot create duplicate probes for the same control.
        private var recoveryProbeTasks: [WriteKey: Task<Void, Never>] = [:]

        /// Monotonic connection incarnation per display ID. A CoreGraphics display ID can be
        /// reused after a disconnect, so capability equality alone cannot identify the same
        /// physical connection.
        private let displayConnectionGate = DDCDisplayConnectionGate()

        /// Monotonic per-key counter so a debounced write's own completion can tell whether
        /// it's still the current pending attempt for its key before clearing `pendingWrites`
        /// — a newer `debouncedWrite` call for the same key may have already taken the slot.
        private var pendingWriteGeneration: [WriteKey: Int] = [:]

        /// Background polling task for reading hardware values.
        private var pollingTask: Task<Void, Never>?

        /// Displays with a polling read still queued or running on `ddcQueue`. A poll tick
        /// skips these, so a slow or unresponsive monitor can't build an unbounded backlog of
        /// reads that user-initiated writes would then wait behind.
        private var pollReadsInFlight: Set<CGDirectDisplayID> = []

        /// Capability probes still queued or running. A probe for a display that already has
        /// a live one is skipped: a silent monitor holds `ddcQueue` for about a second per VCP
        /// code, and launch, the Settings toggle, and each reconfiguration callback all ask.
        private var probesInFlight: [CGDirectDisplayID: DDCInFlightProbe] = [:]
        private var nextProbeID: UInt64 = 0

        /// Pending automatic retries for displays whose first probe found no DDC support.
        private var automaticProbeRetryTasks: [CGDirectDisplayID: Task<Void, Never>] = [:]

        var pendingWorkCountForTesting: Int {
            pendingWrites.count + pendingHardwareWrites.values.reduce(0, +)
        }

        /// Test seam for waiting until an asynchronous read has attempted publication.
        var readPublicationHookForTesting: (() -> Void)?

        /// Polling interval for DDC reads (seconds).
        var pollingInterval: TimeInterval = 5.0

        /// Write debounce delay (seconds).
        private let writeDebounceDelay: TimeInterval = 0.1

        // MARK: - DDC Interface

        /// The DDC I/O interface used for all hardware communication.
        /// Injected at init for testability; defaults to `DefaultDDCInterface`.
        let ddcInterface: DDCInterface

        /// Supplies the currently connected external displays.
        /// Injected in tests so capability probing does not depend on live hardware.
        private let connectedExternalDisplayIDsProvider: () -> [CGDirectDisplayID]

        /// Refreshes display models after capability changes.
        /// Injected in tests to avoid touching live display gamma state.
        private let displayRefreshHandler: () -> Void

        /// Publishes an accepted external brightness read to the authoritative display model.
        /// Kept injectable so hardware-manager tests do not need the process-wide singleton.
        private let hardwareBrightnessReadHandler: @MainActor (CGDirectDisplayID, Double) -> Void

        /// Supplies native backlight eligibility without making tests depend on live displays.
        private let nativeBrightnessSupportProvider: (CGDirectDisplayID) -> Bool

        /// Reapplies a display's output after repeated write failures dropped a VCP code, so
        /// brightness falls back to software. Injectable so tests need not use the singleton.
        private let writeFallbackHandler: @MainActor (CGDirectDisplayID) -> Void

        /// Short retry window for a newly connected display whose DDC service is still starting.
        private let automaticProbeRetryDelays: [Duration] = [.milliseconds(250), .seconds(1)]

        // MARK: - Initialization

        init(
            ddcInterface: DDCInterface = DefaultDDCInterface(),
            connectedExternalDisplayIDsProvider: @escaping () -> [CGDirectDisplayID] = {
                BrightnessManager.activeDisplayIDs().filter { CGDisplayIsBuiltin($0) == 0 }
            },
            displayRefreshHandler: @escaping () -> Void = {
                BrightnessManager.shared.refreshDisplays()
            },
            hardwareBrightnessReadHandler: @escaping @MainActor (CGDirectDisplayID, Double) -> Void = {
                BrightnessManager.shared.synchronizeExternalHardwareBrightness(for: $0, to: $1)
            },
            nativeBrightnessSupportProvider: @escaping (CGDirectDisplayID) -> Bool = {
                BrightnessManager.shared.supportsNativeBacklight(for: $0)
            },
            writeFallbackHandler: @escaping @MainActor (CGDirectDisplayID) -> Void = {
                BrightnessManager.shared.applyCurrentBrightness(for: $0)
            }
        ) {
            self.ddcInterface = ddcInterface
            self.connectedExternalDisplayIDsProvider = connectedExternalDisplayIDsProvider
            self.displayRefreshHandler = displayRefreshHandler
            self.hardwareBrightnessReadHandler = hardwareBrightnessReadHandler
            self.nativeBrightnessSupportProvider = nativeBrightnessSupportProvider
            self.writeFallbackHandler = writeFallbackHandler
            nativeBrightnessWorkGate.beginEnabledSession()
        }

        /// Test-only initializer: the same seams as `init`, but native backlight support
        /// defaults to off and a failed write falls back to nothing, so tests never consult or
        /// reapply the live display model (a mock display ID can match a real display).
        convenience init(
            forTesting _: Bool,
            ddcInterface: DDCInterface = DefaultDDCInterface(),
            connectedExternalDisplayIDsProvider: @escaping () -> [CGDirectDisplayID] = {
                BrightnessManager.activeDisplayIDs().filter { CGDisplayIsBuiltin($0) == 0 }
            },
            displayRefreshHandler: @escaping () -> Void = {
                BrightnessManager.shared.refreshDisplays()
            },
            hardwareBrightnessReadHandler: @escaping @MainActor (CGDirectDisplayID, Double) -> Void = {
                BrightnessManager.shared.synchronizeExternalHardwareBrightness(for: $0, to: $1)
            },
            nativeBrightnessSupportProvider: @escaping (CGDirectDisplayID) -> Bool = { _ in false },
            writeFallbackHandler: @escaping @MainActor (CGDirectDisplayID) -> Void = { _ in }
        ) {
            self.init(
                ddcInterface: ddcInterface,
                connectedExternalDisplayIDsProvider: connectedExternalDisplayIDsProvider,
                displayRefreshHandler: displayRefreshHandler,
                hardwareBrightnessReadHandler: hardwareBrightnessReadHandler,
                nativeBrightnessSupportProvider: nativeBrightnessSupportProvider,
                writeFallbackHandler: writeFallbackHandler
            )
        }

        // MARK: - Public API

        /// Starts a fresh DDC lifecycle. Work from an older lifecycle remains invalid.
        func enable() {
            guard !isEnabled || isDisabling || sessionGate.capture() == nil else { return }
            sessionGate.beginEnabledSession()
            isEnabled = true
            isDisabling = false
        }

        /// Invalidates the active lifecycle and returns only after all older queued I/O
        /// has drained. Re-enabling while this barrier drains creates an independent session.
        func disable() async {
            guard let session = sessionGate.capture() else {
                isEnabled = false
                isDisabling = false
                return
            }

            sessionGate.invalidate(session)
            isDisabling = true
            stopPolling()
            cancelPendingWrites()
            probesInFlight.removeAll()
            cancelAutomaticProbeRetries()

            await withCheckedContinuation { continuation in
                ddcQueue.async {
                    continuation.resume()
                }
            }

            if sessionGate.capture() == nil {
                isEnabled = false
            }
            isDisabling = false
            writeTiming.reset()
        }

        /// Returns the DDC capability record for a display, if available.
        func capability(for displayID: CGDirectDisplayID) -> HardwareDisplayCapability? {
            capabilities[displayID]
        }

        /// Returns whether a display supports DDC hardware control.
        func supportsDDC(for displayID: CGDirectDisplayID) -> Bool {
            capabilities[displayID]?.supportsDDC ?? false
        }

        /// Probes external displays for DDC capabilities.
        ///
        /// Called when:
        /// - DDC is enabled for the first time or toggled back on (`force: true`, the
        ///   default) — re-probes every connected external display, since capabilities
        ///   may have changed (e.g. DDC/CI toggled in the monitor's OSD).
        /// - A display-reconfiguration event reports displays that have never been
        ///   probed (`force: false`) — probes only the unprobed ones, so hot-plugged
        ///   monitors gain DDC support without waiting for a relaunch or Settings toggle.
        ///
        /// Probing is done on a background queue to avoid blocking the UI (~360ms per display).
        /// Results are merged into `capabilities` rather than replacing it wholesale, and
        /// any display that disconnected while the (multi-display) probe was in flight is
        /// dropped instead of being resurrected.
        ///
        /// A display that already has a probe running for this session and connection is
        /// skipped either way: that probe will publish fresh capabilities.
        func probeAllDisplays(force: Bool = true) {
            guard let session = sessionGate.capture() else { return }
            let connectedDisplayIDs = connectedExternalDisplayIDsProvider()
            let idsToProbe = connectedDisplayIDs.filter {
                (force || capabilities[$0] == nil) && !isProbeInFlight(for: $0)
            }
            guard !idsToProbe.isEmpty else { return }

            probe(
                displayIDs: idsToProbe,
                session: session,
                retryDelays: force ? [] : automaticProbeRetryDelays
            )
        }

        private func probe(
            displayIDs: [CGDirectDisplayID],
            session: DDCSession,
            retryDelays: [Duration],
            recoveryWriteKey: WriteKey? = nil,
            remainingRecoveryDelays: [Duration] = []
        ) {
            let ddcIO = ddcInterface
            let ddcQueue = ddcQueue
            let nativeBrightnessDisplayIDs = Set(displayIDs.filter(isExternalNativeBrightnessActive(for:)))
            let nativeWorkSession = nativeBrightnessWorkGate.capture()
            let connectionTokens = Dictionary(uniqueKeysWithValues: displayIDs.map {
                ($0, displayConnectionGate.current(for: $0))
            })
            nextProbeID &+= 1
            let probeID = nextProbeID
            for (displayID, connection) in connectionTokens {
                probesInFlight[displayID] = DDCInFlightProbe(
                    id: probeID,
                    session: session,
                    nativeWorkSession: nativeWorkSession,
                    connection: connection
                )
            }

            ddcQueue.async { [weak self] in
                guard let self else { return }
                var results: [CGDirectDisplayID: HardwareDisplayCapability] = [:]

                for displayID in displayIDs {
                    // Stop early but still hop to the main actor below to release the
                    // in-flight entries; the publication guards there reject the results.
                    guard sessionGate.isCurrent(session),
                          isNativeConfigurationCurrent(nativeWorkSession)
                    else { break }
                    // A disconnected monitor invalidates only its own work. Keep probing and
                    // publishing the rest of the batch while the global session is still live.
                    guard let connectionToken = connectionTokens[displayID], !isStandbyIOPaused(for: displayID),
                          displayConnectionGate.isCurrent(connectionToken)
                    else { continue }
                    let capability = ddcIO.probeCapabilities(
                        for: displayID,
                        skippingBrightness: nativeBrightnessDisplayIDs.contains(displayID)
                    )
                    results[displayID] = capability
                }

                Task { @MainActor [weak self] in
                    guard let self else { return }
                    finishProbe(probeID, for: displayIDs)
                    guard sessionGate.isCurrent(session),
                          isNativeConfigurationCurrent(nativeWorkSession)
                    else { return }
                    let stillConnected = Set(connectedExternalDisplayIDsProvider())
                    for (displayID, cap) in results where stillConnected.contains(displayID) {
                        guard let connectionToken = connectionTokens[displayID],
                              displayConnectionGate.isCurrent(connectionToken)
                        else { continue }
                        // A capability refresh keeps the same physical connection. Preserve
                        // pending user writes and their protection against stale initial reads.
                        capabilities[displayID] = cap
                        cancelRecoveryProbes(for: displayID)
                        // A fresh probe gets a fresh failure budget — otherwise a display that
                        // previously hit the fallback threshold on some VCP code stays primed
                        // to re-downgrade after a single transient failure post-reprobe,
                        // instead of the full `maxWriteFailuresBeforeFallback` count.
                        consecutiveWriteFailures = consecutiveWriteFailures.filter { $0.key.displayID != displayID }
                    }
                    // Read initial values for DDC-capable displays
                    for (displayID, cap) in results where cap.supportsDDC && stillConnected.contains(displayID) {
                        self.readAllValues(for: displayID)
                    }
                    for (displayID, cap) in results
                        where !cap.supportsDDC
                        && !isExternalNativeBrightnessActive(for: displayID)
                        && stillConnected.contains(displayID)
                    {
                        scheduleAutomaticProbeRetry(
                            for: displayID,
                            session: session,
                            retryDelays: retryDelays
                        )
                    }
                    if let recoveryWriteKey,
                       let capability = results[recoveryWriteKey.displayID],
                       stillConnected.contains(recoveryWriteKey.displayID),
                       !capability.supportedCodes.contains(recoveryWriteKey.vcp)
                    {
                        let currentRecoveryKey = WriteKey(
                            vcp: recoveryWriteKey.vcp,
                            connection: displayConnectionGate.current(for: recoveryWriteKey.displayID)
                        )
                        scheduleWriteFailureRecovery(
                            for: currentRecoveryKey,
                            session: session,
                            retryDelays: remainingRecoveryDelays
                        )
                    }
                    // Refresh BrightnessManager so its output policy picks up
                    // the newly-probed capabilities
                    displayRefreshHandler()
                }
            }
        }

        /// Sets the hardware brightness for a display via DDC/CI.
        ///
        /// The value is normalized from 0.0–1.0 to the display's VCP max value.
        /// Writes are debounced to prevent overwhelming the monitor during slider drags.
        ///
        /// - Parameters:
        ///   - displayID: CoreGraphics display identifier
        ///   - value: Brightness value (0.0–1.0)
        func setHardwareBrightness(for displayID: CGDirectDisplayID, to value: Double) {
            guard !isExternalNativeBrightnessActive(for: displayID) else { return }
            let clamped = min(max(value, 0.0), 1.0)
            writeLocalValue(
                .brightness,
                for: displayID,
                rawValue: { UInt16((clamped * Double($0.maxBrightness)).rounded()) },
                publish: { hardwareBrightness[displayID] = clamped }
            )
        }

        /// Sets the hardware contrast for a display via DDC/CI.
        ///
        /// - Parameters:
        ///   - displayID: CoreGraphics display identifier
        ///   - value: Contrast value (0.0–1.0)
        func setHardwareContrast(for displayID: CGDirectDisplayID, to value: Double) {
            let clamped = min(max(value, 0.0), 1.0)
            writeLocalValue(
                .contrast,
                for: displayID,
                rawValue: { UInt16((clamped * Double($0.maxContrast)).rounded()) },
                publish: { hardwareContrast[displayID] = clamped }
            )
        }

        /// Sets the hardware volume for a display via DDC/CI.
        ///
        /// - Parameters:
        ///   - displayID: CoreGraphics display identifier
        ///   - value: Volume value (0.0–1.0)
        func setHardwareVolume(for displayID: CGDirectDisplayID, to value: Double) {
            let clamped = min(max(value, 0.0), 1.0)
            writeLocalValue(
                .volume,
                for: displayID,
                rawValue: { UInt16((clamped * Double($0.maxVolume)).rounded()) },
                publish: { hardwareVolume[displayID] = clamped }
            )
        }

        /// Toggles audio mute for a display via DDC/CI.
        ///
        /// DDC mute values: 1 = muted, 2 = unmuted (per MCCS v2.2a).
        ///
        /// - Parameter displayID: CoreGraphics display identifier
        func toggleMute(for displayID: CGDirectDisplayID) {
            let newMuted = !(hardwareMute[displayID] ?? false)
            writeLocalValue(
                .audioMute,
                for: displayID,
                rawValue: { _ in newMuted ? 1 : 2 },
                publish: { hardwareMute[displayID] = newMuted }
            )
        }

        /// Sets the input source for a display via DDC/CI.
        ///
        /// - Parameters:
        ///   - displayID: CoreGraphics display identifier
        ///   - source: The input source to switch to
        func setInputSource(for displayID: CGDirectDisplayID, to source: InputSource) {
            writeLocalValue(
                .inputSource,
                for: displayID,
                rawValue: { _ in source.rawValue },
                publish: { activeInputSource[displayID] = source }
            )
        }

        /// Returns the available input sources for a display.
        ///
        /// Filters to common modern inputs (DisplayPort, HDMI, USB-C) that users are likely
        /// to encounter. Legacy sources (VGA, DVI, S-Video, composite, component, tuner) are
        /// excluded to keep the menu manageable. Monitors silently ignore sources they don't have.
        func availableInputSources(for displayID: CGDirectDisplayID) -> [InputSource] {
            guard supportsDDC(for: displayID),
                  capabilities[displayID]?.supportsInputSource == true
            else {
                return []
            }
            return [.displayPort1, .displayPort2, .hdmi1, .hdmi2, .usbC]
        }

        /// Starts background polling for hardware values.
        ///
        /// Periodically reads brightness, contrast, and volume from DDC-capable displays
        /// to detect changes made via the monitor's OSD or remote control.
        func startPolling() {
            guard sessionGate.capture() != nil else { return }
            stopPolling()
            // The two-step weak unwrap is deliberate, not redundant: the interval is read
            // through `self?` *before* the sleep, and `self` is only bound strongly *after*
            // it. A strong reference held across the `await` would keep this manager alive
            // for a full poll interval after its last real owner released it. Reading the
            // interval each iteration also lets `applyRuntimeSettings` retune the cadence.
            pollingTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard let pollingInterval = self?.pollingInterval else { return }
                    try? await Task.sleep(for: .seconds(pollingInterval))
                    guard !Task.isCancelled else { return }
                    guard let self, sessionGate.capture() != nil else { return }
                    // Reads would wake a sleeping monitor and are wasted on a blanked one.
                    guard !ScreenSleepState.shouldPausePolling else { continue }
                    pollAllDisplays()
                }
            }
        }

        /// Stops the background polling task.
        func stopPolling() {
            pollingTask?.cancel()
            pollingTask = nil
        }

        /// Applies settings that can change while the app is running.
        func applyRuntimeSettings(
            controlMode: DDCControlMode,
            pollingInterval: Int,
            writeDelayMilliseconds: Int,
            experimentalNativeBrightnessEnabled: Bool = false
        ) {
            let nativeConfigurationChanged = self.controlMode != controlMode
                || self.experimentalNativeBrightnessEnabled != experimentalNativeBrightnessEnabled
            self.controlMode = controlMode
            // Clamped to the Settings ranges: an interval of 0 would make the poll loop spin.
            let pollingRange = AppSettings.ddcPollingIntervalRange
            let writeDelayRange = AppSettings.ddcWriteDelayRange
            self.pollingInterval = TimeInterval(
                min(max(pollingInterval, pollingRange.lowerBound), pollingRange.upperBound)
            )
            minimumWriteInterval = TimeInterval(
                min(max(writeDelayMilliseconds, writeDelayRange.lowerBound), writeDelayRange.upperBound)
            ) / 1000.0
            self.experimentalNativeBrightnessEnabled = experimentalNativeBrightnessEnabled
            if nativeConfigurationChanged {
                // Starting a new session invalidates brightness I/O captured under the old one.
                nativeBrightnessWorkGate.beginEnabledSession()
                cancelPendingBrightnessWrites()
            }
        }

        private func isExternalNativeBrightnessActive(for displayID: CGDirectDisplayID) -> Bool {
            isExternalNativeBrightnessActive && nativeBrightnessSupportProvider(displayID)
        }

        /// Whether work captured under `session` still matches the current native/DDC brightness
        /// ownership. Only brightness I/O is invalidated by an ownership change.
        private nonisolated func isNativeConfigurationCurrent(
            _ session: DDCSession?,
            for vcp: VCPCode = .brightness
        ) -> Bool {
            vcp != .brightness || session.map(nativeBrightnessWorkGate.isCurrent) == true
        }

        /// Whether a queued write may still touch the bus or publish its outcome: DDC is still
        /// on, the display has not reconnected, and brightness ownership has not changed.
        private nonisolated func isLive(_ context: DDCWriteContext, for vcp: VCPCode) -> Bool {
            sessionGate.isCurrent(context.session)
                && displayConnectionGate.isCurrent(context.connection)
                && isNativeConfigurationCurrent(context.nativeWorkSession, for: vcp)
        }

        /// Cleans up state for disconnected displays.
        func removeDisplay(_ displayID: CGDirectDisplayID) {
            advanceDisplayConnection(for: displayID)
            capabilities.removeValue(forKey: displayID)
            hardwareBrightness.removeValue(forKey: displayID)
            hardwareContrast.removeValue(forKey: displayID)
            hardwareVolume.removeValue(forKey: displayID)
            hardwareMute.removeValue(forKey: displayID)
            activeInputSource.removeValue(forKey: displayID)
            writeTiming.removeDisplay(displayID)
            cancelRecoveryProbes(for: displayID)
            probesInFlight.removeValue(forKey: displayID)
            automaticProbeRetryTasks.removeValue(forKey: displayID)?.cancel()
        }

        private func cancelPendingWrites() {
            for task in pendingWrites.values {
                task.cancel()
            }
            pendingWrites.removeAll()
            pendingWriteGeneration.removeAll()
            pendingHardwareWrites.removeAll()
            lastLocalWriteTime.removeAll()
            consecutiveWriteFailures.removeAll()
            for task in recoveryProbeTasks.values {
                task.cancel()
            }
            recoveryProbeTasks.removeAll()
        }

        private func cancelPendingBrightnessWrites() {
            let keys = Set(pendingWrites.keys.filter { $0.vcp == .brightness }
                + pendingHardwareWrites.keys.filter { $0.vcp == .brightness })
            for key in keys {
                pendingWrites[key]?.cancel()
                pendingWrites.removeValue(forKey: key)
                pendingWriteGeneration.removeValue(forKey: key)
                pendingHardwareWrites.removeValue(forKey: key)
            }
        }

        // MARK: - Private: DDC Read

        // The helper carries the immutable gates and I/O seam needed by the background queue.
        // swiftlint:disable:next function_parameter_count
        private nonisolated static func readHardwareValues(
            for displayID: CGDirectDisplayID,
            capability: HardwareDisplayCapability,
            skippingBrightness: Bool,
            session: DDCSession,
            connection: DDCDisplayConnectionToken,
            ddcInterface: any DDCInterface,
            sessionGate: DDCSessionGate,
            displayConnectionGate: DDCDisplayConnectionGate
        ) -> HardwareReadValues? {
            // The display can be unplugged or DDC disabled mid-read; re-check before each
            // transaction so an abandoned poll never publishes values from a dead connection.
            let isLive = { sessionGate.isCurrent(session) && displayConnectionGate.isCurrent(connection) }
            return ddcInterface.withReadBatch(for: displayID) { read in
                var results: [VCPCode: DDCReadResult] = [:]
                for vcp in HardwareReadValues.codes where capability.supportedCodes.contains(vcp) {
                    if vcp == .brightness, skippingBrightness {
                        continue
                    }
                    guard isLive() else { return nil }
                    results[vcp] = read(vcp)
                }
                return HardwareReadValues(results: results)
            }
        }

        /// Reads all supported VCP values for a display.
        ///
        /// Captures the DDC interface locally before the queued work to avoid
        /// accessing `self` from a non-isolated context for I/O operations.
        /// The queue work only hops back to MainActor for publishing results.
        ///
        /// - Parameter completion: Runs on the main actor once the queued read has finished
        ///   and any publication was attempted. Not called when no read is queued.
        /// - Returns: Whether a read was queued.
        @discardableResult
        private func readAllValues(
            for displayID: CGDirectDisplayID,
            completion: (@MainActor @Sendable () -> Void)? = nil
        ) -> Bool {
            guard let session = sessionGate.capture() else { return false }
            guard let cap = capabilities[displayID], cap.supportsDDC else { return false }
            let connection = displayConnectionGate.current(for: displayID)
            let nativeWorkSession = nativeBrightnessWorkGate.capture()

            let ddcIO = ddcInterface
            let ddcQueue = ddcQueue
            let skippingBrightness = isExternalNativeBrightnessActive(for: displayID)
            ddcQueue.async { [weak self] in
                guard let self else { return }
                if isStandbyIOPaused(for: displayID) {
                    Task { @MainActor in completion?() }
                    return
                }
                let readStartedAt = Date()
                let values = Self.readHardwareValues(
                    for: displayID,
                    capability: cap,
                    skippingBrightness: skippingBrightness,
                    session: session,
                    connection: connection,
                    ddcInterface: ddcIO,
                    sessionGate: sessionGate,
                    displayConnectionGate: displayConnectionGate
                )

                // Apply all read values on the main actor in a single hop
                Task { @MainActor [weak self] in
                    defer { completion?() }
                    guard let self, let values else { return }
                    defer { readPublicationHookForTesting?() }
                    guard sessionGate.isCurrent(session),
                          displayConnectionGate.isCurrent(connection),
                          capabilities[displayID] == cap
                    else { return }
                    let canApply = { (vcp: VCPCode) in
                        self.isNativeConfigurationCurrent(nativeWorkSession, for: vcp)
                            && self.shouldApplyRead(
                                vcp: vcp,
                                connection: connection,
                                readStartedAt: readStartedAt
                            )
                    }
                    if let brightness = values.brightness, canApply(.brightness) {
                        hardwareBrightness[displayID] = brightness
                        if controlMode == .hardware {
                            hardwareBrightnessReadHandler(displayID, brightness)
                        }
                    }
                    if let contrast = values.contrast, canApply(.contrast) {
                        hardwareContrast[displayID] = contrast
                    }
                    if let volume = values.volume, canApply(.volume) {
                        hardwareVolume[displayID] = volume
                    }
                    if let muted = values.muted, canApply(.audioMute) {
                        hardwareMute[displayID] = muted
                    }
                    if let inputSource = values.inputSource, canApply(.inputSource) {
                        activeInputSource[displayID] = inputSource
                    }
                }
            }
            return true
        }

        /// Polls all DDC-capable displays for updated values, skipping any display whose
        /// previous poll read hasn't finished yet.
        private func pollAllDisplays() {
            for (displayID, cap) in capabilities where cap.supportsDDC && !pollReadsInFlight.contains(displayID) {
                let queued = readAllValues(for: displayID) { [weak self] in
                    self?.pollReadsInFlight.remove(displayID)
                }
                if queued {
                    pollReadsInFlight.insert(displayID)
                }
            }
        }

        // MARK: - Private: DDC Write

        /// Debounces DDC writes to prevent overwhelming the monitor.
        ///
        /// When the user drags a slider, this coalesces rapid changes into a single
        /// DDC write after the debounce delay. A per-display pending task ensures
        /// the last value wins.
        private func debouncedWrite(
            vcp: VCPCode,
            value: UInt16,
            for displayID: CGDirectDisplayID,
            connection: DDCDisplayConnectionToken,
            nativeWorkSession: DDCSession? = nil
        ) {
            guard let session = sessionGate.capture() else { return }
            guard displayConnectionGate.isCurrent(connection) else { return }
            // Cancel any pending write for this display+VCP pair
            let writeKey = WriteKey(vcp: vcp, connection: connection)
            pendingWrites[writeKey]?.cancel()

            let generation = (pendingWriteGeneration[writeKey] ?? 0) + 1
            pendingWriteGeneration[writeKey] = generation

            pendingWrites[writeKey] = Task { [weak self] in
                defer {
                    if let self, sessionGate.isCurrent(session),
                       isNativeConfigurationCurrent(nativeWorkSession, for: vcp)
                    {
                        clearPendingWriteSlotIfCurrent(writeKey, generation: generation)
                    }
                }

                try? await Task.sleep(for: .seconds(self?.writeDebounceDelay ?? 0.1))
                guard !Task.isCancelled,
                      let self,
                      sessionGate.isCurrent(session),
                      displayConnectionGate.isCurrent(connection),
                      vcp != .brightness || !isExternalNativeBrightnessActive(for: displayID),
                      isNativeConfigurationCurrent(nativeWorkSession, for: vcp)
                else {
                    // Undo the pending count only when this task observes cancellation or
                    // invalidation before enqueueing I/O. Once enqueued, performWrite owns
                    // the decrement, so cancelling a task cannot double-decrement it.
                    // Configuration changes already cleared the old request's state. A new
                    // request can reuse this key, so stale cleanup must not consume its count.
                    if let self, sessionGate.isCurrent(session),
                       isNativeConfigurationCurrent(nativeWorkSession, for: vcp)
                    {
                        decrementPendingHardwareWrite(writeKey)
                    }
                    return
                }

                // Perform the write
                performWrite(
                    vcp: vcp,
                    value: value,
                    for: displayID,
                    context: DDCWriteContext(
                        session: session,
                        connection: connection,
                        nativeWorkSession: nativeWorkSession
                    )
                )
            }
        }

        /// Removes a finished debounce task from `pendingWrites` — but only if no newer
        /// `debouncedWrite` call for the same key has already taken the slot (tracked via
        /// `pendingWriteGeneration`), so this cleanup can never clobber a task that
        /// superseded the one finishing here.
        private func clearPendingWriteSlotIfCurrent(_ writeKey: WriteKey, generation: Int) {
            guard pendingWriteGeneration[writeKey] == generation else { return }
            pendingWrites.removeValue(forKey: writeKey)
            pendingWriteGeneration.removeValue(forKey: writeKey)
        }

        /// Decrements the pending-write count for a key, removing the entry once it reaches
        /// zero. Shared by a cancelled debounced write and a completed one — both represent
        /// one fewer write still "in flight" toward the hardware.
        private func decrementPendingHardwareWrite(_ writeKey: WriteKey) {
            guard let remaining = pendingHardwareWrites[writeKey] else { return }
            if remaining > 1 {
                pendingHardwareWrites[writeKey] = remaining - 1
            } else {
                pendingHardwareWrites.removeValue(forKey: writeKey)
            }
        }

        /// Performs a single DDC write using the injected DDC interface.
        ///
        /// Tracks consecutive write failures per display+VCP code. After
        /// `maxWriteFailuresBeforeFallback` consecutive failures for that code, only that
        /// code is dropped from the display's supported set (e.g. a flaky volume control
        /// stops being offered) rather than downgrading the whole display to `.notSupported`.
        /// If the failing code was brightness (or it was the last remaining supported code),
        /// this naturally falls back to software brightness for the same reason `.notSupported`
        /// used to — `DisplayOutputPolicy` checks `supportsBrightness`, which is now `false`.
        private func performWrite(
            vcp: VCPCode,
            value: UInt16,
            for displayID: CGDirectDisplayID,
            context: DDCWriteContext
        ) {
            let session = context.session
            let ddcIO = ddcInterface
            let minInterval = minimumWriteInterval
            let threshold = maxWriteFailuresBeforeFallback
            let ddcQueue = ddcQueue
            let writeTiming = writeTiming
            let writeKey = WriteKey(vcp: vcp, connection: context.connection)
            ddcQueue.async { [weak self] in
                guard let self, isLive(context, for: vcp) else { return }
                writeTiming.waitUntilReady(for: displayID, minimumInterval: minInterval)
                guard isLive(context, for: vcp) else { return }
                if isStandbyIOPaused(for: displayID) {
                    Task { @MainActor [weak self] in
                        guard let self, isLive(context, for: vcp) else { return }
                        decrementPendingHardwareWrite(writeKey)
                    }
                    return
                }
                let success = ddcIO.write(vcp: vcp, value: value, for: displayID)

                Task { @MainActor [weak self] in
                    guard let self, isLive(context, for: vcp) else { return }
                    decrementPendingHardwareWrite(writeKey)

                    if success {
                        consecutiveWriteFailures[writeKey] = 0
                    } else {
                        let count = (consecutiveWriteFailures[writeKey] ?? 0) + 1
                        consecutiveWriteFailures[writeKey] = count

                        if count >= threshold, let cap = capabilities[displayID] {
                            var remainingCodes = cap.supportedCodes
                            remainingCodes.remove(vcp)
                            capabilities[displayID] = HardwareDisplayCapability(
                                displayID: cap.displayID,
                                supportsDDC: !remainingCodes.isEmpty,
                                supportedCodes: remainingCodes,
                                maxBrightness: cap.maxBrightness,
                                maxContrast: cap.maxContrast,
                                maxVolume: cap.maxVolume,
                                transportReachable: cap.transportReachable
                            )
                            scheduleWriteFailureRecovery(
                                for: writeKey,
                                session: session,
                                retryDelays: writeFailureRecoveryDelays
                            )
                            writeFallbackHandler(displayID)
                        }
                    }
                }
            }
        }

        private func scheduleWriteFailureRecovery(
            for writeKey: WriteKey,
            session: DDCSession,
            retryDelays: [Duration]
        ) {
            guard let delay = retryDelays.first else { return }
            guard recoveryProbeTasks[writeKey] == nil else { return }
            guard displayConnectionGate.isCurrent(writeKey.connection) else { return }

            recoveryProbeTasks[writeKey] = Task { [weak self] in
                do {
                    guard let self else { return }
                    try await Task.sleep(for: delay)
                    guard sessionGate.isCurrent(session) else { return }
                    guard connectedExternalDisplayIDsProvider().contains(writeKey.displayID) else { return }
                    guard displayConnectionGate.isCurrent(writeKey.connection) else { return }

                    recoveryProbeTasks.removeValue(forKey: writeKey)
                    probe(
                        displayIDs: [writeKey.displayID],
                        session: session,
                        retryDelays: [],
                        recoveryWriteKey: writeKey,
                        remainingRecoveryDelays: Array(retryDelays.dropFirst())
                    )
                } catch {
                    self?.recoveryProbeTasks.removeValue(forKey: writeKey)
                }
            }
        }

        private func cancelRecoveryProbes(for displayID: CGDirectDisplayID) {
            for key in recoveryProbeTasks.keys where key.displayID == displayID {
                recoveryProbeTasks[key]?.cancel()
                recoveryProbeTasks.removeValue(forKey: key)
            }
        }

        private func advanceDisplayConnection(for displayID: CGDirectDisplayID) {
            for key in pendingWrites.keys where key.displayID == displayID {
                pendingWrites[key]?.cancel()
            }
            pendingWrites = pendingWrites.filter { $0.key.displayID != displayID }
            pendingWriteGeneration = pendingWriteGeneration.filter { $0.key.displayID != displayID }
            pendingHardwareWrites = pendingHardwareWrites.filter { $0.key.displayID != displayID }
            lastLocalWriteTime = lastLocalWriteTime.filter { $0.key.displayID != displayID }
            consecutiveWriteFailures = consecutiveWriteFailures.filter { $0.key.displayID != displayID }
            displayConnectionGate.advance(for: displayID)
        }

        private func markLocalWrite(
            vcp: VCPCode,
            connection: DDCDisplayConnectionToken
        ) {
            let writeKey = WriteKey(vcp: vcp, connection: connection)
            pendingHardwareWrites[writeKey, default: 0] += 1
            lastLocalWriteTime[writeKey] = Date()
        }

        private func shouldApplyRead(
            vcp: VCPCode,
            connection: DDCDisplayConnectionToken,
            readStartedAt: Date
        ) -> Bool {
            let writeKey = WriteKey(vcp: vcp, connection: connection)
            guard (pendingHardwareWrites[writeKey] ?? 0) == 0 else { return false }
            guard let localWriteTime = lastLocalWriteTime[writeKey] else { return true }
            return localWriteTime <= readStartedAt
        }
    }

    // MARK: - Disconnected Displays

    extension HardwareBrightnessManager {
        /// Removes the state of every display that is no longer connected. Capabilities alone
        /// don't cover it: a monitor unplugged before its first probe finished has none yet, but
        /// still holds an in-flight probe that would stop a reconnect from being probed, and
        /// possibly a pending retry.
        func removeDisplays(notIn connectedDisplayIDs: Set<CGDirectDisplayID>) {
            var trackedDisplayIDs = Set(capabilities.keys)
            trackedDisplayIDs.formUnion(probesInFlight.keys)
            trackedDisplayIDs.formUnion(automaticProbeRetryTasks.keys)
            trackedDisplayIDs.formUnion(recoveryProbeTasks.keys.map(\.displayID))
            trackedDisplayIDs.formUnion(pendingWrites.keys.map(\.displayID))
            for displayID in trackedDisplayIDs.subtracting(connectedDisplayIDs) {
                removeDisplay(displayID)
            }
        }
    }

    // MARK: - Local Writes

    fileprivate extension HardwareBrightnessManager {
        /// Shared body of the user-facing setters: requires a live session and a display
        /// that supports `vcp`, marks the write as local so in-flight reads cannot undo it,
        /// publishes the new value, then queues the debounced hardware write. Brightness
        /// writes also carry the current native/DDC ownership so a later change cancels them.
        func writeLocalValue(
            _ vcp: VCPCode,
            for displayID: CGDirectDisplayID,
            rawValue: (HardwareDisplayCapability) -> UInt16,
            publish: () -> Void
        ) {
            guard sessionGate.capture() != nil else { return }
            guard let cap = capabilities[displayID], cap.supportedCodes.contains(vcp) else { return }

            let connection = displayConnectionGate.current(for: displayID)
            markLocalWrite(vcp: vcp, connection: connection)
            publish()
            debouncedWrite(
                vcp: vcp,
                value: rawValue(cap),
                for: displayID,
                connection: connection,
                nativeWorkSession: vcp == .brightness ? nativeBrightnessWorkGate.capture() : nil
            )
        }
    }

    // MARK: - Standby

    private extension HardwareBrightnessManager {
        func updatePausedDisplays() {
            let hold = StandbyDDCHold(routes: standbyHold.routes.union(stalledRoutes))
            let previous = pausedDisplays.withLock { value in
                defer { value = hold }
                return value
            }
            if !previous.routes.isEmpty, previous != hold {
                probeAllDisplays(force: false)
            }
        }

        /// A stuck driver call cannot be cancelled, so everything else leaves its queue. Work stranded
        /// there belongs to an ended session and does nothing if the queue ever moves again.
        func standbyStallChanged(_ routes: Set<StandbyRoute>, abandonQueue: Bool) {
            stalledRoutes = routes
            if abandonQueue {
                let unfinished = Set((Array(pendingWrites.keys) + pendingHardwareWrites.keys).map(\.displayID))
                ddcQueue = Self.makeDDCQueue()
                if sessionGate.capture() != nil {
                    sessionGate.beginEnabledSession()
                }
                cancelPendingWrites()
                cancelAutomaticProbeRetries()
                probesInFlight.removeAll()
                pollReadsInFlight.removeAll()
                unfinished.forEach(writeFallbackHandler)
            }
            updatePausedDisplays()
            probeAllDisplays(force: false)
        }
    }

    // MARK: - Probe Bookkeeping

    /// A capability probe queued or running on `ddcQueue` for one display.
    private struct DDCInFlightProbe {
        let id: UInt64
        let session: DDCSession
        let nativeWorkSession: DDCSession?
        let connection: DDCDisplayConnectionToken
    }

    fileprivate extension HardwareBrightnessManager {
        func scheduleAutomaticProbeRetry(
            for displayID: CGDirectDisplayID,
            session: DDCSession,
            retryDelays: [Duration]
        ) {
            guard let delay = retryDelays.first else { return }

            automaticProbeRetryTasks[displayID]?.cancel()
            automaticProbeRetryTasks[displayID] = Task { [weak self] in
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }

                guard let self, !Task.isCancelled else { return }
                automaticProbeRetryTasks.removeValue(forKey: displayID)
                guard sessionGate.isCurrent(session) else { return }
                guard connectedExternalDisplayIDsProvider().contains(displayID) else { return }
                guard capabilities[displayID]?.supportsDDC != true else { return }
                // Another probe already running will publish (and retry) for this display.
                guard !isProbeInFlight(for: displayID) else { return }

                probe(
                    displayIDs: [displayID],
                    session: session,
                    retryDelays: Array(retryDelays.dropFirst())
                )
            }
        }

        /// Whether a probe for `displayID` is still queued or running and its results can
        /// still be published. Entries from a disabled session, an older brightness
        /// ownership, or a previous connection of the same ID do not count.
        func isProbeInFlight(for displayID: CGDirectDisplayID) -> Bool {
            guard let probe = probesInFlight[displayID] else { return false }
            return sessionGate.isCurrent(probe.session)
                && isNativeConfigurationCurrent(probe.nativeWorkSession)
                && displayConnectionGate.isCurrent(probe.connection)
        }

        /// Releases the in-flight entries a finished probe still owns. A newer probe for the
        /// same display may have replaced an entry and keeps it.
        func finishProbe(_ probeID: UInt64, for displayIDs: [CGDirectDisplayID]) {
            for displayID in displayIDs where probesInFlight[displayID]?.id == probeID {
                probesInFlight.removeValue(forKey: displayID)
            }
        }

        func cancelAutomaticProbeRetries() {
            for task in automaticProbeRetryTasks.values {
                task.cancel()
            }
            automaticProbeRetryTasks.removeAll()
        }
    }

#endif // !APPSTORE
