//
//  LocalControlAccess.swift
//  Dimmerly
//
//  Who may use Local Control: the approved apps, and the one request for approval that can
//  be waiting for an answer. The API itself is described on `LocalControlRouter`.
//

#if !APPSTORE
    import CryptoKit
    import Foundation
    import Observation
    import OSLog

    /// An app the user approved. Only a hash of its key is kept, so neither the saved list nor
    /// this value can be used to connect. The list is in Dimmerly's settings and isn't protected
    /// from software in the user's account that can write them.
    struct LocalControlApp: Codable, Equatable, Identifiable {
        let id: UUID
        /// The name the app gave itself, cleaned by `LocalControlAppName`. Not verified.
        let name: String
        /// Where the program that asked was. For the user to recognize; later requests are
        /// checked against `protection`, so the app can be moved.
        let programPath: String?
        /// SHA-256 of the key. The key is 256 random bits, so it needs no salt or slow hash.
        let keyHash: Data
        let approvedAt: Date
        let protection: LocalControlProtection

        var program: LocalControlProgram? {
            LocalControlProgram(path: programPath)
        }
    }

    /// Makes the name an app sent safe to show. The app is not trusted yet, so the name must not
    /// be able to reorder, hide or push away Dimmerly's own words.
    enum LocalControlAppName {
        static let maximumCharacters = 40
        /// The name to show, or nil if nothing visible is left of it.
        static func cleaned(_ raw: String, limit maximumCharacters: Int = maximumCharacters) -> String? {
            // Also limits stacked combining marks, which count as one character.
            let maximumScalars = 2 * maximumCharacters
            var scalars = String.UnicodeScalarView()
            for scalar in raw.precomposedStringWithCanonicalMapping.unicodeScalars {
                if scalar.properties.isWhitespace {
                    scalars.append(" ")
                    continue
                }
                switch scalar.properties.generalCategory {
                case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned:
                    // `.format` holds the bidirectional controls and the zero-width characters.
                    continue
                default:
                    scalars.append(scalar)
                }
            }
            let words = String(scalars).split(separator: " ").joined(separator: " ")
            guard words.unicodeScalars.contains(where: isVisible) else { return nil }
            guard words.count > maximumCharacters || words.unicodeScalars.count > maximumScalars else { return words }
            var limited = String(words.prefix(maximumCharacters - 1))
            while limited.unicodeScalars.count >= maximumScalars {
                limited.unicodeScalars.removeLast()
            }
            return limited.trimmingCharacters(in: .whitespaces) + "…"
        }

        private static func isVisible(_ scalar: Unicode.Scalar) -> Bool {
            guard !scalar.properties.isDefaultIgnorableCodePoint else { return false }
            switch scalar.properties.generalCategory {
            case .spaceSeparator, .nonspacingMark, .enclosingMark, .spacingMark: return false
            default: return true
            }
        }
    }

    /// Asks the user about one app at a time.
    @MainActor
    protocol LocalControlPrompting: AnyObject {
        /// Shows the question. `decide` is called with the answer, at most once per question.
        func show(
            appName: String, program: LocalControlProgram?, protection: LocalControlProtection,
            decide: @escaping @MainActor (Bool) -> Void
        )
        /// Takes the question away unanswered. Does nothing when none is shown.
        func dismiss()
    }

    /// The approved apps and the requests for approval. Everything runs on the main actor and
    /// every check reads the state as it is at that moment, so removing an app or switching
    /// Local Control off counts for the very next request, whenever its connection was opened.
    @MainActor
    @Observable
    final class LocalControlAccess {
        /// How long the user has to answer a request.
        nonisolated static let defaultAnswerTime: Duration = .seconds(120)
        /// How long an approved app has to collect its key. Longer than a poll, because the app's
        /// own window may have closed while the user answered in Dimmerly.
        static let collectTime: Duration = .seconds(300)
        /// How long the program that collected a key can collect it again, in case the answer
        /// that carried it was lost. Counted from the first collection, never extended.
        static let recoverTime: Duration = .seconds(60)
        /// How long a refused or expired request can still be asked about.
        static let outcomeTime: Duration = .seconds(300)
        /// The pause after a request that was refused or left unanswered. It doubles each time in
        /// a row, up to the maximum. Apps can't be told apart before they are approved, so the
        /// pause applies to all of them.
        static let firstPause: Duration = .seconds(60)
        static let maximumPause: Duration = .seconds(3600)

        enum RequestResult: Equatable {
            case created(id: String, expiresIn: Int)
            /// Another request is waiting for an answer.
            case busy(retryAfter: Int)
            /// The last request was refused or ignored a short while ago.
            case paused(retryAfter: Int)
            /// The signature of the program that asks couldn't be checked.
            case uncertain
        }

        enum RequestStatus: Equatable {
            case pending(expiresIn: Int)
            case approved(key: String)
            case denied
            case expired
            /// The signature of the program that asks couldn't be checked.
            case uncertain
        }

        private enum Phase {
            case pending
            /// The key waits here, in memory only, until the app collects it.
            case approved(app: UUID, key: String)
            /// The key was handed out once. For a short time the same program, and no other, can
            /// have it again, so a lost answer doesn't leave an approval with no key. The app is
            /// saved by now.
            case collected(app: UUID, key: String, by: Collector)
            case denied
            case expired
        }

        /// Who took a key: the program, and the process that ran it.
        private struct Collector: Equatable {
            let programPath: String?
            let token: Data?

            init(_ peer: LocalControlPeer) {
                programPath = peer.programPath
                token = peer.token
            }
        }

        private struct Request {
            let name: String
            let programPath: String?
            let protection: LocalControlProtection
            var phase: Phase
            var deadline: ContinuousClock.Instant

            var isPending: Bool {
                if case .pending = phase {
                    return true
                }
                return false
            }
        }

        /// The approved apps, oldest first. An app that has not collected its key yet is listed,
        /// so it can be removed, but is not saved.
        private(set) var apps: [LocalControlApp]

        /// By SHA-256 of the request id, so a lookup's timing says nothing about a real id.
        @ObservationIgnored private var requests: [Data: Request] = [:]
        @ObservationIgnored private var unansweredInARow = 0
        @ObservationIgnored private var pausedUntil: ContinuousClock.Instant?
        @ObservationIgnored private var expiry: Task<Void, Never>?
        @ObservationIgnored private let store: JSONDefaultsArrayStore<LocalControlApp>
        @ObservationIgnored private let prompt: LocalControlPrompting
        @ObservationIgnored private let answerTime: Duration
        @ObservationIgnored private let now: () -> ContinuousClock.Instant

        /// Development builds before the signature check kept a list under
        /// `dimmerlyLocalControlApps`. It stays untouched and unused: it doesn't say which program
        /// each key is for, and those builds would drop `protection` from a list they share.
        nonisolated static let defaultsKey = "dimmerlyLocalControlApprovals"

        init(
            defaults: UserDefaults,
            prompt: LocalControlPrompting,
            answerTime: Duration = LocalControlAccess.defaultAnswerTime,
            now: @escaping () -> ContinuousClock.Instant = { .now }
        ) {
            store = JSONDefaultsArrayStore(
                key: Self.defaultsKey,
                backupKey: Self.defaultsKey + "Backup",
                defaults: defaults,
                logger: Logger(subsystem: "rs.in.olujic.dimmerly", category: "LocalControl"),
                elementsDescription: "approved Local Control apps"
            )
            self.prompt = prompt
            self.answerTime = answerTime
            self.now = now
            apps = store.load()
        }

        // MARK: Approved apps

        /// The approved app whose key this is. That alone doesn't give access: the program using
        /// the key must fit the app's `protection` too. Compares with every app's hash, each in
        /// constant time, so the time taken says nothing about how close a guess was.
        func app(forKey key: String) -> LocalControlApp? {
            let hash = Self.hash(key)
            var match: LocalControlApp?
            for app in apps where Self.constantTimeEqual(app.keyHash, hash) {
                match = app
            }
            return match
        }

        /// Takes an app's access away, at once.
        func remove(_ id: LocalControlApp.ID) {
            apps.removeAll { $0.id == id }
            requests = requests.filter { _, request in
                switch request.phase {
                case .approved(id, _), .collected(id, _, _): false
                default: true
                }
            }
            save()
        }

        // MARK: Requests for approval

        /// Starts a request and shows it to the user, unless one is waiting or requests are paused.
        /// `name` must come from `LocalControlAppName.cleaned`; `peer` is the program that asks,
        /// and the one its key will be for.
        func request(name: String, from peer: LocalControlPeer) -> RequestResult {
            if let refusal = refusalOfNewRequests() {
                return refusal
            }
            guard let protection = LocalControlProtection(peer.signature) else { return .uncertain }
            let id = Self.randomToken()
            let hash = Self.hash(id)
            let deadline = now() + answerTime
            requests[hash] = Request(
                name: name, programPath: peer.programPath, protection: protection, phase: .pending,
                deadline: deadline
            )
            scheduleExpiry()
            prompt.show(
                appName: name, program: LocalControlProgram(path: peer.programPath), protection: protection
            ) { [weak self] allowed in
                self?.answer(hash, allowed: allowed)
            }
            return .created(id: id, expiresIn: seconds(until: deadline))
        }

        /// Why no request can start now, whoever asks, or nil if one can.
        func refusalOfNewRequests() -> RequestResult? {
            settle()
            if let waiting = requests.values.first(where: \.isPending) {
                return .busy(retryAfter: seconds(until: waiting.deadline))
            }
            if let pausedUntil, pausedUntil > now() {
                return .paused(retryAfter: seconds(until: pausedUntil))
            }
            return nil
        }

        /// Whether the key of this request was handed out, so that asking again would hand it out a
        /// second time.
        func hasHandedOutKey(ofRequest id: String) -> Bool {
            settle()
            if case .collected? = requests[Self.hash(id)]?.phase {
                return true
            }
            return false
        }

        func hasRequest(_ id: String) -> Bool {
            settle()
            return requests[Self.hash(id)] != nil
        }

        /// The state of a request, or nil when there is none with this id that `peer` may ask
        /// about: the key goes only to a program it will work for. An approved request gives its
        /// key to the first such caller. For `recoverTime` after that the same process can have it
        /// again, which hands out nothing new, and then the request is forgotten.
        func status(ofRequest id: String, from peer: LocalControlPeer) -> RequestStatus? {
            settle()
            let hash = Self.hash(id)
            guard let request = requests[hash] else { return nil }
            switch request.protection.verdict(for: peer.signature) {
            case .accepted: break
            case .refused: return nil
            case .uncertain: return .uncertain
            }
            switch request.phase {
            case .pending: return .pending(expiresIn: seconds(until: request.deadline))
            case .denied: return .denied
            case .expired: return .expired
            case let .approved(app, key):
                requests[hash]?.phase = .collected(app: app, key: key, by: Collector(peer))
                requests[hash]?.deadline = now() + Self.recoverTime
                save()
                scheduleExpiry()
                return .approved(key: key)
            case let .collected(_, key, collector):
                guard collector == Collector(peer) else { return nil }
                // Whoever holds the other end of the connection reads the answer, so it must be
                // this process alone.
                switch peer.exclusiveSocket {
                case true?: return .approved(key: key)
                case false?: return nil
                case nil: return .uncertain
                }
            }
        }

        /// The user's answer. Ignored unless that very request is still waiting, so a click on a
        /// question that has just expired, or whose switch was just turned off, approves nothing.
        private func answer(_ hash: Data, allowed: Bool) {
            settle()
            guard let request = requests[hash], request.isPending else { return }
            prompt.dismiss()
            if allowed {
                let key = Self.randomToken()
                let app = LocalControlApp(
                    id: UUID(), name: request.name, programPath: request.programPath,
                    keyHash: Self.hash(key), approvedAt: Date(), protection: request.protection
                )
                apps.append(app)
                requests[hash]?.phase = .approved(app: app.id, key: key)
                requests[hash]?.deadline = now() + Self.collectTime
                allowRequestsAgain()
            } else {
                requests[hash]?.phase = .denied
                requests[hash]?.deadline = now() + Self.outcomeTime
                pause()
            }
            scheduleExpiry()
        }

        /// Forgets every request and closes the prompt. An approval whose key was not collected
        /// goes too. The apps that have their key stay approved.
        func cancelRequests() {
            expiry?.cancel()
            expiry = nil
            let uncollected = uncollectedApps
            requests.removeAll()
            if !uncollected.isEmpty {
                apps.removeAll { uncollected.contains($0.id) }
            }
            prompt.dismiss()
        }

        /// Ends the pause after refused requests: the user approved one, or used the switch.
        func allowRequestsAgain() {
            unansweredInARow = 0
            pausedUntil = nil
        }

        private func pause() {
            let doublings = min(unansweredInARow, 10)
            unansweredInARow += 1
            pausedUntil = now() + min(Self.firstPause * (1 << doublings), Self.maximumPause)
        }

        /// Applies every deadline that has passed. Called before each read, so nothing depends on
        /// the timer below being punctual.
        private func settle() {
            let time = now()
            for (hash, request) in requests where request.deadline <= time {
                switch request.phase {
                case .pending:
                    requests[hash]?.phase = .expired
                    requests[hash]?.deadline = time + Self.outcomeTime
                    prompt.dismiss()
                    pause()
                case let .approved(app, _):
                    requests[hash] = nil
                    apps.removeAll { $0.id == app }
                case .denied, .expired, .collected:
                    requests[hash] = nil
                }
            }
        }

        /// Wakes up at the next deadline, to close an unanswered prompt.
        private func scheduleExpiry() {
            expiry?.cancel()
            guard let next = requests.values.map(\.deadline).min() else { return }
            let delay = now().duration(to: next)
            expiry = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                settle()
                scheduleExpiry()
            }
        }

        private var uncollectedApps: Set<UUID> {
            Set(requests.values.compactMap { request in
                if case let .approved(app, _) = request.phase {
                    return app
                }
                return nil
            })
        }

        private func save() {
            let uncollected = uncollectedApps
            store.save(apps.filter { !uncollected.contains($0.id) })
        }

        /// Whole seconds until `deadline`, rounded up.
        private func seconds(until deadline: ContinuousClock.Instant) -> Int {
            let left = now().duration(to: deadline).components
            return max(1, Int(left.seconds) + (left.attoseconds > 0 ? 1 : 0))
        }

        // MARK: Secrets

        /// 256 bits from the system's random source, as 64 hex digits.
        private static func randomToken() -> String {
            SymmetricKey(size: .bits256).withUnsafeBytes { bytes in
                bytes.map { String(format: "%02x", $0) }.joined()
            }
        }

        static func hash(_ secret: String) -> Data {
            Data(SHA256.hash(data: Data(secret.utf8)))
        }

        /// Looks at every byte whether or not an earlier one differed.
        static func constantTimeEqual(_ first: Data, _ second: Data) -> Bool {
            guard first.count == second.count else { return false }
            return zip(first, second).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
        }
    }
#endif
